//
//  ExportModel.swift
//  Exporter
//
//  UI 协调层：授权、探测、读取、JSON 生成与发送。
//  重活（查询/编码）经由 HealthKitManager 的 nonisolated 方法与 Task.detached 移出主线程，
//  所有 @Observable 状态更新仍在主线程，避免数据竞争与界面冻结。
//

import Foundation
import UIKit

@MainActor
@Observable
final class ExportModel {
    let settings: AppSettings
    let health: HealthKitManager
    private let manualSender: (any ExportFileSender)?
    /// 仅供测试：按本次发送用的设置构造手动发送（用来确认重发总是用当前设置）。
    private let manualSenderFactory: (@Sendable (ManualSendTarget) -> any ExportFileSender)?
    /// 导出文件的专用目录（明确的文件保护；启动清理）。
    let files: ExportFileStore

    // 导出产物（大数据落盘，仅轻量摘要驻留内存，避免巨型字符串卡渲染）
    var exportFileURL: URL? {
        didSet {
            if exportFileURL != oldValue { clearManualSendFeedback() }
        }
    }
    var exportByteCount = 0
    var previewSnippet = ""
    var previewTruncated = false
    var sampleCount = 0
    var metricCounts: [MetricCount] = []
    /// 本次所选、但没能读取的指标（按注册顺序）。预览里标「未能读取」，不猜是不是权限问题。
    var unreadMetrics: [HealthMetric] = []
    var dataStart: Date?
    var dataEnd: Date?

    var isWorking = false
    /// 正在读取 / 生成文件（可取消）。发送时 isWorking 也为真，但不显示取消读取。
    private(set) var isReading = false
    private var readTask: Task<Void, Never>?
    private var readID: UUID?
    /// 仅供测试：每写完一块导出文件（参数为 .partial 暂存文件）在后台线程调用一次。
    var afterArtifactChunk: (@Sendable (URL) throws -> Void)?
    /// 仅供测试：替换读取个人资料。真实读取是同步的 HealthKit 调用，模拟器上 healthd 慢时会长时间占住线程；
    /// 用假查询引擎的测试不应依赖它。线上为 nil。
    var readProfileOverride: (@Sendable () -> ExportProfile)?
    var statusMessage: String?
    var errorMessage: String?
    var showPreview = false {
        didSet {
            if oldValue && !showPreview {
                // 预览关闭后不把已经呈现的发送错误转交给首页重复弹窗。
                if let outcome = manualSendOutcome {
                    switch outcome.result {
                    case .success: break
                    case .deliveryUnconfirmed, .failure: errorMessage = nil
                    }
                }
                clearManualSendFeedback()
                pendingAddressChange = nil
            }
        }
    }

    /// 重发保留的文件时地址与原发送时不同：等用户确认（预览里弹出确认框）。
    var pendingAddressChange: SendAddressChange?

    // 预览反馈只属于当前手动发送，不从首页保存的收据恢复。
    private(set) var isSending = false
    /// 正在上传的文件：上传期间不删除（新导出替换、启动清理都跳过它）。
    private(set) var sendingFileURL: URL?
    private(set) var manualSendOutcome: ManualSendOutcome?
    private var manualFeedbackAttemptID: UUID?

    struct ManualSendOutcome {
        enum Result: Equatable {
            case success(sampleCount: Int, destination: SendReceipt.Destination)
            case deliveryUnconfirmed
            case failure
        }

        let id: UUID
        let result: Result
        /// 已为当前这份文件写下有效的待恢复标记（只有这时才说「文件已保留」）。
        var fileKept = false
    }

    // 授权
    var authorizationDetermined = false
    var showAuthSettingsAlert = false
    /// 请求前的多面板流程说明（健康数据 + 用药 + 验光处方共三个系统面板依次弹出）。
    var showAuthFlowNotice = false

    // 各指标最近样本（保守探测：有=已授权且有数据；空=未授权或无数据；失败=未能读取）。
    // 懒探测：展开某分类时才查询该组，结果缓存；probeStates 区分「查询中」与「已结束」，
    // 查询没返回时不显示「无数据」。
    private(set) var probeResults: [HealthMetric: HealthKitManager.LatestProbe] = [:]
    private(set) var probeStates: [HealthCategory: ProbeState] = [:]
    /// 每个分类当前这一轮探测的标识：只有仍是当前一轮的结果才写回，迟到的旧结果丢弃。
    private var probeGenerations: [HealthCategory: UUID] = [:]
    /// 待派发的单项探测（所有分类共用一个有界窗口，按登记顺序派发）。
    @ObservationIgnored private var probeQueue: [ProbeJob] = []
    /// 已派发、还没收尾的单项探测。被取消的也留在这里直到它真正结束，所以窗口上限对在途查询始终成立。
    @ObservationIgnored private var probeRunning: [UUID: (job: ProbeJob, task: Task<Void, Never>)] = [:]
    /// 当前一轮里已经返回的结果：整个分类都返回后才一起写进 probeResults。
    @ObservationIgnored private var probePartial: [HealthCategory: [HealthMetric: HealthKitManager.LatestProbe]] = [:]
    /// 每一轮还没返回的指标。
    @ObservationIgnored private var probePending: [UUID: Set<HealthMetric>] = [:]
    /// 等某一轮结束（或被作废）的调用方。
    @ObservationIgnored private var probeWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// 进入过后台（如去系统设置改权限）；回到前台时刷新可见分类。
    private var needsForegroundRefresh = false
    private var authorizationRefreshID: UUID?

    /// 一项待派发的探测：只执行登记时的那一轮（generation），派发前和写回前都核对。
    nonisolated private struct ProbeJob: Sendable {
        let id = UUID()
        let metric: HealthMetric
        let category: HealthCategory
        let generation: UUID
    }

    /// 仅供测试：在途（已派发未收尾）的单项探测数。
    var probeInFlightCount: Int { probeRunning.count }

    enum ProbeState: Equatable {
        case loading
        case finished
    }

    /// 首页指标副标题对应的状态。
    enum ProbeDisplay: Equatable {
        case loading
        case latest(Date)
        /// 无数据或未授权（HealthKit 不区分二者）。
        case empty
        /// 这次没能读取（不猜权限）。
        case failed
    }

    // 大导出确认弹层（非 nil 即显示）
    var confirm: LargeExportConfirm?

    /// 确认弹层背后的条数估算（有上限的查询，任务链上的一环）。
    private var fetchTask: Task<Void, Never>?
    /// 当前估算的标识：只有仍是当前估算的结果才写回弹层，迟到结果不会覆盖新结果。
    private var estimateID: UUID?
    /// 读后兜底弹出确认时已经读完的结果：「继续全部」直接用它，不再查询。估算弹层没有这份结果。
    private var pendingOutcome: HealthKitManager.FetchOutcome?

    /// 大导出确认状态。estimatedCount 为 nil 表示仍在估算。
    struct LargeExportConfirm {
        let spanText: String
        var estimatedCount: Int?
        let recentDays: Int
        /// 估算到了上限：实际条数可能更多，显示「至少 N 条」。
        var estimateIsLowerBound = false
    }

    /// 估算条数从无到有时的读屏播报（复用弹层里的文案）；其他变化不播报。internal：供单测。
    static func estimateAnnouncement(previousCount: Int?, confirm: LargeExportConfirm?) -> String? {
        guard previousCount == nil, let confirm, let count = confirm.estimatedCount else { return nil }
        return confirm.estimateIsLowerBound ? "至少 \(count) 条样本" : "约 \(count) 条样本"
    }

    /// 预览摘要里展示的单指标条数。后台任务中构造，需脱离 MainActor 隔离。
    nonisolated struct MetricCount: Identifiable, Sendable {
        let type: String
        let count: Int
        var id: String { type }

        var displayName: String {
            HealthMetric(rawValue: type)?.displayName ?? type
        }
    }

