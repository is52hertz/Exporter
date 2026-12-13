//
//  LargeExportProgressTests.swift
//  ExporterTests
//
//  大导出确认按每个指标的进度判断（06），以及取消估算时停止查询、迟到结果只结束一次（07）。
//  查询全部走注入的假引擎，不读真实健康数据；进度与设置用独立的 UserDefaults suite。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

// MARK: - 测试替身

/// 假查询引擎：按类型标识决定立即返回、失败或一直阻塞；记录启动与停止，并可在之后手动补发（迟到）回调。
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
    }

    private let lock = NSLock()
    private var reply: @Sendable (String) -> Reply
    private var _calls: [Call] = []
    private var _stopped: Set<Int> = []
    private var completions: [Int: @Sendable (Result<[HKSample], Error>) -> Void] = [:]

    init(reply: @escaping @Sendable (String) -> Reply) {
        self.reply = reply
    }

    var calls: [Call] { lock.withLock { _calls } }
    var stopped: Set<Int> { lock.withLock { _stopped } }

    func setReply(_ reply: @escaping @Sendable (String) -> Reply) {
        lock.withLock { self.reply = reply }
    }

    /// 补发某次查询的回调（模拟停止后系统仍迟到回调，或重复回调）。
    func deliver(_ id: Int, _ result: Result<[HKSample], Error>) {
        let completion = lock.withLock { completions[id] }
        completion?(result)
    }

    var engine: HealthQueryEngine {
        HealthQueryEngine(
            sampleQuery: { type, _, _, _, completion in
                self.start(type, anchored: false) { completion($0) }
            },
            anchoredQuery: { type, _, _, completion in
                self.start(type, anchored: true) { result in
                    completion(result.map { ($0, HKQueryAnchor(fromValue: 42)) })
                }
            })
    }

    private func start(_ type: HKSampleType, anchored: Bool,
                       completion: @escaping @Sendable (Result<[HKSample], Error>) -> Void) -> HealthQueryStop {
        let (id, reply) = lock.withLock { () -> (Int, Reply) in
            let id = _calls.count
            _calls.append(Call(id: id, identifier: type.identifier, anchored: anchored))
            completions[id] = completion
            return (id, self.reply(type.identifier))
        }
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
            self.lock.withLock { _ = self._stopped.insert(id) }
        }
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private func metric(_ raw: String) -> HealthMetric { HealthMetric(rawValue: raw)! }

private func quantitySample(_ raw: String, unit: HKUnit, value: Double, at date: Date) -> HKSample {
    HKQuantitySample(type: HKQuantityType(HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + raw.prefix(1).uppercased() + raw.dropFirst())),
                     quantity: HKQuantity(unit: unit, doubleValue: value), start: date, end: date)
}

/// 独立的设置 / 进度存储，测试结束时清掉。
@MainActor
private final class Harness {
    let suiteName = "test.exporter.largeExport.\(UUID().uuidString)"
    let defaults: UserDefaults
    let anchors: AnchorStore
    let settings: AppSettings
    let fake: FakeQueryEngine
    let model: ExportModel

