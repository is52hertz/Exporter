//
//  PerObjectAuthSequencerTests.swift
//  ExporterTests
//
//  逐对象授权（用药记录、验光处方）调度：已授权后补开、回调迟到、弹层占用、连续点击。
//

import Testing
import Foundation
import HealthKit
@testable import Exporter

@MainActor
private final class FakeHealth {
    var canPresent = true
    var isPresenting = false
    /// true：请求挂起，直到 finish 被调用（模拟面板正在显示或回调迟到）。
    var holdRequests = false
    /// 请求回调时抛出的错误。
    var error: Error?
    private(set) var requested: [HKObjectType] = []
    private var waiting: [CheckedContinuation<Void, Error>] = []

    func request(_ type: HKObjectType) async throws {
        requested.append(type)
        if holdRequests {
            try await withCheckedThrowingContinuation { waiting.append($0) }
        } else if let error {
            throw error
        }
    }

    func finishAll(throwing error: Error? = nil) {
        let pending = waiting
        waiting.removeAll()
        for continuation in pending {
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
    }

    var waitingCount: Int { waiting.count }

    func makeSequencer() -> PerObjectAuthSequencer {
        var timing = PerObjectAuthSequencer.Timing()
        timing.poll = .milliseconds(5)
        timing.settlePolls = 10
        timing.settleGrace = .zero
        timing.appearPolls = 10
        return PerObjectAuthSequencer(
            timing: timing,
            canPresent: { [unowned self] in canPresent },
            isPresenting: { [unowned self] in isPresenting },
            request: { [unowned self] type in try await request(type) }
        )
    }
}

private let medication = PerObjectAuthSequencer.Target(type: HKObjectType.userAnnotatedMedicationType(), name: "用药记录")
private let vision = PerObjectAuthSequencer.Target(type: HKObjectType.visionPrescriptionType(), name: "验光处方")

/// 让出主线程直到条件成立（最多约 1 秒）。
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
struct PerObjectAuthSequencerTests {

    @Test func reopeningAfterAuthorizationRequestsBothSheetsEveryTime() async {
        // 授权已决后，「管理健康权限」里补开：只发逐对象请求，且每次都会发。
        let health = FakeHealth()
        let sequencer = health.makeSequencer()
        #expect(await sequencer.run([medication, vision]) == .completed)
        #expect(await sequencer.run([medication, vision]) == .completed)
        #expect(health.requested == [medication.type, vision.type, medication.type, vision.type])
        #expect(!sequencer.isBusy)
    }

    @Test func userCancellingASheetStillOpensTheNext() async {
        let health = FakeHealth()
        health.error = HKError(.errorUserCanceled)
        let sequencer = health.makeSequencer()
        #expect(await sequencer.run([medication, vision]) == .completed)
        #expect(health.requested.count == 2)
    }

    @Test func otherErrorsAreReportedAsUnconfirmed() async {
        let health = FakeHealth()
        health.error = HKError(.errorAuthorizationDenied)
        let sequencer = health.makeSequencer()
        #expect(await sequencer.run([medication, vision]) == .unconfirmed(["用药记录", "验光处方"]))
    }

    @Test func lateCallbackStopsLaterSheetsAndBlocksReentryUntilItArrives() async {
        // 用药请求发出后既没看到面板也没回调：不发验光请求，不允许重入；迟到回调后才放开。
        let health = FakeHealth()
        health.holdRequests = true
        let sequencer = health.makeSequencer()
        #expect(await sequencer.run([medication, vision]) == .unconfirmed(["用药记录", "验光处方"]))
        #expect(health.requested == [medication.type])
        #expect(sequencer.isBusy)
        #expect(await sequencer.run([medication, vision]) == .busy)
        #expect(health.requested.count == 1)

        health.finishAll()
        await waitUntil { !sequencer.isBusy }
        #expect(!sequencer.isBusy)
        health.holdRequests = false
        #expect(await sequencer.run([medication, vision]) == .completed)
        #expect(health.requested == [medication.type, medication.type, vision.type])
    }

