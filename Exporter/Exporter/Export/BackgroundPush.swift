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
        case notConfirmed
    }

    /// 整轮期限：从这批里最早的一次唤醒算起（含约 2 秒合并等待），覆盖读取、编码、发送和安排通知。
    /// 后台唤醒通常只有约 30 秒可用；留出余量后在 25 秒时收尾，每个系统回调恰好结束一次。
    nonisolated static let roundDeadline: Duration = .seconds(25)

    private let configuration: () -> Configuration?
    private let fetchPage: ([HealthMetric], Int) async throws -> HealthKitManager.BackgroundPage
    private let sender: (Configuration, POSTStartAuthorization) -> any ExportSender
    private let commit: (HealthKitManager.FetchOutcome, SendReceipt) -> Void
    // Persist the completed send independently of local notification settings or awaits.
    private let recordAttempt: (SendAttempt) -> Void
    /// 读取结果单独记录（nil = 读取成功），不产生发送记录。
    private let recordRead: (BackgroundReadStatus.Unreadable?, Date) -> Void
    private let report: (ResultNotice) async -> Void
    private let encode: ([HealthSample], Bool) async -> Data
    private let batchingDelay: Duration
    private let deadline: Duration
    private let waitForDeadline: (ContinuousClock.Instant) async throws -> Void
    private let pageSize: Int
    private let logger = Logger(subsystem: "cn.Teethe.HealthExporter", category: "BackgroundPush")
    private var pending: [Wake] = []
    private var worker: Task<Void, Never>?
    private var currentRound: Round?
    private var activeStartAuthorization: POSTStartAuthorization?

    init(configuration: @escaping () -> Configuration?,
         fetchPage: @escaping ([HealthMetric], Int) async throws -> HealthKitManager.BackgroundPage,
         sender: @escaping (Configuration, POSTStartAuthorization) -> any ExportSender,
         commit: @escaping (HealthKitManager.FetchOutcome, SendReceipt) -> Void,
         recordAttempt: @escaping (SendAttempt) -> Void = { _ in },
         recordRead: @escaping (BackgroundReadStatus.Unreadable?, Date) -> Void = { _, _ in },
         report: @escaping (ResultNotice) async -> Void = { _ in },
         encode: (([HealthSample], Bool) async -> Data)? = nil,
         device: ExportDocument.DeviceInfo,
         batchingDelay: Duration = .seconds(2),
         deadline: Duration = BackgroundPush.roundDeadline,
         waitForDeadline: ((ContinuousClock.Instant) async throws -> Void)? = nil,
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
        self.pageSize = pageSize
    }

    /// 每次系统唤醒（或解锁后的重试）交一个结束回调。回调恰好调用一次：
    /// 本轮完成、整轮期限到或推送被撤销时，以先到者为准。
    @discardableResult
    func notify(completion: @escaping () -> Void) -> Task<Void, Never>? {
        guard configuration() != nil else {
            completion()
            return nil
        }
        pending.append(Wake(deadline: .now.advanced(by: deadline), completion: completion))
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
        currentRound?.end()
        completePending()
    }

    private func drain() async {
        defer {
            worker = nil
            // A new opt-in may enqueue notifications while a cancelled fetch is unwinding.
            if !pending.isEmpty { worker = Task { await drain() } }
        }
        while let first = pending.first, !Task.isCancelled {
            // 期限从这批最早的唤醒算起；排在上一轮后面的唤醒剩余时间更少，合并等待也不超过期限。
            let roundDeadline = first.deadline
            do {
                try await Task.sleep(until: min(ContinuousClock.now.advanced(by: batchingDelay), roundDeadline),
                                     clock: .continuous)
            } catch {
                return
            }
            let batch = pending
            pending.removeAll()
            let round = Round()
            currentRound = round
            await round.run(until: roundDeadline, waitingWith: waitForDeadline) { [weak self] round in
                await self?.push(round)
            }
            if currentRound === round { currentRound = nil }
            if round.expired {
                logger.notice("Background push round reached its deadline; unsent pages stay pending.")
            }
            // Give the report its scheduling attempt before completing the HealthKit wakes.
            batch.forEach { $0.complete() }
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
    private func push(_ round: Round) async {
        guard let config = configuration(), round.isLive else { return }
        activeStartAuthorization = round.startAuthorization
        defer {
            // 过期后被放弃的一轮可能晚于新一轮才退出，不能清掉新一轮的发送许可。
            if activeStartAuthorization === round.startAuthorization { activeStartAuthorization = nil }
        }

        var excluded = Set<HealthMetric>()
        var failed = Set<HealthMetric>()
        var anyRead = false
        var sentCount = 0
        var notice: ResultNotice?
        while round.isLive {
            let metrics = config.metrics.filter { !excluded.contains($0) }
            guard !metrics.isEmpty else { break }
            let page: HealthKitManager.BackgroundPage
            do {
                page = try await fetchPage(metrics, pageSize)
            } catch {
                if isCurrent(config, round), !isCancellation(error) {
                    logger.error("Background push could not read samples; anchors were not advanced.")
                    recordRead(anyRead ? .partial(count: max(1, failed.count)) : .all, Date())
                }
                break
            }
            guard isCurrent(config, round) else { break }
            failed.formUnion(page.failedMetrics)
            anyRead = anyRead || !page.readMetrics.isEmpty
            recordRead(failed.isEmpty ? nil : (anyRead ? .partial(count: failed.count) : .all), Date())
            if !page.failedMetrics.isEmpty {
                logger.error("Background push could not read some sample types; their anchors were kept.")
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
                    recordAttempt(SendAttempt(date: Date(), origin: .background, outcome: outcome))
                }
                logger.error("Background push delivery was not confirmed; anchors were not advanced.")
                notice = .notConfirmed
                break
            }
            guard isCurrent(config, round) else { break }
            let date = Date()
            commit(outcome, receipt.dated(at: date, origin: .background))
            guard isCurrent(config, round) else { break }
            sentCount += outcome.samples.count
            recordAttempt(SendAttempt(date: date, origin: .background,
                                      outcome: .success(sampleCount: sentCount, destination: receipt.destination)))
            notice = .success(sampleCount: sentCount, destination: receipt.destination)
            guard page.hasMore else { break }
            // 已读到末尾、本页已提交的指标，本轮不再查；读不出或被跳过的也不在本轮反复重试。
            excluded.formUnion(page.completedMetrics)
            excluded.formUnion(page.failedMetrics)
            excluded.formUnion(outcome.skippedMetrics)
        }
        guard let notice, isCurrent(config, round) else { return }
        await report(notice)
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
    let startAuthorization = POSTStartAuthorization()
    private(set) var isLive = true
    private(set) var expired = false
    private var task: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var onEnd: (() -> Void)?

    func run(until deadline: ContinuousClock.Instant,
             waitingWith wait: @escaping (ContinuousClock.Instant) async throws -> Void,
             _ body: @escaping (Round) async -> Void) async {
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
                self.expired = self.isLive
                self.end()
            }
        }
    }

    func end() {
        guard isLive else { return }
        isLive = false
        startAuthorization.invalidate()
        task?.cancel()
        watchdog?.cancel()
        let onEnd = self.onEnd
        self.onEnd = nil
        onEnd?()
    }
}
