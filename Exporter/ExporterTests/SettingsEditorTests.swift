import Foundation
import Testing
@testable import Exporter

/// 设置页等待通知权限时：开关已显示为开，「完成」须禁用；取消与关闭推送照常生效。
@MainActor
struct SettingsEditorTests {
    /// 权限查询一直挂起，直到测试手动返回结果。
    @MainActor
    private final class DelayedPermissions {
        private var pendingStatus: [CheckedContinuation<SettingsEditor.Authorization, Never>] = []
        private(set) var requests = 0

        var permissions: SettingsEditor.NotificationPermissions {
            .init(status: { [unowned self] in
                await withCheckedContinuation { continuation in
                    MainActor.assumeIsolated { self.pendingStatus.append(continuation) }
                }
            }, request: { [unowned self] in
                requests += 1
                return true
            }, isAppActive: { true })
        }

        func waitForQuery() async {
            while pendingStatus.isEmpty { await Task.yield() }
        }

        func resume(_ authorization: SettingsEditor.Authorization) {
            pendingStatus.removeFirst().resume(returning: authorization)
        }
    }

    private static let saved = AppSettings.EndpointDraft(endpoint: "https://saved.test/hook", backupEndpoint: "",
                                                         authorizationHeader: "")

    @Test func doneIsDisabledWhileWaitingAndSavesTheAllowedResult() async throws {
        try await withSettings { settings, defaults in
            let fake = DelayedPermissions()
            let editor = SettingsEditor(settings: settings, permissions: fake.permissions)
            try await expectPendingQuery(editor, fake, settings)

            let task = try #require(editor.notificationEnableTask)
            fake.resume(.allowed)
            await task.value

            #expect(!editor.isEnablingNotifications)
            #expect(editor.draft.backgroundNotificationMode == .failures)
            #expect(editor.canSave)
            #expect(await editor.save())
            #expect(settings.backgroundNotificationMode == .failures)
            #expect(AppSettings(defaults: defaults).backgroundNotificationMode == .failures)
        }
    }

    @Test func undeterminedPermissionPromptsOnceThenSavesTheResult() async throws {
        try await withSettings { settings, _ in
            let fake = DelayedPermissions()
            let editor = SettingsEditor(settings: settings, permissions: fake.permissions)
            try await expectPendingQuery(editor, fake, settings)

            let task = try #require(editor.notificationEnableTask)
            fake.resume(.notDetermined)
            await fake.waitForQuery()
            #expect(fake.requests == 1)
            #expect(!editor.canSave, "请求授权后的再次查询仍在等待")
            fake.resume(.allowed)
            await task.value

            #expect(editor.draft.backgroundNotificationMode == .failures)
            #expect(await editor.save())
            #expect(settings.backgroundNotificationMode == .failures)
        }
    }

    @Test func deniedResultReEnablesDoneWithoutOptingIn() async throws {
        try await withSettings { settings, defaults in
            let fake = DelayedPermissions()
            let editor = SettingsEditor(settings: settings, permissions: fake.permissions)
            try await expectPendingQuery(editor, fake, settings)

            let task = try #require(editor.notificationEnableTask)
            fake.resume(.denied)
            await task.value

            #expect(editor.notificationAuthorization == .denied)
            #expect(!editor.notificationsOn)
            #expect(!editor.notificationEnableFailed)
            #expect(editor.canSave)
            #expect(await editor.save())
            #expect(settings.backgroundNotificationMode == .off)
            #expect(AppSettings(defaults: defaults).backgroundNotificationMode == .off)
        }
    }

    @Test func cancelWhileWaitingSavesNothingEvenIfPermissionArrivesLater() async throws {
        try await withSettings { settings, defaults in
            let fake = DelayedPermissions()
            let editor = SettingsEditor(settings: settings, permissions: fake.permissions)
            try await expectPendingQuery(editor, fake, settings)

            let task = try #require(editor.notificationEnableTask)
            editor.cancel()  // 「取消」在等待期间仍可用
            #expect(!editor.isEnablingNotifications)
            fake.resume(.allowed)
            await task.value

            #expect(editor.draft.backgroundNotificationMode == .off)
            #expect(settings.backgroundNotificationMode == .off)
            #expect(settings.backgroundPushEnabled)
            let relaunched = AppSettings(defaults: defaults)
            #expect(relaunched.backgroundNotificationMode == .off)
            #expect(relaunched.backgroundPushEnabled)
        }
    }

    @Test func turningPushOffWhileWaitingIsImmediateAndDropsTheResult() async throws {
        try await withSettings { settings, defaults in
            let fake = DelayedPermissions()
            let editor = SettingsEditor(settings: settings, permissions: fake.permissions)
            try await expectPendingQuery(editor, fake, settings)

            let task = try #require(editor.notificationEnableTask)
            editor.setBackgroundPush(false)
            #expect(!settings.backgroundPushEnabled, "关闭推送在等待期间也立即生效")
            #expect(!AppSettings(defaults: defaults).backgroundPushEnabled)
            #expect(editor.canSave)
            fake.resume(.allowed)
            await task.value

            #expect(editor.draft.backgroundNotificationMode == .off)
            #expect(await editor.save())
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.backgroundNotificationMode == .off)
        }
    }

    // MARK: Helpers

    /// 打开「推送通知」并停在权限查询上：开关显示为开，「完成」不可用且不写入。
    private func expectPendingQuery(_ editor: SettingsEditor, _ fake: DelayedPermissions,
                                    _ settings: AppSettings) async throws {
        #expect(editor.canSave)
        editor.setNotifications(true)
        await fake.waitForQuery()
        #expect(editor.isEnablingNotifications)
        #expect(editor.notificationsOn)
        #expect(!editor.canSave)
        #expect(await editor.save() == false)
        #expect(settings.backgroundNotificationMode == .off)
    }

    private func withSettings(_ body: (AppSettings, UserDefaults) async throws -> Void) async throws {
        let suite = "SettingsEditorTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.applyEndpointDraftSynchronously(Self.saved))
        settings.setBackgroundPushEnabled(true, with: Self.saved)
        #expect(settings.backgroundPushEnabled)
        try await body(settings, defaults)
    }
}
