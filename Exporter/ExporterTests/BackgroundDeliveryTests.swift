//
//  BackgroundDeliveryTests.swift
//  ExporterTests
//
//  观察唤醒到推送的整条路径（Sol 632）：期限从观察回调算起并覆盖冷启动钥匙串等待；
//  解锁 / 激活补读与钥匙串恢复、后台登记的合并与复核。HealthKit、网络、时钟和期限都注入。
//

import Foundation
import HealthKit
import Security
import Testing
@testable import Exporter

@MainActor
final class DeliveryHarness {
    typealias WakeHandler = BackgroundDelivery.Environment.WakeHandler

    static let draft = AppSettings.EndpointDraft(endpoint: "https://receiver.example.test/hook", backupEndpoint: "",
                                                 authorizationHeader: "Bearer harness")

    let suite = "BackgroundDeliveryTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store = InMemoryEndpointRecordStore()
    let clock = TestClock()
    let deadlineControl = BackgroundPushTests.ManualDeadline()
    private(set) var settings: AppSettings!
    private(set) var delivery: BackgroundDelivery!
    private(set) var background: AnchorStore!

    private(set) var fetches = 0
    private(set) var sends = 0
    var fetchError: (any Error)?
    var failedMetrics: [HealthMetric] = []
    /// 非 nil 时 fetch 先等这个闸门。
    var fetchGate: BackgroundPushTests.Gate?
    private(set) var registrationCalls: [String] = []
    /// 登记回调：可抛错或挂起。
    var registration: ((Bool, HealthMetric) async throws -> Void)?
    private(set) var wakeHandlers: [HealthMetric: WakeHandler] = [:]
    private(set) var tokens: [HealthMetric: NSObject] = [:]

