import Foundation
import Observation
import Testing
@testable import Exporter

/// 设置页草稿：开启推送只在「完成」时生效；取消 / 下滑关闭不写入；关闭推送立即生效。
@MainActor
struct SettingsDraftTests {
    @MainActor
    private final class ObservationProbe {
        var changed = false
    }

    nonisolated enum Dismissal: String, CaseIterable, Sendable {
        case cancel, swipeDown
    }

    private static let saved = AppSettings.EndpointDraft(endpoint: "https://saved.test/hook", backupEndpoint: "",
                                                         authorizationHeader: "Bearer saved-test-value")

    /// 「取消」和下滑关闭都只是丢弃草稿（设置页消失时不写入任何项），后台配置不变。
    @Test(arguments: Dismissal.allCases)
    func dismissingWithoutDoneNeverEnablesPush(_ dismissal: Dismissal) async throws {
        try await withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
            #expect(settings.applyEndpointDraftSynchronously(Self.saved))
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            #expect(delivery.currentConfiguration() == nil)
            let reconfigured = trackReconfiguration(delivery)

            var draft = settings.makeSettingsDraft()
            settings.setBackgroundPush(true, in: &draft)
            #expect(settings.backgroundPushEnabled(applying: draft))
            draft.backgroundNotificationMode = .all
            draft.largeExportThresholdDays = 9
            draft.includeUUID = false
            draft.connection.authorizationHeader = "Bearer discarded-test-value"
            // 暂存期间不写入、不触发后台重新配置。
            #expect(!settings.backgroundPushEnabled)
            #expect(!reconfigured.changed)

            // 取消 / 下滑：不调用 applySettingsDraft，草稿随设置页一起丢弃。
            #expect(!reconfigured.changed, "\(dismissal.rawValue) 不应触发后台重新配置")
            #expect(delivery.currentConfiguration() == nil)
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.backgroundNotificationMode == .off)
            #expect(settings.largeExportThresholdDays == 3)
            #expect(settings.includeUUID, "UUID 默认开，丢弃的草稿不能把它关掉")
            #expect(settings.endpointDraft == Self.saved)