    init(selected: [HealthMetric], reply: @escaping @Sendable (String) -> FakeQueryEngine.Reply) {
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        anchors = AnchorStore(defaults: defaults)
        settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = Set(selected)
        settings.mode = .incremental
        settings.largeExportThresholdDays = 3
        fake = FakeQueryEngine(reply: reply)
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor"),
                                      queryEngine: fake.engine)
        model = ExportModel(settings: settings, health: health)
    }

    func cleanUp() {
        if let url = model.exportFileURL { try? FileManager.default.removeItem(at: url) }
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// 存一份有效进度（anchor + 读取时间）。
    func saveProgress(_ metric: HealthMetric, at date: Date) {
        anchors.save(HKQueryAnchor(fromValue: 7), for: metric, readAt: date)
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() && clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

private let heartUnit = HKUnit.count().unitDivided(by: .minute())

// MARK: - 06 按指标进度判断大导出

@MainActor
struct LargeExportProgressTests {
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
        #expect(store.progressDate(for: metric("stepCount")) == nil)
        let archived = try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 3),
                                                        requiringSecureCoding: true)
        store.saveArchivedAnchor(archived, for: metric("stepCount"), readAt: readAt)
        #expect(store.progressDate(for: metric("stepCount")) == readAt)
        store.reset(metric("stepCount"))
        #expect(store.progressDate(for: metric("stepCount")) == nil)
    }

    /// 解档失败的进度和旧版本只有 anchor 没有时间的进度都不算有效进度。
    @Test func corruptOrUndatedAnchorHasNoProgress() throws {
        let suite = "test.exporter.anchorCorrupt.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AnchorStore(defaults: defaults)
        defaults.set(Data("not an archive".utf8), forKey: "anchor.heartRate")
        defaults.set(Date(), forKey: "anchorDate.heartRate")
        #expect(store.anchor(for: metric("heartRate")) == nil)
        #expect(store.progressDate(for: metric("heartRate")) == nil)

        defaults.set(try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 3),
                                                      requiringSecureCoding: true), forKey: "anchor.stepCount")
        #expect(store.anchor(for: metric("stepCount")) != nil)
        #expect(store.progressDate(for: metric("stepCount")) == nil)

        let health = HealthKitManager(anchorStore: store)
        #expect(health.progressDates(for: [metric("heartRate"), metric("stepCount")]).isEmpty)
    }

    /// 新加的指标没有进度：不能按其他指标的新进度直接放行，而是记下来读完再判断。
    @Test func newlyAddedMetricIsFlaggedForHistoryCheck() {
        let now = Date()
        let plan = ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("stepCount"), metric("heartRate")],
                                          progress: [metric("stepCount"): now.addingTimeInterval(-3600)], now: now)
        #expect(plan == .direct(unprogressed: [metric("heartRate")]))
    }

    /// 久未选中的指标进度很旧：按最旧的进度判断，弹确认。
    @Test func longUnselectedMetricUsesOldestProgress() {
        let now = Date()
        let plan = ExportModel.exportPlan(
            snapshot: snapshot(), metrics: [metric("stepCount"), metric("heartRate")],
            progress: [metric("stepCount"): now.addingTimeInterval(-3600),
                       metric("heartRate"): now.addingTimeInterval(-40 * 86_400)], now: now)
        guard case .confirm(let text) = plan else {
            Issue.record("久未选中的指标应弹确认，实际 \(plan)")
            return
        }
        #expect(text.contains("约 40 天"))
    }

    /// 所选指标都没有有效进度（首次、全部损坏）：按全部历史提示。
    @Test func noValidProgressPromptsFullHistory() {
        let plan = ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("heartRate")],
                                          progress: [:], now: Date())
        #expect(plan == .confirm(spanText: "所选指标尚未同步过，本次将导出全部历史数据，可能较多。"))
    }

    @Test func recentProgressAndShortRangeExportDirectly() {
        let now = Date()
        #expect(ExportModel.exportPlan(snapshot: snapshot(), metrics: [metric("stepCount")],
                                       progress: [metric("stepCount"): now.addingTimeInterval(-86_400)], now: now)
                == .direct(unprogressed: []))
        #expect(ExportModel.exportPlan(snapshot: snapshot(.range), metrics: [metric("stepCount")],
                                       progress: [:], now: now) == .direct(unprogressed: []))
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

    /// 刚完成步数增量后加入心率：读到多年前的心率时弹确认（条数已知），不直接生成文件、不提交进度；取消后仍不提交。
    @Test func newlyAddedMetricWithHistoryPromptsAndCancelCommitsNothing() async {
        let now = Date()
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { identifier in
            if identifier == HKQuantityTypeIdentifier.heartRate.rawValue {
                return .samples([quantitySample("heartRate", unit: heartUnit, value: 60, at: now.addingTimeInterval(-700 * 86_400))])
            }
            return .samples([quantitySample("stepCount", unit: .count(), value: 10, at: now.addingTimeInterval(-3600))])
        }
        defer { h.cleanUp() }
        let stepProgress = now.addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        #expect(h.model.confirm == nil, "步数进度很新，不应在读取前弹确认")
        #expect(h.model.isWorking)
        await waitUntil { h.model.confirm != nil || !h.model.isWorking }
        let confirm = h.model.confirm
        #expect(confirm?.estimatedCount == 2)
        #expect(confirm?.spanText.contains("心率") == true)
        #expect(h.model.exportFileURL == nil)
        #expect(!h.model.showPreview)

        h.model.confirmCancel()
        #expect(h.model.confirm == nil)
        #expect(h.anchors.progressDate(for: metric("heartRate")) == nil)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.model.exportFileURL == nil)
    }

    /// 确认「继续全部」后才提交：每个指标记下自己的进度时间。
    @Test func continueAllRecordsPerMetricProgressTime() async {
        let now = Date()
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { identifier in
            if identifier == HKQuantityTypeIdentifier.heartRate.rawValue {
                return .samples([quantitySample("heartRate", unit: heartUnit, value: 60, at: now.addingTimeInterval(-700 * 86_400))])
            }
            return .samples([])
        }
        defer { h.cleanUp() }
        h.saveProgress(metric("stepCount"), at: now.addingTimeInterval(-3600))

        h.model.startExport()
        await waitUntil { h.model.confirm?.estimatedCount != nil || !h.model.isWorking }
        await waitUntil { !h.model.isWorking }
        let started = Date()
        h.model.confirmContinueAll()
        await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview)
        #expect(h.model.errorMessage == nil)
        let heart = h.anchors.progressDate(for: metric("heartRate"))
        let step = h.anchors.progressDate(for: metric("stepCount"))
        #expect(heart != nil && heart! <= started && heart! > now.addingTimeInterval(-60))
        #expect(step != nil && step! > now.addingTimeInterval(-60))
        #expect(h.settings.lastSyncDate != nil)
    }

    /// 选「仅最近」：按日期段读取，不推进任何进度，也不刷新上次同步。
    @Test func recentOnlyCommitsNoProgress() async {
        let now = Date()
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { identifier in
            if identifier == HKQuantityTypeIdentifier.heartRate.rawValue {
                return .samples([quantitySample("heartRate", unit: heartUnit, value: 60, at: now.addingTimeInterval(-700 * 86_400))])
            }
            return .samples([])
        }
        defer { h.cleanUp() }
        let stepProgress = now.addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: stepProgress)

        h.model.startExport()
        await waitUntil { h.model.confirm?.estimatedCount != nil || !h.model.isWorking }
        await waitUntil { !h.model.isWorking }
        #expect(h.model.confirm != nil)
        let anchoredCalls = h.fake.calls.count
        h.model.confirmRecentOnly()
        await waitUntil { h.model.showPreview || h.model.errorMessage != nil }
        #expect(h.model.showPreview)
        #expect(h.fake.calls.dropFirst(anchoredCalls).allSatisfy { !$0.anchored }, "仅最近应走日期段查询")
        #expect(h.anchors.progressDate(for: metric("heartRate")) == nil)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == stepProgress)
        #expect(h.settings.lastSyncDate == nil)
    }

    /// 全部指标都被跳过：不生成文件、不报成功、不刷新上次同步，原进度不变。
    @Test func allSkippedRunReportsNoSuccess() async {
        let now = Date()
        let h = Harness(selected: [metric("stepCount"), metric("heartRate")]) { _ in
            .failure(HKError(.errorAuthorizationNotDetermined))
        }
        defer { h.cleanUp() }
        let progress = now.addingTimeInterval(-3600)
        h.saveProgress(metric("stepCount"), at: progress)
        h.saveProgress(metric("heartRate"), at: progress)

        h.model.startExport()
        #expect(h.model.confirm == nil)
        await waitUntil { !h.model.isWorking }
        #expect(h.model.errorMessage?.contains("没有更新同步进度") == true)
        #expect(h.model.statusMessage == nil)
        #expect(!h.model.showPreview)
        #expect(h.model.exportFileURL == nil)
        #expect(h.settings.lastSyncDate == nil)
        #expect(h.anchors.progressDate(for: metric("stepCount")) == progress)
        #expect(h.anchors.progressDate(for: metric("heartRate")) == progress)
    }

    /// 进度损坏的指标按全部历史提示：只选它时在读取前就弹确认。
    @Test func corruptAnchorPromptsBeforeReading() async {
        let h = Harness(selected: [metric("heartRate")]) { _ in .block }
        defer { h.cleanUp() }
        h.defaults.set(Data("broken".utf8), forKey: "anchor.heartRate")
        h.defaults.set(Date(), forKey: "anchorDate.heartRate")

        h.model.startExport()
        #expect(h.model.confirm?.spanText == "所选指标尚未同步过，本次将导出全部历史数据，可能较多。")
        h.model.confirmCancel()
        await waitUntil { h.fake.stopped.count == h.fake.calls.count }
    }
}