    convenience init() {
        self.init(settings: AppSettings(), health: HealthKitManager())
    }

    init(settings: AppSettings, health: HealthKitManager, manualSender: (any ExportFileSender)? = nil,
         files: ExportFileStore = .live,
         manualSenderFactory: (@Sendable (ManualSendTarget) -> any ExportFileSender)? = nil) {
        self.settings = settings
        self.health = health
        self.manualSender = manualSender
        self.manualSenderFactory = manualSenderFactory
        self.files = files
    }

    var canRead: Bool { !settings.selectedMetrics.isEmpty }

    private var selectedMetricsInOrder: [HealthMetric] {
        HealthMetric.registered.filter { settings.selectedMetrics.contains($0) }
    }

    // MARK: 授权

    func refreshAuthorizationState() async {
        await finishAuthorizationRefresh(beginAuthorizationRefresh())
    }

    /// 登记一次授权状态刷新：之前开始、还没返回的查询从这一刻起作废。不挂起。
    private func beginAuthorizationRefresh() -> UUID {
        let id = UUID()
        authorizationRefreshID = id
        return id
    }

    private func finishAuthorizationRefresh(_ id: UUID) async {
        guard authorizationRefreshID == id else { return }
        // 部分类型不出现在授权面板（地区/设备功能限制），系统状态会永远停在 shouldRequest；
        // 已成功请求过一次即视为已决（再请求面板也不会出现这些类型）。
        if settings.hasRequestedAuthorization {
            authorizationDetermined = true
        } else {
            let determined = await health.isAuthorizationDetermined(for: HealthMetric.registered)
            // 迟到的旧查询不覆盖之后开始的那次。
            guard authorizationRefreshID == id else { return }
            authorizationDetermined = determined
        }
    }

    /// 未决 → 先弹流程说明（授权分三个系统面板）；已决 → 弹说明（引导去设置）。
    func handleAuthorizationTap() {
        guard !isAuthorizing else { return }
        if authorizationDetermined {
            showAuthSettingsAlert = true
        } else {
            showAuthFlowNotice = true
        }
    }

    /// 用户确认流程说明后实际发起授权（依次弹出健康数据 / 用药 / 验光处方面板）。
    func proceedAuthorization() async {
        await runAuthorization { [self] in
            errorMessage = nil
            do {
                let outcome = try await health.requestAuthorization(for: HealthMetric.registered)
                settings.hasRequestedAuthorization = true
                apply(outcome, firstRun: true)
            } catch {
                errorMessage = error.localizedDescription
            }
            await refreshAuthorizationState()
            await reprobeKnownCategories()
        }
    }

    /// 授权已决后补开用药记录、验光处方面板（标准健康数据面板系统不会再弹，也不重走）。
    func requestPerObjectAuthorizationAgain() async {
        await runAuthorization { [self] in
            errorMessage = nil
            let outcome = await health.requestPerObjectAuthorizations(for: HealthMetric.registered)
            apply(outcome, firstRun: false)
            await reprobeKnownCategories()
        }
    }

    /// 首次授权和补开共用的忙状态：一轮没结束（包括面板之间的空档）就不再发起任何授权。
    private(set) var isAuthorizing = false

    /// 已有授权流程在进行时直接返回 false，不执行 work。internal：供单测。
    @discardableResult
    func runAuthorization(_ work: () async -> Void) async -> Bool {
        guard !isAuthorizing else { return false }
        isAuthorizing = true
        defer { isAuthorizing = false }
        await work()
        return true
    }

    private func apply(_ outcome: PerObjectAuthSequencer.Outcome, firstRun: Bool) {
        switch Self.authorizationFeedback(outcome, firstRun: firstRun) {
        case .status(let text): statusMessage = text
        case .error(let text): errorMessage = text
        }
    }

    enum AuthorizationFeedback: Equatable {
        case status(String)
        case error(String)
    }

    /// 授权结果对应的提示。internal：供单测断言文案。
    static func authorizationFeedback(_ outcome: PerObjectAuthSequencer.Outcome, firstRun: Bool) -> AuthorizationFeedback {
        switch outcome {
        case .completed:
            return .status(firstRun ? "授权流程已结束。" : "用药记录和验光处方的授权流程已结束。")
        case .unavailable:
            return .error("这台设备不支持健康数据。")
        case .busy:
            return .error("上一个授权请求还没有结束，请稍后再试。如果一直这样，可以重新打开 App。")
        case .unconfirmed(let names):
            let list = "「" + names.joined(separator: "」「") + "」"
            let prefix = firstRun ? "健康数据授权已完成，但" : ""
            return .error("\(prefix)未能确认\(list)的授权是否完成。可以稍后点「健康权限已设置」，选择「选择用药记录和验光处方」再试。")
        }
    }

    func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: 探测（懒加载：按分类）

    /// 某个指标在首页应显示的探测状态。所属分类还没查完（或正在刷新）时是 loading。
    func probeDisplay(for metric: HealthMetric) -> ProbeDisplay {
        guard probeStates[metric.category] == .finished else { return .loading }
        switch probeResults[metric] {
        case .latest(let date)?: return .latest(date)
        case .failed?: return .failed
        case .empty?, nil: return .empty
        }
    }

    /// 探测一个分类下所有指标的最近样本；已探测过（或正在探测）的分类直接返回，force 时重新探测。
    /// 新一轮开始时上一轮立即作废（排队的不再派发，在途的停止），迟到的旧结果不会覆盖新结果。
    func probeCategory(_ category: HealthCategory, force: Bool = false) async {
        guard force || probeStates[category] == nil else { return }
        let generation = startProbeRound(category)
        await waitForProbeRound(generation, category: category)
    }

    /// 授权状态变化后重新探测已展开过的分类。登记在一步里完成，之后才挂起。
    func reprobeKnownCategories() async {
        let categories = HealthCategory.allCases.filter { probeStates[$0] != nil }
        let rounds = categories.map { ($0, startProbeRound($0)) }
        for (category, generation) in rounds {
            await waitForProbeRound(generation, category: category)
        }
    }

    /// 进入后台：回到前台时需要重新确认授权和探测结果（用户可能在系统设置里改了权限）。
    func noteEnteredBackground() {
        needsForegroundRefresh = true
    }

    /// 从后台回到前台：刷新授权状态，重新探测当前展开的分类；其他已探测的分类作废，再展开时重查。
    /// 没有进过后台（如只是下拉控制中心）时不刷新。
    ///
    /// 第一次挂起之前在主线程一步做完：作废之前所有轮次（不可见的清空，可见的清掉旧日期、登记本轮加载中和代次），
    /// 并登记本次授权状态刷新。之后查授权和探测互不等待；更晚的一次回前台会让这一轮整体作废，
    /// 这一轮迟到的授权结果和探测结果都写不回，也不会再开新一轮。
    func returnedToForeground(visible: Set<HealthCategory>) async {
        guard needsForegroundRefresh else { return }
        needsForegroundRefresh = false
        for category in HealthCategory.allCases where !visible.contains(category) && probeStates[category] != nil {
            invalidateProbes(category)
            probeStates[category] = nil
        }
        let rounds = HealthCategory.allCases.filter(visible.contains).map { ($0, startProbeRound($0)) }
        let authorizationID = beginAuthorizationRefresh()
        await finishAuthorizationRefresh(authorizationID)
        for (category, generation) in rounds {
            await waitForProbeRound(generation, category: category)
        }
    }