    private init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    /// 已保存地址并开启推送；loadGate 非 nil 时新的 AppSettings 冷启动读取钥匙串会卡在闸门上。
    static func make(metrics: [String] = ["stepCount"], loadGate: DispatchSemaphore? = nil,
                     readFailure: OSStatus? = nil) async throws -> DeliveryHarness {
        let harness = try DeliveryHarness()
        harness.defaults.set(metrics, forKey: "settings.selectedMetrics")
        let saved = AppSettings(defaults: harness.defaults, endpointStore: harness.store)
        #expect(await saved.applyEndpointDraft(draft))
        saved.setBackgroundPushEnabled(true, with: draft)
        if let loadGate {
            harness.store.synchronousAccess = false
            harness.store.readGate = loadGate
        }
        harness.store.readFailure = readFailure
        harness.settings = AppSettings(defaults: harness.defaults, endpointStore: harness.store)
        harness.background = AnchorStore(defaults: harness.defaults, keyPrefix: "backgroundAnchor")
        let health = HealthKitManager(anchorStore: AnchorStore(defaults: harness.defaults),
                                      backgroundAnchorStore: harness.background)
        harness.delivery = BackgroundDelivery(settings: harness.settings, health: health,
                                              environment: harness.environment())
        return harness
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func environment() -> BackgroundDelivery.Environment {
        var env = BackgroundDelivery.Environment.forTests()
        env.fetchPage = { [unowned self] metrics, _ in
            fetches += 1
            if let fetchGate { await fetchGate.wait() }
            if let fetchError { throw fetchError }
            let read = metrics.filter { !failedMetrics.contains($0) }
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let samples = read.map {
                HealthSample(type: $0.rawValue, category: $0.category.rawValue, value: 1, stringValue: nil,
                             unit: "count", start: now, end: now, source: "Test", uuid: "s-\($0.rawValue)")
            }
            let anchors = try read.map {
                HealthKitManager.FetchOutcome.PendingAnchor(
                    metric: $0, anchorData: try #require(AnchorStore.archive(HKQueryAnchor(fromValue: 9))))
            }
            return .init(outcome: .init(samples: samples, pendingAnchors: anchors, isIncremental: true, skippedMetrics: []),
                         readMetrics: read, failedMetrics: failedMetrics, partialMetric: nil)
        }
        env.sender = { [unowned self] _, startAuthorization in
            HarnessSender { _ in
                guard startAuthorization.withValidPermission({ true }) != nil else { throw CancellationError() }
                self.sends += 1
                return SendReceipt(destination: .primary, host: "receiver.example.test")
            }
        }
        env.now = clock.read
        env.waitForDeadline = { [deadlineControl] instant in try await deadlineControl.wait(until: instant) }
        env.batchingDelay = .zero
        env.registrationDefaults = defaults
        env.observe = { [unowned self] metric, handler in
            let token = NSObject()
            wakeHandlers[metric] = handler
            tokens[metric] = token
            return token
        }
        env.stopObserving = { [unowned self] token in
            for (metric, current) in tokens where current === token {
                tokens[metric] = nil
                wakeHandlers[metric] = nil
            }
        }
        env.setBackgroundDelivery = { [unowned self] enabled, metric in
            registrationCalls.append("\(enabled ? "on" : "off"):\(metric.rawValue)")
            try await registration?(enabled, metric)
        }
        return env
    }

    struct WaitTimedOut: Error {}

    /// 等条件成立；超时在调用处（写着条件的那一行）记失败并抛错结束测试，不继续执行后面的断言。
    func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("等待的条件在 30 秒内未满足", sourceLocation: sourceLocation)
                throw WaitTimedOut()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 让已排队的主线程工作跑完（读取完成后的复核、入队等）。
    func settle() async throws {
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        for _ in 0..<5 { await Task.yield() }
    }
}

private nonisolated struct HarnessSender: ExportSender {
    let operation: @MainActor @Sendable (Data) async throws -> SendReceipt

    func send(_ data: Data) async throws -> SendReceipt {
        try await operation(data)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct BackgroundDeliveryTests {
    // MARK: 期限从观察回调算起（Sol 632 · 1）

    /// 冷启动读取钥匙串卡住：期限到就结束回调一次，不等读取；之后读取完成也不读健康数据、不发请求。
    @Test func hungColdStartLoadCompletesOnceAtTheWakeDeadline() async throws {
        let gate = DispatchSemaphore(value: 0)
        let h = try await DeliveryHarness.make(loadGate: gate)
        defer { h.cleanUp() }
        #expect(h.settings.endpointRecordStatus == .loading)

        var completions = 0
        let receivedAt = h.clock.now
        h.delivery.handleWake(receivedAt: receivedAt, isCurrent: { true }) { completions += 1 }
        await h.deadlineControl.untilWaiting(1)
        #expect(h.deadlineControl.requested == [receivedAt.advanced(by: .seconds(25))])
        #expect(completions == 0)

        h.clock.advance(by: .seconds(25))
        h.deadlineControl.expire(through: receivedAt.advanced(by: .seconds(25)))
        try await h.waitUntil { completions == 1 }

        h.store.readGate = nil
        gate.signal()
        try await h.waitUntil { h.settings.endpointRecordStatus == .available }
        try await h.settle()
        #expect(completions == 1)
        #expect(h.fetches == 0)
        #expect(h.sends == 0)
    }

    /// 读取钥匙串用了 8 秒：本轮期限仍是回调时刻 + 25 秒，只剩 17 秒。
    @Test func slowColdStartLoadLeavesOnlyTheRestOfTheWakeBudget() async throws {
        let gate = DispatchSemaphore(value: 0)
        let h = try await DeliveryHarness.make(loadGate: gate)
        defer { h.cleanUp() }
        let fetchGate = BackgroundPushTests.Gate()
        h.fetchGate = fetchGate
        // 冷启动时观察已建立（配置仍待钥匙串读完）；读完后唤醒按最新配置入队。
        h.delivery.start()

        var completions = 0
        let receivedAt = h.clock.now
        h.delivery.handleWake(receivedAt: receivedAt, isCurrent: { true }) { completions += 1 }
        await h.deadlineControl.untilWaiting(1)
        h.clock.advance(by: .seconds(8))
        h.store.readGate = nil
        gate.signal()

        await fetchGate.untilWaiting(1)
        await h.deadlineControl.untilWaiting(1)
        let roundDeadline = try #require(h.deadlineControl.requested.last)
        #expect(roundDeadline == receivedAt.advanced(by: .seconds(25)))
        #expect(h.clock.now.duration(to: roundDeadline) == .seconds(17))

        fetchGate.open()
        try await h.waitUntil { completions == 1 }
        #expect(h.sends == 1)
    }

    /// 观察回调经注入的观察入口进来时带着回调时刻。
    @Test func observerCallbackTimeIsTheRoundDeadlineBase() async throws {
        let h = try await DeliveryHarness.make()
        defer { h.cleanUp() }
        h.delivery.start()
        let metric = try #require(HealthMetric(rawValue: "stepCount"))
        let handler = try #require(h.wakeHandlers[metric])
        let token = try #require(h.tokens[metric])
        let fetchGate = BackgroundPushTests.Gate()
        h.fetchGate = fetchGate

        let receivedAt = h.clock.now
        h.clock.advance(by: .seconds(3))
        var completions = 0
        handler(token, receivedAt) { completions += 1 }
        await fetchGate.untilWaiting(1)
        await h.deadlineControl.untilWaiting(1)
        #expect(h.deadlineControl.requested.last == receivedAt.advanced(by: .seconds(25)))
        fetchGate.open()
        try await h.waitUntil { completions == 1 }
    }

    // MARK: 解锁 / 激活补读与钥匙串恢复、后台登记（Sol 632 · 3）

    /// 只来一次解锁：钥匙串此时还读不出，恢复读取后复核状态并补读一次，不需要第二次事件。
    @Test func singleUnlockRecoversTheKeychainThenRereads() async throws {
        let h = try await DeliveryHarness.make(readFailure: errSecInteractionNotAllowed)
        defer { h.cleanUp() }
        #expect(h.settings.endpointRecordStatus == .unavailable)
        let earlier = Date(timeIntervalSince1970: 1_000)
        h.settings.backgroundReadStatus.recordRead(nil, at: earlier)
        h.settings.backgroundReadStatus.recordRead(.all, at: Date(timeIntervalSince1970: 2_000))
        h.delivery.start()
        #expect(!h.wakeHandlers.isEmpty, "读不出钥匙串时保留唤醒入口")

        h.store.readFailure = nil
        h.delivery.handleRecoveryEvent()
        try await h.waitUntil { h.sends == 1 }
        #expect(h.fetches == 1)
        try await h.waitUntil { h.settings.backgroundReadStatus.unreadable == nil }
        #expect(try #require(h.settings.backgroundReadStatus.lastSuccessfulRead) > earlier)
    }

    /// 钥匙串读取中收到解锁，期间关闭推送：读完后按最新开关复核，不补读。
    @Test func pushTurnedOffDuringRecoveryLoadDoesNotReread() async throws {
        let gate = DispatchSemaphore(value: 0)
        let h = try await DeliveryHarness.make(loadGate: gate)
        defer { h.cleanUp() }
        h.settings.backgroundReadStatus.recordRead(.all, at: Date())
        h.delivery.start()
        h.delivery.handleRecoveryEvent()
        h.settings.backgroundPushEnabled = false

        h.store.readGate = nil
        gate.signal()
        try await h.waitUntil { h.settings.endpointRecordStatus == .available }
        try await h.settle()
        #expect(h.fetches == 0)
        #expect(h.sends == 0)
        #expect(h.settings.backgroundReadStatus.unreadable == .all, "没有补读，状态保留")
    }

    /// 同一次解锁先后来了「保护数据可用」和「应用激活」：只补读一次，复用同一次钥匙串读取。
    @Test func twoRecoveryNotificationsReuseOneLoadAndOneReread() async throws {
        let gate = DispatchSemaphore(value: 0)
        let h = try await DeliveryHarness.make(loadGate: gate)
        defer { h.cleanUp() }
        h.settings.backgroundReadStatus.recordRead(.all, at: Date())
        h.delivery.start()
        let fetchGate = BackgroundPushTests.Gate()
        h.fetchGate = fetchGate
        let readsBefore = h.store.readCount

        h.delivery.handleRecoveryEvent()
        h.delivery.handleRecoveryEvent()
        try await h.waitUntil { h.store.readsWaiting == 1 }
        h.store.readGate = nil
        gate.signal()
        await fetchGate.untilWaiting(1)
        // 补读还在进行时又来一次激活：也不重复入队。
        h.delivery.handleRecoveryEvent()
        try await h.settle()
        #expect(h.fetches == 1)
        fetchGate.open()
        try await h.waitUntil { h.sends == 1 }
        try await h.settle()
        #expect(h.fetches == 1)
        #expect(h.store.readCount == readsBefore + 1, "两次通知复用同一次钥匙串读取")
    }

    /// 前一项登记失败、正在等后一项登记时解锁：失败标记还没写，但按差集照样重试前一项。
    @Test func unlockDuringNextRegistrationRetriesTheEarlierFailure() async throws {
        let step = try #require(HealthMetric(rawValue: "stepCount"))
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        let ordered = HealthMetric.registered.filter { $0 == step || $0 == heart }
        let (first, second) = (ordered[0], ordered[1])
        let h = try await DeliveryHarness.make(metrics: [step.rawValue, heart.rawValue])
        defer { h.cleanUp() }
        let registrationGate = BackgroundPushTests.Gate()
        var attempts: [HealthMetric: Int] = [:]
        h.registration = { enabled, metric in
            guard enabled else { return }
            attempts[metric, default: 0] += 1
            if metric == first, attempts[metric] == 1 { throw HKError(.errorDatabaseInaccessible) }
            if metric == second, attempts[metric] == 1 { await registrationGate.wait() }
        }
        h.delivery.start()
        await registrationGate.untilWaiting(1)
        #expect(attempts[first] == 1)
        #expect(!h.settings.backgroundReadStatus.registrationFailed, "失败标记要等这一轮登记结束才写")

        h.delivery.handleRecoveryEvent()
        registrationGate.open()
        try await h.waitUntil { attempts[first] == 2 }
        try await h.settle()
        #expect(attempts[second] == 1)
        #expect(!h.settings.backgroundReadStatus.registrationFailed)
    }
}
