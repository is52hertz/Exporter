//
//  SettingsView.swift
//  Exporter
//
//  配置远程 API endpoint 与可选鉴权头。
//  整页编辑都是草稿，点「完成」才写入；取消或下滑关闭即丢弃。唯一例外：关闭推送立即生效。
//

import SwiftUI
import UIKit

struct SettingsView: View {
    @State private var editor: SettingsEditor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    init(settings: AppSettings) {
        _editor = State(initialValue: SettingsEditor(settings: settings))
    }

    private var settings: AppSettings { editor.settings }
    private var draft: AppSettings.SettingsDraft { editor.draft }
    private var pushEnabled: Bool { editor.pushEnabled }
    private var notificationAuthorization: BackgroundSendNotifications.Authorization? { editor.notificationAuthorization }
    private var isEnablingNotifications: Bool { editor.isEnablingNotifications }

    private var backgroundPushBinding: Binding<Bool> {
        Binding(get: { editor.pushEnabled }, set: { editor.setBackgroundPush($0) })
    }

    private var backgroundNotificationsBinding: Binding<Bool> {
        Binding(get: { editor.notificationsOn }, set: { editor.setNotifications($0) })
    }

    private var successNotificationsBinding: Binding<Bool> {
        Binding(get: { editor.draft.backgroundNotificationMode == .all }, set: { editor.setSuccessNotifications($0) })
    }

    private var shouldRefreshNotificationAuthorization: Bool {
        editor.shouldRefreshNotificationAuthorization(sceneActive: scenePhase == .active)
    }