// MARK: - 07 取消估算停止查询

@MainActor
struct EstimateCancellationTests {
    private static let thirteen = Array(HealthMetric.registered.filter { $0.kind == .quantity }.prefix(13))

    /// 阻塞前 12 项查询后取消：已启动的全部停止，第 13 项从未启动，读取以取消结束。
    @Test func cancelledFetchStopsStartedQueriesAndNeverStartsThirteenth() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let suite = "test.exporter.fetchCancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults), queryEngine: fake.engine)
        let metrics = Self.thirteen
        let task = Task { try await health.fetch(metrics: metrics, mode: .incremental, start: nil, end: nil) }
        await waitUntil { fake.calls.count >= 12 }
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

    /// 逐对象授权类型的任何错误平时会被跳过；取消时必须以取消结束，不能当成「跳过」返回结果。
    @Test func cancellationBeatsPerObjectErrorTolerance() async throws {
        let fake = FakeQueryEngine { _ in .block }
        let health = HealthKitManager(queryEngine: fake.engine)
        let metrics = [metric("visionPrescription"), metric("medicationDoseEvent")]
        let task = Task { try await health.fetch(metrics: metrics, mode: .range, start: nil, end: nil) }
        await waitUntil { fake.calls.count == 2 }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    /// 已取消的任务不启动查询。
    @Test func alreadyCancelledFetchStartsNothing() async {
        let fake = FakeQueryEngine { _ in .block }
        let health = HealthKitManager(queryEngine: fake.engine)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await health.fetch(metrics: Self.thirteen, mode: .range, start: nil, end: nil)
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
        let h = Harness(selected: Self.thirteen) { _ in .block }
        defer { h.cleanUp() }
        h.model.startExport()
        #expect(h.model.confirm != nil)
        await waitUntil { h.fake.calls.count >= 12 }
        #expect(h.fake.calls.count == 12)

        h.model.confirmCancel()
        await waitUntil { h.fake.stopped.count == 12 }
        #expect(h.fake.stopped == Set(0..<12))
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.fake.calls.count == 12)
        #expect(h.model.confirm == nil)
        #expect(h.model.errorMessage == nil, "取消不是错误")
    }

