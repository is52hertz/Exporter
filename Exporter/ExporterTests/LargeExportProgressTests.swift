//
//  LargeExportProgressTests.swift
//  ExporterTests
//
//  大导出确认按每个指标的进度判断，缺进度指标先探测（06 / Ato 616），
//  取消时停止查询、迟到结果只结束一次、取消后重开不重叠（07 / Sol 618）。
//  查询全部走注入的假引擎，不读真实健康数据；进度与设置用独立的 UserDefaults suite。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

// MARK: - 测试替身

/// 假查询引擎：按查询决定立即返回、失败或一直阻塞；记录启动与停止，并可在之后手动补发（迟到）回调。
/// 可让指定的一个查询在登记启动后、返回停止动作前挂起（模拟查询已发出但还没拿到停止句柄的窗口）。
/// 只卡一个启动点：挂起会占住调用它的线程，卡多个时线程不够会让后面的查询启动不了。
/// 挂起有上限（60 秒），测试异常退出时也不会永久占住线程。
final class FakeQueryEngine: @unchecked Sendable {
    enum Reply {
        case samples([HKSample])
        case failure(Error)
        case block
    }

    struct Call {
        let id: Int
        let identifier: String
        let anchored: Bool
        let limit: Int
        let sortKey: String?
        let ascending: Bool?
        let anchor: HKQueryAnchor?
        let predicate: NSPredicate?

        var isProbe: Bool { !anchored && limit == 1 }
    }

    private let lock = NSLock()
    private var reply: @Sendable (Call) -> Reply
    private var _calls: [Call] = []
    private var _stopCounts: [Int: Int] = [:]
    private var completions: [Int: @Sendable (Result<[HKSample], Error>) -> Void] = [:]
    private let holdCall: Int?
    private let hold = DispatchSemaphore(value: 0)
    private var released = false

    init(holdCall: Int? = nil, reply: @escaping @Sendable (Call) -> Reply) {
        self.holdCall = holdCall
        self.reply = reply
    }

    var calls: [Call] { lock.withLock { _calls } }
    var stopped: Set<Int> { lock.withLock { Set(_stopCounts.keys) } }
    var stopCounts: [Int: Int] { lock.withLock { _stopCounts } }

    func setReply(_ reply: @escaping @Sendable (Call) -> Reply) {
        lock.withLock { self.reply = reply }
    }

    /// 放行挂起在启动中的查询。可重复调用（例如 defer 兜底），只放行一次。
    func releaseHeld() {
        let first = lock.withLock { () -> Bool in
            defer { released = true }
            return !released
        }
        if first, holdCall != nil { hold.signal() }
    }

    /// 补发某次查询的回调（模拟停止后系统仍迟到回调，或重复回调）。
    func deliver(_ id: Int, _ result: Result<[HKSample], Error>) {
        let completion = lock.withLock { completions[id] }
        completion?(result)
    }

    var engine: HealthQueryEngine {
        HealthQueryEngine(
            sampleQuery: { type, predicate, limit, sort, completion in
                self.start(type, anchored: false, limit: limit, sort: sort, anchor: nil, predicate: predicate) { completion($0) }
            },
            anchoredQuery: { type, predicate, anchor, limit, completion in
                self.start(type, anchored: true, limit: limit, sort: [], anchor: anchor, predicate: predicate) { result in
                    completion(result.map { ($0, 0, HKQueryAnchor(fromValue: 42)) })
                }
            })
    }

    private func start(_ type: HKSampleType, anchored: Bool, limit: Int, sort: [NSSortDescriptor],
                       anchor: HKQueryAnchor?, predicate: NSPredicate?,
                       completion: @escaping @Sendable (Result<[HKSample], Error>) -> Void) -> HealthQueryStop {
        let (id, reply) = lock.withLock { () -> (Int, Reply) in
            let id = _calls.count
            let call = Call(id: id, identifier: type.identifier, anchored: anchored, limit: limit,
                            sortKey: sort.first?.key, ascending: sort.first?.ascending, anchor: anchor,
                            predicate: predicate)
            _calls.append(call)
            completions[id] = completion
            return (id, self.reply(call))
        }
        if id == holdCall { _ = hold.wait(timeout: .now() + 60) }
        switch reply {
        case .samples(let samples):
            let box = UncheckedBox(samples)
            DispatchQueue.global().async { completion(.success(box.value)) }
        case .failure(let error):
            DispatchQueue.global().async { completion(.failure(error)) }
        case .block:
            break
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._stopCounts[id, default: 0] += 1 }
        }
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private func metric(_ raw: String) -> HealthMetric { HealthMetric(rawValue: raw)! }

private func identifier(_ raw: String) -> String {
    "HKQuantityTypeIdentifier" + raw.prefix(1).uppercased() + raw.dropFirst()
}

private func quantitySample(_ raw: String, unit: HKUnit, value: Double, at date: Date) -> HKSample {
    HKQuantitySample(type: HKQuantityType(HKQuantityTypeIdentifier(rawValue: identifier(raw))),
                     quantity: HKQuantity(unit: unit, doubleValue: value), start: date, end: date)
}

private let heartUnit = HKUnit.count().unitDivided(by: .minute())
private let yearsAgo = Date().addingTimeInterval(-700 * 86_400)

private func oldHeart() -> HKSample { quantitySample("heartRate", unit: heartUnit, value: 60, at: yearsAgo) }

/// 独立的设置 / 进度存储，测试结束时清掉。
@MainActor
private final class Harness {
    let suiteName = "test.exporter.largeExport.\(UUID().uuidString)"
    let defaults: UserDefaults
    let anchors: AnchorStore
    let settings: AppSettings
    let fake: FakeQueryEngine
    let model: ExportModel

