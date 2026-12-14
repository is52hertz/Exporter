import Foundation
import Observation
import OSLog

@MainActor
final class BackgroundPush {
    nonisolated struct Configuration: Equatable, Sendable {
        let metrics: [HealthMetric]
        let endpoint: String
        let backupEndpoint: String
        let authorizationHeader: String
        let includeUUID: Bool
    }

    nonisolated enum ResultNotice: Equatable, Sendable {
        case success(sampleCount: Int, destination: SendReceipt.Destination)
        /// 一轮里有的页送到主地址、有的页送到备用地址。
        case splitSuccess(primaryCount: Int, backupCount: Int)
        case notConfirmed

        init?(_ outcome: SendAttempt.Outcome) {
            switch outcome {
            case .success(let count, let destination): self = .success(sampleCount: count, destination: destination)
            case .splitSuccess(let primary, let backup): self = .splitSuccess(primaryCount: primary, backupCount: backup)
            case .deliveryUnconfirmed, .failure: return nil
            }
        }
    }

    /// 整轮期限：从收到观察回调的那一刻（单调时钟）算起，覆盖冷启动等待钥匙串、排队、约 2 秒合并等待、
    /// 读取、编码、发送和安排通知。后台唤醒通常只有约 30 秒可用；留出余量后在 25 秒时收尾，
    /// 每个系统回调恰好结束一次。
    nonisolated static let roundDeadline: Duration = .seconds(25)

    private let configuration: () -> Configuration?
    private let fetchPage: ([HealthMetric], Int) async throws -> HealthKitManager.BackgroundPage
    private let sender: (Configuration, POSTStartAuthorization) -> any ExportSender
    private let commit: (HealthKitManager.FetchOutcome, SendReceipt) -> Void
    // Persist the completed send independently of local notification settings or awaits.
    private let recordAttempt: (SendAttempt) -> Void
    /// 读取结果单独记录（nil = 读取成功），不产生发送记录。
    private let recordRead: (BackgroundReadStatus.Unreadable?, Date) -> Void
    /// 第二个参数：本轮是否仍有效（含时钟），供通知在异步等待之后、安排之前重新核对。
    /// 第三个参数是本轮的线程安全启动许可，通知在后台队列交给系统前也要认领它。
    private let report: (ResultNotice, @escaping @MainActor () -> Bool, POSTStartAuthorization) async -> Void
    private let encode: ([HealthSample], Bool) async -> Data
    private let batchingDelay: Duration
    private let deadline: Duration
    private let waitForDeadline: (ContinuousClock.Instant) async throws -> Void
    /// 单调时钟。期限判断（入轮、POST 启动许可、提交前复核）都看它，不只看标志。
    private let now: @Sendable () -> ContinuousClock.Instant
    private let pageSize: Int
    private let logger = Logger(subsystem: "cn.Teethe.HealthExporter", category: "BackgroundPush")
    private var pending: [Wake] = []
    private var worker: Task<Void, Never>?
    private var currentRound: Round?
    /// 进行中的合并等待及其结束时刻。
    private var coalescing: (wait: Task<Void, Never>, until: ContinuousClock.Instant)?
    private var activeStartAuthorization: POSTStartAuthorization?

    init(configuration: @escaping () -> Configuration?,
         fetchPage: @escaping ([HealthMetric], Int) async throws -> HealthKitManager.BackgroundPage,
         sender: @escaping (Configuration, POSTStartAuthorization) -> any ExportSender,
         commit: @escaping (HealthKitManager.FetchOutcome, SendReceipt) -> Void,
         recordAttempt: @escaping (SendAttempt) -> Void = { _ in },
         recordRead: @escaping (BackgroundReadStatus.Unreadable?, Date) -> Void = { _, _ in },
         report: @escaping (ResultNotice, @escaping @MainActor () -> Bool, POSTStartAuthorization) async -> Void = { _, _, _ in },
         encode: (([HealthSample], Bool) async -> Data)? = nil,
         device: ExportDocument.DeviceInfo,
         batchingDelay: Duration = .seconds(2),
         deadline: Duration = BackgroundPush.roundDeadline,
         waitForDeadline: ((ContinuousClock.Instant) async throws -> Void)? = nil,
         now: (@Sendable () -> ContinuousClock.Instant)? = nil,
         pageSize: Int = HealthKitManager.backgroundPageSize) {
        self.configuration = configuration
        self.fetchPage = fetchPage
        self.sender = sender
        self.commit = commit
        self.recordAttempt = recordAttempt
        self.recordRead = recordRead
        self.report = report
        self.encode = encode ?? { samples, includeUUID in
            await Task.detached(priority: .utility) {
                JSONExporter.encode(ExportDocument(
                    samples: samples, device: device,
                    range: .init(mode: .incremental, start: nil, end: nil),
                    includeUUID: includeUUID))
            }.value
        }
        self.batchingDelay = batchingDelay
        self.deadline = deadline
        self.waitForDeadline = waitForDeadline ?? { try await Task.sleep(until: $0, clock: .continuous) }
        self.now = now ?? { ContinuousClock.now }
        self.pageSize = pageSize
    }

