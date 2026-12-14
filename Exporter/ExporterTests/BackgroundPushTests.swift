import Foundation
import HealthKit
import Testing
import UserNotifications
@testable import Exporter

/// 手动推进的单调时钟：不随真实时间走，测试显式 advance。
nonisolated final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private let base = ContinuousClock.now
    private var offset: Duration = .zero

    var now: ContinuousClock.Instant { lock.withLock { base.advanced(by: offset) } }

    func advance(by duration: Duration) {
        lock.withLock { offset += duration }
    }

    var read: @Sendable () -> ContinuousClock.Instant { { [self] in now } }
}

@MainActor
struct BackgroundPushTests {
    @Test func optInDefaultsOffAndPersists() throws {
        let suite = "BackgroundPushTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        #expect(!settings.backgroundPushEnabled)
        settings.backgroundPushEnabled = true
        #expect(AppSettings(defaults: defaults).backgroundPushEnabled)
        settings.backgroundPushEnabled = false
        #expect(!AppSettings(defaults: defaults).backgroundPushEnabled)
    }

    @Test func manualAndBackgroundCursorsAreIndependent() throws {
        let suite = "BackgroundPushTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metric = try #require(HealthMetric(rawValue: "stepCount"))
        let manual = AnchorStore(defaults: defaults)
        let background = AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor")
        let manualAnchor = HKQueryAnchor(fromValue: 3)
        let backgroundAnchor = HKQueryAnchor(fromValue: 7)

        manual.save(manualAnchor, for: metric)
        #expect(background.anchor(for: metric) == nil)
        background.save(backgroundAnchor, for: metric)
        #expect(manual.anchor(for: metric) == manualAnchor)
        #expect(background.anchor(for: metric) == backgroundAnchor)
    }

    @Test func optOutCompletesWithoutFetching() async throws {
        let fixture = try Fixture()
        fixture.configuration = nil
        await fixture.notify()?.value
        #expect(fixture.events == ["complete"])
    }

    @Test func burstSendsOnceAndCommitsOnlyAfterPrimarySuccessWithoutBackup() async throws {
        let fixture = try Fixture()
        let batch = fixture.notify()
        fixture.notify()
        fixture.notify()
        await batch?.value
        #expect(fixture.events == ["fetch", "send", "commit", "attempt", "report", "complete", "complete", "complete"])
        #expect(fixture.notices == [.success(sampleCount: 1, destination: .primary)])
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
    }

