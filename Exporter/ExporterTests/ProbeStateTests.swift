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

@MainActor
struct ProbeStateTests {
    @MainActor
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let fake: FakeQueryEngine
        let model: ExportModel

        init(reply: @escaping @Sendable (FakeQueryEngine.Call) -> FakeQueryEngine.Reply) {
            suite = "ProbeStateTests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            fake = FakeQueryEngine(reply: reply)
            let health = HealthKitManager(anchorStore: AnchorStore(defaults: defaults),
                                          backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "bg"),
                                          queryEngine: fake.engine)
            let settings = AppSettings(defaults: defaults)
            // 授权状态不查真实 HealthKit。
            settings.hasRequestedAuthorization = true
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
        try await waitUntil { f.fake.calls.count == count }
        #expect(f.model.probeStates[.heart] == .loading)
        for metric in heartMetrics {
            #expect(f.model.probeDisplay(for: metric) == .loading)
        }

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let heartID = heart.sampleType?.identifier
        for call in f.fake.calls {
            f.fake.deliver(call.id, .success(call.identifier == heartID ? [sample(at: date)] : []))
        }
        await task.value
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
}