    /// 登记一个分类的新一轮探测（不挂起）：作废旧一轮，清掉旧结果，标为加载中，把各指标排进共用窗口。
    private func startProbeRound(_ category: HealthCategory) -> UUID {
        invalidateProbes(category)
        let generation = UUID()
        probeGenerations[category] = generation
        probeStates[category] = .loading
        // 刷新期间不展示上一轮的结果（可能已经过时，如刚在设置里撤销了权限）。
        let metrics = HealthMetric.registered.filter { $0.category == category }
        var partial: [HealthMetric: HealthKitManager.LatestProbe] = [:]
        for metric in metrics {
            probeResults[metric] = nil
            if metric.sampleType == nil {
                partial[metric] = .empty
            } else {
                probeQueue.append(ProbeJob(metric: metric, category: category, generation: generation))
            }
        }
        probePartial[category] = partial
        probePending[generation] = Set(metrics.filter { $0.sampleType != nil })
        if probePending[generation]?.isEmpty == true { commitProbeRound(category, generation: generation) }
        pumpProbes()
        return generation
    }

    /// 作废一个分类当前的一轮：排队的不再派发，在途的取消（经 runOnce 停止查询），等它的调用方放行。
    /// 取消不算失败：作废后的结果在写回前就被丢掉。
    private func invalidateProbes(_ category: HealthCategory) {
        guard let old = probeGenerations.removeValue(forKey: category) else { return }
        probeQueue.removeAll { $0.generation == old }
        for (_, running) in probeRunning where running.job.generation == old {
            running.task.cancel()
        }
        probePartial[category] = nil
        probePending[old] = nil
        resumeProbeWaiters(old)
    }

    /// 在共用的有界窗口里派发排队的探测。派发前核对代次，过时的直接丢掉。
    /// 已取消、还没收尾的探测仍占着窗口，所以同时在途的查询不会超过上限。
    private func pumpProbes() {
        while probeRunning.count < HealthKitManager.maxConcurrentQueries, !probeQueue.isEmpty {
            let job = probeQueue.removeFirst()
            guard probeGenerations[job.category] == job.generation else { continue }
            let health = self.health
            let metric = job.metric
            // 查询在主线程外启动；收尾回到主线程核对代次。
            let task = Task.detached { [weak self] in
                let result = await health.probeLatest(metric)
                let cancelled = Task.isCancelled
                await self?.finishProbe(job, result: result, cancelled: cancelled)
            }
            probeRunning[job.id] = (job, task)
        }
    }

    private func finishProbe(_ job: ProbeJob, result: HealthKitManager.LatestProbe, cancelled: Bool) {
        probeRunning[job.id] = nil
        defer { pumpProbes() }
        // 写回前再核对一次：被取消或已不是当前一轮的结果都丢掉（取消不记成「未能读取」）。
        guard !cancelled, probeGenerations[job.category] == job.generation,
              probePending[job.generation]?.remove(job.metric) != nil else { return }
        probePartial[job.category, default: [:]][job.metric] = result
        if probePending[job.generation]?.isEmpty == true {
            commitProbeRound(job.category, generation: job.generation)
        }
    }

    /// 一个分类的结果全部返回：一起写回并标为已结束。
    private func commitProbeRound(_ category: HealthCategory, generation: UUID) {
        guard probeGenerations[category] == generation else { return }
        for (metric, result) in probePartial[category] ?? [:] { probeResults[metric] = result }
        probePartial[category] = nil
        probePending[generation] = nil
        probeStates[category] = .finished
        resumeProbeWaiters(generation)
    }

