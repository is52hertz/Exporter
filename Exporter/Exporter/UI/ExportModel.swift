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
    private let manualSender: (any ExportSender)?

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

    /// 确认弹层背后的估算读取。新的读取开始前先取消并等它收尾，避免新旧两轮查询叠加。
    private var fetchTask: Task<Void, Never>?
    /// 当前估算的标识：只有仍是当前估算的结果才写回弹层，迟到结果不会覆盖新结果。
    private var estimateID: UUID?
    private var pendingOutcome: HealthKitManager.FetchOutcome?

    /// 大导出确认状态。estimatedCount 为 nil 表示仍在估算。
    struct LargeExportConfirm {
        let spanText: String
        var estimatedCount: Int?
        let recentDays: Int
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

    init(settings: AppSettings, health: HealthKitManager, manualSender: (any ExportSender)? = nil) {
        self.settings = settings
        self.health = health
        self.manualSender = manualSender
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
        let snap = makeSnapshot()
        let metrics = selectedMetricsInOrder
        let progress = snap.mode == .incremental ? health.progressDates(for: metrics) : [:]
        switch Self.exportPlan(snapshot: snap, metrics: metrics, progress: progress, now: Date()) {
        case .confirm(let spanText):
            presentConfirm(snapshot: snap, spanText: spanText)
        case .direct(let unprogressed):
            runExport(snapshot: snap, metrics: metrics, unprogressed: unprogressed)
        }
    }

    /// 开始导出前的判断结果。
    enum ExportPlan: Equatable {
        /// 跨度超过阈值或无法确定：先弹确认。
        case confirm(spanText: String)
        /// 直接读取。unprogressed 是没有有效进度的指标（新加、进度损坏、旧版本未记时间）：
        /// 它们会从头读取，读完后若含早于阈值的数据，改为弹确认，不直接生成文件。
        case direct(unprogressed: Set<HealthMetric>)
    }

    /// 按快照决定是否先弹大导出确认。增量模式按所选指标里最旧的进度时间估算跨度；
    /// 所选指标都没有有效进度时按全部历史提示。internal：供单测。
    static func exportPlan(snapshot: ExportSnapshot, metrics: [HealthMetric],
                           progress: [HealthMetric: Date], now: Date) -> ExportPlan {
        let threshold = TimeInterval(snapshot.thresholdDays) * 86_400
        func days(_ span: TimeInterval) -> Int { max(1, Int((span / 86_400).rounded())) }
        switch snapshot.mode {
        case .range:
            let span = snapshot.rangeEnd.timeIntervalSince(snapshot.rangeStart)
            return span > threshold
                ? .confirm(spanText: "本次将导出指定时间段约 \(days(span)) 天的数据。")
                : .direct(unprogressed: [])
        case .incremental:
            let unprogressed = metrics.filter { progress[$0] == nil }
            guard let oldest = metrics.compactMap({ progress[$0] }).min() else {
                return .confirm(spanText: "所选指标尚未同步过，本次将导出全部历史数据，可能较多。")
            }
            let span = now.timeIntervalSince(oldest)
            guard span > threshold else { return .direct(unprogressed: Set(unprogressed)) }
            var text = "本次将导出自上次同步约 \(days(span)) 天的数据。"
            if !unprogressed.isEmpty {
                text += "另有\(metricList(unprogressed))还没有同步进度，将导出全部历史。"
            }
            return .confirm(spanText: text)
        }
    }

    /// 读取结果里，没有有效进度且含早于阈值数据的指标（按注册顺序）。在后台线程调用。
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

    /// 「「心率」「步数」等 5 项指标」式的简短列表。
    nonisolated static func metricList(_ metrics: [HealthMetric]) -> String {
        let names = "「" + metrics.prefix(3).map(\.displayName).joined(separator: "」「") + "」"
        return metrics.count > 3 ? "\(names)等 \(metrics.count) 项指标" : names
    }

    // MARK: 确认流程

    private func presentConfirm(snapshot snap: ExportSnapshot, spanText: String) {
        confirmSnapshot = snap
        confirm = LargeExportConfirm(spanText: spanText, estimatedCount: nil, recentDays: snap.thresholdDays)

        let metrics = selectedMetricsInOrder
        let mode = snap.mode
        let start = snap.mode == .range ? snap.rangeStart : nil
        let end = snap.mode == .range ? snap.rangeEnd : nil

        let previous = cancelFetchTask()
        let id = UUID()
        estimateID = id
        fetchTask = Task { [weak self] in
            // 上一轮估算已取消：等它的查询停止后再开始，同时进行的查询不超过一轮的上限。
            await previous?.value
            guard let self, !Task.isCancelled, self.estimateID == id else { return }
            do {
                let outcome = try await self.health.fetch(metrics: metrics, mode: mode, start: start, end: end)
                guard !Task.isCancelled, self.estimateID == id else { return }
                self.pendingOutcome = outcome
                self.confirm?.estimatedCount = outcome.samples.count
            } catch {
                guard !Task.isCancelled, self.estimateID == id else { return }
                self.estimateID = nil
                self.confirm = nil
                self.confirmSnapshot = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 取消当前估算并让它的结果作废；返回被取消的任务，新读取可先等它收尾。
    private func cancelFetchTask() -> Task<Void, Never>? {
        let previous = fetchTask
        previous?.cancel()
        fetchTask = nil
        estimateID = nil
        pendingOutcome = nil
        return previous
    }

    /// 继续导出全部：复用确认阶段已取的样本，不重复查询。
    func confirmContinueAll() {
        guard let outcome = pendingOutcome else { return }   // 估算未完成时按钮应禁用
        // 连点守护：同步置 isWorking，同一 runloop 内的第二次点击直接被拦下。
        guard !isWorking else { return }
        isWorking = true
        let snap = confirmSnapshot ?? makeSnapshot()
        confirm = nil
        confirmSnapshot = nil
        _ = cancelFetchTask()
        Task {
            defer { isWorking = false }
            await finishExport(outcome: outcome, isFullIncremental: outcome.isIncremental, snapshot: snap)
        }
    }

    /// 仅导出最近 N 天：取消进行中的全量查询，改跑局部 range 读取（不动 anchor / lastSyncDate）。
    func confirmRecentOnly() {
        // 连点守护：同步置 isWorking，同一 runloop 内的第二次点击直接被拦下。
        guard !isWorking else { return }
        isWorking = true
        let snap = confirmSnapshot ?? makeSnapshot()
        let metrics = selectedMetricsInOrder
        confirm = nil
        confirmSnapshot = nil
        let previous = cancelFetchTask()
        let recentSnap = Self.recentSnapshot(from: snap, now: Date())
        let start = recentSnap.rangeStart
        let end = recentSnap.rangeEnd
        Task {
            defer { isWorking = false }
            // 先等被取消的全量估算停止，再发起最近 N 天的查询。
            await previous?.value
            do {
                let outcome = try await health.fetch(metrics: metrics, mode: .range, start: start, end: end)
                await finishExport(outcome: outcome, isFullIncremental: false, snapshot: recentSnap)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func confirmCancel() {
        _ = cancelFetchTask()
        confirm = nil
        confirmSnapshot = nil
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
        let previous = cancelFetchTask()
        Task {
            defer { isWorking = false }
            await previous?.value
            do {
                let outcome = try await health.fetch(metrics: metrics, mode: mode, start: start, end: end)
                // 没有有效进度的指标是从头读的：含早于阈值的数据时改为弹确认（条数已知），不直接生成文件。
                let now = Date()
                let history = await Task.detached(priority: .userInitiated) {
                    Self.unprogressedHistory(in: outcome.samples, unprogressed: unprogressed,
                                             thresholdDays: thresholdDays, now: now)
                }.value
                if !history.isEmpty {
                    confirmSnapshot = snap
                    pendingOutcome = outcome
                    confirm = LargeExportConfirm(
                        spanText: "\(Self.metricList(history))还没有同步进度，本次将导出全部历史数据，可能较多。",
                        estimatedCount: outcome.samples.count, recentDays: snap.thresholdDays)
                    return
                }
                await finishExport(outcome: outcome, isFullIncremental: isFullIncremental, snapshot: snap)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 序列化并落盘 JSON、打开预览；文件成功落盘后才提交 anchor（仅全量增量）。
    /// 顺序不可颠倒：写盘失败（磁盘满 / 编码错误 / 临时目录被清）时绝不能推进同步位置，
    /// 否则这些样本下次增量会被永久跳过 —— 这正是 anchor 延迟提交设计要防的失败模式。
    private func finishExport(outcome: HealthKitManager.FetchOutcome, isFullIncremental: Bool,
                              snapshot: ExportSnapshot) async {
        let device = ExportDocument.DeviceInfo(
            model: UIDevice.current.model,
            os: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        )
        let range = ExportDocument.ExportRange(
            mode: snapshot.mode,
            start: snapshot.mode == .range ? snapshot.rangeStart : nil,
            end: snapshot.mode == .range ? snapshot.rangeEnd : nil
        )
        // 增量读取没有任何指标拿到有效进度（如全部未授权被跳过）：不生成文件、不报成功、不刷新同步时间。
        if isFullIncremental && outcome.pendingAnchors.isEmpty {
            errorMessage = "所选指标都无法读取（可能未授权），没有生成文件，也没有更新同步进度。"
            return
        }
        do {
            let health = self.health
            let profile = await Task.detached(priority: .userInitiated) { health.readProfile() }.value
            let artifact = try await Self.produceArtifact(samples: outcome.samples,
                                                          device: device,
                                                          range: range,
                                                          includeUUID: snapshot.includeUUID,
                                                          profile: profile,
                                                          replacing: exportFileURL)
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
    nonisolated static func produceArtifact(samples: [HealthSample],
                                                    device: ExportDocument.DeviceInfo,
                                                    range: ExportDocument.ExportRange,
                                                    includeUUID: Bool,
                                                    profile: ExportProfile?,
                                                    replacing previousURL: URL?) async throws -> ExportArtifact {
        try await Task.detached(priority: .userInitiated) {
            let document = ExportDocument(samples: samples, device: device,
                                          range: range, includeUUID: includeUUID,
                                          profile: profile)
            let data = JSONExporter.encode(document)

            // 唯一文件名：同一秒内连续导出不会撞名；新文件写成功后才删旧文件，
            // 写失败时上一份可分享的文件仍在。
            let stamp = Date().formatted(.iso8601.year().month().day()
                .timeSeparator(.omitted).dateSeparator(.omitted).time(includingFractionalSeconds: false))
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("HealthExport-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            try data.write(to: fileURL, options: .atomic)
            if let previousURL, previousURL != fileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }

            let (snippet, truncated) = Self.makeSnippet(from: data)
            var counts: [(String, Int)] = []
            for group in document.groups {
                counts.append((group.type, group.rows.count))
            }
            return ExportArtifact(fileURL: fileURL,
                                  byteCount: data.count,
                                  snippet: snippet,
                                  truncated: truncated,
                                  sampleCount: samples.count,
                                  metricCounts: counts.map { MetricCount(type: $0.0, count: $0.1) },
                                  dataStart: samples.first?.start,
                                  dataEnd: samples.last?.end)
        }.value
    }

    /// 取 JSON 开头若干 KB 作预览，按行边界截断，保证 UTF-8 合法。
    nonisolated private static func makeSnippet(from data: Data) -> (String, Bool) {
        guard data.count > previewByteLimit else {
            return (String(decoding: data, as: UTF8.self), false)
        }
        var head = data.prefix(previewByteLimit)
        if let lastNewline = head.lastIndex(of: UInt8(ascii: "\n")) {
            head = head[..<lastNewline]
        }
        return (String(decoding: head, as: UTF8.self), true)
    }

    // MARK: 发送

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
        var transportInvoked = false
        do {
            let sender = manualSender ?? HTTPSender(endpoint: settings.endpoint,
                                                    backupEndpoint: settings.backupEndpoint,
                                                    authorizationHeader: settings.authorizationHeader)
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: fileURL)
            }.value
            guard !data.isEmpty, !Task.isCancelled else { return }
            transportInvoked = true
            let resultReceipt = try await sender.send(data)
            let date = Date()
            let receipt = resultReceipt.dated(at: date)
            settings.lastSendReceipt = receipt
            settings.lastSendAttempt = SendAttempt(date: date, origin: .manual,
                                                   outcome: .success(sampleCount: sentSampleCount, destination: receipt.destination))
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled else { return }
            manualSendOutcome = ManualSendOutcome(
                id: attemptID, result: .success(sampleCount: sentSampleCount, destination: receipt.destination)
            )
        } catch {
            let outcome = transportInvoked ? SendAttempt.Outcome(sendError: error) : nil
            if let outcome {
                settings.lastSendAttempt = SendAttempt(date: Date(), origin: .manual, outcome: outcome)
            }
            guard manualFeedbackAttemptID == attemptID, !Task.isCancelled,
                  !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            let result: ManualSendOutcome.Result = outcome == .deliveryUnconfirmed ? .deliveryUnconfirmed : .failure
            manualSendOutcome = ManualSendOutcome(id: attemptID, result: result)
            errorMessage = error.localizedDescription
        }
    }
}