    /// 取消后重新估算：上一轮的迟到结果（含重复回调）不覆盖新结果，也不让弹层再结束一次。
    @Test func lateResultsFromCancelledEstimateDoNotOverwriteNewer() async throws {
        let now = Date()
        let selected = [metric("stepCount"), metric("heartRate")]
        let h = Harness(selected: selected) { _ in .block }
        defer { h.cleanUp() }

        h.model.startExport()
        await waitUntil { h.fake.calls.count == 2 }
        h.model.confirmCancel()
        await waitUntil { h.fake.stopped.count == 2 }
        let oldCalls = h.fake.calls

        h.fake.setReply { _ in .samples([]) }
        h.model.startExport()
        await waitUntil { h.model.confirm?.estimatedCount != nil }
        #expect(h.model.confirm?.estimatedCount == 0)
        #expect(h.fake.calls.count == 4, "新一轮只在旧查询停止后启动")

        let late = (0..<5).map { quantitySample("stepCount", unit: .count(), value: Double($0), at: now) }
        for call in oldCalls {
            h.fake.deliver(call.id, .success(late))
            h.fake.deliver(call.id, .success(late))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.model.confirm?.estimatedCount == 0, "旧估算的迟到结果不应覆盖新结果")
        #expect(h.model.errorMessage == nil)
        h.model.confirmCancel()
    }
}