    /// 等某一轮结束或被作废。已经结束或作废时立即返回。
    private func waitForProbeRound(_ generation: UUID, category: HealthCategory) async {
        guard probeGenerations[category] == generation, probePending[generation] != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            probeWaiters[generation, default: []].append(continuation)
        }
    }

    private func resumeProbeWaiters(_ generation: UUID) {
        for waiter in probeWaiters.removeValue(forKey: generation) ?? [] { waiter.resume() }
    }

    // MARK: 导出入口

    /// 一次导出所用设置的快照：弹层出现 / 导出启动时取一次，之后估算与最终导出都读这份，
    /// 估算期间改设置不会让导出的时间范围、模式与估算互相矛盾。
    struct ExportSnapshot: Equatable {
        let mode: SyncMode
        let rangeStart: Date
        let rangeEnd: Date
        let includeUUID: Bool
        let thresholdDays: Int
    }

    private(set) var confirmSnapshot: ExportSnapshot?
    /// 确认弹层对应的指标快照：估算、「继续全部」与「仅最近」都用这一批。
    private var confirmMetrics: [HealthMetric]?

    /// 「仅最近 N 天」的快照：模式改为 range、起止为最近 N 天，文件里标注的范围与实际查询一致。
    static func recentSnapshot(from snap: ExportSnapshot, now: Date) -> ExportSnapshot {
        ExportSnapshot(mode: .range,
                       rangeStart: now.addingTimeInterval(-Double(snap.thresholdDays) * 86_400),
                       rangeEnd: now, includeUUID: snap.includeUUID, thresholdDays: snap.thresholdDays)
    }

    private func makeSnapshot() -> ExportSnapshot {
        ExportSnapshot(mode: settings.mode, rangeStart: settings.rangeStart,
                       rangeEnd: settings.rangeEnd, includeUUID: settings.includeUUID,
                       thresholdDays: settings.largeExportThresholdDays)
    }

    func startExport() {
        // 重入守护：估算进行中（确认弹层在显示）或导出执行中时拒绝再次进入。
        // 估算期间 isWorking 仍为 false，必须靠 confirm 非空拦住，否则再次 startExport
        // 会取消并重启同一估算、清空 pendingOutcome（R1）。估算失败/取消后 confirm 归
        // nil，可正常重新开始。
        guard !isWorking, confirm == nil else { return }
        guard canRead else {
            errorMessage = "请至少选择一个指标。"
            return
        }
        clearManualSendFeedback()
        errorMessage = nil
        // 上一次的结果提示不留到这一次（失败时不能还显示上次的「读取到 N 条」）。
        statusMessage = nil
        let snap = makeSnapshot()
        let metrics = selectedMetricsInOrder
        let progress = snap.mode == .incremental ? health.progress(for: metrics) : [:]
        switch Self.exportPlan(snapshot: snap, metrics: metrics, progress: progress, now: Date()) {
        case .confirm(let spanText):
            presentConfirm(snapshot: snap, metrics: metrics, spanText: spanText)
        case .direct(let unprogressed):
            runExport(snapshot: snap, metrics: metrics, unprogressed: unprogressed)
        }
    }

    /// 开始导出前的判断结果。
    enum ExportPlan: Equatable {
        /// 跨度超过阈值或无法确定：先弹确认。
        case confirm(spanText: String)
        /// 直接读取。unprogressed 是没有可用 anchor 的指标（新加、anchor 解档失败），读取会从头开始：
        /// 读取前先探测它们最早一条样本，早于阈值或探测失败就先弹确认；
        /// 读完后再检查一次（兜底），含早于阈值的数据时改为弹确认，不直接生成文件。
        case direct(unprogressed: Set<HealthMetric>)
    }

    /// 所选指标都没有可用 anchor 时的提示（读取会从头开始）。
    static let noProgressText = "所选指标没有可用的导出进度，本次将导出全部历史数据，可能较多。"

    /// 按快照决定是否先弹大导出确认。增量模式按所选指标里最旧的进度时间估算跨度；
    /// 旧版本保存、没有时间的 anchor 仍然有效（读取只取其后新增），但时间未知，按中性说明提示；
    /// 所选指标都没有可用 anchor 时按全部历史提示。internal：供单测。
    static func exportPlan(snapshot: ExportSnapshot, metrics: [HealthMetric],
                           progress: [HealthMetric: AnchorStore.Progress], now: Date) -> ExportPlan {
        let threshold = TimeInterval(snapshot.thresholdDays) * 86_400
        func days(_ span: TimeInterval) -> Int { max(1, Int((span / 86_400).rounded())) }
        switch snapshot.mode {
        case .range:
            let span = snapshot.rangeEnd.timeIntervalSince(snapshot.rangeStart)
            return span > threshold
                ? .confirm(spanText: "本次将导出指定时间段约 \(days(span)) 天的数据。")
                : .direct(unprogressed: [])
        case .incremental:
            var dated: [Date] = []
            var undated: [HealthMetric] = []
            var none: [HealthMetric] = []
            for metric in metrics {
                switch progress[metric] ?? .none {
                case .dated(let date): dated.append(date)
                case .undated: undated.append(metric)
                case .none: none.append(metric)
                }
            }
            guard !dated.isEmpty || !undated.isEmpty else { return .confirm(spanText: noProgressText) }
            var parts: [String] = []
            if let oldest = dated.min(), now.timeIntervalSince(oldest) > threshold {
                parts.append("本次将导出自上次导出约 \(days(now.timeIntervalSince(oldest))) 天的数据。")
            }
            if !undated.isEmpty {
                let who = undated.count == metrics.count ? "所选指标" : "部分指标"
                parts.append("\(who)无法确定上次导出时间，本次增量可能较多。")
            }
            guard !parts.isEmpty else { return .direct(unprogressed: Set(none)) }
            if !none.isEmpty {
                parts.append("另有\(metricList(none))还没有导出进度，将导出全部历史。")
            }
            return .confirm(spanText: parts.joined())
        }
    }

    /// 读取结果里，没有可用进度且含早于阈值数据的指标（按注册顺序）。在后台线程调用。
    nonisolated static func unprogressedHistory(in samples: [HealthSample], unprogressed: Set<HealthMetric>,
                                                thresholdDays: Int, now: Date) -> [HealthMetric] {
        guard !unprogressed.isEmpty else { return [] }
        let cutoff = now.addingTimeInterval(-TimeInterval(thresholdDays) * 86_400)
        var found = Set<HealthMetric>()
        // samples 已按 start 升序：遇到不早于阈值的样本即可停止。
        for sample in samples {
            guard sample.start < cutoff else { break }
            if let metric = HealthMetric(rawValue: sample.type), unprogressed.contains(metric) {
                found.insert(metric)
                if found.count == unprogressed.count { break }
            }
        }
        return HealthMetric.registered.filter(found.contains)
    }

    /// 探测结果里需要先弹确认的指标（按注册顺序）：最早样本早于阈值（old），或探测失败、范围未知（unknown）。
    nonisolated static func probeFlagged(_ results: [HealthMetric: HealthKitManager.OldestProbe],
                                         thresholdDays: Int, now: Date) -> (old: [HealthMetric], unknown: [HealthMetric]) {
        let cutoff = now.addingTimeInterval(-TimeInterval(thresholdDays) * 86_400)
        var old: [HealthMetric] = []
        var unknown: [HealthMetric] = []
        for metric in HealthMetric.registered {
            switch results[metric] {
            case .oldest(let date) where date < cutoff: old.append(metric)
            case .failed: unknown.append(metric)
            default: break
            }
        }
        return (old, unknown)
    }

    /// 探测触发确认时的说明文案。
    nonisolated static func probeConfirmText(old: [HealthMetric], unknown: [HealthMetric]) -> String {
        var parts: [String] = []
        if !old.isEmpty {
            parts.append("\(metricList(old))还没有导出进度，本次将导出全部历史数据，可能较多。")
        }
        if !unknown.isEmpty {
            parts.append("无法确认\(metricList(unknown))的数据范围，可能较多。")
        }
        return parts.joined()
    }

    /// 「「心率」「步数」等 5 项指标」式的简短列表。
    nonisolated static func metricList(_ metrics: [HealthMetric]) -> String {
        let names = "「" + metrics.prefix(3).map(\.displayName).joined(separator: "」「") + "」"
        return metrics.count > 3 ? "\(names)等 \(metrics.count) 项指标" : names
    }

    // MARK: 任务链

    /// 最近一次启动的估算 / 读取任务。每个新任务先等它结束（即使它或新任务已被取消），
    /// 所以取消后立刻重开时，新一轮查询要等旧一轮的查询全部停止后才开始，两轮不会重叠。
    private var lastWork: Task<Void, Never>?

    @discardableResult
    private func chainWork(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastWork
        let task = Task {
            // 等待前序任务不受本任务取消影响：取消了也要等它收尾。
            await previous?.value
            await body()
        }
        lastWork = task
        return task
    }

    // MARK: 确认流程

    private func presentConfirm(snapshot snap: ExportSnapshot, metrics: [HealthMetric], spanText: String) {
        confirmSnapshot = snap
        confirmMetrics = metrics
        confirm = LargeExportConfirm(spanText: spanText, estimatedCount: nil, recentDays: snap.thresholdDays)

        let mode = snap.mode
        let start = snap.mode == .range ? snap.rangeStart : nil
        let end = snap.mode == .range ? snap.rangeEnd : nil

        cancelEstimate()
        let id = UUID()
        estimateID = id
        // 只做有上限的计数查询，不读取全部样本；「继续全部」时才完整读取。
        fetchTask = chainWork { [weak self] in
            guard let self, !Task.isCancelled, self.estimateID == id else { return }
            do {
                let estimate = try await self.health.estimate(metrics: metrics, mode: mode, start: start, end: end)
                guard !Task.isCancelled, self.estimateID == id else { return }
                self.confirm?.estimatedCount = estimate.count
                self.confirm?.estimateIsLowerBound = estimate.isLowerBound
            } catch {
                guard !Task.isCancelled, self.estimateID == id else { return }
                self.estimateID = nil
                self.confirm = nil
                self.confirmSnapshot = nil
                self.confirmMetrics = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 取消当前估算并让它的结果作废。任务本身仍留在任务链上，下一轮会先等它收尾。
    private func cancelEstimate() {
        fetchTask?.cancel()
        fetchTask = nil
        estimateID = nil
        pendingOutcome = nil
    }

    /// 启动一次可取消的读取 / 生成文件（接在任务链上）。调用前须已同步置 isWorking（连点守护）。
    private func beginReading(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        readID = id
        isReading = true
        readTask = chainWork { [self] in
            await work()
            guard readID == id else { return }
            readID = nil
            readTask = nil
            isReading = false
            isWorking = false
        }
    }

    /// 取消正在进行的读取：停止查询，不生成文件、不提交进度、不更新上次同步。
    func cancelReading() {
        readTask?.cancel()
    }

    /// 读取被取消时的收尾：不当作错误。
    private func noteReadingCancelled() {
        statusMessage = "已取消读取，没有生成文件。"
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }

    /// 继续导出全部：估算只数了条数，这里才完整读取（可取消）；读后兜底时已读完的结果直接复用，不重复查询。
    func confirmContinueAll() {
        guard confirm?.estimatedCount != nil else { return }   // 估算未完成时按钮应禁用
        // 连点守护：同步置 isWorking，同一 runloop 内的第二次点击直接被拦下。
        guard !isWorking else { return }
        isWorking = true
        let snap = confirmSnapshot ?? makeSnapshot()
        let metrics = confirmMetrics ?? selectedMetricsInOrder
        let readyOutcome = pendingOutcome
        confirm = nil
        confirmSnapshot = nil
        confirmMetrics = nil
        cancelEstimate()
        let mode = snap.mode
        let start = snap.mode == .range ? snap.rangeStart : nil
        let end = snap.mode == .range ? snap.rangeEnd : nil
        // 任务链保证被取消的估算停止后才发起完整读取。
        beginReading { [self] in
            let outcome: HealthKitManager.FetchOutcome
            if let readyOutcome {
                outcome = readyOutcome
            } else {
                guard !Task.isCancelled else { return noteReadingCancelled() }
                do {
                    outcome = try await health.fetch(metrics: metrics, mode: mode, start: start, end: end)
                } catch where Self.isCancellation(error) {
                    return noteReadingCancelled()
                } catch {
                    errorMessage = error.localizedDescription
                    return
                }
                guard !Task.isCancelled else { return noteReadingCancelled() }
            }
            await finishExport(outcome: outcome, metrics: metrics,
                               isFullIncremental: outcome.isIncremental, snapshot: snap)
        }
    }

    /// 仅导出最近 N 天：取消进行中的全量查询，改跑局部 range 读取（不动 anchor / lastSyncDate）。
    /// 与确认弹层使用同一批指标。
    func confirmRecentOnly() {
        // 连点守护：同步置 isWorking，同一 runloop 内的第二次点击直接被拦下。
        guard !isWorking else { return }
        isWorking = true
        let snap = confirmSnapshot ?? makeSnapshot()
        let metrics = confirmMetrics ?? selectedMetricsInOrder
        confirm = nil
        confirmSnapshot = nil
        confirmMetrics = nil
        cancelEstimate()
        let recentSnap = Self.recentSnapshot(from: snap, now: Date())
        let start = recentSnap.rangeStart
        let end = recentSnap.rangeEnd
        // 任务链保证被取消的全量估算停止后才发起最近 N 天的查询。
        beginReading { [self] in
            guard !Task.isCancelled else { return noteReadingCancelled() }
            do {
                let outcome = try await health.fetch(metrics: metrics, mode: .range, start: start, end: end)
                guard !Task.isCancelled else { return noteReadingCancelled() }
                await finishExport(outcome: outcome, metrics: metrics, isFullIncremental: false, snapshot: recentSnap)
            } catch where Self.isCancellation(error) {
                noteReadingCancelled()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func confirmCancel() {
        cancelEstimate()
        confirm = nil
        confirmSnapshot = nil
        confirmMetrics = nil
    }

    // MARK: 执行

    private func runExport(snapshot snap: ExportSnapshot, metrics: [HealthMetric], unprogressed: Set<HealthMetric>) {
        // 连点守护：同步置 isWorking（原来在 Task 体内，同一 runloop 内连点会双启动）。
        guard !isWorking else { return }
        isWorking = true
        let isFullIncremental = snap.mode == .incremental
        let start = snap.mode == .range ? snap.rangeStart : nil
        let end = snap.mode == .range ? snap.rangeEnd : nil
        let mode = snap.mode
        let thresholdDays = snap.thresholdDays
        cancelEstimate()
        beginReading { [self] in
            guard !Task.isCancelled else { return noteReadingCancelled() }
            do {
                // 没有可用进度的指标先探测最早一条样本：早于阈值或探测失败时，在完整读取前弹确认。
                if !unprogressed.isEmpty {
                    let probeMetrics = metrics.filter(unprogressed.contains)
                    let probes = try await health.probeOldest(probeMetrics)
                    guard !Task.isCancelled else { return noteReadingCancelled() }
                    let flagged = Self.probeFlagged(probes, thresholdDays: thresholdDays, now: Date())
                    if !flagged.old.isEmpty || !flagged.unknown.isEmpty {
                        presentConfirm(snapshot: snap, metrics: metrics,
                                       spanText: Self.probeConfirmText(old: flagged.old, unknown: flagged.unknown))
                        return
                    }
                }
                let outcome = try await health.fetch(metrics: metrics, mode: mode, start: start, end: end)
                guard !Task.isCancelled else { return noteReadingCancelled() }
                // 兜底：探测与读取之间可能有补录。没有可用进度的指标读到早于阈值的数据时改为弹确认（条数已知），不直接生成文件。
                let now = Date()
                let history = await Task.detached(priority: .userInitiated) {
                    Self.unprogressedHistory(in: outcome.samples, unprogressed: unprogressed,
                                             thresholdDays: thresholdDays, now: now)
                }.value
                guard !Task.isCancelled else { return noteReadingCancelled() }
                if !history.isEmpty {
                    confirmSnapshot = snap
                    confirmMetrics = metrics
                    pendingOutcome = outcome
                    confirm = LargeExportConfirm(
                        spanText: "\(Self.metricList(history))还没有导出进度，本次将导出全部历史数据，可能较多。",
                        estimatedCount: outcome.samples.count, recentDays: snap.thresholdDays)
                    return
                }
                await finishExport(outcome: outcome, metrics: metrics, isFullIncremental: isFullIncremental, snapshot: snap)
            } catch where Self.isCancellation(error) {
                noteReadingCancelled()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 序列化并落盘 JSON、打开预览；文件成功落盘后才提交 anchor（仅全量增量）。
    /// 顺序不可颠倒：写盘失败（磁盘满 / 编码错误 / 临时目录被清）时绝不能推进同步位置，
    /// 否则这些样本下次增量会被永久跳过 —— 这正是 anchor 延迟提交设计要防的失败模式。
    private func finishExport(outcome: HealthKitManager.FetchOutcome, metrics: [HealthMetric],
                              isFullIncremental: Bool, snapshot: ExportSnapshot) async {
        let device = ExportDocument.DeviceInfo(
            model: UIDevice.current.model,
            os: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        )
        let range = ExportDocument.ExportRange(
            mode: snapshot.mode,
            start: snapshot.mode == .range ? snapshot.rangeStart : nil,
            end: snapshot.mode == .range ? snapshot.rangeEnd : nil
        )
        // 本次所选指标全部被明确跳过（未授权），或增量读取没有任何指标拿到进度：不生成文件、不报成功、
        // 不刷新同步时间。各模式都适用；指标正常读取但没有数据的合法空结果不受影响。
        let allSkipped = !metrics.isEmpty && Set(metrics).isSubset(of: outcome.skippedMetrics)
        if allSkipped || (isFullIncremental && outcome.pendingAnchors.isEmpty) {
            statusMessage = nil
            errorMessage = isFullIncremental
                ? "所选指标都未能读取，没有生成文件，也没有更新导出进度。"
                : "所选指标都未能读取，没有生成文件。"
            return
        }
        do {
            let health = self.health
            let readProfile = readProfileOverride ?? { health.readProfile() }
            let profile = await Task.detached(priority: .userInitiated) { readProfile() }.value
            guard !Task.isCancelled else { return noteReadingCancelled() }
            // 旧文件在确认没有取消后才删除：编码期间取消时丢弃新文件，上一份仍可用。
            let artifact = try await Self.produceArtifact(samples: outcome.samples,
                                                          device: device,
                                                          range: range,
                                                          includeUUID: snapshot.includeUUID,
                                                          profile: profile,
                                                          replacing: nil,
                                                          files: files,
                                                          afterChunk: afterArtifactChunk)
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: artifact.fileURL)
                return noteReadingCancelled()
            }
            if let previousURL = exportFileURL, previousURL != artifact.fileURL, files.isExportFile(previousURL),
               !isFileInUse(previousURL) {
                try? FileManager.default.removeItem(at: previousURL)
            }
            // 写盘成功，此刻才提交 anchor / lastSyncDate（仅全量增量）。
            if isFullIncremental {
                health.commit(outcome)
                settings.lastSyncDate = Date()
            }
            exportFileURL = artifact.fileURL
            exportByteCount = artifact.byteCount
            previewSnippet = artifact.snippet
            previewTruncated = artifact.truncated
            sampleCount = artifact.sampleCount
            metricCounts = artifact.metricCounts
            let unread = Set(outcome.skippedMetrics)
            unreadMetrics = HealthMetric.registered.filter(unread.contains)
            dataStart = artifact.dataStart
            dataEnd = artifact.dataEnd
            var message = "读取到 \(artifact.sampleCount) 条样本。"
            if !unreadMetrics.isEmpty {
                // 跳过的可能是未授权，也可能是这次查询出错（逐对象类型的任何错误都会跳过）：只说没能读取。
                let names = unreadMetrics.prefix(3).map(\.displayName).joined(separator: "、")
                let suffix = unreadMetrics.count > 3 ? "等" : ""
                message += "\(unreadMetrics.count) 项指标未能读取（\(names)\(suffix)）。"
            }
            statusMessage = message
            showPreview = true
        } catch where Self.isCancellation(error) {
            // 写文件期间取消：暂存文件已删除，上一份文件保留，不提交进度。
            noteReadingCancelled()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 后台产物：JSON 文件 + 截断预览 + 摘要。主线程只接收这份轻量结构。
    nonisolated struct ExportArtifact: Sendable {
        let fileURL: URL
        let byteCount: Int
        let snippet: String
        let truncated: Bool
        let sampleCount: Int
        let metricCounts: [MetricCount]
        let dataStart: Date?
        let dataEnd: Date?
    }

    /// 摘要「数据范围」：全部样本的最早开始与最晚结束。最后开始的样本不一定最后结束
    /// （跨夜睡眠后同晚又有心率），所以不能取末条样本的结束时间。没有样本时为 nil。
    nonisolated static func dataSpan(of samples: [HealthSample]) -> (start: Date, end: Date)? {
        guard let first = samples.first else { return nil }
        var start = first.start
        var end = first.end
        for sample in samples.dropFirst() {
            if sample.start < start { start = sample.start }
            if sample.end > end { end = sample.end }
        }
        return (start, end)
    }

    /// 预览片段最大字节数；之外的内容只进文件，避免超长 Text 卡死主线程布局。
    nonisolated private static let previewByteLimit = 64 * 1024

    /// 在后台线程序列化、写临时文件并裁出预览片段，避免阻塞主线程。
    /// 文本分块写入同目录的暂存文件（不在内存里同时保留整份文本和它的二进制副本），
    /// 写完后改名为正式文件；输出与 `JSONExporter.encode` 逐字节相同。
    /// 调用方被取消时停止写入并删除暂存文件，抛出 `CancellationError`。
    nonisolated static func produceArtifact(samples: [HealthSample],
                                                    device: ExportDocument.DeviceInfo,
                                                    range: ExportDocument.ExportRange,
                                                    includeUUID: Bool,
                                                    profile: ExportProfile?,
                                                    replacing previousURL: URL?,
                                                    files: ExportFileStore = .live,
                                                    exportedAt: Date = Date(),
                                                    afterChunk: (@Sendable (URL) throws -> Void)? = nil) async throws -> ExportArtifact {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let document = ExportDocument(samples: samples, device: device,
                                          range: range, includeUUID: includeUUID,
                                          profile: profile, exportedAt: exportedAt)

            // 唯一文件名：同一秒内连续导出不会撞名；新文件写成功后才删旧文件，
            // 写失败时上一份可分享的文件仍在。
            let stamp = Date().formatted(.iso8601.year().month().day()
                .timeSeparator(.omitted).dateSeparator(.omitted).time(includingFractionalSeconds: false))
            // 专用目录（明确的文件保护、不进备份）；目录建不出来、保护等级或排除备份设不上时抛出，
            // 在写第一块之前停下：不生成文件，调用方也不会提交进度。
            let folder = try files.prepareDirectory()
            let fileURL = folder.appendingPathComponent("HealthExport-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            let (byteCount, head) = try Self.writeChunked(document, to: fileURL, afterChunk: afterChunk)
            if let previousURL, previousURL != fileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }

            let (snippet, truncated) = Self.makeSnippet(head: head, totalByteCount: byteCount)
            let span = Self.dataSpan(of: samples)
            var counts: [(String, Int)] = []
            for group in document.groups {
                counts.append((group.type, group.rows.count))
            }
            return ExportArtifact(fileURL: fileURL,
                                  byteCount: byteCount,
                                  snippet: snippet,
                                  truncated: truncated,
                                  sampleCount: samples.count,
                                  metricCounts: counts.map { MetricCount(type: $0.0, count: $0.1) },
                                  dataStart: span?.start,
                                  dataEnd: span?.end)
        }
        // 分离任务不继承取消：把调用方（读取任务）的取消转给它。
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// 分块写入同目录的暂存文件，完成后改名为 fileURL。每块之后检查取消。
    /// 返回总字节数和开头最多 previewByteLimit + 1 字节（用于预览片段）。失败或取消时删除暂存文件。
    nonisolated private static func writeChunked(_ document: ExportDocument, to fileURL: URL,
                                                 afterChunk: (@Sendable (URL) throws -> Void)?) throws -> (Int, Data) {
        let fileManager = FileManager.default
        let partialURL = fileURL.appendingPathExtension("partial")
        // 明确的文件保护等级（见 ExportFileStore）；改名后保持不变。
        guard fileManager.createFile(atPath: partialURL.path, contents: nil,
                                     attributes: ExportFileStore.fileAttributes) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: partialURL])
        }
        var byteCount = 0
        var head = Data()
        do {
            let handle = try FileHandle(forWritingTo: partialURL)
            defer { try? handle.close() }
            try JSONExporter.write(document) { chunk in
                let data = Data(chunk.utf8)
                if head.count <= previewByteLimit {
                    head.append(data.prefix(previewByteLimit + 1 - head.count))
                }
                try handle.write(contentsOf: data)
                byteCount += data.count
                try afterChunk?(partialURL)
                try Task.checkCancellation()
            }
            try handle.close()
            try Task.checkCancellation()
            try fileManager.moveItem(at: partialURL, to: fileURL)
        } catch {
            try? fileManager.removeItem(at: partialURL)
            throw error
        }
        return (byteCount, head)
    }

    /// 取 JSON 开头若干 KB 作预览，按行边界截断，保证 UTF-8 合法。
    /// head 是文件开头最多 previewByteLimit + 1 字节；不超过上限时就是整份内容。
    nonisolated private static func makeSnippet(head: Data, totalByteCount: Int) -> (String, Bool) {
        guard totalByteCount > previewByteLimit else {
            return (String(decoding: head, as: UTF8.self), false)
        }
        var prefix = head.prefix(previewByteLimit)
        if let lastNewline = prefix.lastIndex(of: UInt8(ascii: "\n")) {
            prefix = prefix[..<lastNewline]
        }
        return (String(decoding: prefix, as: UTF8.self), true)
    }

    // MARK: 导出文件保留与清理

    /// 正在使用、不能删除的文件：正在上传的、限时保留待恢复的。
    private func isFileInUse(_ url: URL) -> Bool {
        if url == sendingFileURL { return true }
        if let kept = recoverableFileURL, url == kept { return true }
        return false
    }

    /// 发送开始时的摘要（发送没有成功时据此保留文件）。不是导出目录里的合法导出文件就不保留。
    /// 只有总条数和字节数：逐项明细和日期不进偏好设置。
    private struct RecoveryDraft {
        let fileURL: URL
        let configured: SendHosts
        let sampleCount: Int
        let byteCount: Int
    }

    /// 标记为待恢复（只保留最近一份）。同一份文件再次没成功时合并：文件层的未确认记录不被后来的失败抹掉。
    /// 换成另一份文件时，上一份待恢复的文件（名字合法、且不在使用中）删掉。返回是否为这份文件写下了标记。
    @discardableResult
    private func keepForRecovery(_ draft: RecoveryDraft?, outcome: RecoverableExport.Outcome,
                                 attempted: SendReceipt.Destination?, at date: Date) -> Bool {
        guard let draft, files.isExportFile(draft.fileURL), draft.byteCount > 0 else { return false }
        let name = draft.fileURL.lastPathComponent
        let previous = settings.recoverableExport
        let attempt = AttemptHosts(configured: draft.configured, attempted: attempted)
        if let previous, previous.fileName == name {
            settings.recoverableExport = previous.recording(attempt, outcome: outcome, at: date,
                                                            sampleCount: draft.sampleCount, byteCount: draft.byteCount)
        } else {
            settings.recoverableExport = .first(fileName: name, attempt: attempt, outcome: outcome, at: date,
                                                sampleCount: draft.sampleCount, byteCount: draft.byteCount)
            if let previous, let previousURL = files.exportFileURL(named: previous.fileName),
               previousURL != exportFileURL, previousURL != sendingFileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }
        }
        return true
    }

    /// 待恢复文件的位置；标记里的文件名不合法时为 nil（损坏的标记不能指向任意位置）。
    var recoverableFileURL: URL? {
        settings.recoverableExport.flatMap { files.exportFileURL(named: $0.fileName) }
    }

    /// 首页可显示的待恢复文件（未过期）。
    func visibleRecoverableExport(now: Date = Date()) -> RecoverableExport? {
        guard let kept = settings.recoverableExport, !kept.isExpired(at: now),
              ExportFileStore.isExportFileName(kept.fileName) else { return nil }
        return kept
    }

    /// 当前预览是否就是待恢复的文件。
    var isPreviewingRecoverableExport: Bool {
        guard let url = exportFileURL, let kept = recoverableFileURL else { return false }
        return url == kept
    }

    /// 这份文件的待恢复标记（当前文件就是标记指向的文件时）。
    func recoverableExport(for url: URL?) -> RecoverableExport? {
        guard let url, let kept = settings.recoverableExport, let keptURL = recoverableFileURL, url == keptURL else { return nil }
        return kept
    }

    // MARK: 重发地址（Ato 652）

    /// 本次手动发送会用的地址：总是当前设置，不用保留文件里记下的旧地址。只取主机名。
    var currentSendAddress: CurrentSendAddress {
        if settings.isEndpointRecordUnavailable { return .unreadable }
        let primary = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primary.isEmpty else { return .unconfigured }
        guard let primaryHost = HTTPSender.validatedURL(primary)?.host, !primaryHost.isEmpty else { return .invalid }
        let backup = settings.backupEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !backup.isEmpty else {
            return .valid(SendHosts(primary: SendHosts.normalized(primaryHost), backup: nil))
        }
        guard let backupHost = HTTPSender.validatedBackupURL(backup)?.host, !backupHost.isEmpty else { return .invalid }
        return .valid(SendHosts(primary: SendHosts.normalized(primaryHost), backup: SendHosts.normalized(backupHost)))
    }

    /// 预览底部的地址行：当前文件仍有待恢复标记时一直显示（重新打开时，以及同页发送失败或未确认之后），
    /// 让用户看清本次会发到哪里；没有标记时为空。
    var previewAddressLines: [String] {
        guard let kept = recoverableExport(for: exportFileURL) else { return [] }
        return RecoveryCopy.addressLines(original: kept.originalSendHosts, current: currentSendAddress)
    }

    /// 重新打开的保留文件在当前地址状态下不能发：没有配置地址，或地址暂时读不出（发送按钮不可点）。
    var isRecoverableSendBlocked: Bool {
        guard isPreviewingRecoverableExport else { return false }
        switch currentSendAddress {
        case .unconfigured, .unreadable: return true
        case .valid, .invalid: return false
        }
    }

    struct SendAddressChange: Equatable {
        let fileName: String
        /// nil：原发送地址未知。
        let original: SendHosts?
        let current: SendHosts
    }

    nonisolated struct ManualSendTarget: Sendable {
        let endpoint: String
        let backupEndpoint: String
        let authorizationHeader: String
        /// 发送方在每次向某一处发起 POST 前报告角色（主 / 备用），用来记下实际最后尝试的是哪一处。
        let reportAttempt: @Sendable (SendReceipt.Destination) -> Void
    }

    /// 要发的是保留的文件，且当前主 / 备用主机和原发送时不同（或原发送地址未知）：返回需要用户确认的变化。
    /// 当前地址不合规时不在这里拦，交给发送报出原有的地址错误。
    func sendAddressChange(for fileURL: URL) -> SendAddressChange? {
        guard let kept = recoverableExport(for: fileURL),
              case .valid(let current) = currentSendAddress else { return nil }
        let original = kept.originalSendHosts
        guard original != current else { return nil }
        return SendAddressChange(fileName: kept.fileName, original: original, current: current)
    }

    static let recoverableMissingMessage = RecoveryCopy.recoverableMissing

    /// 重新打开待恢复的文件：只打开预览，不发送；是否再发由用户在预览里点「发送到 API」决定。
    /// 打开前核对文件：确实不在（或标记无效）才清除标记；暂时读不出保留标记、可以重试；
    /// 为空、长度和记录不符或不是普通文件时不打开（不显示错的摘要，也不让人发残缺文件）。
    func reopenRecoverableExport() async {
        guard !isWorking, !showPreview, confirm == nil, let kept = settings.recoverableExport else { return }
        guard !kept.isExpired(at: Date()), let url = files.exportFileURL(named: kept.fileName) else {
            settings.recoverableExport = nil
            errorMessage = Self.recoverableMissingMessage
            return
        }
        isWorking = true
        defer { isWorking = false }
        let expected = kept.byteCount
        let result = await Task.detached(priority: .userInitiated) { Self.readRecoverable(url, expectedByteCount: expected) }.value
        // 等待期间标记变了（如另一处已清掉）：不打开。
        guard settings.recoverableExport == kept else { return }
        let head: (byteCount: Int, snippet: String, truncated: Bool)
        switch result {
        case .ok(let preview): head = preview
        case .missing:
            settings.recoverableExport = nil
            errorMessage = Self.recoverableMissingMessage
            return
        case .damaged:
            errorMessage = RecoveryCopy.recoverableDamaged
            return
        case .unreadable:
            errorMessage = RecoveryCopy.recoverableUnreadable
            return
        }
        if let current = exportFileURL, current != url, files.isExportFile(current), !isFileInUse(current) {
            try? FileManager.default.removeItem(at: current)
        }
        exportFileURL = url
        exportByteCount = head.byteCount
        previewSnippet = head.snippet
        previewTruncated = head.truncated
        sampleCount = kept.sampleCount
        // 逐项明细和日期不进偏好设置，重新打开时摘要只有文件大小。
        metricCounts = []
        unreadMetrics = []
        dataStart = nil
        dataEnd = nil
        errorMessage = nil
        showPreview = true
    }

    nonisolated enum RecoverableRead: Sendable {
        case ok((byteCount: Int, snippet: String, truncated: Bool))
        case missing
        case damaged
        case unreadable
    }

    /// 核对保留的文件并读开头。在后台线程调用。
    nonisolated static func readRecoverable(_ url: URL, expectedByteCount: Int) -> RecoverableRead {
        switch ExportFileStore.inspect(url) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .notRegularFile: return .damaged
        case .regular(let byteCount):
            guard byteCount > 0, byteCount == expectedByteCount else { return .damaged }
            do {
                return .ok(try readPreview(of: url))
            } catch {
                return ExportFileStore.isMissing(error) ? .missing : .unreadable
            }
        }
    }

    /// 读文件开头生成预览片段（不读整份文件）。在后台线程调用。
    nonisolated static func readPreview(of url: URL) throws -> (byteCount: Int, snippet: String, truncated: Bool) {
        let byteCount = try fileByteCount(at: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: previewByteLimit + 1) ?? Data()
        let (snippet, truncated) = makeSnippet(head: head, totalByteCount: byteCount)
        return (byteCount, snippet, truncated)
    }

    /// 启动时清理导出目录里的过期文件（含写到一半的 .partial、旧版本留在临时目录的文件）。
    /// 跳过正在预览 / 分享的当前文件、正在上传的文件、仍在保留期内的待恢复文件，以及刚改过的文件；
    /// 待恢复文件过了保留期就一并删除。接在任务链上，导出会等它结束。
    @discardableResult
    func cleanUpExportFiles(now: Date = Date()) -> Task<Void, Never> {
        var keep: Set<String> = []
        if let kept = settings.recoverableExport {
            if kept.isExpired(at: now) {
                settings.recoverableExport = nil
            } else if ExportFileStore.isExportFileName(kept.fileName) {
                // 暂时读不出的保留文件也留着（标记还在就不删）。名字不合法的标记不影响清理哪些文件。
                keep.insert(kept.fileName)
            }
        }
        for url in [exportFileURL, sendingFileURL].compactMap({ $0 }) where files.isExportFile(url) {
            keep.insert(url.lastPathComponent)
        }
        let files = self.files
        let keepNames = keep
        return chainWork {
            _ = await Task.detached(priority: .utility) {
                files.removeStaleFiles(keeping: keepNames, now: now)
            }.value
        }
    }

    // MARK: 发送

    /// 文件字节数；文件不存在时抛出。在后台线程调用。
    nonisolated static func fileByteCount(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private func clearManualSendFeedback() {
        manualFeedbackAttemptID = nil
        manualSendOutcome = nil
    }

    /// confirmingAddressChange：用户在地址确认框里点了「确认发送」时传入当时确认的变化；
    /// 确认之后地址又变了，会重新要求确认。
    func send(confirmingAddressChange confirmed: SendAddressChange? = nil) async {
        guard showPreview, !isWorking, !Task.isCancelled else { return }
        clearManualSendFeedback()
        // 第一次 await 之前就占用发送状态并记下这次尝试对应的预览文件和条数：
        // 等钥匙串期间连点不会再发起一次，关闭预览或换成另一份导出后，这次尝试就作废。
        let attemptID = UUID()
        let attemptFileURL = exportFileURL
        let sentSampleCount = sampleCount
        manualFeedbackAttemptID = attemptID
        isWorking = true
        isSending = true
        defer {
            manualFeedbackAttemptID = nil
            sendingFileURL = nil
            isSending = false
            isWorking = false
        }
        // 已配置的地址与鉴权读不出（如设备锁定）、仍在读取或旧配置损坏时停止发送，不退回无鉴权或旧地址。
        if settings.isEndpointRecordUnavailable {
            let available = await settings.reloadEndpointRecordIfNeeded()
            // 等待期间预览已关闭、换了文件或任务被取消：既不发送，也不弹出属于旧预览的错误。
            guard manualFeedbackAttemptID == attemptID, showPreview, exportFileURL == attemptFileURL,
                  !Task.isCancelled else { return }
            guard available else {
                errorMessage = settings.endpointRecordMessage ?? AppSettings.endpointRecordUnavailableMessage
                return
            }
        }
        guard settings.hasEndpoint else {
            errorMessage = "未配置 API endpoint，可在设置中填写，或使用分享导出。"
            return
        }
        guard let fileURL = attemptFileURL else {
            errorMessage = "没有可发送的数据，请先读取。"
            return
        }
        // 上传前核对文件：导出目录里名字合法的导出文件、普通文件、能打开、非空；
        // 保留的文件还要和记录的长度一致。只取大小（不读内容），上传时由 URLSession 从文件按需读取。
        let kept = recoverableExport(for: fileURL)
        let state: ExportFileStore.FileState
        if files.isExportFile(fileURL) {
            state = await Task.detached(priority: .userInitiated) { ExportFileStore.inspect(fileURL) }.value
        } else {
            state = .missing
        }
        guard manualFeedbackAttemptID == attemptID, showPreview, exportFileURL == attemptFileURL,
              !Task.isCancelled else { return }
        let byteCount: Int
        switch (state, kept) {
        case (.missing, .some):
            settings.recoverableExport = nil
            errorMessage = Self.recoverableMissingMessage
            return
        case (.unreadable, .some):
            errorMessage = RecoveryCopy.recoverableUnreadable
            return
        case (.notRegularFile, .some):
            errorMessage = RecoveryCopy.recoverableDamaged
            return
        case (.regular(let count), .some(let kept)) where count == 0 || count != kept.byteCount:
            errorMessage = RecoveryCopy.recoverableDamaged
            return
        case (.regular(0), nil):
            errorMessage = RecoveryCopy.emptyFile
            return
        case (.missing, nil), (.unreadable, nil), (.notRegularFile, nil):
            errorMessage = RecoveryCopy.unreadableFile
            return
        case (.regular(let count), _):
            byteCount = count
        }
        // 重发保留的文件：总是发到当前设置的地址。与原发送时不同（或原发送地址未知）就先确认，用户点「确认发送」才发。
        let change = sendAddressChange(for: fileURL)
        if let confirmed {
            // 带着确认来的：只有当前文件、保留记录、当前主备地址和确认的内容仍完全对应才发。
            // 对不上就绝不发：又有新的变化就重新确认；已改回原地址、文件不再是保留的那份或确认作废，
            // 就回到预览（地址行按当前设置显示），等用户重新点发送。确认「发往 B」不能当成点了「发往 A」。
            guard change == confirmed else {
                pendingAddressChange = change
                return
            }
        } else if let change {
            // 普通点击：只有地址没变时才直接发。
            pendingAddressChange = change
            return
        }
        pendingAddressChange = nil
        errorMessage = nil
        // 发送没有成功时，按发送开始时的配置和摘要限时保留这份文件（只有主机名和总数）。
        let configured: SendHosts
        if case .valid(let hosts) = currentSendAddress {
            configured = hosts
        } else {
            configured = SendHosts(primary: nil, backup: nil)
        }
        let recovery = RecoveryDraft(fileURL: fileURL, configured: configured,
                                     sampleCount: sentSampleCount, byteCount: byteCount)
        let attempts = AttemptRecorder()
        sendingFileURL = fileURL
        var transportInvoked = false
        do {
            let target = ManualSendTarget(endpoint: settings.endpoint, backupEndpoint: settings.backupEndpoint,
                                          authorizationHeader: settings.authorizationHeader,
                                          reportAttempt: { attempts.record($0) })
            let sender = manualSenderFactory?(target) ?? manualSender
                ?? HTTPSender(endpoint: target.endpoint, backupEndpoint: target.backupEndpoint,
                              authorizationHeader: target.authorizationHeader,
                              attemptObserver: target.reportAttempt)
            try Task.checkCancellation()
            transportInvoked = true
            let resultReceipt = try await sender.send(fileAt: fileURL)
            let date = Date()
            let receipt = resultReceipt.dated(at: date)
            settings.lastSendReceipt = receipt
            settings.lastSendAttempt = SendAttempt(date: date, origin: .manual,
                                                   outcome: .success(sampleCount: sentSampleCount, destination: receipt.destination))
            // 已送达：这份文件不再需要恢复入口（文件本身留到下次导出或下次启动清理）。
            if recoverableExport(for: fileURL) != nil {
                settings.recoverableExport = nil
            }
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled else { return }
            manualSendOutcome = ManualSendOutcome(
                id: attemptID, result: .success(sampleCount: sentSampleCount, destination: receipt.destination)
            )
        } catch {
            let outcome = transportInvoked ? SendAttempt.Outcome(sendError: error) : nil
            var fileKept = false
            if let outcome {
                let date = Date()
                settings.lastSendAttempt = SendAttempt(date: date, origin: .manual, outcome: outcome,
                                                       reason: SendAttempt.Reason(sendError: error))
                // 真的发起过 POST 且没有成功：保留文件、提供重新打开的入口，不自动重发。预览关闭了也照样保留。
                // 记下当时配置的主机和实际最后尝试的是哪一处；之前的未确认记录合并保留。
                fileKept = keepForRecovery(recovery,
                                           outcome: outcome == .deliveryUnconfirmed ? .deliveryUnconfirmed : .failure,
                                           attempted: attempts.last, at: date)
            }
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled,
                  !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            let result: ManualSendOutcome.Result = outcome == .deliveryUnconfirmed ? .deliveryUnconfirmed : .failure
            manualSendOutcome = ManualSendOutcome(id: attemptID, result: result, fileKept: fileKept)
            errorMessage = error.localizedDescription
        }
    }
}

/// 记下发送方报告的、实际最后尝试的是哪一处（主 / 备用）。
private nonisolated final class AttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _last: SendReceipt.Destination?

    var last: SendReceipt.Destination? { lock.withLock { _last } }

    func record(_ destination: SendReceipt.Destination) {
        lock.withLock { _last = destination }
    }
}