    init(selected: [HealthMetric], holdCall: Int? = nil,
         reply: @escaping @Sendable (FakeQueryEngine.Call) -> FakeQueryEngine.Reply) {
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        anchors = AnchorStore(defaults: defaults)
        settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = Set(selected)
        settings.mode = .incremental
        settings.largeExportThresholdDays = 3
        fake = FakeQueryEngine(holdCall: holdCall, reply: reply)
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor"),
                                      queryEngine: fake.engine)
        model = ExportModel(settings: settings, health: health)
        // 不碰真实 HealthKit（healthd 慢时同步调用会占住线程，拖住同时运行的其他测试）。
        model.readProfileOverride = { ExportProfile() }
    }

    func cleanUp() {
        if let url = model.exportFileURL { try? FileManager.default.removeItem(at: url) }
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// 存一份有效进度（anchor + 读取时间）。
    func saveProgress(_ metric: HealthMetric, at date: Date) {
        anchors.save(HKQueryAnchor(fromValue: 7), for: metric, readAt: date)
    }

    /// 旧版本的进度：只有 anchor，没有时间。
    func saveLegacyAnchor(_ metric: HealthMetric, value: Int) throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: value),
                                                    requiringSecureCoding: true)
        defaults.set(data, forKey: "anchor.\(metric.rawValue)")
    }

    /// 日期段模式，跨度 1 天（不超过阈值）。
    func useShortRange() {
        settings.mode = .range
        settings.rangeEnd = Date()
        settings.rangeStart = settings.rangeEnd.addingTimeInterval(-86_400)
    }

    func finished(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil(sourceLocation: sourceLocation) { !self.model.isWorking }
    }
}

private struct WaitTimedOut: Error {}

/// 等条件成立；超时就在调用处（sourceLocation 指向写着条件的那一行）记一条失败并抛错结束本测试，
/// 不再无声地继续执行后面的断言。
@MainActor
private func waitUntil(timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        guard clock.now < deadline else {
            Issue.record("等待的条件在 \(timeout) 内未满足", sourceLocation: sourceLocation)
            throw WaitTimedOut()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private let thirteen = Array(HealthMetric.registered.filter { $0.kind == .quantity }.prefix(13))

// MARK: - 06 进度状态与判断规则

@MainActor
struct LargeExportPlanTests {
    private func snapshot(_ mode: SyncMode = .incremental, days: Int = 3) -> ExportModel.ExportSnapshot {
        let now = Date()
        return .init(mode: mode, rangeStart: now.addingTimeInterval(-86_400), rangeEnd: now,
                     includeUUID: false, thresholdDays: days)
    }

    @Test func progressDateRecordedWithAnchorAndClearedOnReset() throws {
        let suite = "test.exporter.anchorDate.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AnchorStore(defaults: defaults)
        let readAt = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(store.progress(for: metric("stepCount")) == .none)
        let archived = try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 3),
                                                        requiringSecureCoding: true)
        store.saveArchivedAnchor(archived, for: metric("stepCount"), readAt: readAt)
        #expect(store.progress(for: metric("stepCount")) == .dated(readAt))
        #expect(store.progressDate(for: metric("stepCount")) == readAt)
        store.reset(metric("stepCount"))
        #expect(store.progress(for: metric("stepCount")) == .none)
    }

    /// 解档失败 = 没有可用进度；旧版本只有 anchor 没有时间 = 进度有效、时间未知。
    @Test func corruptAndLegacyAnchorStates() throws {
        let suite = "test.exporter.anchorStates.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AnchorStore(defaults: defaults)
        defaults.set(Data("not an archive".utf8), forKey: "anchor.heartRate")
        defaults.set(Date(), forKey: "anchorDate.heartRate")
        #expect(store.progress(for: metric("heartRate")) == .none)

        defaults.set(try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 3),
                                                      requiringSecureCoding: true), forKey: "anchor.stepCount")
        #expect(store.anchor(for: metric("stepCount")) == HKQueryAnchor(fromValue: 3))
        #expect(store.progress(for: metric("stepCount")) == .undated)

        let health = HealthKitManager(anchorStore: store)
        #expect(health.progress(for: [metric("heartRate"), metric("stepCount")])
                == [metric("heartRate"): .none, metric("stepCount"): .undated])
    }

    @Test func newlyAddedMetricIsFlaggedForProbe() {
        let now = Date()
        let plan = ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("stepCount"), metric("heartRate")],
                                          progress: [metric("stepCount"): .dated(now.addingTimeInterval(-3600)),
                                                     metric("heartRate"): .none], now: now)
        #expect(plan == .direct(unprogressed: [metric("heartRate")]))
    }

    @Test func longUnselectedMetricUsesOldestProgress() {
        let now = Date()
        let plan = ExportModel.exportPlan(
            snapshot: snapshot(), metrics: [metric("stepCount"), metric("heartRate")],
            progress: [metric("stepCount"): .dated(now.addingTimeInterval(-3600)),
                       metric("heartRate"): .dated(now.addingTimeInterval(-40 * 86_400))], now: now)
        guard case .confirm(let text) = plan else {
            Issue.record("久未选中的指标应弹确认，实际 \(plan)")
            return
        }
        #expect(text.contains("约 40 天"))
    }

    /// 真正的首次（没有任何 anchor）：读取会从头开始，说明全部历史。
    @Test func noUsableProgressPromptsFullHistory() {
        let plan = ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("heartRate")],
                                          progress: [:], now: Date())
        #expect(plan == .confirm(spanText: ExportModel.noProgressText))
        #expect(ExportModel.noProgressText.contains("全部历史"))
    }

    /// 旧版无时间的 anchor：不说「尚未同步」或「全部历史」，只说时间未知、增量可能较多。
    @Test func legacyUndatedAnchorUsesNeutralWording() {
        let now = Date()
        let mixed = ExportModel.exportPlan(
            snapshot: snapshot(), metrics: [metric("stepCount"), metric("heartRate")],
            progress: [metric("stepCount"): .undated, metric("heartRate"): .dated(now.addingTimeInterval(-3600))],
            now: now)
        #expect(mixed == .confirm(spanText: "部分指标无法确定上次导出时间，本次增量可能较多。"))
        let allLegacy = ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("stepCount")],
                                               progress: [metric("stepCount"): .undated], now: now)
        guard case .confirm(let text) = allLegacy else {
            Issue.record("旧版进度应弹确认，实际 \(allLegacy)")
            return
        }
        #expect(text == "所选指标无法确定上次导出时间，本次增量可能较多。")
        #expect(!text.contains("尚未同步") && !text.contains("全部历史"))
    }

    @Test func recentProgressAndShortRangeExportDirectly() {
        let now = Date()
        #expect(ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("stepCount")],
                                       progress: [metric("stepCount"): .dated(now.addingTimeInterval(-86_400))], now: now)
                == .direct(unprogressed: []))
        #expect(ExportModel.exportPlan(snapshot: snapshot(.range), metrics: [metric("stepCount")],
                                       progress: [:], now: now) == .direct(unprogressed: []))
    }

    @Test func probeResultsFlagOldDataAndFailuresOnly() {
        let now = Date()
        let results: [HealthMetric: HealthKitManager.OldestProbe] = [
            metric("heartRate"): .oldest(now.addingTimeInterval(-700 * 86_400)),
            metric("stepCount"): .oldest(now.addingTimeInterval(-86_400)),
            metric("activeEnergyBurned"): .empty,
            metric("bodyMass"): .failed,
        ]
        let flagged = ExportModel.probeFlagged(results, thresholdDays: 3, now: now)
        #expect(flagged.old == [metric("heartRate")])
        #expect(flagged.unknown == [metric("bodyMass")])
    }

    @Test func unprogressedHistoryOnlyCountsOldDataOfUnprogressedMetrics() {
        let now = Date()
        func sample(_ raw: String, daysAgo: Double) -> HealthSample {
            let date = now.addingTimeInterval(-daysAgo * 86_400)
            return HealthSample(type: raw, category: "x", value: 1, stringValue: nil, unit: "count",
                                start: date, end: date, source: "t", uuid: UUID().uuidString)
        }
        let samples = [sample("stepCount", daysAgo: 700), sample("heartRate", daysAgo: 1)]
        #expect(ExportModel.unprogressedHistory(in: samples, unprogressed: [metric("heartRate")],
                                                thresholdDays: 3, now: now).isEmpty)
        #expect(ExportModel.unprogressedHistory(in: samples, unprogressed: [metric("stepCount")],
                                                thresholdDays: 3, now: now) == [metric("stepCount")])
    }
}