    /// 一次唤醒的绝对期限。receivedAt 是收到观察回调时记下的单调时钟时刻；没有时按现在算。
    func wakeDeadline(receivedAt: ContinuousClock.Instant? = nil) -> ContinuousClock.Instant {
        (receivedAt ?? now()).advanced(by: deadline)
    }

    /// 每次系统唤醒（或解锁后的重试）交一个结束回调。回调恰好调用一次：
    /// 本轮完成、整轮期限到或推送被撤销时，以先到者为准。deadline 为 nil 时从现在起算。
    @discardableResult
    func notify(deadline: ContinuousClock.Instant? = nil, completion: @escaping () -> Void) -> Task<Void, Never>? {
        enqueue(Wake(deadline: deadline ?? wakeDeadline(), completion: completion))
    }

    /// 唤醒要先等前置条件（冷启动时钥匙串仍在读取）再入队。期限仍从唤醒时算，等待也计入：
    /// 到期就结束回调，不等共享的读取；读取晚于期限完成时不再入队、不发请求。
    func notify(deadline: ContinuousClock.Instant,
                after prerequisite: @escaping @MainActor () async -> Bool,
                completion: @escaping () -> Void) {
        let wake = Wake(deadline: deadline, completion: completion)
        guard now() < deadline else {
            wake.complete()
            return
        }
        let watchdog = Task { [waitForDeadline] in
            do {
                try await waitForDeadline(deadline)
            } catch {
                return
            }
            wake.complete()
        }
        Task { [weak self] in
            let ready = await prerequisite()
            watchdog.cancel()
            guard let self, ready, !wake.isCompleted else {
                wake.complete()
                return
            }
            self.enqueue(wake)
        }
    }

    @discardableResult
    private func enqueue(_ wake: Wake) -> Task<Void, Never>? {
        guard !wake.isCompleted, now() < wake.deadline, configuration() != nil else {
            wake.complete()
            return nil
        }
        pending.append(wake)
        // 合并等待会把这个唤醒拖过期限：提前结束等待，立即开始。
        if let coalescing, wake.deadline <= coalescing.until { coalescing.wait.cancel() }
        if worker == nil {
            worker = Task { await drain() }
        }
        return worker
    }

