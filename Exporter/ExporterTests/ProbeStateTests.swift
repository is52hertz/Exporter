//
//  ProbeStateTests.swift
//  ExporterTests
//
//  15：区分「查询中」与「已结束」；回到前台刷新可见分类、丢弃迟到的旧结果；
//  查询出错标「未能读取」而不是猜权限。查询全部走注入的假引擎，不读真实健康数据。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

private let heart = HealthMetric(rawValue: "heartRate")!
private let medication = HealthMetric(rawValue: "medicationDoseEvent")!
private let heartMetrics = HealthMetric.registered.filter { $0.category == .heart }

private func sample(at date: Date) -> HKSample {
    HKQuantitySample(type: HKQuantityType(.heartRate),
                     quantity: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: 60),
                     start: date, end: date)
}

/// 可暂停的授权状态查询：每次调用都挂起，直到测试按调用顺序号放行并给出结果。
final class PausableAuthQuery: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var answers: [Int: Bool] = [:]
    private var _callCount = 0

    var callCount: Int { lock.withLock { _callCount } }

    func query() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer = lock.withLock { () -> Bool? in
                let index = _callCount
                _callCount += 1
                if let answer = answers.removeValue(forKey: index) { return answer }
                waiting[index] = continuation
                return nil
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }

    /// 放行第 index 次调用（从 0 开始；还没来的调用到来时立即返回）。
    func release(_ index: Int, determined: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            if let waiter = waiting.removeValue(forKey: index) { return waiter }
            answers[index] = determined
            return nil
        }
        continuation?.resume(returning: determined)
    }
}

/// 记录在途查询与峰值的假引擎：stop 或返回后不再算在途。respond 返回 nil 的查询一直阻塞，
/// 之后可以用 deliver 补发（迟到）回调。
final class WindowProbeEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var respond: @Sendable (String) -> [HKSample]?
    private var _identifiers: [String] = []
    private var active: Set<Int> = []
    private var _peak = 0
    private var _stopped: Set<Int> = []
    private var completions: [Int: @Sendable (Result<[HKSample], Error>) -> Void] = [:]

    init(respond: @escaping @Sendable (String) -> [HKSample]?) { self.respond = respond }

    var callCount: Int { lock.withLock { _identifiers.count } }
    var peak: Int { lock.withLock { _peak } }
    var activeCount: Int { lock.withLock { active.count } }
    var stopped: Set<Int> { lock.withLock { _stopped } }

    func setRespond(_ respond: @escaping @Sendable (String) -> [HKSample]?) {
        lock.withLock { self.respond = respond }
    }

    func deliver(_ id: Int, _ samples: [HKSample]) {
        let completion = lock.withLock { completions[id] }
        completion?(.success(samples))
    }

    var engine: HealthQueryEngine {
        HealthQueryEngine(
            sampleQuery: { type, _, _, _, completion in self.start(type.identifier, completion) },
            anchoredQuery: { _, _, _, _, completion in
                completion(.failure(CancellationError()))
                return {}
            })
    }

    private func start(_ identifier: String,
                       _ completion: @escaping @Sendable (Result<[HKSample], Error>) -> Void) -> HealthQueryStop {
        let (id, reply) = lock.withLock { () -> (Int, [HKSample]?) in
            let id = _identifiers.count
            _identifiers.append(identifier)
            active.insert(id)
            _peak = max(_peak, active.count)
            completions[id] = { [weak self] result in
                _ = self?.lock.withLock { self?.active.remove(id) }
                completion(result)
            }
            return (id, respond(identifier))
        }
        if let reply {
            let box = SamplesBox(reply)
            let finish = lock.withLock { completions[id] }
            DispatchQueue.global().async { finish?(.success(box.samples)) }
        }
        return { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.active.remove(id)
                _ = self._stopped.insert(id)
            }
        }
    }
}