// MARK: - 06 流程：先探测、读后兜底、全部跳过

@MainActor
struct LargeExportProgressTests {
    /// 刚同步过步数，新加有多年数据的心率：只做 limit 1 的升序探测，就在完整读取前弹确认。
    @Test func newMetricWithYearsOfDataPromptsBeforeFullRead() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            if call.anchored { return .block }   // 完整读取（估算）一直不返回
            return call.identifier == identifier("heartRate") ? .samples([oldHeart()]) : .samples([])
        }
        defer { h.cleanUp() }
        let stepProgress = Date().addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        #expect(h.model.isReading)
        try await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        #expect(h.model.confirm?.spanText.contains("心率") == true)
        #expect(h.model.confirm?.estimatedCount == nil, "确认出现时完整读取尚未完成")
        let first = h.fake.calls.first
        #expect(first?.identifier == identifier("heartRate"))
        #expect(first?.anchored == false)
        #expect(first?.limit == 1)
        #expect(first?.sortKey == HKSampleSortIdentifierStartDate)
        #expect(first?.ascending == true)
        #expect(h.fake.calls.filter(\.isProbe).count == 1, "有进度的步数不探测")

        try await h.finished()
        h.model.confirmCancel()
        try await waitUntil { h.fake.stopped.count == h.fake.calls.filter(\.anchored).count }
        #expect(h.anchors.progress(for: metric("heartRate")) == .none)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.model.exportFileURL == nil)
    }

    /// 新加但没有数据（或未授权读到空）的指标：不提示，直接导出并提交。
    @Test func newMetricWithNoDataDoesNotPrompt() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in .samples([]) }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: Date().addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.showPreview || h.model.confirm != nil || h.model.errorMessage != nil }
        #expect(h.model.confirm == nil)
        #expect(h.model.showPreview)
        #expect(h.fake.calls.contains { $0.isProbe && $0.identifier == identifier("heartRate") })
        #expect(h.anchors.progressDate(for: metric("heartRate")) != nil)
    }

    /// 有进度的、新加有旧数据的、新加没数据的混在一起：只为有旧数据的那项提示。
    @Test func mixedSelectionPromptsForOldNewMetric() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate"), metric("activeEnergyBurned")]) { call in
            if call.anchored { return .block }
            return call.identifier == identifier("heartRate") ? .samples([oldHeart()]) : .samples([])
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: Date().addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        let text = h.model.confirm?.spanText ?? ""
        #expect(text.contains("心率"))
        #expect(!text.contains(metric("activeEnergyBurned").displayName))
        #expect(h.fake.calls.filter(\.isProbe).count == 2)
        try await h.finished()
        h.model.confirmCancel()
    }

    /// 探测出错（非授权类）：范围未知，按需确认处理。
    @Test func probeErrorPrompts() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            if call.anchored { return .block }
            return .failure(HKError(.errorDatabaseInaccessible))
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: Date().addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        #expect(h.model.confirm?.spanText.contains("无法确认「心率」的数据范围") == true)
        try await h.finished()
        h.model.confirmCancel()
    }

    /// 逐对象类型（用药、验光）探测遇到非授权错误：不能借用完整读取的宽松跳过，判为 .failed。
    @Test(arguments: ["medicationDoseEvent", "visionPrescription"])
    func perObjectProbeNonAuthorizationErrorFails(_ raw: String) async throws {
        let fake = FakeQueryEngine { _ in .failure(HKError(.errorDatabaseInaccessible)) }
        let health = HealthKitManager(queryEngine: fake.engine)
        let results = try await health.probeOldest([metric(raw)])
        #expect(results[metric(raw)] == .failed)
    }

    /// 逐对象类型探测遇到明确的授权未决 / 被拒，或正常的空数组：仍是 .empty。
    @Test(arguments: ["medicationDoseEvent", "visionPrescription"])
    func perObjectProbeExplicitUnauthorizedIsEmpty(_ raw: String) async throws {
        for error in [HKError(.errorAuthorizationNotDetermined), HKError(.errorAuthorizationDenied)] {
            let fake = FakeQueryEngine { _ in .failure(error) }
            let health = HealthKitManager(queryEngine: fake.engine)
            let results = try await health.probeOldest([metric(raw)])
            #expect(results[metric(raw)] == .empty)
        }
        let fake = FakeQueryEngine { _ in .samples([]) }
        let results = try await HealthKitManager(queryEngine: fake.engine).probeOldest([metric(raw)])
        #expect(results[metric(raw)] == .empty)
    }

    /// 刚同步过步数，新加用药 / 验光且探测出非授权错误：读前弹「范围未知」，可取消，取消后不写不提交。
    @Test(arguments: ["medicationDoseEvent", "visionPrescription"])
    func perObjectProbeErrorPromptsWithSyncedSteps(_ raw: String) async throws {
        let target = metric(raw).sampleType!.identifier
        let h = Harness(selected: [metric("stepCount"), metric(raw)]) { call in
            if call.anchored { return .block }
            return call.identifier == target ? .failure(HKError(.errorDatabaseInaccessible)) : .samples([])
        }
        defer { h.cleanUp() }
        let stepProgress = Date().addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        try await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        #expect(h.model.confirm?.spanText.contains("无法确认「\(metric(raw).displayName)」的数据范围") == true)
        #expect(h.model.confirm?.estimatedCount == nil, "确认出现在完整读取完成之前")
        #expect(h.fake.calls.filter(\.isProbe).count == 1, "有进度的步数不探测")
        try await h.finished()
        h.model.confirmCancel()
        try await waitUntil { h.fake.stopped.count == h.fake.calls.filter(\.anchored).count }
        #expect(h.model.confirm == nil)
        #expect(h.model.exportFileURL == nil)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.anchors.progress(for: metric(raw)) == .none)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
    }

    /// 刚同步过步数，新加用药 / 验光但明确未授权：不弹提示，直接导出。
    @Test(arguments: ["medicationDoseEvent", "visionPrescription"])
    func perObjectProbeExplicitUnauthorizedDoesNotPrompt(_ raw: String) async throws {
        let target = metric(raw).sampleType!.identifier
        let h = Harness(selected: [metric("stepCount"), metric(raw)]) { call in
            call.identifier == target ? .failure(HKError(.errorAuthorizationDenied)) : .samples([])
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: Date().addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.showPreview || h.model.confirm != nil || h.model.errorMessage != nil }
        #expect(h.model.confirm == nil)
        #expect(h.model.showPreview)
    }

    /// 探测遇到授权未决：与读取时一样视为读不到（空），不提示。
    @Test func probeAuthorizationErrorCountsAsEmpty() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            call.identifier == identifier("heartRate") ? .failure(HKError(.errorAuthorizationNotDetermined)) : .samples([])
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: Date().addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.showPreview || h.model.confirm != nil || h.model.errorMessage != nil }
        #expect(h.model.confirm == nil)
        #expect(h.model.showPreview)
    }

    /// 兜底：探测为空，但读取时已有补录的多年数据 → 读后改弹确认（条数已知），不写文件、不提交；取消后仍不提交。
    @Test func postReadCheckCatchesBackfillAfterProbe() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            guard call.anchored else { return .samples([]) }
            return call.identifier == identifier("heartRate")
                ? .samples([oldHeart()])
                : .samples([quantitySample("stepCount", unit: .count(), value: 10, at: Date())])
        }
        defer { h.cleanUp() }
        let stepProgress = Date().addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        try await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        #expect(h.model.confirm?.estimatedCount == 2)
        #expect(h.model.confirm?.spanText.contains("心率") == true)
        #expect(h.model.exportFileURL == nil)
        try await h.finished()

        h.model.confirmCancel()
        #expect(h.anchors.progress(for: metric("heartRate")) == .none)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.model.exportFileURL == nil)
    }

    /// 确认「继续全部」后才提交：每个指标记下自己的进度时间。
    @Test func continueAllRecordsPerMetricProgressTime() async throws {
        let now = Date()
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            call.identifier == identifier("heartRate") ? .samples([oldHeart()]) : .samples([])
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: now.addingTimeInterval(-3600))

        h.model.startExport()
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        try await h.finished()
        #expect(!h.fake.calls.contains { $0.limit == HKObjectQueryNoLimit }, "确认前不做无上限的读取")
        let before = h.fake.calls.count
        let started = Date()
        h.model.confirmContinueAll()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        let committed = Date()
        #expect(h.model.showPreview)
        #expect(h.model.errorMessage == nil)
        let full = Array(h.fake.calls.dropFirst(before))
        #expect(full.count == 2 && full.allSatisfy { $0.anchored && $0.limit == HKObjectQueryNoLimit },
                "「继续全部」才完整读取，每项一次")
        // 进度时间是各自发起完整读取的时间（不晚于提交时刻）。
        let heart = h.anchors.progressDate(for: metric("heartRate"))
        let step = h.anchors.progressDate(for: metric("stepCount"))
        #expect(heart != nil && heart! >= started && heart! <= committed)
        #expect(step != nil && step! >= started && step! <= committed)
        #expect(h.settings.lastSyncDate != nil)
    }

    /// 选「仅最近」：用同一批指标按日期段读取，不推进任何进度，也不刷新上次同步。
    @Test func recentOnlyCommitsNoProgress() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            call.identifier == identifier("heartRate") ? .samples([oldHeart()]) : .samples([])
        }
        defer { h.cleanUp() }
        let stepProgress = Date().addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        try await h.finished()
        let before = h.fake.calls.count
        h.settings.selectedMetrics = [metric("bodyMass")]   // 弹层期间改选择不影响这次导出
        h.model.confirmRecentOnly()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview)
        let recent = Array(h.fake.calls.dropFirst(before))
        #expect(recent.allSatisfy { !$0.anchored && $0.limit == HKObjectQueryNoLimit }, "仅最近应走日期段查询")
        #expect(Set(recent.map(\.identifier)) == [identifier("stepCount"), identifier("heartRate")])
        #expect(h.anchors.progress(for: metric("heartRate")) == .none)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
        #expect(h.settings.lastSyncDate == nil)
    }

    /// 旧版无时间的 anchor 仍被实际读取使用（只读其后新增），提示不宣称从未同步或重导全部。
    @Test func legacyAnchorIsStillUsedByTheRead() async throws {
        let h = Harness(selected: [metric("stepCount")]) { _ in .samples([]) }
        defer { h.cleanUp() }
        try h.saveLegacyAnchor(metric("stepCount"), value: 3)

        h.model.startExport()
        let text = h.model.confirm?.spanText ?? ""
        #expect(text.contains("无法确定上次导出时间"))
        #expect(!text.contains("尚未同步") && !text.contains("全部历史"))
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        let estimate = h.fake.calls.first { $0.anchored }
        #expect(estimate?.anchor == HKQueryAnchor(fromValue: 3), "估算也从旧 anchor 起数")
        #expect(estimate?.limit == HealthKitManager.estimateLimitPerMetric)
        #expect(!h.fake.calls.contains { $0.isProbe }, "有旧 anchor 的指标不探测")
        h.model.confirmContinueAll()
        try await h.finished()
        let read = h.fake.calls.first { $0.anchored && $0.limit == HKObjectQueryNoLimit }
        #expect(read?.anchor == HKQueryAnchor(fromValue: 3), "实际查询应带上旧 anchor")
        #expect(h.model.showPreview)
    }

    /// 进度损坏、只选这一项：没有可用进度，读取前就按全部历史提示。
    @Test func corruptAnchorPromptsBeforeReading() async throws {
        let h = Harness(selected: [metric("heartRate")]) { _ in .block }
        defer { h.cleanUp() }
        h.defaults.set(Data("broken".utf8), forKey: "anchor.heartRate")
        h.defaults.set(Date(), forKey: "anchorDate.heartRate")

        h.model.startExport()
        #expect(h.model.confirm?.spanText == ExportModel.noProgressText)
        try await waitUntil { !h.fake.calls.isEmpty }
        h.model.confirmCancel()
        try await waitUntil { h.fake.stopped.count == h.fake.calls.count }
    }

    /// 探测期间取消（含 12 项并行窗口）：不启动第 13 项探测，不读取、不写文件、不提交。
    @Test func cancelDuringProbeWritesNothing() async throws {
        let h = Harness(selected: thirteen + [metric("heartRate")]) { _ in .block }
        defer { h.cleanUp() }
        let progress = Date().addingTimeInterval(-3600)
        h.saveProgress(metric("heartRate"), at: progress)

        h.model.startExport()
        try await waitUntil { h.fake.calls.count >= 12 }
        #expect(h.fake.calls.count == 12)
        #expect(h.fake.calls.allSatisfy { $0.isProbe })
        h.model.cancelReading()
        try await h.finished()
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.fake.calls.count == 12)
        #expect(h.fake.stopped == Set(0..<12))
        #expect(!h.model.isReading)
        #expect(h.model.confirm == nil)
        #expect(h.model.errorMessage == nil)
        #expect(h.model.statusMessage == "已取消读取，没有生成文件。")
        #expect(h.model.exportFileURL == nil)
        #expect(h.anchors.progressDate(for: metric("heartRate")) == progress)
        #expect(h.settings.lastSyncDate == nil)
    }

    /// 完整读取期间取消：已启动的查询停止，之后不再启动查询，不写文件、不提交、不改上次同步。
    @Test func cancelDuringFullReadWritesNothing() async throws {
        let h = Harness(selected: thirteen) { _ in .block }
        defer { h.cleanUp() }
        let progress = Date().addingTimeInterval(-3600)
        for m in thirteen { h.saveProgress(m, at: progress) }

        h.model.startExport()
        #expect(h.model.confirm == nil)
        try await waitUntil { h.fake.calls.count >= 12 }
        #expect(h.fake.calls.allSatisfy { $0.anchored })
        h.model.cancelReading()
        try await h.finished()
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.fake.calls.count == 12)
        #expect(h.fake.stopped == Set(0..<12))
        #expect(h.model.errorMessage == nil)
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == nil)
        #expect(h.settings.lastSyncDate == nil)
        #expect(thirteen.allSatisfy { h.anchors.progressDate(for: $0) == progress })
    }

    /// 全部跳过：不生成文件、不报成功、不刷新上次同步；上一次成功的状态提示被清掉。
    @Test func allSkippedAfterSuccessClearsStatusAndCommitsNothing() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in .samples([]) }
        defer { h.cleanUp() }
        for m in [metric("stepCount"), metric("heartRate")] { h.saveProgress(m, at: Date().addingTimeInterval(-3600)) }

        h.model.startExport()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.statusMessage?.hasPrefix("读取到") == true)
        let firstFile = h.model.exportFileURL
        let lastSync = h.settings.lastSyncDate
        let progress = h.anchors.progressDate(for: metric("stepCount"))
        h.model.showPreview = false

        h.fake.setReply { _ in .failure(HKError(.errorAuthorizationNotDetermined)) }
        h.model.startExport()
        try await h.finished()
        #expect(h.model.errorMessage == "所选指标都无法读取（可能未授权），没有生成文件，也没有更新导出进度。")
        #expect(h.model.statusMessage == nil, "不能还显示上一次的成功")
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == firstFile)
        #expect(h.settings.lastSyncDate == lastSync)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == progress)
    }

    /// 日期段模式全部跳过：同样不生成 0 条文件。
    @Test func allSkippedDateRangeWritesNoFile() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in
            .failure(HKError(.errorAuthorizationNotDetermined))
        }
        defer { h.cleanUp() }
        h.useShortRange()

        h.model.startExport()
        #expect(h.model.confirm == nil)
        try await h.finished()
        #expect(h.model.errorMessage == "所选指标都无法读取（可能未授权），没有生成文件。")
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == nil)
    }

    /// 「仅最近」全部跳过：同样不生成 0 条文件。
    @Test func allSkippedRecentOnlyWritesNoFile() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in
            .failure(HKError(.errorAuthorizationNotDetermined))
        }
        defer { h.cleanUp() }

        h.model.startExport()
        #expect(h.model.confirm?.spanText == ExportModel.noProgressText)
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        h.model.confirmRecentOnly()
        try await h.finished()
        #expect(h.model.errorMessage == "所选指标都无法读取（可能未授权），没有生成文件。")
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == nil)
    }

    /// 指标正常读取但没有数据：合法的空结果照常生成文件。
    @Test func legitimateEmptyResultStillExports() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in .samples([]) }
        defer { h.cleanUp() }
        h.useShortRange()

        h.model.startExport()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview)
        #expect(h.model.errorMessage == nil)
        #expect(h.model.sampleCount == 0)
        #expect(h.model.statusMessage == "读取到 0 条样本。")
        #expect(h.model.exportFileURL != nil)
    }
}