    /// The tracked settings are MainActor-only. Observation calls back synchronously before
    /// the setting changes. Revoke transport permission here, not in a queued actor job.
    func trackConfiguration(_ read: () -> Configuration?,
                            onChange: @escaping @MainActor @Sendable () -> Void = {}) -> Configuration? {
        withObservationTracking(read, onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.revokeActiveStart()
                onChange()
            }
        })
    }

    private func revokeActiveStart() {
        activeStartAuthorization?.invalidate()
        activeStartAuthorization = nil
    }

    func cancel() {
        revokeActiveStart()
        worker?.cancel()
        // 不等在途的读取、编码、发送或通知退出：立即结束本轮并完成回调，迟到的结果不再提交。
        currentRound?.cancel()
        completePending()
    }

    private func drain() async {
        defer {
            worker = nil
            // A new opt-in may enqueue notifications while a cancelled fetch is unwinding.
            if !pending.isEmpty { worker = Task { await drain() } }
        }
        while !pending.isEmpty, !Task.isCancelled {
            // 合并等待：只有排队的唤醒都还剩超过一个窗口时才等；剩余时间不足窗口就直接开始。
            // 等待期间来了剩余时间不足的唤醒（如冷启动等了很久才入队），enqueue 会提前结束等待。
            let windowEnd = now().advanced(by: batchingDelay)
            if batchingDelay > .zero, windowEnd < pending.map(\.deadline).min()! {
                let wait = Task { [waitForDeadline] in _ = try? await waitForDeadline(windowEnd) }
                coalescing = (wait, windowEnd)
                await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
                coalescing = nil
                guard !Task.isCancelled else { return }
            }
            let batch = pending
            pending.removeAll()
            // 按当下时钟逐个结束已过期的唤醒；期限只取仍有效的唤醒里最早的那个，
            // 过期的旧唤醒不会让还有时间的新唤醒跟着跳过。
            let current = now()
            var live: [Wake] = []
            for wake in batch where !wake.isCompleted {
                if current < wake.deadline {
                    live.append(wake)
                } else {
                    logger.notice("Background push wake reached its deadline before its round could start.")
                    wake.complete()
                }
            }
            guard let roundDeadlineNow = live.map(\.deadline).min() else { continue }
            let round = Round(deadline: roundDeadlineNow, now: now)
            currentRound = round
            await round.run(waitingWith: waitForDeadline) { [weak self] round in
                await self?.push(round)
            }
            if currentRound === round { currentRound = nil }
            let timedOut = !round.cancelled && (round.expired || now() >= round.deadline)
            if timedOut {
                logger.notice("Background push round reached its deadline; unsent pages stay pending.")
                // 只有读取阶段超时才算「没读完」：由收尾记录一次，迟到的读取结果不能再改状态。
                // 主动取消、编码 / 发送 / 通知阶段超时都不记录读取状态。
                if round.phase == .reading { recordRead(.interrupted, Date()) }
            }
            // Give the report its scheduling attempt before completing the HealthKit wakes.
            live.forEach { $0.complete() }
        }
    }

    private func completePending() {
        let batch = pending
        pending.removeAll()
        batch.forEach { $0.complete() }
    }

    private func isCurrent(_ config: Configuration, _ round: Round) -> Bool {
        round.isLive && !Task.isCancelled && activeStartAuthorization === round.startAuthorization
            && configuration() == config
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// 一轮：逐页读取 → 编码 → 发送 → 收到完整成功响应后只提交这一页的进度，直到读完、失败或期限到。
    /// 某页失败就停在这一页，已成功的页不会重发；下一轮从这一页的进度继续。
    /// 读取状态：非授权类读取错误立即记录（保留上次成功时间）；只有所有页都读完、确有指标读出且
    /// 本轮没有任何读取失败，才记一次整轮读取成功。全部因未授权跳过不算成功。
    private func push(_ round: Round) async {
        guard let config = configuration(), round.isLive else { return }
        activeStartAuthorization = round.startAuthorization
        defer {
            // 过期后被放弃的一轮可能晚于新一轮才退出，不能清掉新一轮的发送许可。
            if activeStartAuthorization === round.startAuthorization { activeStartAuthorization = nil }
        }

        var excluded = Set<HealthMetric>()
        var failed = Set<HealthMetric>()
        var readEver = Set<HealthMetric>()
        // 按目的地累计：多页可能先后走主、备用地址（回退规则不变），不能把总数记到最后一页的地址上。
        var sent: [SendReceipt.Destination: Int] = [:]
        var notice: ResultNotice?
        while round.isLive {
            let metrics = config.metrics.filter { !excluded.contains($0) }
            guard !metrics.isEmpty else { break }
            let page: HealthKitManager.BackgroundPage
            round.phase = .reading
            do {
                page = try await fetchPage(metrics, pageSize)
            } catch {
                if isCurrent(config, round), !isCancellation(error) {
                    round.phase = .working
                    logger.error("Background push could not read samples; anchors were not advanced.")
                    recordRead(Self.readFailure(failed.union(metrics), read: readEver), Date())
                }
                break
            }
            guard isCurrent(config, round) else { break }
            round.phase = .working
            failed.formUnion(page.failedMetrics)
            readEver.formUnion(page.readMetrics)
            if !page.failedMetrics.isEmpty {
                logger.error("Background push could not read some sample types; their anchors were kept.")
                recordRead(Self.readFailure(failed, read: readEver), Date())
            } else if !page.hasMore, failed.isEmpty, !readEver.isEmpty {
                recordRead(nil, Date())
            }

            let outcome = page.outcome
            guard !outcome.samples.isEmpty else { break }
            let data = await encode(outcome.samples, config.includeUUID)
            guard isCurrent(config, round) else { break }

            let receipt: SendReceipt
            do {
                receipt = try await sender(config, round.startAuthorization).send(data)
            } catch {
                guard isCurrent(config, round), !isCancellation(error) else { break }
                if let outcome = SendAttempt.Outcome(sendError: error) {
                    recordAttempt(SendAttempt(date: Date(), origin: .background, outcome: outcome,
                                              reason: SendAttempt.Reason(sendError: error)))
                }
                logger.error("Background push delivery was not confirmed; anchors were not advanced.")
                notice = .notConfirmed
                break
            }
            guard isCurrent(config, round) else { break }
            let date = Date()
            commit(outcome, receipt.dated(at: date, origin: .background))
            guard isCurrent(config, round) else { break }
            sent[receipt.destination, default: 0] += outcome.samples.count
            if let total = SendAttempt.Outcome.delivered(primaryCount: sent[.primary] ?? 0,
                                                         backupCount: sent[.backup] ?? 0) {
                recordAttempt(SendAttempt(date: date, origin: .background, outcome: total))
                notice = ResultNotice(total)
            }
            guard page.hasMore else { break }
            // 已读到末尾、本页已提交的指标，本轮不再查；读不出或被跳过的也不在本轮反复重试。
            excluded.formUnion(page.completedMetrics)
            excluded.formUnion(page.failedMetrics)
            excluded.formUnion(outcome.skippedMetrics)
        }
        guard let notice, isCurrent(config, round) else { return }
        await report(notice, { [weak self] in self?.isCurrent(config, round) ?? false }, round.startAuthorization)
    }

    /// 读不出的范围：除读不出的项以外再没有读成功的指标就是「全部」，否则是其中几项。
    /// 同一项前一页读出、后一页读不出，算读不出。
    private static func readFailure(_ failing: Set<HealthMetric>,
                                    read: Set<HealthMetric>) -> BackgroundReadStatus.Unreadable {
        read.subtracting(failing).isEmpty ? .all : .partial(count: failing.count)
    }
}

