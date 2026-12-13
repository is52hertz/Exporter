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
            }
        }
    }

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
    }

    // 授权
    var authorizationDetermined = false
    var showAuthSettingsAlert = false
    /// 请求前的多面板流程说明（健康数据 + 用药 + 验光处方共三个系统面板依次弹出）。
    var showAuthFlowNotice = false

    // 各指标最近样本时间（保守探测：有=已授权且有数据；无=未授权或无数据）。
    // 懒探测：展开某分类时才查询该组，结果缓存；probedCategories 记录已探测的分类。
    var probeDates: [HealthMetric: Date] = [:]
    var probedCategories: Set<HealthCategory> = []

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
         files: ExportFileStore = .live) {
        self.settings = settings
        self.health = health
        self.manualSender = manualSender
        self.files = files
    }

    var canRead: Bool { !settings.selectedMetrics.isEmpty }

    private var selectedMetricsInOrder: [HealthMetric] {
        HealthMetric.registered.filter { settings.selectedMetrics.contains($0) }
    }

    // MARK: 授权

    func refreshAuthorizationState() async {
        // 部分类型不出现在授权面板（地区/设备功能限制），系统状态会永远停在 shouldRequest；
        // 已成功请求过一次即视为已决（再请求面板也不会出现这些类型）。
        if settings.hasRequestedAuthorization {
            authorizationDetermined = true
        } else {
            authorizationDetermined = await health.isAuthorizationDetermined(for: HealthMetric.registered)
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

    /// 探测一个分类下所有指标的最近样本时间；已探测过的分类直接命中缓存。
    func probeCategory(_ category: HealthCategory) async {
        guard !probedCategories.contains(category) else { return }
        probedCategories.insert(category)
        let metrics = HealthMetric.registered.filter { $0.category == category }
        let results = await withTaskGroup(of: (HealthMetric, Date?).self) { group -> [(HealthMetric, Date?)] in
            for metric in metrics {
                group.addTask { (metric, await self.health.probeLatest(metric)) }
            }
            var acc: [(HealthMetric, Date?)] = []
            for await pair in group { acc.append(pair) }
            return acc
        }
        for (metric, date) in results where date != nil { probeDates[metric] = date }
    }

    /// 授权状态变化后重新探测已展开过的分类（清缓存重查）。
    func reprobeKnownCategories() async {
        let known = probedCategories
        probedCategories = []
        probeDates = [:]
        for category in known {
            await probeCategory(category)
        }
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
                ? "所选指标都无法读取（可能未授权），没有生成文件，也没有更新导出进度。"
                : "所选指标都无法读取（可能未授权），没有生成文件。"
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
                                                          directory: files.directory,
                                                          afterChunk: afterArtifactChunk)
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: artifact.fileURL)
                return noteReadingCancelled()
            }
            if let previousURL = exportFileURL, previousURL != artifact.fileURL, !isFileInUse(previousURL) {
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
            dataStart = artifact.dataStart
            dataEnd = artifact.dataEnd
            var message = "读取到 \(artifact.sampleCount) 条样本。"
            if !outcome.skippedMetrics.isEmpty {
                let names = outcome.skippedMetrics.prefix(3).map(\.displayName).joined(separator: "、")
                let suffix = outcome.skippedMetrics.count > 3 ? " 等" : ""
                message += "跳过 \(outcome.skippedMetrics.count) 项未授权指标（\(names)\(suffix)）。"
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
                                                    directory: URL = ExportFileStore.live.directory,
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
            // 专用目录（明确的文件保护、不进备份）；目录建不出来时抛出，不生成文件。
            let folder = try ExportFileStore(directory: directory).prepareDirectory()
            let fileURL = folder.appendingPathComponent("HealthExport-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            let (byteCount, head) = try Self.writeChunked(document, to: fileURL, afterChunk: afterChunk)
            if let previousURL, previousURL != fileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }

            let (snippet, truncated) = Self.makeSnippet(head: head, totalByteCount: byteCount)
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
                                  dataStart: samples.first?.start,
                                  dataEnd: samples.last?.end)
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
        if let kept = settings.recoverableExport, files.contains(url), url.lastPathComponent == kept.fileName { return true }
        return false
    }

    /// 发送开始时的摘要（发送没有成功时据此保留文件）。不在导出目录里的文件不保留。
    private struct RecoveryDraft {
        let fileURL: URL
        let destinationHost: String?
        let sampleCount: Int
        let byteCount: Int
        let metricCounts: [RecoverableExport.MetricCount]
        let dataStart: Date?
        let dataEnd: Date?
    }

    private func recoveryDraft(for fileURL: URL) -> RecoveryDraft? {
        guard files.contains(fileURL) else { return nil }
        let host = URL(string: settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines))?.host
        return RecoveryDraft(fileURL: fileURL, destinationHost: host, sampleCount: sampleCount,
                             byteCount: exportByteCount,
                             metricCounts: metricCounts.map { .init(type: $0.type, count: $0.count) },
                             dataStart: dataStart, dataEnd: dataEnd)
    }

    /// 标记为待恢复（只保留最近一份）：上一份待恢复的文件若不在使用中就删掉。
    private func keepForRecovery(_ draft: RecoveryDraft?, outcome: RecoverableExport.Outcome, at date: Date) {
        guard let draft else { return }
        let previous = settings.recoverableExport
        settings.recoverableExport = RecoverableExport(
            fileName: draft.fileURL.lastPathComponent, keptAt: date, outcome: outcome,
            destinationHost: draft.destinationHost, sampleCount: draft.sampleCount, byteCount: draft.byteCount,
            metricCounts: draft.metricCounts, dataStart: draft.dataStart, dataEnd: draft.dataEnd)
        if let previous, previous.fileName != draft.fileURL.lastPathComponent {
            let previousURL = files.directory.appendingPathComponent(previous.fileName)
            if previousURL != exportFileURL, previousURL != sendingFileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }
        }
    }

    /// 待恢复文件的位置。
    var recoverableFileURL: URL? {
        settings.recoverableExport.map { files.directory.appendingPathComponent($0.fileName) }
    }

    /// 首页可显示的待恢复文件（未过期）。
    func visibleRecoverableExport(now: Date = Date()) -> RecoverableExport? {
        guard let kept = settings.recoverableExport, !kept.isExpired(at: now) else { return nil }
        return kept
    }

    /// 当前预览是否就是待恢复的文件。
    var isPreviewingRecoverableExport: Bool {
        guard let url = exportFileURL, let kept = recoverableFileURL else { return false }
        return url == kept
    }

    static let recoverableMissingMessage = "上次保留的文件已不在，可改选「指定时间段」重新导出。"

    /// 重新打开待恢复的文件：只打开预览，不发送；是否再发由用户在预览里点「发送到 API」决定。
    func reopenRecoverableExport() async {
        guard !isWorking, !showPreview, confirm == nil, let kept = settings.recoverableExport else { return }
        guard !kept.isExpired(at: Date()) else {
            settings.recoverableExport = nil
            errorMessage = Self.recoverableMissingMessage
            return
        }
        let url = files.directory.appendingPathComponent(kept.fileName)
        isWorking = true
        defer { isWorking = false }
        let head = try? await Task.detached(priority: .userInitiated) { try Self.readPreview(of: url) }.value
        // 等待期间标记变了（如另一处已清掉）：不打开。
        guard settings.recoverableExport == kept else { return }
        guard let head else {
            settings.recoverableExport = nil
            errorMessage = Self.recoverableMissingMessage
            return
        }
        if let current = exportFileURL, current != url, !isFileInUse(current) {
            try? FileManager.default.removeItem(at: current)
        }
        exportFileURL = url
        exportByteCount = head.byteCount
        previewSnippet = head.snippet
        previewTruncated = head.truncated
        sampleCount = kept.sampleCount
        metricCounts = kept.metricCounts.map { MetricCount(type: $0.type, count: $0.count) }
        dataStart = kept.dataStart
        dataEnd = kept.dataEnd
        errorMessage = nil
        showPreview = true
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
            } else {
                keep.insert(kept.fileName)
            }
        }
        for url in [exportFileURL, sendingFileURL].compactMap({ $0 }) where files.contains(url) {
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

    func send() async {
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
        errorMessage = nil
        // 发送没有成功时，按发送开始时的摘要和原发送目标限时保留这份文件。
        let recovery = recoveryDraft(for: fileURL)
        sendingFileURL = fileURL
        var transportInvoked = false
        do {
            let sender = manualSender ?? HTTPSender(endpoint: settings.endpoint,
                                                    backupEndpoint: settings.backupEndpoint,
                                                    authorizationHeader: settings.authorizationHeader)
            // 只取文件大小（不读内容）；上传时由 URLSession 从文件按需读取，不把整份文件读进内存。
            let byteCount = try await Task.detached(priority: .userInitiated) {
                try Self.fileByteCount(at: fileURL)
            }.value
            guard byteCount > 0, !Task.isCancelled else { return }
            transportInvoked = true
            let resultReceipt = try await sender.send(fileAt: fileURL)
            let date = Date()
            let receipt = resultReceipt.dated(at: date)
            settings.lastSendReceipt = receipt
            settings.lastSendAttempt = SendAttempt(date: date, origin: .manual,
                                                   outcome: .success(sampleCount: sentSampleCount, destination: receipt.destination))
            // 已送达：这份文件不再需要恢复入口（文件本身留到下次导出或下次启动清理）。
            if settings.recoverableExport?.fileName == fileURL.lastPathComponent, files.contains(fileURL) {
                settings.recoverableExport = nil
            }
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled else { return }
            manualSendOutcome = ManualSendOutcome(
                id: attemptID, result: .success(sampleCount: sentSampleCount, destination: receipt.destination)
            )
        } catch {
            let outcome = transportInvoked ? SendAttempt.Outcome(sendError: error) : nil
            if let outcome {
                let date = Date()
                settings.lastSendAttempt = SendAttempt(date: date, origin: .manual, outcome: outcome)
                // 真的发起过 POST 且没有成功：保留文件、提供重新打开的入口，不自动重发。预览关闭了也照样保留。
                keepForRecovery(recovery, outcome: outcome == .deliveryUnconfirmed ? .deliveryUnconfirmed : .failure, at: date)
            }
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled,
                  !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            let result: ManualSendOutcome.Result = outcome == .deliveryUnconfirmed ? .deliveryUnconfirmed : .failure
            manualSendOutcome = ManualSendOutcome(id: attemptID, result: result)
            errorMessage = error.localizedDescription
        }
    }
}