// MARK: - 07 取消估算停止查询

@MainActor
struct EstimateCancellationTests {
    /// 阻塞前 12 项查询后取消：已启动的全部停止，第 13 项从未启动，读取以取消结束。
    @Test func cancelledFetchStopsStartedQueriesAndNeverStartsThirteenth() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let suite = "test.exporter.fetchCancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults), queryEngine: fake.engine)
        let metrics = thirteen
        let task = Task { try await health.fetch(metrics: metrics, mode: .incremental, start: nil, end: nil) }
        try await waitUntil { fake.calls.count >= 12 }
        #expect(fake.calls.count == 12)

        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(fake.stopped == Set(0..<12), "已启动的查询都应被停止")
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.calls.count == 12, "取消后不应再启动第 13 项")

        // 停止后系统仍可能迟到回调，甚至重复回调：都被忽略，不会二次恢复（否则 continuation 会崩溃）。
        for call in fake.calls {
            fake.deliver(call.id, .success([]))
            fake.deliver(call.id, .failure(HKError(.errorDatabaseInaccessible)))
        }
    }

    /// 探测：每项 limit 1、按开始时间升序；同样受 12 项窗口和取消约束。
    @Test func probeUsesLimitOneAscendingWithinWindow() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let health = HealthKitManager(queryEngine: fake.engine)
        let metrics = thirteen
        let task = Task { try await health.probeOldest(metrics) }
        try await waitUntil { fake.calls.count >= 12 }
        #expect(fake.calls.count == 12)
        #expect(fake.calls.allSatisfy {
            !$0.anchored && $0.limit == 1 && $0.sortKey == HKSampleSortIdentifierStartDate && $0.ascending == true
        })
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(fake.stopped == Set(0..<12))
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.calls.count == 12)
    }

    /// 逐对象类型走同一条安全的样本查询路径探测，不触发 NSException（真实 HealthKit，模拟器上未授权）。
    /// 同时记录模拟器上这两类在「未授权 / 没选任何对象」常态下的真实结果：这种常态不能被判为 .failed，
    /// 否则从没共享过处方的用户每次导出都会被提示。
    @Test func perObjectTypesProbeOldestSafely() async throws {
        let engine = HealthQueryEngine.live(HKHealthStore())
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
        var observed: [String] = []
        for raw in ["visionPrescription", "medicationDoseEvent"] {
            let type = try #require(metric(raw).sampleType)
            do {
                let samples = try await HealthKitManager.runOnce { finish in
                    engine.sampleQuery(type, nil, 1, sort, finish)
                }
                observed.append("\(raw)=samples:\(samples.count)")
            } catch {
                let ns = error as NSError
                observed.append("\(raw)=error:\(ns.domain):\(ns.code)")
            }
        }
        // 2026-12-13 模拟器（iOS 27.3，从未请求授权）实测：两类都是 samples:0，没有错误。
        print("PROBE-OBSERVE \(observed.joined(separator: " "))")

        let manager = HealthKitManager()
        let results = try await manager.probeOldest([metric("visionPrescription"), metric("medicationDoseEvent")])
        #expect(results.count == 2)
        #expect(!results.values.contains(.failed), "PROBE-OBSERVE \(observed) -> \(results)")
    }

    /// 逐对象授权类型的任何错误平时会被跳过；取消时必须以取消结束，不能当成「跳过」返回结果。
    @Test func cancellationBeatsPerObjectErrorTolerance() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let health = HealthKitManager(queryEngine: fake.engine)
        let metrics = [metric("visionPrescription"), metric("medicationDoseEvent")]
        let task = Task { try await health.fetch(metrics: metrics, mode: .range, start: nil, end: nil) }
        try await waitUntil { fake.calls.count == 2 }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    /// 已取消的任务不启动查询。
    @Test func alreadyCancelledFetchStartsNothing() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let health = HealthKitManager(queryEngine: fake.engine)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await health.fetch(metrics: thirteen, mode: .range, start: nil, end: nil)
        }
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(fake.calls.isEmpty)
    }

    /// 单次查询的收尾只发生一次：先到的结果生效，迟到/重复回调和之后的取消都被忽略；取消先到时停止查询。
    @Test func queryGateFinishesOnce() async throws {
        final class Hooks: @unchecked Sendable {
            var finish: (@Sendable (Result<Int, Error>) -> Void)?
            var stops = 0
        }
        let first = Hooks()
        let value = try await HealthKitManager.runOnce { finish in
            first.finish = finish
            finish(.success(1))
            finish(.success(2))
            return { first.stops += 1 }
        }
        #expect(value == 1)
        first.finish?(.failure(CancellationError()))
        #expect(first.stops == 0)

        let second = Hooks()
        let started = AsyncStream<Void>.makeStream()
        let task = Task {
            try await HealthKitManager.runOnce { finish in
                second.finish = finish
                started.continuation.yield()
                return { second.stops += 1 }
            }
        }
        for await _ in started.stream { break }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(second.stops == 1)
        second.finish?(.success(3))   // 停止后迟到的结果不会再恢复
    }

    /// 估算时取消：已启动的查询停止，第 13 项不再启动。
    @Test func confirmCancelStopsEstimateQueries() async throws {
        let h = Harness(selected: thirteen) { _ in .block }
        defer { h.cleanUp() }
        h.model.startExport()
        #expect(h.model.confirm != nil)
        try await waitUntil { h.fake.calls.count >= 12 }
        #expect(h.fake.calls.count == 12)

        h.model.confirmCancel()
        try await waitUntil { h.fake.stopped.count == 12 }
        #expect(h.fake.stopped == Set(0..<12))
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.fake.calls.count == 12)
        #expect(h.model.confirm == nil)
        #expect(h.model.errorMessage == nil, "取消不是错误")
    }

    /// 取消后立刻重新估算：上一轮的迟到结果（含重复回调）不覆盖新结果，也不让弹层再结束一次。
    @Test func lateResultsFromCancelledEstimateDoNotOverwriteNewer() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in .block }
        defer { h.cleanUp() }

        h.model.startExport()
        try await waitUntil { h.fake.calls.count == 2 }
        h.fake.setReply { _ in .samples([]) }
        h.model.confirmCancel()
        h.model.startExport()          // 不等旧查询停止，立刻重开
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        #expect(h.model.confirm?.estimatedCount == 0)
        #expect(h.fake.calls.count == 4)
        #expect(h.fake.stopCounts == [0: 1, 1: 1])

        let late = (0..<5).map { quantitySample("stepCount", unit: .count(), value: Double($0), at: Date()) }
        for id in [0, 1] {
            h.fake.deliver(id, .success(late))
            h.fake.deliver(id, .success(late))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.model.confirm?.estimatedCount == 0, "旧估算的迟到结果不应覆盖新结果")
        #expect(h.model.errorMessage == nil)
        h.model.confirmCancel()
    }

    /// 旧查询已登记启动、还没交回停止动作时取消并立刻重开（连续两次）：放行前新一轮不启动任何查询；
    /// 放行后旧查询各停止一次，最后一轮正常完成。只卡第一个查询的启动点；第二个正常启动（一直不返回）。
    @Test(.timeLimit(.minutes(2)))
    func restartAfterCancelWaitsForOldRoundToWindDown() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")], holdCall: 0) { call in
            call.id < 2 ? .block : .samples([])
        }
        defer { h.cleanUp() }
        // 断言失败或等待超时提前退出时也放行，不留下被占住的线程。
        defer { h.fake.releaseHeld() }

        h.model.startExport()
        try await waitUntil { h.fake.calls.count == 2 }
        h.model.confirmCancel()
        h.model.startExport()
        h.model.confirmCancel()
        h.model.startExport()
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.fake.calls.count == 2, "旧一轮停止前不应启动新查询")
        #expect(h.model.confirm?.estimatedCount == nil)

        h.fake.releaseHeld()
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        #expect(h.model.confirm?.estimatedCount == 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.fake.calls.count == 4, "中间被取消的一轮不启动查询，只有最后一轮启动")
        #expect(h.fake.stopCounts == [0: 1, 1: 1], "旧查询各停止且只停止一次")
        h.model.confirmCancel()
    }
}