            // 重启后仍未开启，后台不注册推送。
            let relaunched = AppSettings(defaults: defaults)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(BackgroundDelivery(settings: relaunched, health: HealthKitManager()).currentConfiguration() == nil)
        }
    }

    @Test func doneEnablesPushTogetherWithTheAddressAndOtherEdits() async throws {
        try await withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            let reconfigured = trackReconfiguration(delivery)

            var draft = settings.makeSettingsDraft()
            settings.setBackgroundPush(true, in: &draft)
            #expect(!settings.backgroundPushEnabled(applying: draft), "无有效主地址时不能暂存开启")
            draft.connection = Self.saved
            settings.setBackgroundPush(true, in: &draft)
            #expect(settings.backgroundPushEnabled(applying: draft))
            draft.backgroundNotificationMode = .failures
            draft.largeExportThresholdDays = 9
            draft.includeUUID = false
            #expect(!settings.backgroundPushEnabled)
            #expect(!reconfigured.changed)

            #expect(await settings.applySettingsDraft(draft))
            #expect(reconfigured.changed)
            #expect(settings.backgroundPushEnabled)
            #expect(settings.endpointDraft == Self.saved)
            #expect(delivery.currentConfiguration()?.endpoint == "https://saved.test/hook")
            #expect(delivery.currentConfiguration()?.includeUUID == false)

            let relaunched = AppSettings(defaults: defaults)
            #expect(relaunched.backgroundPushEnabled)
            #expect(relaunched.backgroundNotificationMode == .failures)
            #expect(relaunched.largeExportThresholdDays == 9)
            #expect(!relaunched.includeUUID, "点「完成」存下的关闭在重启后保留")
        }
    }

    @Test func turningPushOffIsImmediateAndCancelOrDoneNeverRestoresIt() async throws {
        for finish in ["cancel", "done", "reenableThenCancel"] {
            try await withDefaults { defaults in
                let settings = AppSettings(defaults: defaults)
                settings.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
                #expect(settings.applyEndpointDraftSynchronously(Self.saved))
                settings.setBackgroundPushEnabled(true, with: Self.saved)
                let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
                #expect(delivery.currentConfiguration() != nil)

                var draft = settings.makeSettingsDraft()
                settings.setBackgroundPush(false, in: &draft)
                #expect(!settings.backgroundPushEnabled, "关闭应立即生效")
                #expect(!AppSettings(defaults: defaults).backgroundPushEnabled)
                #expect(delivery.currentConfiguration() == nil)

                switch finish {
                case "done":
                    #expect(await settings.applySettingsDraft(draft))
                case "reenableThenCancel":
                    settings.setBackgroundPush(true, in: &draft)
                    #expect(settings.backgroundPushEnabled(applying: draft))
                default:
                    break
                }
                #expect(!settings.backgroundPushEnabled, "\(finish) 后仍应关闭")
                #expect(!AppSettings(defaults: defaults).backgroundPushEnabled)
            }
        }
    }

    @Test func doneDoesNotEnableWithoutAUsableAddressOrRestoreAnExternalDisable() async throws {
        try await withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            #expect(settings.applyEndpointDraftSynchronously(Self.saved))

            // 暂存开启后把主地址清空（仅本机）：完成保存地址，但不开启推送。
            var draft = settings.makeSettingsDraft()
            settings.setBackgroundPush(true, in: &draft)
            draft.connection.endpoint = ""
            #expect(!settings.backgroundPushEnabled(applying: draft))
            #expect(await settings.applySettingsDraft(draft))
            #expect(!settings.backgroundPushEnabled)
            #expect(!settings.hasEndpoint)

            // 打开设置时推送已开，期间被其他途径关闭：完成不会替用户重新开启。
            #expect(settings.applyEndpointDraftSynchronously(Self.saved))
            settings.setBackgroundPushEnabled(true, with: Self.saved)
            let untouched = settings.makeSettingsDraft()
            settings.backgroundPushEnabled = false
            #expect(await settings.applySettingsDraft(untouched))
            #expect(!settings.backgroundPushEnabled)
        }
    }

    // MARK: 所选指标的读取

    @Test func freshInstallSelectsAllWithoutPausingAndPersistsTheSelection() async throws {
        try await withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            #expect(settings.selectedMetrics == Set(HealthMetric.registered))
            #expect(!settings.backgroundPushEnabled)
            #expect(!settings.backgroundPushNeedsReview)
            #expect(Set(defaults.stringArray(forKey: "settings.selectedMetrics") ?? []).count == HealthMetric.registered.count)

            // 之后开启推送并重启：已有显式选择，不会被当作旧版暂停。
            #expect(settings.applyEndpointDraftSynchronously(Self.saved))
            settings.setBackgroundPushEnabled(true, with: Self.saved)
            let relaunched = AppSettings(defaults: defaults)
            #expect(relaunched.backgroundPushEnabled)
            #expect(!relaunched.backgroundPushNeedsReview)
        }
    }

    /// 首次升级：旧版开了推送但从未保存选择（缺键），无法确认原范围，暂停推送并要求复核。
    @Test func upgradeWithoutSavedSelectionPausesPushUntilReenabled() async throws {
        try await withDefaults { defaults in
            defaults.set(["settings.endpoint": "https://saved.test/hook", "settings.backupEndpoint": "",
                          "settings.authHeader": ""], forKey: "settings.endpointConfiguration")
            defaults.set(true, forKey: "settings.backgroundPushEnabled")

            let settings = AppSettings(defaults: defaults)
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.backgroundPushNeedsReview)
            #expect(settings.selectedMetrics == Set(HealthMetric.registered))
            #expect(BackgroundDelivery(settings: settings, health: HealthKitManager()).currentConfiguration() == nil)

            // 重启：仍暂停、仍需复核，选择不变。
            let relaunched = AppSettings(defaults: defaults)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(relaunched.backgroundPushNeedsReview)
            #expect(relaunched.selectedMetrics == settings.selectedMetrics)

            // 用户复核后在设置里重新开启：提示清除，重启后保持开启。
            relaunched.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
            var draft = relaunched.makeSettingsDraft()
            relaunched.setBackgroundPush(true, in: &draft)
            #expect(await relaunched.applySettingsDraft(draft))
            #expect(relaunched.backgroundPushEnabled)
            #expect(!relaunched.backgroundPushNeedsReview)
            let again = AppSettings(defaults: defaults)
            #expect(again.backgroundPushEnabled)
            #expect(!again.backgroundPushNeedsReview)
            #expect(again.selectedMetrics == relaunched.selectedMetrics)
        }
    }

    /// 写回选择后、关闭推送前被杀：「需复核」已落盘、推送开关仍为开、选择已写回。
    /// 重启后不得恢复推送，用户仍看到复核提示。
    @Test func interruptedPauseNeverResumesPushOnRelaunch() async throws {
        try await withDefaults { defaults in
            defaults.set(["settings.endpoint": "https://saved.test/hook", "settings.backupEndpoint": "",
                          "settings.authHeader": ""], forKey: "settings.endpointConfiguration")
            defaults.set(true, forKey: "settings.backgroundPushEnabled")
            defaults.set(true, forKey: "settings.backgroundPushNeedsReview")
            defaults.set(HealthMetric.registered.map(\.rawValue), forKey: "settings.selectedMetrics")

            let settings = AppSettings(defaults: defaults)
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.backgroundPushNeedsReview)
            #expect(!defaults.bool(forKey: "settings.backgroundPushEnabled"))
            #expect(BackgroundDelivery(settings: settings, health: HealthKitManager()).currentConfiguration() == nil)

            let relaunched = AppSettings(defaults: defaults)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(relaunched.backgroundPushNeedsReview)
            #expect(BackgroundDelivery(settings: relaunched, health: HealthKitManager()).currentConfiguration() == nil)
        }
    }

    /// 较早中断：只写了「需复核」，缺键或损坏值仍在、推送仍开。重启继续暂停并完成写回。
    @Test func pauseInterruptedBeforeWriteBackStaysPaused() async throws {
        let stored: [Any?] = [nil, ["stepCount", 42] as [Any]]
        for value in stored {
            try await withDefaults { defaults in
                defaults.set(true, forKey: "settings.backgroundPushEnabled")
                defaults.set(true, forKey: "settings.backgroundPushNeedsReview")
                if let value { defaults.set(value, forKey: "settings.selectedMetrics") }

                let settings = AppSettings(defaults: defaults)
                #expect(!settings.backgroundPushEnabled)
                #expect(settings.backgroundPushNeedsReview)
                #expect(defaults.stringArray(forKey: "settings.selectedMetrics") != nil)
                let relaunched = AppSettings(defaults: defaults)
                #expect(!relaunched.backgroundPushEnabled)
                #expect(relaunched.backgroundPushNeedsReview)
            }
        }
    }

    @Test func missingSelectionWithPushOffKeepsTheDefaultWithoutReview() async throws {
        try await withDefaults { defaults in
            defaults.set(["settings.endpoint": "https://saved.test/hook", "settings.backupEndpoint": "",
                          "settings.authHeader": ""], forKey: "settings.endpointConfiguration")
            let settings = AppSettings(defaults: defaults)
            #expect(settings.selectedMetrics == Set(HealthMetric.registered))
            #expect(!settings.backgroundPushEnabled)
            #expect(!settings.backgroundPushNeedsReview)
        }
    }

    /// 损坏值（混合类型 / 非数组）：只保留可识别的已知指标，不退回全选，并暂停推送。
    @Test func unreadableSelectionKeepsOnlyKnownEntriesAndPausesPush() async throws {
        let step = try #require(HealthMetric(rawValue: "stepCount"))
        let cases: [(Any, Set<HealthMetric>)] = [
            (["stepCount", 42, "unknownFutureMetric"] as [Any], [step]),
            ([1, 2] as [Any], []),
            ("stepCount", []),
            (Data([0x01]), []),
        ]
        for (stored, expected) in cases {
            try await withDefaults { defaults in
                defaults.set(true, forKey: "settings.backgroundPushEnabled")
                defaults.set(stored, forKey: "settings.selectedMetrics")

                let settings = AppSettings(defaults: defaults)
                #expect(settings.selectedMetrics == expected, "\(stored)")
                #expect(!settings.backgroundPushEnabled)
                #expect(settings.backgroundPushNeedsReview)

                let relaunched = AppSettings(defaults: defaults)
                #expect(relaunched.selectedMetrics == expected)
                #expect(!relaunched.backgroundPushEnabled)
                #expect(relaunched.backgroundPushNeedsReview)
            }
        }
    }

    /// 可读的字符串数组：丢弃未知 id 只会缩小范围，不暂停；合法空数组保持为空。
    @Test func readableSelectionDropsUnknownIDsAndKeepsAnEmptySelection() async throws {
        let step = try #require(HealthMetric(rawValue: "stepCount"))
        for (stored, expected) in [(["stepCount", "unknownFutureMetric"], Set([step])), ([], []),
                                   (["unknownFutureMetric"], [])] as [([String], Set<HealthMetric>)] {
            try await withDefaults { defaults in
                defaults.set(true, forKey: "settings.backgroundPushEnabled")
                defaults.set(stored, forKey: "settings.selectedMetrics")

                let settings = AppSettings(defaults: defaults)
                #expect(settings.selectedMetrics == expected, "\(stored)")
                #expect(settings.backgroundPushEnabled)
                #expect(!settings.backgroundPushNeedsReview)
                #expect(defaults.stringArray(forKey: "settings.selectedMetrics") == stored, "不改写可读的存储值")
                #expect(AppSettings(defaults: defaults).selectedMetrics == expected)
            }
        }
    }

    // MARK: Helpers

    /// 与 BackgroundDelivery.applySettings 相同的观察方式：变化即代表后台会重新配置。
    private func trackReconfiguration(_ delivery: BackgroundDelivery) -> ObservationProbe {
        let probe = ObservationProbe()
        withObservationTracking {
            _ = delivery.currentConfiguration()
        } onChange: {
            MainActor.assumeIsolated { probe.changed = true }
        }
        return probe
    }

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "SettingsDraftTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }
}