private struct SamplesBox: @unchecked Sendable {
    let samples: [HKSample]
    init(_ samples: [HKSample]) { self.samples = samples }
}

@MainActor
struct ProbeStateTests {
    @MainActor
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let fake: FakeQueryEngine
        let model: ExportModel

        init(requested: Bool = true, auth: PausableAuthQuery? = nil,
             reply: @escaping @Sendable (FakeQueryEngine.Call) -> FakeQueryEngine.Reply) {
            suite = "ProbeStateTests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            fake = FakeQueryEngine(reply: reply)
            // 授权状态不查真实 HealthKit：没设「已请求」时走注入的可暂停查询。
            var authQuery: (@Sendable ([HealthMetric]) async -> Bool)?
            if let auth { authQuery = { _ in await auth.query() } }
            let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults),
                                          backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "bg"),
                                          queryEngine: fake.engine,
                                          authorizationStatusQuery: authQuery)
            let settings = AppSettings(defaults: defaults)
            settings.hasRequestedAuthorization = requested
            model = ExportModel(settings: settings, health: health)
            model.readProfileOverride = { ExportProfile() }
        }

        func cleanUp() {
            if let url = model.exportFileURL { try? FileManager.default.removeItem(at: url) }
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private struct TimedOut: Error {}

    private func waitUntil(timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("等待的条件在 \(timeout) 内未满足", sourceLocation: sourceLocation)
                throw TimedOut()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// 慢查询：结果回来之前一直是「探测中」，不能先显示「无数据或未授权」。
    @Test func slowProbeStaysLoadingUntilResultsArrive() async throws {
        let f = Fixture { _ in .block }
        defer { f.cleanUp() }
        let count = heartMetrics.filter { $0.sampleType != nil }.count

        let task = Task { await f.model.probeCategory(.heart) }
        // 共用窗口：一次最多派发 12 项，返回一项补一项。
        try await waitUntil { f.fake.calls.count == min(count, 12) }
        #expect(f.model.probeStates[.heart] == .loading)
        for metric in heartMetrics {
            #expect(f.model.probeDisplay(for: metric) == .loading)
        }

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let heartID = heart.sampleType?.identifier
        var delivered = 0
        while delivered < count {
            try await waitUntil { f.fake.calls.count > delivered }
            let call = f.fake.calls[delivered]
            #expect(f.model.probeStates[.heart] == .loading, "整个分类返回之前一直是加载中")
            f.fake.deliver(call.id, .success(call.identifier == heartID ? [sample(at: date)] : []))
            delivered += 1
        }
        await task.value
        #expect(f.fake.calls.count == count)
        #expect(f.model.probeStates[.heart] == .finished)
        #expect(f.model.probeDisplay(for: heart) == .latest(date))
        let others = heartMetrics.filter { $0 != heart }
        #expect(others.allSatisfy { f.model.probeDisplay(for: $0) == .empty })
    }

    /// 正常空集：结束后显示「无数据或未授权」（HealthKit 不区分二者），不是「未能读取」。
    @Test func normalEmptySetIsEmptyNotFailed() async throws {
        let f = Fixture { _ in .samples([]) }
        defer { f.cleanUp() }

        await f.model.probeCategory(.heart)

        #expect(f.model.probeStates[.heart] == .finished)
        #expect(heartMetrics.allSatisfy { f.model.probeDisplay(for: $0) == .empty })
    }

    /// 暂时性错误：标「未能读取」；逐对象类型（用药）也一样，只有明确的授权错误才按「无数据或未授权」。
    /// 回到前台重新探测成功后恢复显示。
    @Test func transientErrorIsUnreadableAndRecoversOnReturn() async throws {
        let f = Fixture { _ in .failure(HKError(.errorDatabaseInaccessible)) }
        defer { f.cleanUp() }

        await f.model.probeCategory(.medications)
        await f.model.probeCategory(.heart)
        #expect(f.model.probeDisplay(for: medication) == .failed)
        #expect(f.model.probeDisplay(for: heart) == .failed)

        f.fake.setReply { _ in .failure(HKError(.errorAuthorizationNotDetermined)) }
        await f.model.probeCategory(.medications, force: true)
        #expect(f.model.probeDisplay(for: medication) == .empty, "明确的授权错误不算读取失败")

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = [sample(at: date)]
        f.fake.setReply { _ in .samples(samples) }
        f.model.noteEnteredBackground()
        await f.model.returnedToForeground(visible: [.heart, .medications])
        #expect(f.model.probeDisplay(for: heart) == .latest(date))
        #expect(f.model.probeDisplay(for: medication) == .latest(date))
    }

    /// 撤权后回来：可见分类重新探测，旧日期不保留；不可见的已探测分类作废，再展开时重查。
    /// 没有进过后台（如只是下拉控制中心）不刷新。
    @Test func revokeAndReturnRefreshesVisibleAndDropsStaleDates() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = [sample(at: date)]
        let f = Fixture { _ in .samples(samples) }
        defer { f.cleanUp() }
        await f.model.probeCategory(.heart)
        await f.model.probeCategory(.medications)
        #expect(f.model.probeDisplay(for: heart) == .latest(date))
        let callsBefore = f.fake.calls.count

        // 系统隐藏拒绝：撤权后查询返回空。
        f.fake.setReply { _ in .samples([]) }
        await f.model.returnedToForeground(visible: [.heart])
        #expect(f.fake.calls.count == callsBefore, "没进过后台不刷新")
        #expect(f.model.probeDisplay(for: heart) == .latest(date))

        f.model.noteEnteredBackground()
        await f.model.returnedToForeground(visible: [.heart])
        #expect(f.model.probeDisplay(for: heart) == .empty)
        #expect(f.model.probeStates[.medications] == nil, "不可见分类作废")
        #expect(f.model.probeDisplay(for: medication) == .loading)

        await f.model.probeCategory(.medications)
        #expect(f.model.probeDisplay(for: medication) == .empty, "再展开时重新探测")
    }

    /// 迟到的旧结果：上一轮还没返回时开始新一轮，旧一轮之后才回来的结果不覆盖新结果。
    @Test func lateResultFromEarlierRoundIsIgnored() async throws {
        let f = Fixture { _ in .block }
        defer { f.cleanUp() }
        let stale = Date(timeIntervalSince1970: 1_700_000_000)

        let first = Task { await f.model.probeCategory(.medications) }
        try await waitUntil { f.fake.calls.count == 1 }
        f.fake.setReply { _ in .samples([]) }
        await f.model.probeCategory(.medications, force: true)
        #expect(f.model.probeDisplay(for: medication) == .empty)

        f.fake.deliver(0, .success([sample(at: stale)]))
        await first.value
        #expect(f.model.probeDisplay(for: medication) == .empty, "旧一轮的日期不能覆盖")
        #expect(f.model.probeStates[.medications] == .finished)
    }

    /// 导出时用药查询出错：预览标「未能读取」，首页提示也不说「未授权」。
    @Test func exportLabelsFailedReadAsUnreadable() async throws {
        let stepCount = try #require(HealthMetric(rawValue: "stepCount"))
        let medicationID = try #require(medication.sampleType?.identifier)
        let f = Fixture { call in
            call.identifier == medicationID ? .failure(HKError(.errorDatabaseInaccessible)) : .samples([])
        }
        defer { f.cleanUp() }
        f.model.settings.selectedMetrics = [stepCount, medication]
        f.model.settings.mode = .range
        f.model.settings.rangeEnd = Date()
        f.model.settings.rangeStart = f.model.settings.rangeEnd.addingTimeInterval(-86_400)

        f.model.startExport()
        try await waitUntil { !f.model.isWorking && (f.model.showPreview || f.model.errorMessage != nil) }

        #expect(f.model.showPreview)
        #expect(f.model.unreadMetrics == [medication])
        let status = try #require(f.model.statusMessage)
        #expect(status.contains("1 项指标未能读取（用药记录）"))
        #expect(!status.contains("未授权"))
    }

    // MARK: Sol r1：回前台与授权查询的先后、共用有界窗口

    /// Sol 的 A/B 顺序（没设「已请求」，授权状态要问系统）：
    /// A 带心脏展开回前台，授权查询挂住——此时心脏不显示撤权前的旧日期；收起心脏，
    /// B 只展开用药回前台并先完成；之后放开 A：A 的授权结果和迟到的心脏探测都无效，
    /// 不会重新探测心脏，调用数与 B 的可见 / 隐藏状态都不变。
    @Test func staleForegroundRoundCannotWriteOrReprobeAfterNewerRound() async throws {
        let auth = PausableAuthQuery()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let oldSamples = [sample(at: old)]
        let f = Fixture(requested: false, auth: auth) { _ in .samples(oldSamples) }
        defer { f.cleanUp() }
        await f.model.probeCategory(.heart)
        #expect(f.model.probeDisplay(for: heart) == .latest(old))
        let heartIDs = Set(heartMetrics.compactMap { $0.sampleType?.identifier })

        // 撤权后回来：心脏的查询一直不返回（慢），用药返回空。
        f.fake.setReply { call in heartIDs.contains(call.identifier) ? .block : .samples([]) }
        let callsBeforeA = f.fake.calls.count
        f.model.noteEnteredBackground()
        let roundA = Task { await f.model.returnedToForeground(visible: [.heart]) }
        try await waitUntil { auth.callCount == 1 }
        #expect(f.model.probeDisplay(for: heart) == .loading, "授权查询挂起期间不显示旧日期")
        #expect(heartMetrics.allSatisfy { f.model.probeDisplay(for: $0) == .loading })
        // 探测不等授权查询：已经派发到窗口里。
        let heartQueried = heartMetrics.filter { $0.sampleType != nil }.count
        try await waitUntil { f.fake.calls.count == callsBeforeA + min(12, heartQueried) }
        let aHeartCalls = f.fake.calls.dropFirst(callsBeforeA).map(\.id)
        #expect(aHeartCalls.count <= 12)

        // 收起心脏，第二次回前台 B 只展开用药；B 的授权查询先放行，B 先完成。
        f.model.noteEnteredBackground()
        let roundB = Task { await f.model.returnedToForeground(visible: [.medications]) }
        try await waitUntil { auth.callCount == 2 }
        auth.release(1, determined: true)
        await roundB.value
        #expect(f.model.authorizationDetermined)
        #expect(f.model.probeStates[.heart] == nil, "B 里心脏不可见：作废")
        #expect(f.model.probeStates[.medications] == .finished)
        #expect(f.model.probeDisplay(for: medication) == .empty)
        try await waitUntil { Set(aHeartCalls).isSubset(of: f.fake.stopped) }
        let callsAfterB = f.fake.calls.count
        let medicationCalls = f.fake.calls.filter { $0.identifier == medication.sampleType?.identifier }.count

        // 放开 A：授权结果、迟到的心脏日期都不写回，也不再开新一轮。
        auth.release(0, determined: false)
        for id in aHeartCalls { f.fake.deliver(id, .success(oldSamples)) }
        await roundA.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.model.authorizationDetermined, "A 迟到的授权结果被丢弃")
        #expect(f.fake.calls.count == callsAfterB, "A 不会重新探测心脏")
        #expect(f.fake.calls.filter { $0.identifier == medication.sampleType?.identifier }.count == medicationCalls)
        #expect(auth.callCount == 2)
        #expect(f.model.probeStates[.heart] == nil)
        #expect(f.model.probeDisplay(for: heart) == .loading)
        #expect(f.model.probeStates[.medications] == .finished)
        #expect(f.model.probeDisplay(for: medication) == .empty)
        #expect(f.model.probeInFlightCount == 0)
    }

    /// 两轮都展开同一分类：旧一轮迟到的授权结果和探测结果都不把新一轮的结果改回加载中或旧日期。
    @Test func staleRoundOnSameCategoryDoesNotResetNewerResult() async throws {
        let auth = PausableAuthQuery()
        let stale = Date(timeIntervalSince1970: 1_700_000_000)
        let fresh = Date(timeIntervalSince1970: 1_800_000_000)
        let f = Fixture(requested: false, auth: auth) { _ in .block }
        defer { f.cleanUp() }

        f.model.noteEnteredBackground()
        let roundA = Task { await f.model.returnedToForeground(visible: [.medications]) }
        try await waitUntil { auth.callCount == 1 && f.fake.calls.count == 1 }

        let freshSamples = [sample(at: fresh)]
        f.fake.setReply { _ in .samples(freshSamples) }
        f.model.noteEnteredBackground()
        let roundB = Task { await f.model.returnedToForeground(visible: [.medications]) }
        try await waitUntil { auth.callCount == 2 }
        auth.release(1, determined: false)
        await roundB.value
        #expect(f.model.probeDisplay(for: medication) == .latest(fresh))
        #expect(f.fake.stopped.contains(0), "旧一轮的查询停掉")

        auth.release(0, determined: true)
        f.fake.deliver(0, .success([sample(at: stale)]))
        await roundA.value
        #expect(f.model.probeDisplay(for: medication) == .latest(fresh))
        #expect(f.model.probeStates[.medications] == .finished)
        #expect(!f.model.authorizationDetermined, "A 迟到的授权结果被丢弃")
        #expect(f.fake.calls.count == 2)
    }

    /// 没设「已请求」：授权状态来自系统查询；迟到的旧查询不覆盖之后的那次。
    @Test func authorizationStateFromSystemWhenNotRequested() async throws {
        let auth = PausableAuthQuery()
        let f = Fixture(requested: false, auth: auth) { _ in .samples([]) }
        defer { f.cleanUp() }

        let first = Task { await f.model.refreshAuthorizationState() }
        try await waitUntil { auth.callCount == 1 }
        let second = Task { await f.model.refreshAuthorizationState() }
        try await waitUntil { auth.callCount == 2 }
        auth.release(1, determined: true)
        await second.value
        #expect(f.model.authorizationDetermined)
        auth.release(0, determined: false)
        await first.value
        #expect(f.model.authorizationDetermined)

        // 已请求过一次：不再问系统（产品规则不变）。
        f.model.settings.hasRequestedAuthorization = true
        f.model.authorizationDetermined = false
        await f.model.refreshAuthorizationState()
        #expect(f.model.authorizationDetermined)
        #expect(auth.callCount == 2)
    }

    /// 共用有界窗口：多个分类一起刷新时同时在途的查询不超过 12；新一轮停掉旧一轮的查询，
    /// 停掉不记成「未能读取」；放开旧查询后只看得到最后一轮的结果。
    @Test func refreshSharesOneBoundedWindowAndNewRoundStopsOld() async throws {
        let engine = WindowProbeEngine { _ in nil }
        let suite = "ProbeStateTests.window.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults),
                                      backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "bg"),
                                      queryEngine: engine.engine)
        let settings = AppSettings(defaults: defaults)
        settings.hasRequestedAuthorization = true
        let model = ExportModel(settings: settings, health: health)
        let categories: [HealthCategory] = [.activity, .nutrition, .symptoms, .heart]
        let metrics = HealthMetric.registered.filter { categories.contains($0.category) }
        let queried = metrics.filter { $0.sampleType != nil }
        #expect(queried.count > 24)

        // 第一轮：一直阻塞。只派发 12 项。
        let opening = categories.map { category in Task { await model.probeCategory(category) } }
        try await waitUntil { engine.callCount == 12 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(engine.callCount == 12)
        #expect(engine.peak <= 12)
        #expect(model.probeInFlightCount == 12)

        // 反复回前台：每一轮都停掉上一轮，不叠加。第二轮也阻塞。
        model.noteEnteredBackground()
        let second = Task { await model.returnedToForeground(visible: Set(categories)) }
        try await waitUntil { Set(0..<12).isSubset(of: engine.stopped) && engine.callCount == 24 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(engine.callCount == 24, "旧一轮排队的不再派发")
        #expect(engine.peak <= 12)
        #expect(model.probeInFlightCount <= 12)
        for task in opening { await task.value }
        #expect(categories.allSatisfy { model.probeStates[$0] == .loading })

        // 第三轮：查询会返回。
        let fresh = Date(timeIntervalSince1970: 1_800_000_000)
        let freshSamples = [sample(at: fresh)]
        engine.setRespond { _ in freshSamples }
        model.noteEnteredBackground()
        await model.returnedToForeground(visible: Set(categories))
        await second.value
        #expect(Set(0..<24).isSubset(of: engine.stopped))
        #expect(engine.peak <= 12)
        #expect(engine.callCount == 24 + queried.count)
        #expect(queried.allSatisfy { model.probeDisplay(for: $0) == .latest(fresh) },
                "旧轮被停掉不算「未能读取」")

        // 放开旧轮的查询（迟到回调）：只看得到最后一轮的结果。
        let stale = Date(timeIntervalSince1970: 1_700_000_000)
        for id in 0..<24 { engine.deliver(id, [sample(at: stale)]) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(queried.allSatisfy { model.probeDisplay(for: $0) == .latest(fresh) })
        #expect(categories.allSatisfy { model.probeStates[$0] == .finished })
        #expect(engine.callCount == 24 + queried.count)
        #expect(model.probeInFlightCount == 0)
    }

    /// 窗口会补位：阻塞的查询一项项返回，后面排队的逐步派发，在途始终不超过 12，最后全部完成。
    @Test func windowRefillsUntilAllCategoriesFinish() async throws {
        let f = Fixture { _ in .block }
        defer { f.cleanUp() }
        let categories: [HealthCategory] = [.activity, .heart]
        let queried = HealthMetric.registered.filter { categories.contains($0.category) && $0.sampleType != nil }

        let tasks = categories.map { category in Task { await f.model.probeCategory(category) } }
        var delivered = 0
        while delivered < queried.count {
            try await waitUntil { f.fake.calls.count > delivered }
            #expect(f.fake.calls.count - delivered <= 12)
            #expect(f.model.probeInFlightCount <= 12)
            f.fake.deliver(delivered, .success([]))
            delivered += 1
        }
        for task in tasks { await task.value }
        #expect(f.fake.calls.count == queried.count)
        #expect(categories.allSatisfy { f.model.probeStates[$0] == .finished })
    }

    /// 读屏播报：条数从无到有时播一次（含确认层出现时已有条数），其他变化不播。
    @Test func estimateAnnouncementOnlyOnNilToNumber() {
        var confirm = ExportModel.LargeExportConfirm(spanText: "", estimatedCount: nil, recentDays: 3)
        #expect(ExportModel.estimateAnnouncement(previousCount: nil, confirm: confirm) == nil)
        confirm.estimatedCount = 120
        #expect(ExportModel.estimateAnnouncement(previousCount: nil, confirm: confirm) == "约 120 条样本")
        #expect(ExportModel.estimateAnnouncement(previousCount: 100, confirm: confirm) == nil)
        confirm.estimateIsLowerBound = true
        #expect(ExportModel.estimateAnnouncement(previousCount: nil, confirm: confirm) == "至少 120 条样本")
        #expect(ExportModel.estimateAnnouncement(previousCount: 120, confirm: nil) == nil)
    }
}