    @ViewBuilder
    private var backgroundNotificationControls: some View {
        let optedIn = draft.backgroundNotificationMode != .off
        Toggle("推送通知", isOn: backgroundNotificationsBinding)
            .disabled(!optedIn && !isEnablingNotifications
                      && (notificationAuthorization == .denied || editor.notificationEnableTask != nil))
            .accessibilityIdentifier("background-notifications")
        if optedIn {
            Toggle("成功时也通知", isOn: successNotificationsBinding)
                .disabled(notificationAuthorization != .allowed)
                .accessibilityIdentifier("background-notifications-success")
        }
        if isEnablingNotifications {
            Text("正在确认通知权限…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if notificationAuthorization == .denied || (optedIn && notificationAuthorization == .notDetermined) {
            Text("系统设置中已关闭通知，无法弹出提醒。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("background-notifications-permission-status")
            Button("去设置") {
                guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                openURL(url)
            }
            .accessibilityIdentifier("background-notifications-open-settings")
        } else if editor.notificationEnableFailed {
            Text("未能开启通知，请重试。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var backupError: LocalizedStringKey? {
        let backupAddress = draft.connection.trimmedBackupEndpoint
        guard !backupAddress.isEmpty else { return nil }
        guard !draft.connection.trimmedEndpoint.isEmpty else { return "请先填写主地址。" }
        guard draft.connection.validatedBackupURL == nil else { return nil }
        if let url = URL(string: backupAddress), url.scheme?.lowercased() == "http", url.host?.isEmpty == false {
            return "http 只能用于局域网地址（如 192.168.x.x 或 .local）。其他地址请用 https://。"
        }
        return "备用地址不完整，请检查地址是否以 https:// 或 http:// 开头。"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("主地址")
                            .font(.subheadline)
                        TextField("主地址", text: $editor.draft.connection.endpoint, prompt: Text("https://…"))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .accessibilityIdentifier("primary-endpoint")
                    }
                    if !draft.connection.trimmedEndpoint.isEmpty, !draft.connection.hasValidPrimaryEndpoint {
                        Text(HTTPSender.hasEmbeddedCredentials(draft.connection.trimmedEndpoint)
                             ? "地址里不能包含用户名或密码，请把凭据填到 Authorization 头。"
                             : "请输入完整的主地址，以 https:// 开头。")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("备用地址（可选）")
                            .font(.subheadline)
                        TextField("备用地址（可选）", text: $editor.draft.connection.backupEndpoint, prompt: Text("https://… 或局域网 http://…"))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .accessibilityIdentifier("backup-endpoint")
                    }
                    if let backupError {
                        Text(backupError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else if draft.connection.validatedBackupURL?.scheme?.lowercased() == "http" {
                        Label {
                            Text("这个地址不加密。健康数据和 Authorization 头都可能被同一局域网里的其他设备看到，请只在你信任的网络里使用。")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    // 遮挡输入：已保存的值只以圆点显示，重新输入会整体替换。
                    SecureField("Authorization 头（可选）", text: $editor.draft.connection.authorizationHeader)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("authorization-header")
                    switch settings.endpointRecordStatus {
                    case .available:
                        EmptyView()
                    case .loading:
                        Text("正在读取已保存的地址和鉴权信息…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .unavailable:
                        Text("暂时无法读取已保存的地址和鉴权信息（设备锁定时可能读不到），发送已停止。解锁后重新打开设置；填写新地址并点「完成」会替换原配置。")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    case .legacyCorrupt:
                        Text("旧版本保存的地址配置已损坏，无法自动迁移，发送已停止。请重新填写地址和 Authorization 头并点「完成」。")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if settings.endpointSaveFailed {
                        Text("未能保存到钥匙串，原配置保持不变。请解锁设备后重试。")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("远程 API")
                } footer: {
                    Text("主地址留空时，只在本机预览 / 分享。每次发送都先试主地址，仅在连不上时才改发备用地址。两个地址共用同一个 Authorization 头，例如 “Bearer 你的令牌”。")
                }

                Section {
                    Toggle("后台增量推送", isOn: backgroundPushBinding)
                        .disabled(!pushEnabled && !draft.canEnableBackgroundPush)
                        .accessibilityIdentifier("background-push")
                    if pushEnabled {
                        backgroundNotificationControls
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("开启后，健康数据更新时会自动发送所选且已授权的常规样本。首次推送可能包含历史数据；地址未配置或无效时不会推送。推送时机由系统决定。")
                        if settings.backgroundPushNeedsReview && !pushEnabled {
                            Text("后台推送已暂停：无法确认之前保存的数据指标选择。请先在主页核对所选指标，再重新开启。")
                        }
                        if pushEnabled && !settings.backgroundPushEnabled {
                            Text("点「完成」后才会开启推送；点「取消」或下滑关闭不会开启。")
                        }
                        Text("关闭推送立即生效；本页其他更改在点「完成」后生效。")
                        if pushEnabled {
                            Text("打开「推送通知」后，连续两批未确认送达时会在本机提醒。打开「成功时也通知」后，成功也会提醒。通知不显示具体地址或健康数值。")
                        }
                    }
                }

                Section {
                    Stepper(value: $editor.draft.largeExportThresholdDays, in: AppSettings.largeExportThresholdRange) {
                        Text("大导出确认阈值：\(draft.largeExportThresholdDays) 天")
                    }
                    Toggle("样本包含 UUID", isOn: $editor.draft.includeUUID)
                } header: {
                    Text("导出")
                } footer: {
                    Text("导出数据跨度超过该天数时，会先弹出确认，可选择继续全部或仅最近 \(draft.largeExportThresholdDays) 天。UUID 用于接收端精确去重，会显著增大文件。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        editor.cancel()
                        dismiss()
                    }
                    .disabled(editor.isSaving)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        Task { if await editor.save() { dismiss() } }
                    }
                    // 等待通知权限时不能完成，否则会存下旧值并丢掉查询结果；取消与关闭推送不受影响。
                    .disabled(!editor.canSave)
                }
            }
        }
        .task(id: shouldRefreshNotificationAuthorization) {
            await editor.refreshNotificationAuthorization(sceneActive: scenePhase == .active)
        }
        .onChange(of: pushEnabled) { _, enabled in editor.pushEnabledChanged(enabled) }
        .onChange(of: settings.endpointDraft) { editor.endpointRecordChanged() }
        // 钥匙串写入核对期间不能编辑、取消或下滑关闭，结果出来前保持原样。
        .disabled(editor.isSaving)
        .interactiveDismissDisabled(editor.isSaving)
        .onDisappear { editor.cancel() }
    }
}
