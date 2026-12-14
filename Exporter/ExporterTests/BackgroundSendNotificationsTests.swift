import Foundation
import Testing
import UserNotifications
@testable import Exporter

@MainActor
struct BackgroundSendNotificationsTests {
    @Test func testDeliveriesRouteRevocationsToTheFakeCenter() async throws {
        // 守门：测试里构造的 BackgroundDelivery 撤回通知时只到假通知中心，不会去等真实的通知服务。
        let suite = "BackgroundSendNotificationsTests.wiring.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        if !settings.hasEndpoint { settings.endpoint = "https://original.example.test/export" }
        settings.backgroundPushEnabled = true
        let fake = FakeNotificationCenter()
        let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager(), environment: .forTests(fake))
        settings.backgroundPushEnabled = false
        // 撤回在通知通道的后台队列上执行，等它们返回再检查。
        await fake.until("remove:\(BackgroundSendNotifications.successIdentifier)")
        await fake.until("remove:\(BackgroundSendNotifications.failureIdentifier)")
        #expect(fake.removed.sorted() == [BackgroundSendNotifications.successIdentifier,
                                          BackgroundSendNotifications.failureIdentifier].sorted())
        #expect(!fake.removalRanOnMainThread)
        withExtendedLifetime(delivery) {}
    }

    @Test func freshAndPreviouslyInstalledDefaultsDoNotNotify() async {
        let fixture = Fixture()
        #expect(fixture.settings.backgroundNotificationMode == .off)
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        #expect(fixture.authorizationChecks == 0)
        await fixture.settle()
        #expect(fixture.removedNotices == [BackgroundSendNotifications.failureIdentifier])
        #expect(fixture.requests.isEmpty)
    }

    @Test func failuresOnlyAfterTwoUnconfirmedBatchesAndOnlyOnceUntilSuccess() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.isEmpty)
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.map(\.identifier) == [BackgroundSendNotifications.failureIdentifier])
        #expect(fixture.requests.first?.content.interruptionLevel == .active)
        #expect(fixture.requests.first?.content.sound != nil)
        #expect(fixture.requests.first?.content.userInfo.count == 1)
        #expect(fixture.requests.first.flatMap(fixture.revision).flatMap(UUID.init(uuidString:)) != nil)
        let failure = try #require(fixture.requests.first)
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        await fixture.settle()
        #expect(fixture.removedNotices == [BackgroundSendNotifications.failureIdentifier])
        #expect(fixture.presentationOptions(for: failure).isEmpty)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.count == 1)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.count == 2)
    }

    @Test func failureStreakPersistsAcrossRelaunchAndResetsAfterAddressChange() async {
        let old = Fixture()
        old.settings.backgroundNotificationMode = .failures
        await old.notifications.report(.notConfirmed)
        let restored = Fixture(defaults: old.defaults)
        #expect(restored.settings.backgroundNotificationMode == .failures)
        await restored.notifications.report(.notConfirmed)
        #expect(restored.requests.count == 1)
        restored.settings.endpoint = "https://replacement.example.test/export"
        await restored.notifications.report(.notConfirmed)
        #expect(restored.requests.count == 1)
        await restored.notifications.report(.notConfirmed)
        #expect(restored.requests.count == 2)
    }

    @Test func optionalSuccessNoticesContainOnlyCountAndDestinationRole() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        fixture.settings.endpoint = "https://private.example.test"
        fixture.settings.authorizationHeader = "private-test-value"
        await fixture.notifications.report(.success(sampleCount: 42, destination: .backup))
        let request = try #require(fixture.requests.first)
        #expect(request.identifier == BackgroundSendNotifications.successIdentifier)
        #expect(request.trigger == nil)
        #expect(request.content.body.contains(42.formatted()))
        #expect(!request.content.body.contains("private"))
        #expect(request.content.userInfo.count == 1)
        #expect(fixture.revision(request).flatMap(UUID.init(uuidString:)) != nil)
        #expect(request.content.sound == nil)
        #expect(request.content.interruptionLevel == .passive)
        #expect(request.content.threadIdentifier == "exporter.push")
        await fixture.notifications.report(.success(sampleCount: 42, destination: .primary))
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.last?.content.body != request.content.body)
    }

    /// 一轮里主、备用地址都有送达：通知写总数和两处各自的条数，不写地址。
    @Test func splitSuccessNoticeShowsPerDestinationCounts() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        fixture.settings.endpoint = "https://private.example.test"
        await fixture.notifications.report(.splitSuccess(primaryCount: 5000, backupCount: 2))
        let request = try #require(fixture.requests.first)
        #expect(request.identifier == BackgroundSendNotifications.successIdentifier)
        #expect(request.content.body.contains(5002.formatted()))
        #expect(request.content.body.contains(5000.formatted()))
        #expect(request.content.body.contains("主地址"))
        #expect(request.content.body.contains("备用地址"))
        #expect(!request.content.body.contains("private"))
        #expect(request.content.interruptionLevel == .passive)
    }

    // MARK: 本轮有效性（含时钟）复核（Sol 648 · 2）

    /// 权限查询挂起期间时钟过了本轮期限（计时任务没运行，任务没取消、设置版本也没变）：放开后一次也不安排；
    /// 失败没有标记为已通知，下一轮仍有效时照常提醒。
    @Test func expiryDuringPermissionLookupSchedulesNothing() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        let clock = TestClock()
        let deadline = clock.now.advanced(by: .seconds(25))
        let gate = BackgroundPushTests.Gate()
        fixture.authorizationGate = gate
        let report = Task { await fixture.notifications.report(.notConfirmed, isLive: { clock.now < deadline }) }
        await gate.untilWaiting(1)
        clock.advance(by: .seconds(26))
        gate.open()
        await report.value
        #expect(fixture.requests.isEmpty)
        #expect(fixture.settings.backgroundFailureNoticeIsEligible, "没有标记为已通知")

        fixture.authorizationGate = nil
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.map(\.identifier) == [BackgroundSendNotifications.failureIdentifier])
    }

    /// 等上一条同类通知添加完成期间过了期限：不再安排。
    @Test func expiryWhileWaitingForThePreviousAddSchedulesNothing() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        let gate = BackgroundPushTests.Gate()
        fixture.whileScheduling = { await gate.wait() }
        let first = Task { await fixture.notifications.report(.success(sampleCount: 1, destination: .primary)) }
        await gate.untilWaiting(1)
        let clock = TestClock()
        let deadline = clock.now.advanced(by: .seconds(25))
        let second = Task { await fixture.notifications.report(.success(sampleCount: 2, destination: .primary),
                                                             isLive: { clock.now < deadline }) }
        // 第二条已查过权限、正在等第一条添加完成。
        while fixture.authorizationChecks < 2 { await Task.yield() }
        for _ in 0..<5 { await Task.yield() }
        clock.advance(by: .seconds(26))
        fixture.whileScheduling = nil
        gate.open()
        await first.value
        await second.value
        #expect(fixture.requests.count == 1, "第二条在等待后复核时已过期限")
    }

    /// 系统添加挂起，返回时本轮已过期限：按已有规则撤回，失败不标记为已通知，下一轮仍有效时照常提醒。
    @Test func expiryDuringAddRevokesAndKeepsTheFailureUnnotified() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        let clock = TestClock()
        let deadline = clock.now.advanced(by: .seconds(25))
        let gate = BackgroundPushTests.Gate()
        fixture.whileScheduling = { await gate.wait() }
        let report = Task { await fixture.notifications.report(.notConfirmed, isLive: { clock.now < deadline }) }
        await gate.untilWaiting(1)
        clock.advance(by: .seconds(26))
        gate.open()
        await report.value
        fixture.whileScheduling = nil
        await fixture.settle()

        let added = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(fixture.removedNotices.last == BackgroundSendNotifications.failureIdentifier, "撤回")
        #expect(fixture.presentationOptions(for: added).isEmpty, "旧版本不能再显示")
        #expect(fixture.settings.backgroundFailureNoticeIsEligible, "没有标记为已通知")

        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.count == 2, "下一轮仍会提醒")
    }

    @Test func deniedPermissionDoesNotScheduleAndSchedulingCanRetryOnNextFailure() async {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        fixture.authorization = .denied
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.isEmpty)
        fixture.authorization = .allowed
        fixture.failScheduling = true
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.isEmpty)
        fixture.failScheduling = false
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.count == 1)
    }

    @Test func optOutOrDestinationChangeDuringPermissionLookupInvalidatesNotice() async {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        fixture.beforeAuthorizationReturns = {
            // Even toggling back on does not authorize this already obsolete result.
            fixture.settings.backgroundNotificationMode = .off
            fixture.settings.backgroundNotificationMode = .all
        }
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        #expect(fixture.requests.isEmpty)
        fixture.beforeAuthorizationReturns = { fixture.settings.backgroundPushEnabled = false }
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        #expect(fixture.requests.isEmpty)
        fixture.beforeAuthorizationReturns = nil
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.authorizationChecks == 2)
    }

    @Test func changingSuccessPreferenceWhileAddingFailureDoesNotRepeatTheAlert() async {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        fixture.whileScheduling = { fixture.settings.backgroundNotificationMode = .all }
        await fixture.notifications.report(.notConfirmed)
        fixture.whileScheduling = nil
        await fixture.notifications.report(.notConfirmed)
        await fixture.settle()
        #expect(fixture.requests.map(\.identifier) == [BackgroundSendNotifications.failureIdentifier])
        #expect(fixture.removedNotices.isEmpty)
    }

    @Test func optingOutWhileAddingSuccessWithdrawsTheRequest() async {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        fixture.whileScheduling = { fixture.settings.backgroundNotificationMode = .failures }
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        fixture.whileScheduling = nil
        await fixture.settle()
        #expect(fixture.requests.map(\.identifier) == [BackgroundSendNotifications.successIdentifier])
        // 添加还没回调时退出：先尽力撤一次，排队的撤回仍在这次添加返回之后执行；
        // 成功前先撤回旧的失败通知（另一条通道）。
        #expect(fixture.center.events(for: BackgroundSendNotifications.successIdentifier)
                == ["add", "remove-start", "remove", "remove-start", "remove"])
        #expect(fixture.center.events(for: BackgroundSendNotifications.failureIdentifier) == ["remove-start", "remove"])
        #expect(fixture.requests.allSatisfy { fixture.presentationOptions(for: $0).isEmpty })
    }

    @Test func settingsRevokeBothKindsAfterSchedulingHasReturned() async throws {
        for change in Revocation.allCases {
            let fixture = Fixture()
            fixture.settings.backgroundNotificationMode = .all
            await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
            await fixture.notifications.report(.notConfirmed)
            await fixture.notifications.report(.notConfirmed)
            let success = try #require(fixture.requests.first)
            let failure = try #require(fixture.requests.last)
            #expect(fixture.presentationOptions(for: success) == [.list])
            #expect(fixture.presentationOptions(for: failure) == [.banner, .list, .sound])
            await fixture.settle()
            fixture.center.clearEvents()

            let restore = change.apply(to: fixture.settings)
            await fixture.settle()
            #expect(fixture.removedNotices.sorted() == [success.identifier, failure.identifier].sorted(), "\(change)")
            #expect(fixture.presentationOptions(for: success).isEmpty, "\(change)")
            #expect(fixture.presentationOptions(for: failure).isEmpty, "\(change)")

            // Simulate queued delegate callbacks even after the original settings are restored.
            restore()
            #expect(fixture.presentationOptions(for: success).isEmpty, "\(change)")
            #expect(fixture.presentationOptions(for: failure).isEmpty, "\(change)")
            await fixture.notifications.report(.notConfirmed)
            #expect(fixture.requests.isEmpty, "\(change)")
            await fixture.notifications.report(.notConfirmed)
            let current = try #require(fixture.requests.last)
            #expect(fixture.requests.count == 1, "\(change)")
            #expect(fixture.presentationOptions(for: current) == [.banner, .list, .sound], "\(change)")
        }
    }

    @Test func successOptOutAfterSchedulingLeavesFailureCurrent() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        let success = try #require(fixture.requests.first)
        let failure = try #require(fixture.requests.last)
        await fixture.settle()
        fixture.center.clearEvents()

        fixture.settings.backgroundNotificationMode = .failures
        #expect(fixture.presentationOptions(for: success).isEmpty)
        #expect(fixture.presentationOptions(for: failure) == [.banner, .list, .sound])
        fixture.settings.backgroundNotificationMode = .all
        await fixture.settle()
        #expect(fixture.removedNotices == [success.identifier])
        #expect(fixture.presentationOptions(for: success).isEmpty)
        #expect(fixture.presentationOptions(for: failure) == [.banner, .list, .sound])
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.isEmpty)
    }

    @Test func afterRelaunchOnlyCurrentRevisionCanPresent() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        let old = try #require(fixture.requests.first)
        fixture.settings.authorizationHeader = "replacement-auth"
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        let current = try #require(fixture.requests.last)
        let restored = Fixture(defaults: fixture.defaults)
        #expect(restored.presentationOptions(for: old).isEmpty)
        #expect(restored.presentationOptions(for: current) == [.list])
        #expect(BackgroundSendNotifications.presentationOptions(for: current.identifier, revision: nil,
                                                                settings: restored.settings).isEmpty)
    }

    @Test func recoveryDuringFailureAddWithdrawsTheOldFailureAndKeepsNextStreakEligible() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        fixture.whileScheduling = { [unowned fixture] in
            await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        }
        await fixture.notifications.report(.notConfirmed)
        fixture.whileScheduling = nil
        let old = try #require(fixture.requests.first)
        await fixture.settle()
        // 添加还没回调时恢复：先尽力撤一次，排入的撤回在这次添加返回之后再执行一次。
        #expect(fixture.removedNotices == [old.identifier, old.identifier])
        #expect(fixture.presentationOptions(for: old).isEmpty)
        await fixture.notifications.report(.notConfirmed)
        #expect(fixture.requests.count == 1)
        await fixture.notifications.report(.notConfirmed)
        let replacement = try #require(fixture.requests.last)
        #expect(fixture.requests.count == 2)
        #expect(fixture.presentationOptions(for: replacement) == [.banner, .list, .sound])
        #expect(fixture.presentationOptions(for: old).isEmpty)
    }

    @Test func obsoleteInFlightAddCannotRemoveTheReplacementWithTheSameIdentifier() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        await fixture.notifications.report(.notConfirmed)
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        fixture.whileScheduling = {
            signalStart.yield(())
            for await _ in release { break }
        }
        let staleReport = Task { await fixture.notifications.report(.notConfirmed) }
        var startEvents = started.makeAsyncIterator()
        _ = await startEvents.next()
        fixture.whileScheduling = nil
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        await fixture.notifications.report(.notConfirmed)

        let (authorized, signalAuthorization) = AsyncStream<Void>.makeStream()
        fixture.beforeAuthorizationReturns = { _ = signalAuthorization.yield(()) }
        let currentReport = Task { await fixture.notifications.report(.notConfirmed) }
        var authorizationEvents = authorized.makeAsyncIterator()
        _ = await authorizationEvents.next()
        #expect(fixture.requests.count == 1)
        signalRelease.yield(())
        await staleReport.value
        await currentReport.value

        let old = try #require(fixture.requests.first)
        let current = try #require(fixture.requests.last)
        #expect(fixture.requests.count == 2)
        #expect(fixture.removedNotices == [old.identifier, old.identifier])
        #expect(fixture.center.events(for: old.identifier)
                == ["add", "remove-start", "remove", "remove-start", "remove", "add"])
        #expect(fixture.presentationOptions(for: old).isEmpty)
        #expect(fixture.presentationOptions(for: current) == [.banner, .list, .sound])
    }

    /// 通知服务很慢：关闭推送仍立即生效，旧通知立即作废，系统撤回在后台队列上排队执行，不占主线程。
    @Test func turningPushOffWithAHungRemovalReturnsAtOnceAndStillRevokesOffTheMainThread() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .all
        await fixture.notifications.report(.success(sampleCount: 3, destination: .primary))
        await fixture.notifications.report(.notConfirmed)
        await fixture.notifications.report(.notConfirmed)
        let success = try #require(fixture.requests.first)
        let failure = try #require(fixture.requests.last)
        await fixture.settle()
        fixture.center.clearEvents()
        fixture.center.holdRemovals()
        defer { fixture.center.releaseRemovals() }

        // 设置页关闭推送的同一路径：卡住的撤回若在主线程执行，这里要等到撤回返回才继续。
        var draft = fixture.settings.makeSettingsDraft()
        fixture.settings.setBackgroundPush(false, in: &draft)
        #expect(!fixture.settings.backgroundPushEnabled)
        #expect(fixture.presentationOptions(for: success).isEmpty, "版本号同步作废")
        #expect(fixture.presentationOptions(for: failure).isEmpty)
        await fixture.center.until("remove-start:\(success.identifier)")
        await fixture.center.until("remove-start:\(failure.identifier)")
        #expect(fixture.removedNotices.isEmpty, "撤回仍卡着，主线程已经返回")
        #expect(!fixture.center.removalRanOnMainThread)

        fixture.center.releaseRemovals()
        await fixture.settle()
        #expect(fixture.removedNotices.sorted() == [success.identifier, failure.identifier].sorted())
        #expect(!fixture.center.removalRanOnMainThread)
    }

    /// 关掉再打开推送，撤回卡住期间产生的失败通知要等这次撤回返回之后才添加，不会被它删掉。
    @Test func pushOffThenOnThenAFailureNoticeAddsOnlyAfterTheHungRemovalReturns() async throws {
        let fixture = Fixture()
        fixture.settings.backgroundNotificationMode = .failures
        _ = fixture.notifications
        fixture.center.holdRemovals()
        defer { fixture.center.releaseRemovals() }
        fixture.settings.backgroundPushEnabled = false
        fixture.settings.backgroundPushEnabled = true
        await fixture.center.until("remove-start:\(BackgroundSendNotifications.failureIdentifier)")

        await fixture.notifications.report(.notConfirmed)
        let report = Task { await fixture.notifications.report(.notConfirmed) }
        await fixture.center.until("authorization")
        for _ in 0..<10 { await Task.yield() }
        #expect(fixture.requests.isEmpty, "撤回返回之前不添加同一 identifier 的通知")

        fixture.center.releaseRemovals()
        await report.value
        let current = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(fixture.center.events(for: BackgroundSendNotifications.failureIdentifier)
                == ["remove-start", "remove", "add"])
        #expect(fixture.presentationOptions(for: current) == [.banner, .list, .sound])
        #expect(!fixture.settings.backgroundFailureNoticeIsEligible, "添加成功才记为已通知")
    }

    private enum Revocation: CaseIterable {
        case push, master, primaryEndpoint, backupEndpoint, authorization, metrics, uuid

        @MainActor
        func apply(to settings: AppSettings) -> @MainActor () -> Void {
            let original = settings.endpointDraft
            switch self {
            case .push:
                settings.backgroundPushEnabled = false
                return { settings.backgroundPushEnabled = true }
            case .master:
                settings.backgroundNotificationMode = .off
                return { settings.backgroundNotificationMode = .all }
            case .primaryEndpoint, .backupEndpoint, .authorization:
                var draft = original
                switch self {
                case .primaryEndpoint: draft.endpoint = "https://replacement.example.test/export"
                case .backupEndpoint: draft.backupEndpoint = "http://192.168.1.7/export"
                case .authorization: draft.authorizationHeader = "replacement-auth"
                default: break
                }
                #expect(settings.applyEndpointDraftSynchronously(draft))
                return { _ = settings.applyEndpointDraftSynchronously(original) }
            case .metrics:
                let metrics = settings.selectedMetrics
                settings.selectedMetrics = []
                return { settings.selectedMetrics = metrics }
            case .uuid:
                settings.includeUUID.toggle()
                return { settings.includeUUID.toggle() }
            }
        }
    }

    @MainActor
    private final class Fixture {
        let defaults: UserDefaults
        let settings: AppSettings
        let center = FakeNotificationCenter()
        var authorization: BackgroundSendNotifications.Authorization {
            get { center.authorization }
            set { center.authorization = newValue }
        }
        var authorizationChecks: Int { center.authorizationChecks }
        var failScheduling: Bool {
            get { center.failAdds }
            set { center.failAdds = newValue }
        }
        var beforeAuthorizationReturns: (() -> Void)?
        /// 非 nil 时权限查询挂在这个闸门上。
        var authorizationGate: BackgroundPushTests.Gate?
        var requests: [UNNotificationRequest] { center.scheduled }
        var removedNotices: [String] { center.removed }
        var whileScheduling: (@MainActor () async -> Void)?

        lazy var notifications = BackgroundSendNotifications(settings: settings, center: center.center,
                                                             beforeStartingAdd: center.beforeStartingAdd)

        /// 等排入的系统撤回 / 添加都结束（撤回在后台队列上执行，不再随设置改动同步完成）。
        func settle() async {
            await notifications.noticeCallsFinished()
        }

        init(defaults: UserDefaults? = nil) {
            self.defaults = defaults ?? UserDefaults(suiteName: "BackgroundSendNotificationsTests.\(UUID())")!
            settings = AppSettings(defaults: self.defaults)
            if !settings.hasEndpoint { settings.endpoint = "https://original.example.test/export" }
            settings.backgroundPushEnabled = true
            center.authorization = .allowed
            center.onAuthorization = { [weak self] in
                await self?.authorizationGate?.wait()
                self?.beforeAuthorizationReturns?()
            }
            center.onAdd = { [weak self] _ in await self?.whileScheduling?() }
        }

        func presentationOptions(for request: UNNotificationRequest) -> UNNotificationPresentationOptions {
            BackgroundSendNotifications.presentationOptions(for: request.identifier, revision: revision(request), settings: settings)
        }

        func revision(_ request: UNNotificationRequest) -> String? {
            BackgroundSendNotifications.revision(in: request)
        }
    }
}
