//
//  SettingsEditor.swift
//  Exporter
//
//  设置页的编辑状态：整页草稿 + 通知权限查询。
//  从 SettingsView 抽出，权限查询可注入，便于用延迟返回的假实现测试。
//

import Foundation
import UIKit

@MainActor
@Observable
final class SettingsEditor {
    typealias Authorization = BackgroundSendNotifications.Authorization

    /// 通知权限的查询、请求与前台判断；测试注入延迟返回的假实现。
    struct NotificationPermissions {
        var status: @MainActor () async -> Authorization
        var request: @MainActor () async throws -> Bool
        var isAppActive: @MainActor () -> Bool

        static let system = NotificationPermissions(
            status: { await BackgroundSendNotifications.authorizationStatus() },
            request: { try await BackgroundSendNotifications.requestAuthorization() },
            isAppActive: { UIApplication.shared.applicationState == .active })
    }

    let settings: AppSettings
    var draft: AppSettings.SettingsDraft
    private(set) var notificationAuthorization: Authorization?
    private(set) var notificationEnableTask: Task<Void, Never>?
    private(set) var isEnablingNotifications = false
    private(set) var notificationEnableFailed = false
    /// 正在把地址写入钥匙串并核对；期间整页不可编辑，也不能取消。
    private(set) var isSaving = false
    @ObservationIgnored private var lastNotificationEnableAttempt: UUID?
    @ObservationIgnored private let permissions: NotificationPermissions

    /// 默认参数在非隔离上下文求值，不能直接写 `.system`；传 nil 即用系统实现。
    init(settings: AppSettings, permissions: NotificationPermissions? = nil) {
        self.settings = settings
        self.permissions = permissions ?? .system
        draft = settings.makeSettingsDraft()
    }

    /// 点「完成」后推送是否开启（含本次暂存的开启）。
    var pushEnabled: Bool { settings.backgroundPushEnabled(applying: draft) }

    /// 地址有效且没有正在等待的通知权限查询时才能「完成」：
    /// 等待期间开关已显示为开，此时保存会存下旧值并丢掉查询结果。
    /// 钥匙串读取或保存进行中也不能「完成」。
    var canSave: Bool {
        draft.connection.isValid && !isEnablingNotifications && !isSaving && settings.canSaveEndpoint
    }

    func setBackgroundPush(_ enabled: Bool) {
        if !enabled {
            cancelNotificationEnable()
            notificationEnableFailed = false
        }
        settings.setBackgroundPush(enabled, in: &draft)
    }

    var notificationsOn: Bool { isEnablingNotifications || draft.backgroundNotificationMode != .off }

    func setNotifications(_ enabled: Bool) {
        if enabled {
            enableBackgroundNotifications()
        } else {
            cancelNotificationEnable()
            notificationEnableFailed = false
            draft.backgroundNotificationMode = .off
        }
    }

    func setSuccessNotifications(_ enabled: Bool) {
        guard pushEnabled, notificationAuthorization == .allowed,
              draft.backgroundNotificationMode != .off else { return }
        draft.backgroundNotificationMode = enabled ? .all : .failures
    }

    /// 「完成」：写入草稿；等待通知权限时不保存。钥匙串写入在后台执行，完成前不能再次保存。
    @discardableResult
    func save() async -> Bool {
        guard canSave else { return false }
        isSaving = true
        defer { isSaving = false }
        guard await settings.applySettingsDraft(draft) else { return false }
        cancelNotificationEnable()
        return true
    }

    /// 设置页打开期间钥匙串记录读取完成：用户没改过地址时显示刚读出的配置。
    func endpointRecordChanged() {
        settings.refreshSavedConnection(in: &draft)
    }

    /// 「取消」/ 下滑关闭：不写入任何项，只停掉等待中的查询。
    func cancel() {
        cancelNotificationEnable()
    }

    func pushEnabledChanged(_ enabled: Bool) {
        if !enabled {
            cancelNotificationEnable()
            notificationEnableFailed = false
        }
    }

    private func enableBackgroundNotifications() {
        guard pushEnabled, notificationEnableTask == nil,
              notificationAuthorization != .denied, draft.backgroundNotificationMode == .off else { return }
        lastNotificationEnableAttempt = UUID()
        notificationEnableFailed = false
        isEnablingNotifications = true
        notificationEnableTask = Task { @MainActor in
            defer {
                isEnablingNotifications = false
                notificationEnableTask = nil
            }

            var authorization = await permissions.status()
            var granted = authorization == .allowed
            // A delayed lookup must not prompt after cancellation or after the app leaves the foreground.
            if authorization == .notDetermined, !Task.isCancelled,
               pushEnabled, permissions.isAppActive() {
                granted = (try? await permissions.request()) == true
                authorization = await permissions.status()
            }
            notificationAuthorization = authorization
            guard !Task.isCancelled, pushEnabled,
                  draft.backgroundNotificationMode == .off else { return }

            if granted, authorization == .allowed {
                draft.backgroundNotificationMode = .failures
            } else {
                notificationEnableFailed = authorization != .denied
            }
        }
    }

    private func cancelNotificationEnable() {
        // Keep the task in its slot until it returns: cancellation cannot dismiss an iOS prompt.
        notificationEnableTask?.cancel()
        isEnablingNotifications = false
    }

    func shouldRefreshNotificationAuthorization(sceneActive: Bool) -> Bool {
        sceneActive && pushEnabled && notificationEnableTask == nil
    }

    func refreshNotificationAuthorization(sceneActive: Bool) async {
        guard shouldRefreshNotificationAuthorization(sceneActive: sceneActive) else { return }
        let attempt = lastNotificationEnableAttempt
        let authorization = await permissions.status()
        // A lookup started before a toggle action must not overwrite that action's result.
        guard !Task.isCancelled, pushEnabled,
              lastNotificationEnableAttempt == attempt else { return }
        notificationAuthorization = authorization
        if authorization == .denied {
            notificationEnableFailed = false
        }
    }
}