    @Test func sheetThatDisappearsWithoutCallbackStillTimesOut() async {
        // 面板短暂出现 → 消失（如切去设置再回来）→ 一直没有回调：恢复有限等待，超时后停下并拒绝重入。
        let health = FakeHealth()
        health.holdRequests = true
        health.isPresenting = true
        let sequencer = health.makeSequencer()
        let run = Task { await sequencer.run([medication, vision]) }
        await waitUntil { health.waitingCount == 1 }
        try? await Task.sleep(for: .milliseconds(150))   // 面板显示期间远超等待上限，也不能超时
        health.isPresenting = false
        #expect(await run.value == .unconfirmed(["用药记录", "验光处方"]))
        #expect(health.requested == [medication.type])
        #expect(sequencer.isBusy)
        #expect(await sequencer.run([medication, vision]) == .busy)
        health.finishAll()
        await waitUntil { !sequencer.isBusy }
        #expect(!sequencer.isBusy)
    }

    @Test func longVisibleSheetDoesNotTimeOut() async {
        // 用户在面板上停留远超等待上限，回调来了就算完成。
        let health = FakeHealth()
        health.holdRequests = true
        health.isPresenting = true
        let sequencer = health.makeSequencer()
        let run = Task { await sequencer.run([medication]) }
        await waitUntil { health.waitingCount == 1 }
        try? await Task.sleep(for: .milliseconds(200))
        health.finishAll()
        #expect(await run.value == .completed)
    }

    @Test func occupiedScreenSendsNothing() async {
        // 别的弹层一直占着屏幕：一个请求都不发，两项都未能确认，且不留下占用。
        let health = FakeHealth()
        health.canPresent = false
        let sequencer = health.makeSequencer()
        #expect(await sequencer.run([medication, vision]) == .unconfirmed(["用药记录", "验光处方"]))
        #expect(health.requested.isEmpty)
        #expect(!sequencer.isBusy)
    }

    @Test func secondTapWhileASheetIsOpenIsRejected() async {
        // 面板正在显示时再点一次：直接返回 busy，不叠出第二个请求。
        let health = FakeHealth()
        health.holdRequests = true
        health.isPresenting = true   // 发出后面板立即可见（假对象里与 canPresent 分开控制）
        let sequencer = health.makeSequencer()
        let first = Task { await sequencer.run([medication, vision]) }
        await waitUntil { health.waitingCount == 1 }
        health.canPresent = false

        #expect(await sequencer.run([medication, vision]) == .busy)
        #expect(health.requested == [medication.type])

        // 用户处理完用药面板 → 面板收起 → 发验光请求 → 用户处理完。
        health.canPresent = true
        health.finishAll()
        await waitUntil { health.requested.count == 2 && health.waitingCount == 1 }
        health.finishAll()
        #expect(await first.value == .completed)
        #expect(health.requested == [medication.type, vision.type])
        #expect(!sequencer.isBusy)
    }

    @Test func feedbackNeverClaimsTheSheetDidNotAppear() {
        let unconfirmed = ExportModel.authorizationFeedback(.unconfirmed(["用药记录", "验光处方"]), firstRun: true)
        guard case .error(let text) = unconfirmed else { Issue.record("expected error"); return }
        #expect(text.hasPrefix("健康数据授权已完成"))
        #expect(text.contains("未能确认「用药记录」「验光处方」的授权是否完成"))
        #expect(!text.contains("没有弹出"))
        // 两个面板都取消也会走到 completed，所以只说流程结束，不说授权已更新。
        #expect(ExportModel.authorizationFeedback(.completed, firstRun: false) == .status("用药记录和验光处方的授权流程已结束。"))
        #expect(ExportModel.authorizationFeedback(.completed, firstRun: true) == .status("授权流程已结束。"))
        guard case .error = ExportModel.authorizationFeedback(.unavailable, firstRun: false) else { Issue.record("expected error"); return }
        guard case .error = ExportModel.authorizationFeedback(.busy, firstRun: false) else { Issue.record("expected error"); return }
    }
}
