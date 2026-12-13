//
//  BackgroundPagingQueryTests.swift
//  ExporterTests
//
//  后台分页的真实读取逻辑（fetchBackgroundPage → readBackgroundPart），只把 HKAnchoredObjectQuery 与进度归档
//  换成假实现（Sol 632 · 2）：进度必须确实前进且可归档、删除记录计入额度、空页只在内存里前进、第二页取消。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

/// 假的锚点数据库：每个类型一串记录（样本或删除），进度 = 已读到的位置。
/// 每次查询最多返回 limit 条记录（样本 + 删除）。
nonisolated final class FakeAnchoredStore: @unchecked Sendable {
    enum Record {
        case sample(HKSample)
        case deletion
    }

    private let lock = NSLock()
    private var records: [String: [Record]] = [:]
    private var offsets: [String: Int] = [:]
    private var _calls: [(type: String, limit: Int)] = []
    private var _cancelledCalls = 0
    /// 归档这些进度时失败。
    var badAnchors: [HKQueryAnchor] {
        get { lock.withLock { _badAnchors } }
        set { lock.withLock { _badAnchors = newValue } }
    }
    private var _badAnchors: [HKQueryAnchor] = []
    /// 这些类型读到记录时返回原进度（不前进）。
    var stuckTypes: Set<String> {
        get { lock.withLock { _stuckTypes } }
        set { lock.withLock { _stuckTypes = newValue } }
    }
    private var _stuckTypes: Set<String> = []
    /// 第几次查询（0 起）一直挂起，直到被取消。
    var hangOnCall: Int? {
        get { lock.withLock { _hangOnCall } }
        set { lock.withLock { _hangOnCall = newValue } }
    }
    private var _hangOnCall: Int?

    var calls: [(type: String, limit: Int)] { lock.withLock { _calls } }
    var cancelledCalls: Int { lock.withLock { _cancelledCalls } }

    /// 事件等待：查询开始、挂起的查询因取消结束。测试按事件推进，不轮询。
    private var callWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// 等到累计已开始 count 次查询。
    func untilCallsStarted(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                guard _calls.count < count else { return true }
                callWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 等到累计有 count 次挂起的查询因取消结束。
    func untilCancelled(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                guard _cancelledCalls < count else { return true }
                cancelWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private static func takeReady(_ waiters: inout [(count: Int, continuation: CheckedContinuation<Void, Never>)],
                                  reached current: Int) -> [CheckedContinuation<Void, Never>] {
        let ready = waiters.filter { $0.count <= current }.map(\.continuation)
        waiters.removeAll { $0.count <= current }
        return ready
    }

    func set(_ type: HKSampleType, records: [Record], offset: Int) {
        lock.withLock {
            self.records[type.identifier] = records
            offsets[type.identifier] = offset
        }
    }

    func anchor(_ type: HKSampleType, at position: Int) -> HKQueryAnchor {
        HKQueryAnchor(fromValue: lock.withLock { offsets[type.identifier] ?? 0 } + position)
    }

    var query: HealthKitManager.BackgroundQuery {
        HealthKitManager.BackgroundQuery(
            run: { type, anchor, limit in try await self.run(type, anchor: anchor, limit: limit) },
            archive: { anchor in
                if self.badAnchors.contains(anchor) { return nil }
                return AnchorStore.archive(anchor)
            })
    }

    private func run(_ type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> HealthKitManager.BackgroundBatch {
        let (index, batch, started) = lock.withLock { () -> (Int, HealthKitManager.BackgroundBatch, [CheckedContinuation<Void, Never>]) in
            let index = _calls.count
            _calls.append((type.identifier, limit))
            let started = Self.takeReady(&callWaiters, reached: _calls.count)
            let all = records[type.identifier] ?? []
            let offset = offsets[type.identifier] ?? 0
            let start = anchor.flatMap { anchor in (0...all.count).first { HKQueryAnchor(fromValue: offset + $0) == anchor } } ?? 0
            let slice = all[start..<min(all.count, start + limit)]
            var samples: [HKSample] = []
            var deleted = 0
            for record in slice {
                switch record {
                case .sample(let sample): samples.append(sample)
                case .deletion: deleted += 1
                }
            }
            let end = start + slice.count
            let newAnchor: HKQueryAnchor? = _stuckTypes.contains(type.identifier) ? anchor : HKQueryAnchor(fromValue: offset + end)
            return (index, .init(samples: samples, deletedCount: deleted, newAnchor: newAnchor), started)
        }
        started.forEach { $0.resume() }
        if index == hangOnCall {
            do {
                try await Task.sleep(for: .seconds(3600))
            } catch {
                let stopped = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    _cancelledCalls += 1
                    return Self.takeReady(&cancelWaiters, reached: _cancelledCalls)
                }
                stopped.forEach { $0.resume() }
                throw error
            }
        }
        return batch
    }
}

nonisolated struct BackgroundPagingQueryTests {
    static var step: HealthMetric { HealthMetric(rawValue: "stepCount")! }
    static var heart: HealthMetric { HealthMetric(rawValue: "heartRate")! }
    static var stepType: HKQuantityType { HKQuantityType(.stepCount) }
    static var heartType: HKQuantityType { HKQuantityType(.heartRate) }

    static func steps(_ count: Int, from start: Int = 0) -> [FakeAnchoredStore.Record] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        return (start..<(start + count)).map { index in
            let date = base.addingTimeInterval(Double(index))
            return .sample(HKQuantitySample(type: stepType, quantity: HKQuantity(unit: .count(), doubleValue: Double(index + 1)),
                                            start: date, end: date))
        }
    }

    static func beats(_ count: Int) -> [FakeAnchoredStore.Record] {
        let base = Date(timeIntervalSince1970: 1_700_100_000)
        let unit = HKUnit.count().unitDivided(by: .minute())
        return (0..<count).map { index in
            let date = base.addingTimeInterval(Double(index))
            return .sample(HKQuantitySample(type: heartType, quantity: HKQuantity(unit: unit, doubleValue: 60),
                                            start: date, end: date))
        }
    }

    static func deletions(_ count: Int) -> [FakeAnchoredStore.Record] {
        Array(repeating: .deletion, count: count)
    }

    nonisolated final class Context: @unchecked Sendable {
        let suite = "BackgroundPagingQueryTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let background: AnchorStore
        let fake = FakeAnchoredStore()
        let health: HealthKitManager

        @MainActor
        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            background = AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor")
            health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults), backgroundAnchorStore: background,
                                      backgroundQuery: fake.query)
        }

        deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        /// 模拟这一页发送成功后的提交。
        func commit(_ page: HealthKitManager.BackgroundPage) {
            for anchor in page.outcome.pendingAnchors {
                background.saveArchivedAnchor(anchor.anchorData, for: anchor.metric)
            }
        }

        func callCount(_ type: HKSampleType) -> Int { fake.calls.filter { $0.type == type.identifier }.count }
    }

    /// 新进度归档失败：只隔离这一项，不发它的样本、不带它的进度；其他指标照常。
    @Test func unarchivableAnchorIsolatesTheMetricAndDropsItsSamples() async throws {
        let c = try await Context()
        c.fake.set(Self.stepType, records: Self.steps(3), offset: 0)
        c.fake.set(Self.heartType, records: Self.beats(2), offset: 1_000_000)
        c.fake.badAnchors = [c.fake.anchor(Self.stepType, at: 3)]

        let page = try await c.health.fetchBackgroundPage(metrics: [Self.step, Self.heart], limit: 100)
        #expect(page.failedMetrics == [Self.step])
        #expect(page.readMetrics == [Self.heart])
        #expect(page.outcome.samples.allSatisfy { $0.type == "heartRate" })
        #expect(page.outcome.samples.count == 2)
        #expect(page.outcome.pendingAnchors.map(\.metric) == [Self.heart])
        #expect(c.background.anchor(for: Self.step) == nil, "进度不变")
    }

    /// 读到样本但进度没有前进：隔离这一项，不能发送（否则同一页会在一轮里反复发送）。
    @Test func anchorThatDoesNotAdvanceIsolatesTheMetric() async throws {
        let c = try await Context()
        c.fake.set(Self.stepType, records: Self.steps(3), offset: 0)
        c.background.save(c.fake.anchor(Self.stepType, at: 0), for: Self.step)
        c.fake.stuckTypes = [Self.stepType.identifier]

        let page = try await c.health.fetchBackgroundPage(metrics: [Self.step], limit: 100)
        #expect(page.failedMetrics == [Self.step])
        #expect(page.outcome.samples.isEmpty)
        #expect(page.outcome.pendingAnchors.isEmpty)
        #expect(c.callCount(Self.stepType) == 1, "不在原地重查")
    }

    /// A 占 4999 条，B 只剩 1 条额度且前面有几千条删除：先交付 A 的一页（带 B 前进了的进度），
    /// 下一页再从 B 的新进度读出新增样本；不会用额度 1 反复查到期限。
    @Test func deletionsAfterAFullPageDoNotStallItAndNewDataFollows() async throws {
        let c = try await Context()
        c.fake.set(Self.stepType, records: Self.steps(4999), offset: 0)
        c.fake.set(Self.heartType, records: Self.deletions(3000) + Self.beats(10), offset: 1_000_000)

        let first = try await c.health.fetchBackgroundPage(metrics: [Self.step, Self.heart], limit: 5000)
        #expect(first.outcome.samples.count == 4999)
        #expect(first.partialMetric == Self.heart)
        #expect(first.hasMore)
        #expect(first.outcome.pendingAnchors.map(\.metric) == [Self.step, Self.heart])
        #expect(c.callCount(Self.heartType) == 1, "删除记录计入额度，额度用完就交付")
        c.commit(first)
        #expect(c.background.anchor(for: Self.heart) == c.fake.anchor(Self.heartType, at: 1))

        let second = try await c.health.fetchBackgroundPage(metrics: [Self.heart], limit: 5000)
        #expect(second.outcome.samples.count == 10)
        #expect(!second.hasMore)
        #expect(c.callCount(Self.heartType) == 2)
        c.commit(second)
        #expect(c.background.anchor(for: Self.heart) == c.fake.anchor(Self.heartType, at: 3010))

        let third = try await c.health.fetchBackgroundPage(metrics: [Self.heart], limit: 5000)
        #expect(third.outcome.samples.isEmpty)
        #expect(third.outcome.pendingAnchors.isEmpty)
    }

    /// 全是删除记录：只在内存里按批向前走，不产生可发送的样本，不提前保存进度。
    @Test func allDeletionsAdvanceOnlyInMemory() async throws {
        let c = try await Context()
        c.fake.set(Self.stepType, records: Self.deletions(12_000), offset: 0)

        let page = try await c.health.fetchBackgroundPage(metrics: [Self.step], limit: 5000)
        #expect(page.outcome.samples.isEmpty)
        #expect(!page.hasMore)
        #expect(c.fake.calls.map(\.limit) == [5000, 5000, 5000])
        #expect(c.background.anchor(for: Self.step) == nil, "没有发送就不保存进度")
    }

    /// 删除记录之后才有新数据（整页此前为空）：删除批次只在内存里前进，新数据和它们之后的进度一起交付。
    @Test func emptyBatchesBeforeDataAreSkippedInMemory() async throws {
        let c = try await Context()
        c.fake.set(Self.stepType, records: Self.deletions(7000) + Self.steps(5), offset: 0)

        let page = try await c.health.fetchBackgroundPage(metrics: [Self.step], limit: 5000)
        #expect(page.outcome.samples.count == 5)
        #expect(!page.hasMore)
        c.commit(page)
        #expect(c.background.anchor(for: Self.step) == c.fake.anchor(Self.stepType, at: 7005))
    }

    /// 第二页查询挂起时取消：第一页已提交，第二页不提交、不再发送，挂起的查询随取消结束，回调一次。
    /// 等假查询明确报告第二页已开始再取消，再以「挂起的查询因取消结束」事件确认停止；
    /// 时钟注入测试时钟，不会因为真实时间流逝被 25 秒期限提前拦下。
    @MainActor
    @Test(.timeLimit(.minutes(2)))
    func cancelDuringSecondPageKeepsFirstPageOnly() async throws {
        let c = try Context()
        c.fake.set(Self.stepType, records: Self.steps(5), offset: 0)
        c.fake.hangOnCall = 1
        let sends = SendCounter()
        let clock = TestClock()
        let push = BackgroundPush(
            configuration: { .init(metrics: [Self.step], endpoint: "https://example.test/health", backupEndpoint: "",
                                   authorizationHeader: "", includeUUID: false) },
            fetchPage: { [health = c.health] metrics, limit in try await health.fetchBackgroundPage(metrics: metrics, limit: limit) },
            sender: { _, _ in PagingSender { _ in
                sends.value += 1
                return SendReceipt(destination: .primary, host: "example.test")
            } },
            commit: { [health = c.health] outcome, _ in health.commit(outcome, background: true) },
            device: .init(model: "Simulator", os: "iOS"),
            batchingDelay: .zero,
            waitForDeadline: { _ in try await Task.sleep(for: .seconds(3600)) },
            now: clock.read,
            pageSize: 3)
        var completions = 0
        let worker = push.notify { completions += 1 }
        await c.fake.untilCallsStarted(2)
        #expect(c.fake.calls.count == 2, "第二页的查询已开始")
        #expect(sends.value == 1)
        push.cancel()
        await worker?.value
        #expect(completions == 1)
        await c.fake.untilCancelled(1)
        #expect(c.fake.cancelledCalls == 1, "挂起的查询随取消结束")
        #expect(sends.value == 1)
        #expect(c.background.anchor(for: Self.step) == c.fake.anchor(Self.stepType, at: 3), "只保存第一页的进度")
    }
}

@MainActor
private final class SendCounter {
    var value = 0
}

private nonisolated struct PagingSender: ExportSender {
    let operation: @MainActor @Sendable (Data) async throws -> SendReceipt

    func send(_ data: Data) async throws -> SendReceipt {
        try await operation(data)
    }
}