    @Test func backupSuccessCommitsBackgroundAnchorAndSavesReceipt() async throws {
        let fixture = try Fixture()
        fixture.setBackup("http://192.168.1.2/health")
        fixture.receipt = .init(destination: .backup, host: "192.168.1.2")
        let startedAt = Date()
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "commit", "attempt", "report", "complete"])
        #expect(fixture.notices == [.success(sampleCount: 1, destination: .backup)])
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
        let restarted = try fixture.restartSettings()
        let attempt = try #require(restarted.lastSendAttempt)
        #expect(restarted.backgroundNotificationMode == .off)
        #expect(attempt.origin == .background)
        #expect(attempt.outcome == .success(sampleCount: 1, destination: .backup))
        #expect(startedAt <= attempt.date && attempt.date <= Date())
        #expect(attempt.confirmedHost(from: restarted.lastSendReceipt) == "192.168.1.2")
    }

    @Test(arguments: [false, true])
    func failedSendKeepsAnchorsAndReceiptForNextWake(unconfirmed: Bool) async throws {
        let fixture = try Fixture()
        fixture.setBackup("https://backup.example.test/health")
        let previous = SendReceipt(destination: .backup, host: "previous.example.test")
            .dated(at: Date(timeIntervalSince1970: 123), origin: .manual)
        fixture.settings.lastSendReceipt = previous
        fixture.settings.lastSendAttempt = SendAttempt(date: try #require(previous.confirmedAt), origin: .manual,
                                                       outcome: .success(sampleCount: 4, destination: .backup))
        fixture.sendError = unconfirmed
            ? SenderError.unconfirmedDelivery
            : SenderError.httpStatus(500)
        let startedAt = Date()
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "attempt", "report", "complete"])
        #expect(fixture.notices == [.notConfirmed])
        fixture.expectProgress(advanced: false, receipt: previous)
        let restarted = try fixture.restartSettings()
        let latest = try #require(restarted.lastSendAttempt)
        #expect(restarted.backgroundNotificationMode == .off)
        #expect(restarted.lastSendReceipt == previous)
        #expect(latest.origin == .background)
        #expect(latest.outcome == (unconfirmed ? .deliveryUnconfirmed : .failure(httpStatus: 500)))
        #expect(startedAt <= latest.date && latest.date <= Date())
        #expect(latest.confirmedHost(from: previous) == nil)

        fixture.sendError = nil
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "attempt", "report", "complete",
                                   "fetch", "send", "commit", "attempt", "report", "complete"])
        #expect(fixture.notices == [.notConfirmed, .success(sampleCount: 1, destination: .primary)])
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
    }

    @Test func emptyFetchDoesNotSendOrCommit() async throws {
        let fixture = try Fixture()
        fixture.hasSamples = false
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "complete"])
        #expect(fixture.notices.isEmpty)
    }

    @Test func fetchErrorIsNotReportedAsSendFailure() async throws {
        let fixture = try Fixture()
        fixture.fetchError = URLError(.timedOut)
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "complete"])
        #expect(fixture.notices.isEmpty)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func disablingDuringFetchDoesNotSendOrCommit() async throws {
        let fixture = try Fixture()
        fixture.onFetch = { [unowned fixture] in
            fixture.configuration = nil
            fixture.push.cancel()
        }
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "complete"])
    }

    @Test func backupEditDuringFetchDoesNotSend() async throws {
        let fixture = try Fixture()
        fixture.onFetch = { [unowned fixture] in
            fixture.setBackup("https://backup.example.test/health")
        }
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "complete"])
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func backupEditDuringSendDiscardsStaleSuccess() async throws {
        let fixture = try Fixture()
        fixture.setBackup("https://backup.example.test/health")
        fixture.receipt = .init(destination: .backup, host: "backup.example.test")
        fixture.onSend = { [unowned fixture] in fixture.setBackup("https://other.example.test/health") }
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "complete"])
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func cancelDuringSendDiscardsSuccessEvenIfConfigurationMatches() async throws {
        let fixture = try Fixture()
        fixture.onSend = { [unowned fixture] in fixture.push.cancel() }
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "complete"])
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test(arguments: [false, true])
    func senderCancellationErrorDoesNotReport(urlCancellation: Bool) async throws {
        let fixture = try Fixture()
        fixture.sendError = urlCancellation ? URLError(.cancelled) : CancellationError()
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "complete"])
        #expect(fixture.notices.isEmpty)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func cancelDuringSendDiscardsAmbiguousFailure() async throws {
        let fixture = try Fixture()
        fixture.onSend = { [unowned fixture] in fixture.push.cancel() }
        fixture.sendError = SenderError.unconfirmedDelivery
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "complete"])
        #expect(fixture.notices.isEmpty)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func revokedSendFailureDoesNotReportEvenIfConfigurationMatchesAgain() async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        let original = fixture.savedConfiguration
        #expect(original != nil)
        let previous = SendAttempt(date: Date(timeIntervalSince1970: 123), origin: .manual,
                                   outcome: .failure(httpStatus: nil))
        fixture.settings.lastSendAttempt = previous
        fixture.primaryPOSTOutcome = .failure(URLError(.timedOut), .init())
        fixture.duringPrimaryPOST = { [unowned fixture] in
            // Restore the same settings without running the deferred cancel. The original
            // authorization identity is still revoked and that result must stay silent.
            fixture.settings.backgroundPushEnabled = false
            fixture.settings.backgroundPushEnabled = true
            #expect(fixture.savedConfiguration == original)
        }

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test"])
        #expect(fixture.events == ["fetch", "complete"])
        #expect(fixture.notices.isEmpty)
        let restarted = try fixture.restartSettings()
        #expect(restarted.lastSendAttempt == previous)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func pendingEndpointDraftIsInvisibleToBackgroundNotification() async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        var draft = fixture.settings.endpointDraft
        draft.endpoint = "https://draft.example.test/health"
        draft.backupEndpoint = "http://192.168.1.2/health"
        draft.authorizationHeader = "Bearer draft-fixture"

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test", "saved.example.test"])
        #expect(fixture.postAuthorization == ["Bearer saved-fixture", "Bearer saved-fixture"])
        #expect(fixture.notices == [.success(sampleCount: 1, destination: .backup)])
        fixture.expectProgress(advanced: true, receipt: .init(destination: .backup, host: "saved.example.test"))
        #expect(fixture.settings.endpointDraft != draft)
    }

    @Test(arguments: [false, true])
    func revokedConfigurationCannotStartBackup(switchAddress: Bool) async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        fixture.duringPrimaryPOST = { [unowned fixture] in
            if switchAddress {
                var draft = fixture.settings.endpointDraft
                draft.backupEndpoint = "https://replacement.example.test/health"
                #expect(fixture.settings.applyEndpointDraftSynchronously(draft))
            } else {
                fixture.settings.backgroundPushEnabled = false
            }
        }

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test"])
        #expect(fixture.events == ["fetch", "complete"])
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    /// 后台推送：主地址证书 / TLS 失败（有「未建立连接」证据）时不改发已保存的备用地址，
    /// 按既有失败路径记录（首页发送记录、进度不前移、未确认通知计数）。
    @Test(arguments: primaryTLSFailureCodes)
    func certificateFailureOnPrimaryNeverReachesBackup(_ code: URLError.Code) async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        let evidence = POSTAttemptSummary(metricsReports: [.init(transactions: [.init(fetchType: .networkLoad)])])
        fixture.primaryPOSTOutcome = .failure(URLError(code), evidence)
        let startedAt = Date()

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test"], "备用主机不能收到任何请求")
        #expect(fixture.events == ["fetch", "attempt", "report", "complete"])
        #expect(fixture.notices == [.notConfirmed])
        fixture.expectProgress(advanced: false, receipt: nil)
        for settings in [fixture.settings, try fixture.restartSettings()] {
            let attempt = try #require(settings.lastSendAttempt)
            #expect(attempt.origin == .background)
            #expect(attempt.outcome == .failure(httpStatus: nil))
            #expect(attempt.reason == .secureConnection, "首页能看出证书原因，重启后仍在")
            #expect(startedAt <= attempt.date && attempt.date <= Date())
        }
    }

    /// 没有「未建立连接」证据的证书失败：记为未确认（不丢），带证书原因；不改发、不推进。
    @Test(arguments: primaryTLSFailureCodes)
    func unprovenCertificateFailureIsUnconfirmedWithReason(_ code: URLError.Code) async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        fixture.primaryPOSTOutcome = .failure(URLError(code), .init())

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test"])
        #expect(fixture.notices == [.notConfirmed])
        fixture.expectProgress(advanced: false, receipt: nil)
        for settings in [fixture.settings, try fixture.restartSettings()] {
            let attempt = try #require(settings.lastSendAttempt)
            #expect(attempt.outcome == .deliveryUnconfirmed)
            #expect(attempt.reason == .secureConnection)
        }
    }

    /// 已开始 TLS 握手后超时（单笔、或多笔中任一笔）：不改发备用地址，后台进度不推进。
    @Test(arguments: [false, true])
    func handshakeStartedTimeoutNeverReachesBackup(multipleTransactions: Bool) async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        let started = POSTAttemptSummary.Transaction(fetchType: .networkLoad, startedSecureConnection: true)
        let transactions: [POSTAttemptSummary.Transaction] = multipleTransactions
            ? [POSTAttemptSummary.Transaction(fetchType: .networkLoad), started] : [started]
        fixture.primaryPOSTOutcome = .failure(URLError(.timedOut), .init(metricsReports: [.init(transactions: transactions)]))

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test"], "备用主机不能收到任何请求")
        #expect(fixture.notices == [.notConfirmed])
        fixture.expectProgress(advanced: false, receipt: nil)
        #expect(fixture.settings.lastSendAttempt?.outcome == .failure(httpStatus: nil))
        #expect(fixture.settings.lastSendAttempt?.reason == nil)
    }

    @Test(arguments: preservedFallbackCodes)
    func unreachablePrimaryStillFallsBackToBackup(_ code: URLError.Code) async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        let evidence = POSTAttemptSummary(metricsReports: [.init(transactions: [.init(fetchType: .networkLoad)])])
        fixture.primaryPOSTOutcome = .failure(URLError(code), evidence)

        await fixture.notify()?.value

        #expect(fixture.postHosts == ["example.test", "saved.example.test"])
        #expect(fixture.notices == [.success(sampleCount: 1, destination: .backup)])
        fixture.expectProgress(advanced: true, receipt: .init(destination: .backup, host: "saved.example.test"))
    }

    // MARK: 分页、整轮期限、读取状态

    @Test func secondPageFailureResumesFromSecondPageWithoutResendingFirst() async throws {
        let fixture = try Fixture()
        fixture.pageSize = 3
        fixture.pages = [fixture.pageSamples(1, count: 3), fixture.pageSamples(2, count: 3), fixture.pageSamples(3, count: 2)]
        fixture.failSendContaining = "\"page2-"

        await fixture.notify()?.value

        #expect(fixture.sentPages == ["page1", "page2"])
        #expect(fixture.events == ["fetch", "send", "commit", "attempt", "fetch", "send", "attempt", "report", "complete"])
        #expect(fixture.backgroundAnchor(is: 6), "只保存收到成功响应的第一页的进度")
        #expect(fixture.notices == [.notConfirmed])
        #expect(fixture.settings.lastSendAttempt?.outcome == .failure(httpStatus: 413))
        #expect(fixture.fetchLimits == [3, 3])

        fixture.failSendContaining = nil
        await fixture.notify()?.value

        #expect(fixture.sentPages == ["page1", "page2", "page2", "page3"], "第一页不重发，从第二页继续")
        #expect(fixture.backgroundAnchor(is: 8))
        #expect(fixture.notices == [.notConfirmed, .success(sampleCount: 5, destination: .primary)])
        #expect(fixture.settings.lastSendAttempt?.outcome == .success(sampleCount: 5, destination: .primary))
        #expect(fixture.events.filter { $0 == "complete" }.count == 2)
    }

    @Test func pagesAreBoundedAndEachCommitsOnlyItself() async throws {
        let fixture = try Fixture()
        fixture.pageSize = 2
        fixture.pages = [fixture.pageSamples(1, count: 2), fixture.pageSamples(2, count: 2), fixture.pageSamples(3, count: 1)]
        var anchorsAtSend: [Bool] = []
        fixture.onSend = { [unowned fixture] in
            // 发送第 n 页时，后台进度仍停在前 n-1 页。
            anchorsAtSend.append(fixture.backgroundAnchor(is: 5 + anchorsAtSend.count))
        }

        await fixture.notify()?.value

        #expect(fixture.sentPages == ["page1", "page2", "page3"])
        #expect(anchorsAtSend == [true, true, true])
        #expect(fixture.events.filter { $0 == "commit" }.count == 3)
        #expect(fixture.backgroundAnchor(is: 8))
        #expect(fixture.notices == [.success(sampleCount: 5, destination: .primary)], "一轮只安排一次通知")
        #expect(fixture.events.last == "complete")
    }

    /// 多页先后走主、备用地址（回退规则不变）：按目的地分别计数，不把总数记到最后一页的地址上，也不关联单一主机。
    /// 同一地址的页照旧累计。
    @Test(arguments: [(SendReceipt.Destination.primary, SendReceipt.Destination.backup),
                      (.backup, .primary), (.primary, .primary)])
    func pagesToDifferentDestinationsAreCountedPerDestination(first: SendReceipt.Destination,
                                                              second: SendReceipt.Destination) async throws {
        let fixture = try Fixture()
        fixture.setBackup("http://192.168.1.2/health")
        fixture.pageSize = 3
        fixture.pages = [fixture.pageSamples(1, count: 3), fixture.pageSamples(2, count: 2)]
        func receipt(_ destination: SendReceipt.Destination) -> SendReceipt {
            .init(destination: destination, host: destination == .primary ? "example.test" : "192.168.1.2")
        }
        fixture.onSend = { [unowned fixture] in
            fixture.receipt = receipt(fixture.sentPages.count == 1 ? first : second)
        }

        await fixture.notify()?.value

        #expect(fixture.sentPages == ["page1", "page2"])
        let expected: SendAttempt.Outcome = first == second
            ? .success(sampleCount: 5, destination: first)
            : .splitSuccess(primaryCount: first == .primary ? 3 : 2, backupCount: first == .backup ? 3 : 2)
        #expect(fixture.settings.lastSendAttempt?.outcome == expected)
        #expect(fixture.notices == [try #require(BackgroundPush.ResultNotice(expected))])
        let restarted = try fixture.restartSettings()
        #expect(restarted.lastSendAttempt?.outcome == expected, "分目的地的记录可持久化")
        #expect(restarted.lastSendReceipt?.destination == second, "回执仍是最后一页的")
        let host = try #require(restarted.lastSendAttempt).confirmedHost(from: restarted.lastSendReceipt)
        #expect(host == (first == second ? receipt(second).host : nil), "两处都有送达时不关联单一主机")
    }

    @Test(arguments: HangStage.allCases)
    func hungStagePastDeadlineCompletesOnceWithoutLateCommit(stage: HangStage) async throws {
        let fixture = try Fixture()
        fixture.hang = stage
        let worker = fixture.notify()
        await fixture.gate.untilWaiting(1)
        await fixture.deadlineControl.untilWaiting(1)
        #expect(!fixture.events.contains("complete"), "期限前一直等待卡住的\(stage.rawValue)")

        fixture.deadlineControl.expire(through: .now.advanced(by: .seconds(3600)))
        await worker?.value

        #expect(fixture.events.filter { $0 == "complete" }.count == 1, "期限到就收尾，不等卡住的工作")
        let committedInTime = stage == .notification
        #expect(fixture.events.contains("commit") == committedInTime)

        // 卡住的工作在期限后才返回：不能再提交进度、写发送记录、记录读取状态，也不能再次结束回调。
        let readsBefore = fixture.reads
        fixture.gate.open()
        await fixture.untilEvent(stage.lateEvent)
        #expect(fixture.events.filter { $0 == "complete" }.count == 1)
        #expect(fixture.events.filter { $0 == "commit" }.count == (committedInTime ? 1 : 0))
        #expect(fixture.events.filter { $0 == "attempt" }.count == (committedInTime ? 1 : 0))
        #expect(!fixture.events.contains("send") || stage == .network || committedInTime)
        #expect(fixture.reads == readsBefore)
        if committedInTime {
            fixture.expectProgress(advanced: true, receipt: fixture.receipt)
        } else {
            fixture.expectProgress(advanced: false, receipt: nil)
            #expect(fixture.notices.isEmpty)
        }
    }

    /// 关闭再打开推送时排入的撤回卡住：之后这一轮的失败通知排在它后面，期限到就收尾、只完成一次；
    /// 撤回很久之后才返回，迟到的这次通知不添加，也不把失败记为已通知。
    @Test func hungNoticeRemovalNeverHoldsTheRoundAndItsLateTurnChangesNothing() async throws {
        let fixture = try Fixture()
        let center = FakeNotificationCenter()
        center.authorization = .allowed
        let failure = BackgroundSendNotifications.failureIdentifier
        fixture.settings.backgroundPushEnabled = true
        fixture.settings.backgroundNotificationMode = .failures
        let notifications = BackgroundSendNotifications(settings: fixture.settings, center: center.center)
        fixture.notifications = notifications
        fixture.sendError = SenderError.unconfirmedDelivery
        center.holdRemovals()
        defer { center.releaseRemovals() }
        fixture.settings.backgroundPushEnabled = false
        fixture.settings.backgroundPushEnabled = true
        await center.until("remove-start:\(failure)")

        await fixture.notify()?.value
        #expect(fixture.events.filter { $0 == "complete" }.count == 1)
        let worker = fixture.notify()
        await center.until("authorization")
        #expect(fixture.events.filter { $0 == "complete" }.count == 1, "通知排在卡住的撤回后面，本轮还没收尾")

        fixture.deadlineControl.expire(through: .now.advanced(by: .seconds(3600)))
        await worker?.value
        #expect(fixture.events.filter { $0 == "complete" }.count == 2, "期限到就收尾，不等通知")
        #expect(center.removed.isEmpty, "撤回仍卡着")
        #expect(center.scheduled.isEmpty)

        center.releaseRemovals()
        await fixture.untilEvent("report", count: 2)
        await notifications.noticeCallsFinished()
        #expect(center.scheduled.isEmpty, "本轮已结束，迟到的通知不添加")
        #expect(center.events(for: failure) == ["remove-start", "remove"])
        #expect(fixture.settings.backgroundFailureNoticeIsEligible, "没有记为已通知")
        #expect(fixture.events.filter { $0 == "complete" }.count == 2)
    }

    /// 系统添加卡到期限之后：本轮按期限收尾一次；添加迟到返回时按已有路径撤回，不把失败记为已通知。
    @Test func lateNoticeAddAfterTheDeadlineIsRevokedAndNotMarked() async throws {
        let fixture = try Fixture()
        let center = FakeNotificationCenter()
        center.authorization = .allowed
        let gate = Gate()
        let failure = BackgroundSendNotifications.failureIdentifier
        fixture.settings.backgroundPushEnabled = true
        fixture.settings.backgroundNotificationMode = .failures
        let notifications = BackgroundSendNotifications(settings: fixture.settings, center: center.center)
        fixture.notifications = notifications
        fixture.sendError = SenderError.unconfirmedDelivery
        center.onAdd = { _ in await gate.wait() }
        defer { gate.open() }

        await fixture.notify()?.value
        let worker = fixture.notify()
        await center.until("add:\(failure)")
        let added = try #require(center.scheduled.first)
        fixture.deadlineControl.expire(through: .now.advanced(by: .seconds(3600)))
        await worker?.value
        #expect(fixture.events.filter { $0 == "complete" }.count == 2, "期限到就收尾，不等系统添加")

        gate.open()
        await fixture.untilEvent("report", count: 2)
        await notifications.noticeCallsFinished()
        #expect(fixture.events.filter { $0 == "complete" }.count == 2)
        #expect(center.events(for: failure) == ["add", "remove-start", "remove"], "迟到的通知随后撤回")
        #expect(BackgroundSendNotifications.presentationOptions(
            for: added.identifier, revision: BackgroundSendNotifications.revision(in: added),
            settings: fixture.settings).isEmpty)
        #expect(fixture.settings.backgroundFailureNoticeIsEligible, "没有记为已通知")
    }

    /// 失败通知用的夹具：真实的 BackgroundSendNotifications 配假通知中心，发送一直未确认。
    private func failureNoticeFixture() throws -> (Fixture, FakeNotificationCenter, BackgroundSendNotifications) {
        let fixture = try Fixture()
        let center = FakeNotificationCenter()
        center.authorization = .allowed
        fixture.settings.backgroundPushEnabled = true
        fixture.settings.backgroundNotificationMode = .failures
        let notifications = BackgroundSendNotifications(settings: fixture.settings, center: center.center,
                                                        beforeStartingAdd: center.beforeStartingAdd)
        fixture.notifications = notifications
        fixture.sendError = SenderError.unconfirmedDelivery
        return (fixture, center, notifications)
    }

    private func presentation(_ request: UNNotificationRequest, in settings: AppSettings) -> UNNotificationPresentationOptions {
        BackgroundSendNotifications.presentationOptions(for: request.identifier,
                                                        revision: BackgroundSendNotifications.revision(in: request),
                                                        settings: settings)
    }

    /// 添加已排到后台队列、还没交给系统时，时钟过了本轮期限（计时器还没跑）：认领启动许可失败，
    /// 系统一次也没收到添加；本轮只收尾一次，失败没有记为已通知。
    @Test func roundExpiringBeforeTheQueuedAddStartsSendsNothingToTheSystem() async throws {
        let (fixture, center, notifications) = try failureNoticeFixture()
        let failure = BackgroundSendNotifications.failureIdentifier
        await fixture.notify()?.value
        center.holdAddStarts()
        defer { center.releaseAddStarts() }
        let worker = fixture.notify()
        await center.until("add-start:\(failure)")

        fixture.clock.advance(by: BackgroundPush.roundDeadline + .seconds(1))
        center.releaseAddStarts()
        await worker?.value
        await notifications.noticeCallsFinished()
        #expect(center.scheduled.isEmpty, "许可失效后不调用系统添加")
        #expect(center.events(for: failure).isEmpty)
        #expect(fixture.events.filter { $0 == "complete" }.count == 2)
        #expect(fixture.settings.backgroundFailureNoticeIsEligible, "没有记为已通知")
    }

    /// 添加已排到后台队列、还没交给系统时，关掉再打开推送：这次撤销让许可失效，系统收不到这次添加，
    /// 撤回照常执行；本轮只收尾一次。
    @Test func pushOffAndOnBeforeTheQueuedAddStartsSendsNothingToTheSystem() async throws {
        let (fixture, center, notifications) = try failureNoticeFixture()
        let failure = BackgroundSendNotifications.failureIdentifier
        await fixture.notify()?.value
        center.holdAddStarts()
        defer { center.releaseAddStarts() }
        let worker = fixture.notify()
        await center.until("add-start:\(failure)")

        fixture.settings.backgroundPushEnabled = false
        fixture.settings.backgroundPushEnabled = true
        center.releaseAddStarts()
        await worker?.value
        await notifications.noticeCallsFinished()
        #expect(center.scheduled.isEmpty, "许可失效后不调用系统添加")
        #expect(!center.events(for: failure).contains("add"))
        #expect(center.events(for: failure).last == "remove", "关推送的撤回照常执行")
        #expect(fixture.events.filter { $0 == "complete" }.count == 2)
    }

    /// 旧轮 A 的失败通知已交给系统、回调迟到到期限之后；新轮 B 在同样设置下仍有效、排在 A 后面。
    /// A 迟到返回时只作废并撤回自己那一条，不算撤销：顺序为 add A → remove A 返回 → add B，
    /// A 不能展示，B 能展示，只有 B 记为已通知。
    @Test func staleRoundsLateAddIsRemovedBeforeTheNewerValidNotice() async throws {
        let (fixture, center, notifications) = try failureNoticeFixture()
        let failure = BackgroundSendNotifications.failureIdentifier
        let gate = Gate()
        // 只有第一条添加（A）卡住。
        center.onAdd = { _ in if center.scheduled.count == 1 { await gate.wait() } }
        defer { gate.open() }
        await fixture.notify()?.value

        let workerA = fixture.notify()
        await center.until("add:\(failure)")
        let deadlineA = try #require(fixture.deadlineControl.requested.last)
        fixture.deadlineControl.expire(through: deadlineA)
        await workerA?.value
        #expect(fixture.events.filter { $0 == "complete" }.count == 2, "A 按期限收尾")
        #expect(fixture.settings.backgroundFailureNoticeIsEligible)

        fixture.clock.advance(by: .seconds(30))
        let workerB = fixture.notify()
        await center.until("authorization", count: 2)
        #expect(center.scheduled.count == 1, "B 排在 A 后面")

        gate.open()
        await workerB?.value
        await fixture.untilEvent("report", count: 3)
        await notifications.noticeCallsFinished()
        #expect(center.events(for: failure) == ["add", "remove-start", "remove", "add"])
        let a = try #require(center.scheduled.first)
        let b = try #require(center.scheduled.last)
        #expect(center.scheduled.count == 2)
        #expect(presentation(a, in: fixture.settings).isEmpty, "A 不能展示")
        #expect(presentation(b, in: fixture.settings) == [.banner, .list, .sound], "B 能展示")
        #expect(!fixture.settings.backgroundFailureNoticeIsEligible, "B 记为已通知")
        #expect(fixture.events.filter { $0 == "complete" }.count == 3)
    }

    @Test func roundDeadlineStartsAtTheEarliestWakeAndCoversTheWholeRound() async throws {
        let fixture = try Fixture()
        fixture.hang = .read
        let before = fixture.clock.now
        let worker = fixture.notify()
        await fixture.deadlineControl.untilWaiting(1)
        let deadline = try #require(fixture.deadlineControl.requested.first)
        #expect(deadline == before.advanced(by: BackgroundPush.roundDeadline))
        #expect(BackgroundPush.roundDeadline == .seconds(25))
        fixture.deadlineControl.expire(through: deadline)
        await worker?.value
        fixture.gate.open()
        await fixture.untilEvent("late-read")
        #expect(fixture.events == ["fetch", "complete", "late-read"])
    }

    @Test func wakeQueuedBehindHungRoundCompletesByItsOwnDeadline() async throws {
        let fixture = try Fixture()
        fixture.hang = .read
        var completions = [0, 0]
        let worker = fixture.push.notify { completions[0] += 1 }
        await fixture.gate.untilWaiting(1)
        await fixture.deadlineControl.untilWaiting(1)
        let firstDeadline = try #require(fixture.deadlineControl.requested.first)
        // 第二次唤醒晚 5 秒到达：它的期限从自己的到达时刻算。
        fixture.clock.advance(by: .seconds(5))
        fixture.push.notify { completions[1] += 1 }

        // 第一轮到期：只结束第一轮的回调；排队的唤醒开新一轮，期限按它自己的到达时间算。
        fixture.deadlineControl.expire(through: firstDeadline)
        await fixture.gate.untilWaiting(2)
        await fixture.deadlineControl.untilWaiting(1)
        #expect(completions == [1, 0])
        let secondDeadline = try #require(fixture.deadlineControl.requested.last)
        #expect(secondDeadline > firstDeadline)

        fixture.deadlineControl.expire(through: secondDeadline)
        await worker?.value
        #expect(completions == [1, 1])
        #expect(fixture.events == ["fetch", "fetch"])

        fixture.gate.open()
        await fixture.untilEvent("late-read")
        while fixture.events.filter({ $0 == "late-read" }).count < 2 { await Task.yield() }
        #expect(completions == [1, 1])
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func cancelDuringHungSendCompletesImmediatelyOnce() async throws {
        let fixture = try Fixture()
        fixture.hang = .network
        var completions = 0
        let worker = fixture.push.notify { completions += 1 }
        await fixture.gate.untilWaiting(1)
        fixture.push.cancel()
        await worker?.value
        #expect(completions == 1)
        fixture.gate.open()
        await fixture.untilEvent("late-send")
        #expect(completions == 1)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    /// 期限按观察回调时刻算，不按入队时刻：回调后 10 秒才入队，本轮只剩 15 秒。
    @Test func roundDeadlineComesFromTheWakeNotTheEnqueue() async throws {
        let fixture = try Fixture()
        fixture.hang = .read
        let receivedAt = fixture.clock.now
        let deadline = fixture.push.wakeDeadline(receivedAt: receivedAt)
        fixture.clock.advance(by: .seconds(10))
        var completions = 0
        let worker = fixture.push.notify(deadline: deadline) { completions += 1 }
        await fixture.deadlineControl.untilWaiting(1)
        #expect(fixture.deadlineControl.requested == [receivedAt.advanced(by: .seconds(25))])
        #expect(fixture.clock.now.duration(to: deadline) == .seconds(15))
        fixture.deadlineControl.expire(through: deadline)
        await worker?.value
        #expect(completions == 1)
        fixture.gate.open()
        await fixture.untilEvent("late-read")
    }

    /// 期限已过才入队（主线程繁忙）：不开始读取，回调立即结束一次。
    @Test func wakeEnqueuedAfterItsDeadlineCompletesWithoutWork() async throws {
        let fixture = try Fixture()
        let deadline = fixture.push.wakeDeadline()
        fixture.clock.advance(by: .seconds(26))
        var completions = 0
        await fixture.push.notify(deadline: deadline) { completions += 1 }?.value
        #expect(completions == 1)
        #expect(fixture.events.isEmpty)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    // MARK: 合并等待与逐个过期（Sol 648 · 1）

    /// 唤醒只剩 1 秒（不足 2 秒的合并窗口）：不做合并等待，未过期就直接读取发送。
    @Test func wakeWithLessThanTheWindowLeftReadsWithoutCoalescing() async throws {
        let fixture = try Fixture()
        fixture.batchingDelay = .seconds(2)
        let deadline = fixture.clock.now.advanced(by: .seconds(1))
        var completions = 0
        await fixture.push.notify(deadline: deadline) { completions += 1 }?.value
        #expect(completions == 1)
        #expect(fixture.events == ["fetch", "send", "commit", "attempt", "report"])
        #expect(fixture.deadlineControl.requested == [deadline], "只有本轮期限，没有合并等待")
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
    }

    /// 合并等待期间，队中较早的 A 按测试时钟过期、B 仍有效：A、B 各结束一次，B 照常读取，本轮期限是 B 自己的。
    @Test func expiredOlderWakeDoesNotMakeAValidNewerWakeSkip() async throws {
        let fixture = try Fixture()
        fixture.batchingDelay = .seconds(2)
        let t0 = fixture.clock.now
        let deadlineB = t0.advanced(by: .seconds(25))
        let deadlineA = t0.advanced(by: .seconds(3))
        var completions: [String: Int] = [:]
        let worker = fixture.push.notify(deadline: deadlineB) {
            completions["B", default: 0] += 1
            fixture.events.append("complete-B")
        }
        await fixture.deadlineControl.untilWaiting(1)
        #expect(fixture.deadlineControl.requested == [t0.advanced(by: .seconds(2))], "B 在合并等待")
        fixture.push.notify(deadline: deadlineA) {
            completions["A", default: 0] += 1
            fixture.events.append("complete-A")
        }
        fixture.clock.advance(by: .seconds(5))
        fixture.deadlineControl.expire(through: t0.advanced(by: .seconds(2)))
        await worker?.value

        #expect(completions == ["A": 1, "B": 1])
        #expect(fixture.events == ["complete-A", "fetch", "send", "commit", "attempt", "report", "complete-B"])
        #expect(fixture.deadlineControl.requested.last == deadlineB, "本轮期限取仍有效的 B")
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
    }

    /// 合并等待期间来了只剩 1 秒的唤醒：立即结束等待开始本轮，不把它拖过期限。
    @Test func shortWakeArrivingDuringTheWindowEndsTheWaitEarly() async throws {
        let fixture = try Fixture()
        fixture.batchingDelay = .seconds(2)
        let t0 = fixture.clock.now
        var completions = 0
        let worker = fixture.push.notify(deadline: t0.advanced(by: .seconds(25))) { completions += 1 }
        await fixture.deadlineControl.untilWaiting(1)
        let short = t0.advanced(by: .seconds(1))
        fixture.push.notify(deadline: short) { completions += 1 }
        await worker?.value
        #expect(completions == 2)
        #expect(fixture.events.filter { $0 == "fetch" }.count == 1)
        #expect(fixture.deadlineControl.requested == [t0.advanced(by: .seconds(2)), short],
                "合并等待被提前结束，本轮期限是较短的那个")
    }

    // MARK: 通知按本轮有效性（含时钟）复核（Sol 648 · 2）

    /// 通知还在等时，时钟已过期限但计时任务没运行：交给通知的有效性判断已经为假；期限前完成的发送和进度保留。
    @Test func reportSeesExpiryByClockBeforeTheWatchdogRuns() async throws {
        let fixture = try Fixture()
        let gate = Gate()
        var liveBefore: Bool?
        var liveAfter: Bool?
        fixture.reportOverride = { _, isLive in
            liveBefore = isLive()
            await gate.wait()
            liveAfter = isLive()
        }
        var completions = 0
        let worker = fixture.push.notify { completions += 1 }
        await gate.untilWaiting(1)
        fixture.clock.advance(by: .seconds(26))
        gate.open()
        await worker?.value
        #expect(liveBefore == true)
        #expect(liveAfter == false)
        #expect(completions == 1)
        #expect(fixture.deadlineControl.requested.count == 1, "计时任务从未被触发")
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
        #expect(fixture.settings.lastSendAttempt?.outcome == .success(sampleCount: 1, destination: .primary))
    }

    /// 时钟已过期限但 watchdog 还没运行：主地址失败后不启动备用请求，不写发送记录。
    @Test func clockPastDeadlineBlocksBackupStartBeforeWatchdogRuns() async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        fixture.duringPrimaryPOST = { [clock = fixture.clock] in clock.advance(by: .seconds(26)) }
        var completions = 0
        await fixture.push.notify { completions += 1 }?.value
        #expect(fixture.postHosts == ["example.test"], "备用地址不能在期限后启动")
        #expect(completions == 1)
        #expect(!fixture.events.contains("commit"))
        #expect(!fixture.events.contains("attempt"))
        #expect(fixture.settings.lastSendAttempt == nil)
        fixture.expectProgress(advanced: false, receipt: nil)
        #expect(fixture.deadlineControl.requested.count == 1, "watchdog 从未被触发")
    }

    /// 时钟已过期限但 watchdog 还没运行：主地址迟到的成功不提交进度、不写记录、不通知。
    @Test func clockPastDeadlineBlocksLateSuccessCommitBeforeWatchdogRuns() async throws {
        let fixture = try Fixture()
        fixture.useSavedSettings()
        fixture.duringPrimaryPOST = { [clock = fixture.clock] in clock.advance(by: .seconds(26)) }
        fixture.primaryPOSTOutcome = .response(HTTPURLResponse(url: URL(string: "https://example.test/health")!,
                                                                statusCode: 200, httpVersion: nil, headerFields: nil)!)
        var completions = 0
        await fixture.push.notify { completions += 1 }?.value
        #expect(fixture.postHosts == ["example.test"])
        #expect(completions == 1)
        #expect(!fixture.events.contains("commit"))
        #expect(fixture.settings.lastSendAttempt == nil)
        #expect(fixture.notices.isEmpty)
        fixture.expectProgress(advanced: false, receipt: nil)
    }

    @Test func persistentMetricReadFailureKeepsItsProgressAndSendsTheRest() async throws {
        let fixture = try Fixture()
        fixture.failedMetrics = [fixture.otherMetric]
        await fixture.notify()?.value
        #expect(fixture.events == ["fetch", "send", "commit", "attempt", "report", "complete"])
        #expect(fixture.reads == [.partial(count: 1)])
        #expect(fixture.settings.backgroundReadStatus.unreadable == .partial(count: 1))
        #expect(fixture.settings.backgroundReadStatus.lastSuccessfulRead == nil)
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)

        // 一直读不出：状态保持，不变成发送失败。
        await fixture.notify()?.value
        #expect(fixture.settings.backgroundReadStatus.unreadable == .partial(count: 1))
        #expect(fixture.notices == [.success(sampleCount: 1, destination: .primary),
                                    .success(sampleCount: 1, destination: .primary)])

        fixture.failedMetrics = []
        await fixture.notify()?.value
        #expect(fixture.settings.backgroundReadStatus.unreadable == nil)
        #expect(fixture.settings.backgroundReadStatus.lastSuccessfulRead != nil)
    }

    @Test(arguments: [false, true])
    func wholeStoreUnreadableRecordsStateWithoutSendRecordThenRecovers(throwing: Bool) async throws {
        let fixture = try Fixture()
        let previous = SendAttempt(date: Date(timeIntervalSince1970: 123), origin: .manual,
                                   outcome: .success(sampleCount: 4, destination: .primary))
        fixture.settings.lastSendAttempt = previous
        if throwing {
            fixture.fetchError = HKError(.errorDatabaseInaccessible)
        } else {
            fixture.readMetricsOverride = []
            fixture.failedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
            fixture.hasSamples = false
        }

        await fixture.notify()?.value

        #expect(fixture.events == ["fetch", "complete"])
        #expect(fixture.notices.isEmpty)
        #expect(fixture.reads == [.all])
        #expect(fixture.settings.backgroundReadStatus.unreadable == .all)
        #expect(fixture.settings.backgroundReadStatus.lastSuccessfulRead == nil)
        #expect(fixture.settings.lastSendAttempt == previous, "读不出不产生发送记录")
        #expect(try fixture.restartSettings().lastSendAttempt == previous)
        #expect(try fixture.restartSettings().backgroundReadStatus.unreadable == .all)
        fixture.expectProgress(advanced: false, receipt: nil)

        // 解锁后重试：读出来就清掉状态并照常推送。
        fixture.fetchError = nil
        fixture.readMetricsOverride = nil
        fixture.failedMetrics = []
        fixture.hasSamples = true
        let before = Date()
        await fixture.notify()?.value
        #expect(fixture.reads == [.all, nil])
        let status = try fixture.restartSettings().backgroundReadStatus
        #expect(status.unreadable == nil)
        #expect(try #require(status.lastSuccessfulRead) >= before)
        fixture.expectProgress(advanced: true, receipt: fixture.receipt)
    }

    // MARK: 整轮读取成功 / 失败 / 中断（Sol 632 · 4）

    private static let earlierSuccess = Date(timeIntervalSince1970: 1_000)

    /// 从「上次成功 T + 读不出」开始。
    private func startUnreadable(_ fixture: Fixture) {
        fixture.settings.backgroundReadStatus.recordRead(nil, at: Self.earlierSuccess)
        fixture.settings.backgroundReadStatus.recordRead(.all, at: Date(timeIntervalSince1970: 2_000))
    }

    /// 第一页读出、第二页读不出（抛错或这一项失败）：第一页照常发送提交，但不清除读取失败，成功时间仍是 T。
    @Test(arguments: [true, false])
    func firstPageSuccessDoesNotClearAFailureOnTheSecondPage(throwing: Bool) async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.pages = [fixture.pageSamples(1, count: 2), fixture.pageSamples(2, count: 2)]
        fixture.failingPage = (1, throwing)
        await fixture.notify()?.value

        #expect(fixture.sentPages == ["page1"])
        #expect(fixture.backgroundAnchor(is: 6), "第一页已提交")
        #expect(!fixture.reads.contains(where: { $0 == nil }), "没有记整轮成功")
        let status = fixture.settings.backgroundReadStatus
        #expect(status.lastSuccessfulRead == Self.earlierSuccess)
        #expect(status.unreadable == .all, "唯一的指标第二页读不出，没有其余读成功的项")
        #expect(status.needsAttention, "解锁时会补读")
    }

    /// 第二页读取卡到期限：由收尾记一次「没读完」，成功时间仍是 T；读取迟到返回也不改状态。
    @Test func readTimeoutOnTheSecondPageRecordsInterrupted() async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.pages = [fixture.pageSamples(1, count: 2), fixture.pageSamples(2, count: 2)]
        fixture.hangOnFetch = 2
        let worker = fixture.notify()
        await fixture.gate.untilWaiting(1)
        await fixture.deadlineControl.untilWaiting(1)
        fixture.deadlineControl.expire(through: .now.advanced(by: .seconds(3600)))
        await worker?.value

        #expect(fixture.sentPages == ["page1"])
        #expect(fixture.reads == [.interrupted])
        #expect(fixture.settings.backgroundReadStatus.unreadable == .interrupted)
        #expect(fixture.settings.backgroundReadStatus.lastSuccessfulRead == Self.earlierSuccess)
        #expect(try fixture.restartSettings().backgroundReadStatus.unreadable == .interrupted)

        fixture.gate.open()
        await fixture.untilEvent("late-read")
        #expect(fixture.reads == [.interrupted])
        #expect(fixture.sentPages == ["page1"])
    }

    /// 读取中被撤销（不是超时）：不记录读取状态。
    @Test func cancelDuringReadRecordsNoReadState() async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.hang = .read
        var completions = 0
        let worker = fixture.push.notify { completions += 1 }
        await fixture.gate.untilWaiting(1)
        fixture.push.cancel()
        await worker?.value
        #expect(completions == 1)
        #expect(fixture.reads.isEmpty)
        #expect(fixture.settings.backgroundReadStatus.unreadable == .all)
        fixture.gate.open()
        await fixture.untilEvent("late-read")
        #expect(fixture.reads.isEmpty)
    }

    /// 发送阶段超时：读取已整轮成功（记一次），不再记「没读完」。
    @Test func sendTimeoutIsNotAReadInterruption() async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.hang = .network
        let worker = fixture.notify()
        await fixture.gate.untilWaiting(1)
        fixture.deadlineControl.expire(through: .now.advanced(by: .seconds(3600)))
        await worker?.value
        #expect(fixture.reads == [nil])
        #expect(fixture.settings.backgroundReadStatus.unreadable == nil)
        fixture.gate.open()
        await fixture.untilEvent("late-send")
        #expect(fixture.reads == [nil])
    }

    /// 全部因未授权跳过：不冒充读取成功，状态保持。
    @Test func allSkippedIsNotAReadSuccess() async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.readMetricsOverride = []
        fixture.skippedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
        fixture.hasSamples = false
        await fixture.notify()?.value
        #expect(fixture.reads.isEmpty)
        #expect(fixture.settings.backgroundReadStatus.lastSuccessfulRead == Self.earlierSuccess)
        #expect(fixture.settings.backgroundReadStatus.unreadable == .all)
        #expect(!fixture.events.contains("send"))
    }

    /// 合法的空数据（读出但没有新样本）算整轮成功。
    @Test func legitimateEmptyReadIsASuccess() async throws {
        let fixture = try Fixture()
        startUnreadable(fixture)
        fixture.hasSamples = false
        await fixture.notify()?.value
        #expect(fixture.reads == [nil])
        #expect(fixture.settings.backgroundReadStatus.unreadable == nil)
        #expect(try #require(fixture.settings.backgroundReadStatus.lastSuccessfulRead) > Self.earlierSuccess)
    }

    /// 旧版本存下的单一地址记录照常读出；分目的地的新记录可往返。
    @Test func sendAttemptOutcomeStaysCompatibleWithOldRecords() throws {
        let old = Data(#"{"date":0,"origin":"background","outcome":{"success":{"sampleCount":4,"destination":"backup"}}}"#.utf8)
        let decoded = try JSONDecoder().decode(SendAttempt.self, from: old)
        #expect(decoded.outcome == .success(sampleCount: 4, destination: .backup))
        let split = SendAttempt(date: Date(timeIntervalSince1970: 5), origin: .background,
                                outcome: .splitSuccess(primaryCount: 5000, backupCount: 2))
        #expect(try JSONDecoder().decode(SendAttempt.self, from: JSONEncoder().encode(split)) == split)
        #expect(decoded.reason == nil, "旧存档没有原因字段")
        let withReason = SendAttempt(date: Date(timeIntervalSince1970: 6), origin: .background,
                                     outcome: .deliveryUnconfirmed, reason: .secureConnection)
        let encoded = try JSONEncoder().encode(withReason)
        #expect(try JSONDecoder().decode(SendAttempt.self, from: encoded) == withReason)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains("http") && !text.contains("Bearer"), "只存固定类别")
        let future = Data(text.replacingOccurrences(of: "secureConnection", with: "futureReason").utf8)
        let tolerant = try JSONDecoder().decode(SendAttempt.self, from: future)
        #expect(tolerant.reason == nil && tolerant.outcome == .deliveryUnconfirmed, "未知原因不让整条记录读不出")
        #expect(SendAttempt.Outcome.delivered(primaryCount: 0, backupCount: 0) == nil)
        #expect(SendAttempt.Outcome.delivered(primaryCount: 3, backupCount: 0) == .success(sampleCount: 3, destination: .primary))
    }

    @Test func readStatusRecordingKeepsLastSuccessAndPersists() throws {
        let suite = "BackgroundPushTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.backgroundReadStatus == .initial)
        #expect(!settings.backgroundReadStatus.needsAttention)
        let success = Date(timeIntervalSince1970: 1_000)
        settings.backgroundReadStatus.recordRead(nil, at: success)
        settings.backgroundReadStatus.recordRead(.all, at: Date(timeIntervalSince1970: 2_000))
        #expect(settings.backgroundReadStatus.lastSuccessfulRead == success)
        #expect(settings.backgroundReadStatus.needsAttention)
        settings.backgroundReadStatus.registrationFailed = true
        let restarted = AppSettings(defaults: defaults)
        #expect(restarted.backgroundReadStatus == settings.backgroundReadStatus)
        #expect(restarted.lastSendAttempt == nil)
    }

    nonisolated enum HangStage: String, CaseIterable, Sendable {
        case read, encode, network, notification

        var lateEvent: String {
            switch self {
            case .read: "late-read"
            case .encode: "late-encode"
            case .network: "late-send"
            case .notification: "late-report"
            }
        }
    }

    /// 等待某个计数达到 n（不轮询墙钟）。
    @MainActor
    final class Waiters {
        private var watchers: [(Int, CheckedContinuation<Void, Never>)] = []

        func until(_ count: Int, current: Int) async {
            guard current < count else { return }
            await withCheckedContinuation { watchers.append((count, $0)) }
        }

        func changed(to current: Int) {
            let ready = watchers.filter { $0.0 <= current }
            watchers.removeAll { $0.0 <= current }
            ready.forEach { $0.1.resume() }
        }
    }

    /// 模拟卡住的工作：忽略取消，只有 open() 才返回。
    @MainActor
    final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private var arrivals = 0
        private let watch = Waiters()

        func wait() async {
            arrivals += 1
            watch.changed(to: arrivals)
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        /// 等到累计有 n 次进入 wait()。
        func untilWaiting(_ count: Int) async {
            await watch.until(count, current: arrivals)
        }

        func open() {
            isOpen = true
            let waiters = self.waiters
            self.waiters = []
            waiters.forEach { $0.resume() }
        }
    }

    /// 手动推进的整轮期限：expire(through:) 让期限不晚于该时刻的等待结束；被取消的等待抛出取消。
    @MainActor
    final class ManualDeadline {
        private var waiters: [UUID: (ContinuousClock.Instant, CheckedContinuation<Void, Error>)] = [:]
        private var expiredThrough: ContinuousClock.Instant?
        private let watch = Waiters()
        private(set) var requested: [ContinuousClock.Instant] = []

        func wait(until instant: ContinuousClock.Instant) async throws {
            requested.append(instant)
            if let expiredThrough, instant <= expiredThrough { return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    waiters[id] = (instant, continuation)
                    watch.changed(to: waiters.count)
                }
            } onCancel: {
                Task { @MainActor in self.waiters.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
            }
        }

        /// 等到同时有 n 个期限在等待。
        func untilWaiting(_ count: Int) async {
            await watch.until(count, current: waiters.count)
        }

        func expire(through instant: ContinuousClock.Instant) {
            expiredThrough = max(expiredThrough ?? instant, instant)
            let due = waiters.filter { $0.value.0 <= instant }
            for id in due.keys { waiters.removeValue(forKey: id) }
            due.values.forEach { $0.1.resume() }
        }
    }

    @MainActor
    private final class Fixture {
        private let metric = HealthMetric(rawValue: "stepCount")!
        private let suite = "BackgroundPushTests-\(UUID())"
        private let defaults: UserDefaults
        private let manual: AnchorStore
        private let background: AnchorStore
        private let pendingAnchorData: Data
        let settings: AppSettings
        var configuration: BackgroundPush.Configuration?
        var events: [String] = [] {
            didSet { eventWatch.changed(to: events.count) }
        }
        private let eventWatch = Waiters()

        /// 等到 events 里出现 name（卡住的工作在期限后返回的标记），之后才能结束测试、释放夹具。
        func untilEvent(_ name: String, count: Int = 1) async {
            while events.filter({ $0 == name }).count < count {
                await eventWatch.until(events.count + 1, current: events.count)
            }
        }
        var notices: [BackgroundPush.ResultNotice] = []
        /// 设置后 report 走真实的通知逻辑（配假通知中心）。
        var notifications: BackgroundSendNotifications?
        var hasSamples = true
        var fetchError: (any Error)?
        var sendError: (any Error)?
        var receipt: SendReceipt = .init(destination: .primary, host: "example.test")
        var onFetch: (() -> Void)?
        var onSend: (() -> Void)?
        var duringPrimaryPOST: (() -> Void)?
        var primaryPOSTOutcome: POSTOutcome?
        var postHosts: [String] = []
        var postAuthorization: [String] = []
        /// 分页数据源：按后台进度（anchor 5 + 已提交页数）返回第几页。
        var pages: [[HealthSample]]?
        var failedMetrics: [HealthMetric] = []
        var readMetricsOverride: [HealthMetric]?
        var failSendContaining: String?
        var sentPages: [String] = []
        var fetchLimits: [Int] = []
        var reads: [BackgroundReadStatus.Unreadable?] = []
        var hang: HangStage?
        /// 第几次读取（1 起）卡住；与 hang == .read 不同，只卡这一次。
        var hangOnFetch: Int?
        /// 分页时第几页（0 起）读不出：throw = 整个读取抛错，否则这一项读不出。
        var failingPage: (index: Int, throwing: Bool)?
        var skippedMetrics: [HealthMetric] = []
        private(set) var fetchCount = 0
        let gate = Gate()
        /// 整轮期限由测试手动触发，不依赖墙钟（测试并行时主线程可能很忙）。
        let deadlineControl = ManualDeadline()
        let clock = TestClock()
        var deadline: Duration = BackgroundPush.roundDeadline
        /// 合并等待窗口；默认不等。非零时等待也经 deadlineControl，由测试手动结束。
        var batchingDelay: Duration = .zero
        /// 替换默认的通知记录（例如接上真实的 BackgroundSendNotifications）。
        var reportOverride: ((BackgroundPush.ResultNotice, @escaping @MainActor () -> Bool) async -> Void)?
        var pageSize = HealthKitManager.backgroundPageSize
        private var usesSavedSettings = false
        private lazy var delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
        var savedConfiguration: BackgroundPush.Configuration? { delivery.currentConfiguration() }

        func useSavedSettings() {
            usesSavedSettings = true
            settings.selectedMetrics = [metric]
            var draft = settings.endpointDraft
            draft.endpoint = "https://example.test/health"
            draft.backupEndpoint = "https://saved.example.test/health"
            draft.authorizationHeader = "Bearer saved-fixture"
            #expect(settings.applyEndpointDraftSynchronously(draft))
            settings.backgroundPushEnabled = true
            // Same synchronous invalidation hook as production, but intentionally never call
            // the deferred refresh/cancel. This exercises the gap it cannot guard by itself.
            _ = push.trackConfiguration { delivery.currentConfiguration() }
        }

        private func attemptPOST(_ request: URLRequest) -> POSTOutcome {
            let url = request.url!
            postHosts.append(url.host ?? "")
            postAuthorization.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            if url.host == "example.test" {
                // Revoke or replace settings while the primary is in flight, before returning
                // a failure which otherwise authorizes a backup attempt.
                duringPrimaryPOST?()
                if let primaryPOSTOutcome { return primaryPOSTOutcome }
                let evidence = POSTAttemptSummary(metricsReports: [.init(transactions: [.init(fetchType: .networkLoad)])])
                return .failure(URLError(.cannotConnectToHost), evidence)
            }
            return .response(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            settings = AppSettings(defaults: defaults)
            manual = AnchorStore(defaults: defaults)
            background = AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor")
            pendingAnchorData = try #require(AnchorStore.archive(HKQueryAnchor(fromValue: 7)))
            manual.save(HKQueryAnchor(fromValue: 3), for: metric)
            background.save(HKQueryAnchor(fromValue: 5), for: metric)
            setBackup("")
        }

        deinit {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        func setBackup(_ backupEndpoint: String) {
            configuration = .init(metrics: [metric], endpoint: "https://example.test/health",
                                  backupEndpoint: backupEndpoint, authorizationHeader: "", includeUUID: true)
        }

        func restartSettings() throws -> AppSettings {
            AppSettings(defaults: try #require(UserDefaults(suiteName: suite)))
        }

        var otherMetric: HealthMetric { HealthMetric(rawValue: "heartRate")! }

        func pageSamples(_ number: Int, count: Int) -> [HealthSample] {
            let base = Date(timeIntervalSince1970: 1_700_000_000 + Double(number) * 1000)
            return (0..<count).map { index in
                let start = base.addingTimeInterval(Double(index))
                return HealthSample(type: metric.rawValue, category: metric.category.rawValue, value: Double(index),
                                    stringValue: nil, unit: "count", start: start, end: start,
                                    source: "Test", uuid: "page\(number)-\(index)")
            }
        }

        func backgroundAnchor(is value: Int) -> Bool {
            background.anchor(for: metric) == HKQueryAnchor(fromValue: value)
        }

        /// 当前后台进度对应的页号（0 起）：anchor 5 = 第 0 页，每提交一页加 1。
        private func committedPageCount() -> Int {
            (0...(pages?.count ?? 0)).first { backgroundAnchor(is: 5 + $0) } ?? -1
        }

        func expectProgress(advanced: Bool, receipt: SendReceipt?) {
            #expect(manual.anchor(for: metric) == HKQueryAnchor(fromValue: 3))
            #expect(background.anchor(for: metric) == HKQueryAnchor(fromValue: advanced ? 7 : 5))
            let expected: SendReceipt? = if advanced, let receipt, let date = settings.lastSendAttempt?.date {
                receipt.dated(at: date, origin: .background)
            } else {
                receipt
            }
            #expect(settings.lastSendReceipt == expected)
            #expect(AppSettings(defaults: defaults).lastSendReceipt == expected)
        }

        lazy var push = BackgroundPush(
            configuration: { [unowned self] in usesSavedSettings ? delivery.currentConfiguration() : configuration },
            fetchPage: { [unowned self] metrics, limit in
                #expect(metrics == [metric])
                events.append("fetch")
                fetchLimits.append(limit)
                fetchCount += 1
                onFetch?()
                if hang == .read || hangOnFetch == fetchCount {
                    await gate.wait()
                    events.append("late-read")
                }
                if let fetchError { throw fetchError }
                let readMetrics = readMetricsOverride ?? [metric]
                if let pages {
                    let index = committedPageCount()
                    if let failingPage, failingPage.index == index {
                        if failingPage.throwing { throw HKError(.errorDatabaseInaccessible) }
                        return .init(outcome: .init(samples: [], pendingAnchors: [], isIncremental: true, skippedMetrics: []),
                                     readMetrics: [], failedMetrics: [metric], partialMetric: nil)
                    }
                    guard pages.indices.contains(index) else {
                        return .init(outcome: .init(samples: [], pendingAnchors: [], isIncremental: true, skippedMetrics: []),
                                     readMetrics: readMetrics, failedMetrics: failedMetrics, partialMetric: nil)
                    }
                    let anchor = try #require(AnchorStore.archive(HKQueryAnchor(fromValue: 5 + index + 1)))
                    return .init(outcome: .init(samples: pages[index],
                                                pendingAnchors: [.init(metric: metric, anchorData: anchor)],
                                                isIncremental: true, skippedMetrics: []),
                                 readMetrics: readMetrics, failedMetrics: failedMetrics,
                                 partialMetric: index + 1 < pages.count ? metric : nil)
                }
                let now = Date(timeIntervalSince1970: 1_700_000_000)
                let sample = HealthSample(type: metric.rawValue, category: metric.category.rawValue, value: 42,
                                          stringValue: nil, unit: "count", start: now, end: now,
                                          source: "Test", uuid: "test-sample")
                let anchors: [HealthKitManager.FetchOutcome.PendingAnchor] = readMetrics.contains(metric)
                    ? [.init(metric: metric, anchorData: pendingAnchorData)] : []
                return .init(outcome: .init(samples: hasSamples ? [sample] : [], pendingAnchors: anchors,
                                            isIncremental: true, skippedMetrics: skippedMetrics),
                             readMetrics: readMetrics, failedMetrics: failedMetrics, partialMetric: nil)
            },
            sender: { [unowned self] config, startAuthorization in
                if usesSavedSettings {
                    let sender = BackgroundDelivery.makeSender(config, startAuthorization: startAuthorization)
                    return RoutedSender(sender: sender, attempt: { [weak self] request, _ in
                        guard let self else { return .failure(CancellationError(), .init()) }
                        return await self.attemptPOST(request)
                    })
                }
                return FakeSender { data in
                    let text = String(decoding: data, as: UTF8.self)
                    if let pages = self.pages {
                        let sent = pages.indices.map { "page\($0 + 1)" }.filter { text.contains("\"\($0)-") }
                        #expect(sent.count == 1, "每个请求只带一页")
                        self.sentPages += sent
                    } else {
                        #expect(text.contains("test-sample"))
                    }
                    self.events.append("send")
                    self.onSend?()
                    if self.hang == .network {
                        await self.gate.wait()
                        self.events.append("late-send")
                    }
                    if let error = self.sendError { throw error }
                    if let marker = self.failSendContaining, text.contains(marker) { throw SenderError.httpStatus(413) }
                    return self.receipt
                }
            },
            commit: { [unowned self] outcome, receipt in
                for anchor in outcome.pendingAnchors {
                    background.saveArchivedAnchor(anchor.anchorData, for: anchor.metric)
                }
                settings.lastSendReceipt = receipt
                events.append("commit")
            },
            recordAttempt: { [unowned self] attempt in
                settings.lastSendAttempt = attempt
                events.append("attempt")
            },
            recordRead: { [unowned self] unreadable, date in
                settings.backgroundReadStatus.recordRead(unreadable, at: date)
                reads.append(unreadable)
            },
            report: { [unowned self] notice, isLive, permit in
                if let reportOverride { return await reportOverride(notice, isLive) }
                if hang == .notification {
                    await gate.wait()
                    events.append("late-report")
                }
                await notifications?.report(notice, isLive: isLive, startPermit: permit)
                notices.append(notice)
                events.append("report")
            },
            encode: { [unowned self] samples, includeUUID in
                if hang == .encode {
                    await gate.wait()
                    events.append("late-encode")
                }
                return JSONExporter.encode(ExportDocument(samples: samples, device: .init(model: "Simulator", os: "iOS"),
                                                          range: .init(mode: .incremental, start: nil, end: nil),
                                                          includeUUID: includeUUID))
            },
            device: .init(model: "Simulator", os: "iOS"),
            batchingDelay: batchingDelay,
            deadline: deadline,
            waitForDeadline: { [deadlineControl] instant in try await deadlineControl.wait(until: instant) },
            now: clock.read,
            pageSize: pageSize)

        @discardableResult
        func notify() -> Task<Void, Never>? {
            push.notify { [unowned self] in events.append("complete") }
        }
    }

    /// 后台推送走 HTTPSender，会话是全进程共用、拒绝一切重定向的 backgroundSession，
    /// 并保留后台的 15 秒 / 20 秒时限；手动发送的会话时限不受影响。
    @Test(arguments: ["", "http://192.168.1.2/hook"])
    func backgroundSenderUsesSharedNoRedirectSession(backupEndpoint: String) {
        let config = BackgroundPush.Configuration(metrics: [], endpoint: "https://a.example/hook",
                                                  backupEndpoint: backupEndpoint,
                                                  authorizationHeader: "Bearer t", includeUUID: false)
        let first = BackgroundDelivery.makeSender(config)
        let second = BackgroundDelivery.makeSender(config)
        #expect(first.session === HTTPSender.backgroundSession)
        #expect(second.session === first.session, "每次推送都复用同一个会话")
        #expect(first.endpoint == config.endpoint)
        #expect(first.backupEndpoint == config.backupEndpoint)
        #expect(first.authorizationHeader == config.authorizationHeader)
        #expect(first.session.delegate is NoRedirectDelegate)
        #expect(first.session.configuration.timeoutIntervalForRequest == 15)
        #expect(first.session.configuration.timeoutIntervalForResource == 20)
        #expect(HTTPSender.secureSession !== HTTPSender.backgroundSession)
        #expect(HTTPSender.secureSession.delegate is NoRedirectDelegate)
        #expect(HTTPSender.secureSession.configuration.timeoutIntervalForResource > 20,
                "手动大导出不套用后台短时限")
    }

    /// 后台注册前就用发送器的同一条规则校验地址：http、无主机都不算已配置，不注册监听。
    @Test func backgroundConfigurationRequiresHTTPSEndpoint() throws {
        let suite = "BackgroundPushTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.backgroundPushEnabled = true
        settings.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
        let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
        for bad in ["http://a.example/hook", "https://", "ftp://a.example/x", ""] {
            settings.endpoint = bad
            #expect(delivery.currentConfiguration() == nil, "\(bad) 不应注册后台推送")
        }
        settings.endpoint = " \n https://a.example/hook \t"
        #expect(delivery.currentConfiguration()?.endpoint == "https://a.example/hook")
        #expect(delivery.currentConfiguration()?.backupEndpoint == "")

        settings.backupEndpoint = " \t\n "
        #expect(delivery.currentConfiguration()?.backupEndpoint == "")
        for invalid in ["http://public.example/hook", "https://", "ftp://box.local/hook"] {
            settings.backupEndpoint = invalid
            #expect(delivery.currentConfiguration() == nil)
        }
        for valid in ["https://backup.example/hook", "http://192.168.1.2/hook", "http://box.local/hook"] {
            settings.backupEndpoint = " \t\(valid)\n"
            #expect(delivery.currentConfiguration()?.backupEndpoint == valid)
        }
        settings.endpoint = ""
        #expect(delivery.currentConfiguration() == nil, "备用地址不能替代未配置的主地址")
    }

    /// 后台会话的重定向回调：跨主机 https 与降级到 http 都拿到 nil，不发后续请求。
    @Test func backgroundSessionRefusesRedirects() throws {
        let session = HTTPSender.backgroundSession
        let delegate = try #require(session.delegate as? NoRedirectDelegate)
        let task = session.dataTask(with: URL(string: "https://a.example/hook")!)
        defer { task.cancel() }
        for target in ["https://b.example/steal", "http://a.example/hook"] {
            let resp = HTTPURLResponse(url: URL(string: "https://a.example/hook")!, statusCode: 307,
                                       httpVersion: nil, headerFields: ["Location": target])!
            var followed: URLRequest? = URLRequest(url: URL(string: "https://sentinel.example")!)
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: resp,
                                newRequest: URLRequest(url: URL(string: target)!)) { followed = $0 }
            #expect(followed == nil, "后台推送重定向到 \(target) 不应被跟随")
        }
    }

    private nonisolated struct RoutedSender: ExportSender {
        let sender: HTTPSender
        let attempt: @Sendable (URLRequest, URLSession) async -> POSTOutcome

        func send(_ data: Data) async throws -> SendReceipt {
            try await sender.send(data, attempt: attempt)
        }
    }

    private nonisolated struct FakeSender: ExportSender {
        let operation: @MainActor @Sendable (Data) async throws -> SendReceipt

        func send(_ data: Data) async throws -> SendReceipt {
            try await operation(data)
        }
    }
}

/// 后台分页读取的组页逻辑（不经 HealthKit）：共用页上限、按指标隔离错误、只带读出指标的进度。
nonisolated struct BackgroundPageAssemblyTests {

    typealias Part = HealthKitManager.AnchoredPart

    static func part(_ metric: HealthMetric, count: Int, hasMore: Bool = false) -> Part {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let samples = (0..<count).map { index in
            HealthSample(type: metric.rawValue, category: metric.category.rawValue, value: 1, stringValue: nil,
                         unit: nil, start: base.addingTimeInterval(Double(index * 2 + metric.rawValue.count % 2)),
                         end: base, source: "Test", uuid: "\(metric.rawValue)-\(index)")
        }
        return Part(samples: samples, anchorData: Data(metric.rawValue.utf8), consumed: count, hasMore: hasMore)
    }

    @Test func pageSharesOneBudgetAndStopsAtTheMetricThatFillsIt() async throws {
        let metrics = try ["stepCount", "heartRate", "sleepAnalysis"].map { try #require(HealthMetric(rawValue: $0)) }
        var requested: [String: Int] = [:]
        let page = try await HealthKitManager.assembleBackgroundPage(metrics: metrics, limit: 5) { metric, limit, _ in
            requested[metric.rawValue] = limit
            return metric == metrics[0] ? Self.part(metric, count: 3) : Self.part(metric, count: limit, hasMore: true)
        }
        #expect(requested == ["stepCount": 5, "heartRate": 2])
        #expect(page.readMetrics == Array(metrics.prefix(2)))
        #expect(page.partialMetric == metrics[1])
        #expect(page.unreadMetrics == [metrics[2]])
        #expect(page.hasMore)
        #expect(page.completedMetrics == [metrics[0]])
        #expect(page.outcome.samples.count == 5)
        #expect(page.outcome.samples.map(\.start) == page.outcome.samples.map(\.start).sorted())
        #expect(page.outcome.pendingAnchors.map(\.metric) == Array(metrics.prefix(2)))
    }

    @Test func readErrorIsIsolatedToItsMetric() async throws {
        let metrics = try ["stepCount", "heartRate", "sleepAnalysis", "bodyMass"].map { try #require(HealthMetric(rawValue: $0)) }
        let page = try await HealthKitManager.assembleBackgroundPage(metrics: metrics, limit: 100) { metric, _, _ in
            switch metric.rawValue {
            case "stepCount": throw HKError(.errorDatabaseInaccessible)
            case "heartRate": throw HKError(.errorAuthorizationDenied)
            case "sleepAnalysis": throw URLError(.unknown)
            default: return Self.part(metric, count: 2)
            }
        }
        #expect(page.failedMetrics == [metrics[0], metrics[2]])
        #expect(page.outcome.skippedMetrics == [metrics[1]], "授权未决/被拒按原规则跳过，不算读不出")
        #expect(page.readMetrics == [metrics[3]])
        #expect(page.outcome.pendingAnchors.map(\.metric) == [metrics[3]], "只提交真正读出的指标")
        #expect(!page.hasMore)
    }

    @Test func pageReadPropagatesCancellation() async throws {
        let metric = try #require(HealthMetric(rawValue: "stepCount"))
        await #expect(throws: CancellationError.self) {
            _ = try await HealthKitManager.assembleBackgroundPage(metrics: [metric, metric], limit: 10) { _, _, _ in
                throw CancellationError()
            }
        }
    }
}