/// 一次系统唤醒的结束回调与它的期限；回调最多调用一次。
@MainActor
private final class Wake {
    let deadline: ContinuousClock.Instant
    private var completion: (() -> Void)?

    init(deadline: ContinuousClock.Instant, completion: @escaping () -> Void) {
        self.deadline = deadline
        self.completion = completion
    }

    var isCompleted: Bool { completion == nil }

    func complete() {
        let completion = self.completion
        self.completion = nil
        completion?()
    }
}

/// 一轮推送。正常结束、期限到或被撤销时只收尾一次：撤销尚未开始的请求、取消在途工作，
/// 之后 isLive 为假，迟到的结果不再记录读取状态、提交进度、写发送记录或安排通知。
/// 收尾不等待在途工作退出（读取、编码、网络或通知可能卡住）。
@MainActor
private final class Round {
    let deadline: ContinuousClock.Instant
    let startAuthorization: POSTStartAuthorization
    private let now: @Sendable () -> ContinuousClock.Instant
    enum Phase { case idle, reading, working }

    private var running = true
    private(set) var expired = false
    /// 被 BackgroundPush.cancel() 撤销（不是超时）。
    private(set) var cancelled = false
    /// 当前在读取健康数据还是在之后的编码 / 发送 / 通知。
    var phase: Phase = .idle
    private var task: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var onEnd: (() -> Void)?

    init(deadline: ContinuousClock.Instant, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.deadline = deadline
        self.now = now
        startAuthorization = POSTStartAuthorization(deadline: deadline, now: now)
    }

    /// 未收尾且时钟未到期限。看时钟而不只看标志：watchdog 晚于期限才运行时也挡住迟到的工作。
    var isLive: Bool { running && now() < deadline }

    func run(waitingWith wait: @escaping (ContinuousClock.Instant) async throws -> Void,
             _ body: @escaping (Round) async -> Void) async {
        let deadline = self.deadline
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            onEnd = { continuation.resume() }
            task = Task {
                await body(self)
                self.end()
            }
            watchdog = Task {
                do {
                    try await wait(deadline)
                } catch {
                    return
                }
                self.expired = self.running
                self.end()
            }
        }
    }

    func cancel() {
        guard running else { return }
        cancelled = true
        end()
    }

    func end() {
        guard running else { return }
        running = false
        startAuthorization.invalidate()
        task?.cancel()
        watchdog?.cancel()
        let onEnd = self.onEnd
        self.onEnd = nil
        onEnd?()
    }
}