// MARK: - 08b 估算有上限

@MainActor
struct BoundedEstimateTests {
    /// 增量首次（全部历史）：估算每项一次 anchored 查询，limit 有限；确认前没有任何无上限查询。
    @Test func incrementalEstimateIsBoundedAndFullReadWaitsForContinue() async throws {
        let h = Harness(selected: thirteen) { _ in .samples([]) }
        defer { h.cleanUp() }

        h.model.startExport()
        #expect(h.model.confirm?.spanText == ExportModel.noProgressText)
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        #expect(h.model.confirm?.estimatedCount == 0)
        #expect(h.model.confirm?.estimateIsLowerBound == false)
        let estimate = h.fake.calls
        #expect(estimate.count == thirteen.count)
        #expect(estimate.allSatisfy { $0.anchored && $0.limit == HealthKitManager.estimateLimitPerMetric })
        #expect(!estimate.contains { $0.limit == HKObjectQueryNoLimit || $0.limit <= 0 })

        h.model.confirmContinueAll()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview)
        let full = Array(h.fake.calls.dropFirst(estimate.count))
        #expect(full.count == thirteen.count)
        #expect(full.allSatisfy { $0.anchored && $0.limit == HKObjectQueryNoLimit })
    }

    /// 日期段超过阈值：估算走同一谓词的样本查询，limit 有限、不排序；「继续全部」才做无上限的日期段读取。
    @Test func rangeEstimateIsBounded() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in .samples([]) }
        defer { h.cleanUp() }
        h.settings.mode = .range
        h.settings.rangeEnd = Date()
        h.settings.rangeStart = h.settings.rangeEnd.addingTimeInterval(-10 * 86_400)

        h.model.startExport()
        #expect(h.model.confirm != nil)
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        let estimate = h.fake.calls
        #expect(estimate.count == 2)
        #expect(estimate.allSatisfy {
            !$0.anchored && $0.limit == HealthKitManager.estimateLimitPerMetric && $0.sortKey == nil
        })
        // 估算和完整读取用同一个谓词：所选起止、strictStartDate。
        let expected = HKQuery.predicateForSamples(withStart: h.settings.rangeStart, end: h.settings.rangeEnd,
                                                   options: [.strictStartDate]).predicateFormat
        #expect(estimate.allSatisfy { $0.predicate?.predicateFormat == expected })
        h.model.confirmContinueAll()
        try await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview, "完整读取成功并进入预览")
        #expect(h.model.errorMessage == nil)
        let full = Array(h.fake.calls.dropFirst(estimate.count))
        #expect(full.count == 2 && full.allSatisfy { !$0.anchored && $0.limit == HKObjectQueryNoLimit })
        #expect(full.allSatisfy { $0.predicate?.predicateFormat == expected })
    }

    /// 到达上限：合计按上限计、标记为下限（「至少 N 条」）；不到上限时是准确条数。
    @Test func estimateCapIsReportedAsLowerBound() async throws {
        let now = Date()
        let fake = FakeQueryEngine { call in
            if call.identifier == identifier("heartRate") {
                return .samples((0..<3).map { _ in quantitySample("heartRate", unit: heartUnit, value: 60, at: now) })
            }
            return .samples([quantitySample("stepCount", unit: .count(), value: 1, at: now)])
        }
        let suite = "test.exporter.estimateCap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults), queryEngine: fake.engine)
        let metrics = [metric("heartRate"), metric("stepCount")]

        let capped = try await health.estimate(metrics: metrics, mode: .incremental, start: nil, end: nil, limitPerMetric: 3)
        #expect(capped == .init(count: 4, isLowerBound: true))
        #expect(fake.calls.allSatisfy { $0.limit == 3 })

        let exact = try await health.estimate(metrics: metrics, mode: .range, start: now.addingTimeInterval(-86_400),
                                              end: now, limitPerMetric: 5)
        #expect(exact == .init(count: 4, isLowerBound: false))
    }

    /// 估算跳过规则与读取一致：未授权计 0 条；其他错误让估算失败（弹层关闭并报错，与以前读取失败相同）。
    @Test func estimateSkipsUnauthorizedAndFailsOnOtherErrors() async throws {
        let unauthorized = FakeQueryEngine { _ in .failure(HKError(.errorAuthorizationNotDetermined)) }
        let skipped = try await HealthKitManager(queryEngine: unauthorized.engine)
            .estimate(metrics: [metric("heartRate")], mode: .range, start: nil, end: nil)
        #expect(skipped == .init(count: 0, isLowerBound: false))

        let h = Harness(selected: [metric("heartRate")]) { _ in .failure(HKError(.errorDatabaseInaccessible)) }
        defer { h.cleanUp() }
        h.model.startExport()
        try await waitUntil { h.model.confirm == nil }
        #expect(h.model.errorMessage != nil)
        #expect(h.model.exportFileURL == nil)
    }

    /// 弹层显示下限：每项都数到上限时 estimateIsLowerBound 为真。
    @Test func modelShowsLowerBoundWhenCapped() async throws {
        let limit = HealthKitManager.estimateLimitPerMetric
        let now = Date()
        let many = (0..<limit).map { _ in quantitySample("heartRate", unit: heartUnit, value: 60, at: now) }
        let h = Harness(selected: [metric("heartRate")]) { _ in .samples(many) }
        defer { h.cleanUp() }

        h.model.startExport()
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        #expect(h.model.confirm?.estimatedCount == limit)
        #expect(h.model.confirm?.estimateIsLowerBound == true)
        h.model.confirmCancel()
    }

    /// 「继续全部」后的完整读取期间取消：查询停止，不写文件、不提交、不改上次同步。
    @Test func cancelDuringContinueAllReadWritesNothing() async throws {
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { call in
            call.limit == HKObjectQueryNoLimit ? .block : .samples([])
        }
        defer { h.cleanUp() }

        h.model.startExport()
        try await waitUntil { h.model.confirm?.estimatedCount != nil }
        h.model.confirmContinueAll()
        #expect(h.model.isReading)
        try await waitUntil { h.fake.calls.filter { $0.limit == HKObjectQueryNoLimit }.count == 2 }
        // 两项完整读取都已启动后才取消，否则下面的「都已停止」对一项甚至零项也成立。
        try #require(h.fake.calls.filter { $0.limit == HKObjectQueryNoLimit }.count == 2)
        h.model.cancelReading()
        try await h.finished()
        let full = h.fake.calls.filter { $0.limit == HKObjectQueryNoLimit }
        #expect(full.count == 2, "取消后没有再启动新的完整读取")
        #expect(Set(full.map(\.id)).isSubset(of: h.fake.stopped))
        #expect(h.model.statusMessage == "已取消读取，没有生成文件。")
        #expect(h.model.errorMessage == nil)
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == nil)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.anchors.progress(for: metric("heartRate")) == .none)
    }
}
