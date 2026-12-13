import Foundation
import Security
import Testing
import UIKit
@testable import Exporter

@MainActor
struct EndpointKeychainTests {
    private static let token = "Bearer kc-secret-token-123"
    private static let primary = "https://receiver.example.test/hook?key=url-secret-456"
    private static let backup = "http://192.168.1.20/hook"
    private static let draft = AppSettings.EndpointDraft(endpoint: primary, backupEndpoint: backup,
                                                         authorizationHeader: token)
    /// 用户改成的新地址 B；任何失败路径下它都不能成为发送目标。
    private static let replacement = AppSettings.EndpointDraft(endpoint: "https://b-receiver.example.test/hook",
                                                               backupEndpoint: "", authorizationHeader: "Bearer b-token")
    private static let legacyKeys = ["settings.endpointConfiguration", "settings.endpoint",
                                     "settings.backupEndpoint", "settings.authHeader"]
    private static let activeIDKey = "settings.activeEndpointRecordID.v1"

    // MARK: 保存、重启、改址、清空

    @Test func freshConfigurationIsStoredAsOneBoundRecordAndReloadsAfterRelaunch() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .available)
            #expect(await settings.applyEndpointDraft(Self.draft))

            #expect(store.storedFields?["endpoint"] == Self.primary)
            #expect(store.storedFields?["backupEndpoint"] == Self.backup)
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            #expect(store.records.keys.first == defaults.string(forKey: Self.activeIDKey))
            expectNoSecrets(in: defaults)

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpointDraft == Self.draft)
            #expect(relaunched.authorizationHeader == Self.token)
        }
    }

    @Test func changingTheAddressActivatesANewRecordAndRetiresTheOldOne() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            let firstID = try #require(defaults.string(forKey: Self.activeIDKey))
            var moved = Self.draft
            moved.endpoint = "https://new-receiver.example.test/hook"
            moved.backupEndpoint = ""
            #expect(await settings.applyEndpointDraft(moved))

            let secondID = try #require(defaults.string(forKey: Self.activeIDKey))
            #expect(secondID != firstID)
            #expect(Array(store.records.keys) == [secondID])
            #expect(store.storedFields?["endpoint"] == moved.endpoint)
            #expect(store.storedFields?["backupEndpoint"] == "")
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == moved)
            expectNoSecrets(in: defaults)
        }
    }

    @Test func clearingTheEndpointDeletesTheKeychainRecord() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            #expect(await settings.applyEndpointDraft(.empty))

            #expect(store.records.isEmpty)
            #expect(defaults.string(forKey: Self.activeIDKey) == "")
            #expect(!settings.hasEndpoint)
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpointDraft == .empty)
            expectNoSecrets(in: defaults)
        }
    }

    @Test func failedDeleteOnClearStillStopsUsingTheRecordAndIsRetriedAtLaunch() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            store.deleteFailure = errSecInteractionNotAllowed
            #expect(await settings.applyEndpointDraft(.empty))
            #expect(!settings.hasEndpoint)
            #expect(store.records.count == 1)

            store.deleteFailure = nil
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(store.records.isEmpty)
            #expect(relaunched.endpoint.isEmpty && relaunched.authorizationHeader.isEmpty)
            #expect(relaunched.endpointRecordStatus == .available)
        }
    }

    @Test func leftoverRecordFromAPreviousInstallIsNotRevived() async throws {
        try await withDefaults { defaults, store in
            let previous = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await previous.applyEndpointDraft(Self.draft))
            let reinstalledSuite = "EndpointKeychainTests.reinstall.\(UUID())"
            let reinstalled = try #require(UserDefaults(suiteName: reinstalledSuite))
            defer { reinstalled.removePersistentDomain(forName: reinstalledSuite) }
            let fresh = AppSettings(defaults: reinstalled, endpointStore: store)
            #expect(fresh.endpointDraft.endpoint.isEmpty)
            #expect(fresh.authorizationHeader.isEmpty)
            #expect(store.records.isEmpty)
        }
    }

    @Test func failedKeychainWriteKeepsThePreviousConfiguration() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            store.writeFailure = errSecInteractionNotAllowed
            var edited = Self.draft
            edited.authorizationHeader = "Bearer replacement"
            #expect(await settings.applyEndpointDraft(edited) == false)
            #expect(settings.endpointSaveFailed)
            #expect(settings.endpointDraft == Self.draft)
            store.writeFailure = nil
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.draft)
        }
    }

    // MARK: 候选项核对通过后才切换（Sol 1）

    enum ReadbackFailure: String, CaseIterable {
        /// 写入成功，读回时钥匙串报错。
        case readFails
        /// 写入成功，读回内容与写入不符。
        case mismatch
        /// 读回不符，且删除候选项也失败，候选项残留到下次启动。
        case mismatchAndCandidateDeleteFails
    }

    /// 已有 A 且推送开着；改成 B 时候选项写入成功但读回失败或不符。取消、恢复、重启后，
    /// B 从未成为手动或后台的发送目标，A 始终完整。
    @Test(arguments: ReadbackFailure.allCases)
    func readbackFailureAfterASuccessfulWriteNeverActivatesTheCandidate(_ failure: ReadbackFailure) async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            settings.setBackgroundPushEnabled(true, with: Self.draft)
            #expect(settings.backgroundPushEnabled)
            let recordA = store.records
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            #expect(delivery.currentConfiguration()?.endpoint == Self.primary)

            let editor = Self.editor(for: settings)
            editor.draft.connection = Self.replacement
            switch failure {
            case .readFails:
                store.readFailure = errSecInteractionNotAllowed
            case .mismatch:
                store.readbackOverride = try Self.encodedRecord(Self.draft)
            case .mismatchAndCandidateDeleteFails:
                store.readbackOverride = try Self.encodedRecord(Self.draft)
                store.deleteFailure = errSecInteractionNotAllowed
            }
            let writes = store.writeCount
            #expect(await editor.save() == false)
            #expect(store.writeCount == writes + 1, "候选项确实写入了")
            #expect(settings.endpointSaveFailed)
            if failure == .mismatchAndCandidateDeleteFails {
                #expect(store.records.count == 2)
            } else {
                #expect(store.records == recordA)
            }
            for (id, data) in recordA { #expect(store.records[id] == data, "A 未被改动") }
            Self.expectTargetsA(settings, delivery)

            // 取消，解锁恢复。
            editor.cancel()
            store.readFailure = nil
            store.readbackOverride = nil
            store.deleteFailure = nil
            #expect(await settings.reloadEndpointRecordIfNeeded())
            Self.expectTargetsA(settings, delivery)
            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }
            await fixture.model.send()
            #expect(sender.count == 1)
            Self.expectTargetsA(settings, delivery)

            // 重启：同步路径与钥匙串同样的后台读取路径都只会读到 A，残留候选项被清掉。
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            Self.expectTargetsA(relaunched, BackgroundDelivery(settings: relaunched, health: HealthKitManager()))
            #expect(store.records == recordA)
            store.synchronousAccess = false
            let relaunchedAsync = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunchedAsync.endpointRecordStatus == .loading)
            #expect(await relaunchedAsync.reloadEndpointRecordIfNeeded())
            Self.expectTargetsA(relaunchedAsync, BackgroundDelivery(settings: relaunchedAsync, health: HealthKitManager()))
        }
    }

    /// 候选项写入并核对完成、尚未切换生效 id 时进程被杀：重启后仍是 A，候选项被清理。
    @Test func interruptionBetweenCandidateWriteAndSwitchKeepsTheOldRecord() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            settings.setBackgroundPushEnabled(true, with: Self.draft)
            let recordA = store.records

            // 与保存流程相同的写入 + 读回核对，但不切换。
            let candidate = await EndpointRecordVault(store: store).writeCandidate(Self.replacement)
            #expect(candidate != nil)
            #expect(store.records.count == 2)

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            Self.expectTargetsA(relaunched, BackgroundDelivery(settings: relaunched, health: HealthKitManager()))
            #expect(store.records == recordA)
        }
    }

    @Test(arguments: [false, true])
    func keychainSaveFailureOnDoneDoesNotEnablePushOrApplyOtherItems(hasSavedAddress: Bool) async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            if hasSavedAddress { #expect(await settings.applyEndpointDraft(Self.draft)) }
            let savedDraft = settings.endpointDraft
            let savedRecords = store.records

            // 走设置页实际使用的 SettingsEditor；权限查询用不会被调用的假实现。
            let editor = Self.editor(for: settings)
            editor.draft.connection = Self.draft
            editor.draft.connection.authorizationHeader = "Bearer replacement-token"
            editor.draft.largeExportThresholdDays = 9
            editor.draft.includeUUID = true
            editor.setBackgroundPush(true)
            #expect(editor.pushEnabled)
            #expect(editor.canSave)

            store.writeFailure = errSecInteractionNotAllowed
            #expect(await editor.save() == false)  // 设置页停留，不 dismiss
            #expect(settings.endpointSaveFailed)  // 设置页显示「未能保存到钥匙串…」
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.endpointDraft == savedDraft)
            #expect(settings.largeExportThresholdDays == 3)
            #expect(!settings.includeUUID)
            #expect(store.records == savedRecords)

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(relaunched.endpointDraft == savedDraft)

            // 解锁后再点「完成」：地址先保存成功，推送随之开启。
            store.writeFailure = nil
            #expect(await editor.save())
            #expect(!settings.endpointSaveFailed)
            #expect(settings.backgroundPushEnabled)
            #expect(settings.largeExportThresholdDays == 9 && settings.includeUUID)
            #expect(store.storedFields?["authorizationHeader"] == "Bearer replacement-token")
            #expect(AppSettings(defaults: defaults, endpointStore: store).backgroundPushEnabled)
        }
    }

    // MARK: 已提交后只认生效记录（Sol 2）

    /// 迁移清理被中断：生效 id 已存在，旧字典或部分独立键残留。重启只读生效记录，残留被删除，不重新迁移。
    @Test(arguments: [false, true])
    func committedRecordWinsOverLeftoverLegacyValues(onlyPartialKeysLeft: Bool) async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            let records = store.records
            if onlyPartialKeysLeft {
                defaults.set("Bearer stale-token", forKey: "settings.authHeader")
            } else {
                defaults.set(["settings.endpoint": "https://stale.example.test", "settings.backupEndpoint": "",
                              "settings.authHeader": "Bearer stale-token"], forKey: "settings.endpointConfiguration")
                defaults.set("https://older.example.test", forKey: "settings.endpoint")
            }
            let writes = store.writeCount

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpointDraft == Self.draft)
            #expect(store.writeCount == writes)
            #expect(store.records == records)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
        }
    }

    enum UnreadableRecord: String, CaseIterable {
        case missing, corrupt, unknownVersion
    }

    /// 生效 id 存在但记录缺失、损坏或是未知版本：停止发送，不从残留旧值重新迁移，也不删掉读不懂的记录。
    @Test(arguments: UnreadableRecord.allCases)
    func committedPointerWithAnUnreadableRecordStopsSending(_ kind: UnreadableRecord) async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            settings.setBackgroundPushEnabled(true, with: Self.draft)
            let id = try #require(defaults.string(forKey: Self.activeIDKey))
            switch kind {
            case .missing:
                store.records = [:]
            case .corrupt:
                store.records = [id: Data("not json".utf8)]
            case .unknownVersion:
                var object = try #require(try JSONSerialization.jsonObject(with: Self.encodedRecord(Self.draft)) as? [String: Any])
                object["version"] = 2
                store.records = [id: try JSONSerialization.data(withJSONObject: object)]
            }
            let unreadable = store.records
            defaults.set(Self.primary, forKey: "settings.endpoint")
            defaults.set(Self.token, forKey: "settings.authHeader")
            let writes = store.writeCount

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .unavailable)
            #expect(relaunched.endpoint.isEmpty && relaunched.authorizationHeader.isEmpty)
            #expect(relaunched.backgroundPushEnabled)
            #expect(BackgroundDelivery(settings: relaunched, health: HealthKitManager()).currentConfiguration() == nil)
            #expect(store.writeCount == writes, "不得重新迁移")
            #expect(store.records == unreadable)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }

            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: relaunched, sender: sender)
            defer { fixture.cleanUp() }
            await fixture.model.send()
            #expect(sender.count == 0)
            #expect(fixture.model.errorMessage == AppSettings.endpointRecordUnavailableMessage)
        }
    }

    @Test(arguments: ["dictionaryMissingAField", "dictionaryWrongType", "notADictionary", "separateKeyWrongType"])
    func corruptLegacyValuesAreKeptAndPromptedWithoutAssembling(_ shape: String) async throws {
        try await withDefaults { defaults, store in
            // 更早的独立键完好：字典损坏时也不能退回拼装它们。
            defaults.set(Self.primary, forKey: "settings.endpoint")
            defaults.set(Self.token, forKey: "settings.authHeader")
            switch shape {
            case "dictionaryMissingAField":
                defaults.set(["settings.endpoint": Self.primary, "settings.authHeader": Self.token],
                             forKey: "settings.endpointConfiguration")
            case "dictionaryWrongType":
                defaults.set(["settings.endpoint": 42, "settings.backupEndpoint": "", "settings.authHeader": Self.token],
                             forKey: "settings.endpointConfiguration")
            case "notADictionary":
                defaults.set("garbage", forKey: "settings.endpointConfiguration")
            default:
                defaults.set(7, forKey: "settings.backupEndpoint")
            }
            let before = Self.legacyKeys.map { defaults.object(forKey: $0).map { String(describing: $0) } }

            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .legacyCorrupt)
            #expect(settings.endpoint.isEmpty && settings.authorizationHeader.isEmpty)
            #expect(settings.hasEndpoint)
            #expect(store.writeCount == 0)
            #expect(defaults.object(forKey: Self.activeIDKey) == nil)
            #expect(Self.legacyKeys.map { defaults.object(forKey: $0).map { String(describing: $0) } } == before)
            #expect(await settings.reloadEndpointRecordIfNeeded() == false)

            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }
            await fixture.model.send()
            #expect(sender.count == 0)
            #expect(fixture.model.errorMessage == AppSettings.legacyEndpointCorruptMessage)

            // 用户重新填写后才替换，旧值随之删除。
            #expect(await settings.applyEndpointDraft(Self.replacement))
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.replacement)
        }
    }

    // MARK: 迁移

    @Test func migratesLegacyDictionaryThenDeletesThePlaintextValues() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["settings.endpoint": Self.primary, "settings.backupEndpoint": Self.backup,
                          "settings.authHeader": Self.token], forKey: "settings.endpointConfiguration")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .available)
            #expect(settings.endpointDraft == Self.draft)
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            #expect(store.records.keys.first == defaults.string(forKey: Self.activeIDKey))
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
            expectNoSecrets(in: defaults)
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.draft)
        }
    }

    @Test func earlyInstallWithOnlyAPrimaryAddressStillMigrates() async throws {
        try await withDefaults { defaults, store in
            defaults.set(Self.primary, forKey: "settings.endpoint")
            store.synchronousAccess = false
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .loading)
            #expect(await settings.reloadEndpointRecordIfNeeded())
            #expect(settings.endpointDraft == AppSettings.EndpointDraft(endpoint: Self.primary, backupEndpoint: "",
                                                                         authorizationHeader: ""))
            #expect(defaults.string(forKey: Self.activeIDKey) == store.records.keys.first)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
        }
    }

    @Test func emptyLegacyValuesCommitAnEmptyConfiguration() async throws {
        try await withDefaults { defaults, store in
            defaults.set("", forKey: "settings.endpoint")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .available)
            #expect(settings.endpointDraft == .empty)
            #expect(defaults.string(forKey: Self.activeIDKey) == "")
            #expect(store.writeCount == 0)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
        }
    }

    @Test func readbackMismatchKeepsLegacyValuesAndBlocksSendingUntilMigrationSucceeds() async throws {
        try await withDefaults { defaults, store in
            defaults.set(Self.primary, forKey: "settings.endpoint")
            defaults.set(Self.token, forKey: "settings.authHeader")
            let other = AppSettings.EndpointDraft(endpoint: "https://elsewhere.example.test", backupEndpoint: "",
                                                  authorizationHeader: "")
            store.readbackOverride = try Self.encodedRecord(other)

            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .unavailable)
            #expect(settings.endpoint.isEmpty && settings.authorizationHeader.isEmpty)
            #expect(defaults.string(forKey: "settings.endpoint") == Self.primary)
            #expect(defaults.string(forKey: "settings.authHeader") == Self.token)
            #expect(defaults.object(forKey: Self.activeIDKey) == nil)
            #expect(store.records.isEmpty, "未核对通过的候选项被删除")
            #expect(!settings.canEnableBackgroundPush(with: settings.endpointDraft))

            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }
            await fixture.model.send()
            #expect(sender.count == 0)
            #expect(fixture.model.errorMessage == AppSettings.endpointRecordUnavailableMessage)

            // 下次启动再迁移：成功后才删除旧值。
            store.readbackOverride = nil
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpoint == Self.primary)
            #expect(relaunched.authorizationHeader == Self.token)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
        }
    }

    @Test func failedMigrationWriteKeepsLegacyValuesAndCanBeRetriedInProcess() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["settings.endpoint": Self.primary, "settings.backupEndpoint": "",
                          "settings.authHeader": Self.token], forKey: "settings.endpointConfiguration")
            store.writeFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.isEndpointRecordUnavailable)
            #expect(settings.hasEndpoint)  // 让发送入口报读取失败，而不是「未配置」
            #expect(defaults.dictionary(forKey: "settings.endpointConfiguration") != nil)
            #expect(await settings.reloadEndpointRecordIfNeeded() == false)

            store.writeFailure = nil
            #expect(await settings.reloadEndpointRecordIfNeeded())
            #expect(settings.endpoint == Self.primary && settings.authorizationHeader == Self.token)
            #expect(defaults.object(forKey: "settings.endpointConfiguration") == nil)
        }
    }

    @Test func savingNewSettingsAfterAFailedMigrationRetiresTheLegacyValues() async throws {
        try await withDefaults { defaults, store in
            defaults.set(Self.primary, forKey: "settings.endpoint")
            store.writeFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            store.writeFailure = nil
            #expect(await settings.applyEndpointDraft(Self.replacement))
            #expect(defaults.object(forKey: "settings.endpoint") == nil)
            // 旧值不会在下次启动时覆盖用户刚保存的新配置。
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.replacement)
        }
    }

    // MARK: 读取失败停止发送

    @Test func keychainReadFailureBlocksManualAndBackgroundSending() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: saved.endpointDraft)
            #expect(saved.backgroundPushEnabled)

            store.readFailure = errSecInteractionNotAllowed
            let locked = AppSettings(defaults: defaults, endpointStore: store)
            #expect(locked.endpointRecordStatus == .unavailable)
            #expect(locked.backgroundPushEnabled)
            #expect(locked.endpoint.isEmpty && locked.backupEndpoint.isEmpty && locked.authorizationHeader.isEmpty)
            #expect(BackgroundDelivery(settings: locked, health: HealthKitManager()).currentConfiguration() == nil)
            // 「完成」不改动时不能用空值覆盖锁住的记录。
            #expect(await locked.applyEndpointDraft(locked.endpointDraft))
            #expect(store.storedFields?["authorizationHeader"] == Self.token)

            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: locked, sender: sender)
            defer { fixture.cleanUp() }
            await fixture.model.send()
            #expect(sender.count == 0)
            #expect(fixture.model.errorMessage == AppSettings.endpointRecordUnavailableMessage)

            // 解锁后重试读取，恢复为同一条绑定记录。
            store.readFailure = nil
            await fixture.model.send()
            #expect(sender.count == 1)
            #expect(locked.endpointDraft == Self.draft)
            #expect(BackgroundDelivery(settings: locked, health: HealthKitManager()).currentConfiguration()?
                .authorizationHeader == Self.token)
        }
    }

    /// 打开设置时记录读不出（字段为空），期间恢复；用户没改地址就点「完成」，不能用空白覆盖恢复的配置。
    @Test func doneWithUntouchedFieldsAfterRecoveryKeepsTheRecoveredRecord() async throws {
        try await withDefaults { defaults, store in
            #expect(await AppSettings(defaults: defaults, endpointStore: store).applyEndpointDraft(Self.draft))
            store.readFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let editor = Self.editor(for: settings)
            #expect(editor.draft.connection == .empty)
            // 输入框写回同样的值不算改动。
            editor.draft.connection.endpoint = ""

            store.readFailure = nil
            #expect(await settings.reloadEndpointRecordIfNeeded())
            editor.draft.largeExportThresholdDays = 9
            #expect(await editor.save())
            #expect(settings.endpointDraft == Self.draft)
            #expect(settings.largeExportThresholdDays == 9)
            #expect(store.storedFields?["authorizationHeader"] == Self.token)

            // 设置页收到恢复通知时，未改动的字段换成读出的配置；改过的保留用户输入。
            store.readFailure = errSecInteractionNotAllowed
            let lockedAgain = AppSettings(defaults: defaults, endpointStore: store)
            let untouched = Self.editor(for: lockedAgain)
            let edited = Self.editor(for: lockedAgain)
            edited.draft.connection = Self.replacement
            store.readFailure = nil
            #expect(await lockedAgain.reloadEndpointRecordIfNeeded())
            untouched.endpointRecordChanged()
            edited.endpointRecordChanged()
            #expect(untouched.draft.connection == Self.draft)
            #expect(edited.draft.connection == Self.replacement)
        }
    }

    enum EditedFinish: String, CaseIterable {
        case done
        /// 设置页还没收到恢复的刷新事件就点「完成」。
        case doneBeforeRefreshEvent
        case cancel
    }

    /// 读不出时打开设置并输入 B，期间恢复 A；用户再把地址和令牌全部清空。
    /// 「完成」必须真正清掉 A（页面写着主地址留空只在本机预览），重启后也没有后台配置；「取消」则保留 A。
    @Test(arguments: EditedFinish.allCases)
    func recoveryWhileEditingThenClearingRemovesTheOldAddress(_ finish: EditedFinish) async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: Self.draft)

            store.readFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let editor = Self.editor(for: settings)
            editor.draft.connection = Self.replacement
            store.readFailure = nil
            #expect(await settings.reloadEndpointRecordIfNeeded())
            if finish != .doneBeforeRefreshEvent {
                editor.endpointRecordChanged()
                #expect(editor.draft.connection == Self.replacement, "改过的输入保留")
            }
            editor.draft.connection = .empty

            switch finish {
            case .done, .doneBeforeRefreshEvent:
                #expect(await editor.save())
                #expect(settings.endpointDraft == .empty)
                #expect(store.records.isEmpty)
                #expect(BackgroundDelivery(settings: settings, health: HealthKitManager()).currentConfiguration() == nil)
                let relaunched = AppSettings(defaults: defaults, endpointStore: store)
                #expect(relaunched.endpointRecordStatus == .available)
                #expect(relaunched.endpointDraft == .empty)
                #expect(!relaunched.hasEndpoint)
                let delivery = BackgroundDelivery(settings: relaunched, health: HealthKitManager())
                #expect(delivery.currentConfiguration() == nil)
                #expect(delivery.observationScope() == nil)
            case .cancel:
                editor.cancel()
                let relaunched = AppSettings(defaults: defaults, endpointStore: store)
                Self.expectTargetsA(settings, BackgroundDelivery(settings: settings, health: HealthKitManager()))
                Self.expectTargetsA(relaunched, BackgroundDelivery(settings: relaunched, health: HealthKitManager()))
            }
        }
    }

    // MARK: 整页一次提交（Sol 602 · 2）

    /// 原来向 A 推送且带 UUID；改 B 并关闭 UUID 一起「完成」。清理旧记录卡住期间，
    /// 当前进程和用同一偏好、存储模拟的重启都只会看到 B + UUID 关；候选项失败时保持 A + UUID 开。
    @Test(arguments: [false, true])
    func addressChangeAndUUIDOffAreCommittedTogether(candidateFails: Bool) async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            settings.includeUUID = true
            settings.setBackgroundPushEnabled(true, with: Self.draft)
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            #expect(delivery.currentConfiguration()?.endpoint == Self.primary)
            #expect(delivery.currentConfiguration()?.includeUUID == true)

            let editor = Self.editor(for: settings)
            editor.draft.connection = Self.replacement
            editor.draft.includeUUID = false

            if candidateFails {
                store.writeFailure = errSecInteractionNotAllowed
                #expect(await editor.save() == false)
                for current in [settings, AppSettings(defaults: defaults, endpointStore: store)] {
                    let configuration = BackgroundDelivery(settings: current, health: HealthKitManager()).currentConfiguration()
                    #expect(configuration?.endpoint == Self.primary)
                    #expect(configuration?.authorizationHeader == Self.token)
                    #expect(configuration?.includeUUID == true)
                }
                return
            }

            let gate = DispatchSemaphore(value: 0)
            store.cleanupGate = gate
            let save = Task { await editor.save() }
            try await waitUntil { store.cleanupsWaiting == 1 }
            #expect(editor.isSaving, "仍在清理旧记录")
            for (name, current) in [("当前进程", settings), ("模拟重启", AppSettings(defaults: defaults, endpointStore: store))] {
                let configuration = BackgroundDelivery(settings: current, health: HealthKitManager()).currentConfiguration()
                #expect(configuration?.endpoint == Self.replacement.endpoint, "\(name)")
                #expect(configuration?.authorizationHeader == Self.replacement.authorizationHeader, "\(name)")
                #expect(configuration?.includeUUID == false, "\(name) 不能是 B + UUID 开")
            }
            #expect(defaults.object(forKey: "settings.commitPending.v1") == nil)

            gate.signal()
            #expect(await save.value)
            #expect(delivery.currentConfiguration()?.endpoint == Self.replacement.endpoint)
            #expect(delivery.currentConfiguration()?.includeUUID == false)
            #expect(store.records.count == 1)
            #expect(store.storedFields?["endpoint"] == Self.replacement.endpoint)
        }
    }

    /// 整页提交途中进程退出（标记仍在）：重启后暂停推送，不按半新半旧的设置发送。
    @Test func interruptedPageCommitPausesPushOnRelaunch() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            settings.includeUUID = true
            settings.setBackgroundPushEnabled(true, with: Self.draft)

            defaults.set(true, forKey: "settings.commitPending.v1")
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(BackgroundDelivery(settings: relaunched, health: HealthKitManager()).currentConfiguration() == nil)
            #expect(defaults.object(forKey: "settings.commitPending.v1") == nil)
            #expect(!AppSettings(defaults: defaults, endpointStore: store).backgroundPushEnabled)
        }
    }

    // MARK: 手动发送等钥匙串时不跨预览（Sol 602 · 1）

    /// 预览 A 点发送时钥匙串还在读；等待期间关闭 A、换成 B。放行后（读成功或失败）都不发送、
    /// 不弹旧错误、不改发送记录；B 要用户自己点才发。
    @Test(arguments: [true, false])
    func manualSendWaitingForTheKeychainIsDroppedWhenThePreviewChanges(readSucceeds: Bool) async throws {
        try await withDefaults { defaults, store in
            #expect(await AppSettings(defaults: defaults, endpointStore: store).applyEndpointDraft(Self.draft))
            let gate = DispatchSemaphore(value: 0)
            store.synchronousAccess = false
            store.readGate = gate
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }
            let model = fixture.model

            let first = Task { await model.send() }
            try await waitUntil { store.readsWaiting == 1 }
            #expect(model.isSending)
            await model.send()  // 等待期间再点：直接返回
            #expect(store.readsWaiting == 1)

            // 关闭 A，完成另一次导出并打开 B。
            model.showPreview = false
            let fileB = FileManager.default.temporaryDirectory.appendingPathComponent("EndpointKeychainTests-B-\(UUID()).json")
            try Data("{\"b\":1}".utf8).write(to: fileB, options: .atomic)
            defer { try? FileManager.default.removeItem(at: fileB) }
            model.exportFileURL = fileB
            model.sampleCount = 2
            model.showPreview = true

            if !readSucceeds { store.readFailure = errSecInteractionNotAllowed }
            store.readGate = nil
            gate.signal()
            await first.value

            #expect(sender.count == 0)
            #expect(model.errorMessage == nil)
            #expect(model.manualSendOutcome == nil)
            #expect(!model.isSending && !model.isWorking)
            #expect(settings.lastSendAttempt == nil)
            #expect(settings.lastSendReceipt == nil)

            // B 由用户自己点发送。
            store.readFailure = nil
            await model.send()
            #expect(sender.count == 1)
            #expect(settings.lastSendAttempt?.outcome == .success(sampleCount: 2, destination: .primary))
        }
    }

    /// 等钥匙串期间连点：最多发送一次。
    @Test func repeatedTapsWhileWaitingForTheKeychainSendOnce() async throws {
        try await withDefaults { defaults, store in
            #expect(await AppSettings(defaults: defaults, endpointStore: store).applyEndpointDraft(Self.draft))
            let gate = DispatchSemaphore(value: 0)
            store.synchronousAccess = false
            store.readGate = gate
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }

            let taps = (0..<3).map { _ in Task { await fixture.model.send() } }
            try await waitUntil { store.readsWaiting == 1 }
            await fixture.model.send()
            store.readGate = nil
            gate.signal()
            for tap in taps { await tap.value }
            #expect(sender.count == 1)
        }
    }

    // MARK: 后台独立恢复（Sol 3）

    /// 冷启动时读不出：保留唤醒入口但不发送；保护数据可用后自行恢复，不需要打开设置或手动发送。
    @Test func coldStartUnreadableRecordRecoversWithoutSettingsOrManualSend() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: Self.draft)

            store.readFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            #expect(settings.endpointRecordStatus == .unavailable)
            #expect(delivery.observationScope() != nil, "保留唤醒入口")
            #expect(delivery.currentConfiguration() == nil, "但不发送")

            // 不可读时的唤醒立即结束。
            var completed = false
            delivery.handleWake(isCurrent: { true }) { completed = true }
            #expect(completed)
            // 等唤醒触发的后台重试结束（仍读不出）。
            #expect(await settings.reloadEndpointRecordIfNeeded() == false)

            store.readFailure = nil
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            try await waitUntil { settings.endpointRecordStatus == .available }
            #expect(delivery.currentConfiguration()?.endpoint == Self.primary)
            #expect(delivery.currentConfiguration()?.authorizationHeader == Self.token)
        }
    }

    /// 恢复前关闭推送：恢复后按当前开关复核，绝不发送。
    @Test func pushTurnedOffBeforeRecoveryNeverSends() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: Self.draft)

            store.readFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            settings.backgroundPushEnabled = false
            #expect(delivery.observationScope() == nil)

            store.readFailure = nil
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await waitUntil { settings.endpointRecordStatus == .available }
            #expect(!settings.backgroundPushEnabled)
            #expect(delivery.currentConfiguration() == nil)
            #expect(delivery.observationScope() == nil)
        }
    }

    /// 冷启动唤醒时钥匙串仍在后台读取：唤醒等读取结束；期间关闭推送则不发送。
    @Test func wakeDuringLaunchReadWaitsAndHonorsALaterDisable() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: Self.draft)

            let gate = DispatchSemaphore(value: 0)
            store.synchronousAccess = false
            store.readGate = gate
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            let delivery = BackgroundDelivery(settings: settings, health: HealthKitManager())
            #expect(settings.endpointRecordStatus == .loading)
            #expect(delivery.observationScope() != nil)
            #expect(delivery.currentConfiguration() == nil)

            var completed = false
            delivery.handleWake(isCurrent: { true }) { completed = true }
            #expect(!completed, "等读取结束")
            settings.backgroundPushEnabled = false

            store.readGate = nil
            gate.signal()
            try await waitUntil { completed }
            #expect(settings.endpointRecordStatus == .available)
            #expect(!settings.backgroundPushEnabled)
            #expect(delivery.currentConfiguration() == nil)
        }
    }

    // MARK: 钥匙串读写不占主线程（Sol 5）

    /// 慢读取：构造立即返回，读完之前不发送、不能保存；关闭推送立即生效，读完后不会恢复。
    @Test func slowKeychainReadDoesNotBlockAndDisableStaysImmediate() async throws {
        try await withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: Self.draft)

            let gate = DispatchSemaphore(value: 0)
            store.synchronousAccess = false
            store.readGate = gate
            // 若读取在主线程执行，这里会一直卡住。
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .loading)
            #expect(settings.hasEndpoint)
            #expect(!settings.canSaveEndpoint)
            #expect(!Self.editor(for: settings).canSave)
            #expect(BackgroundDelivery(settings: settings, health: HealthKitManager()).currentConfiguration() == nil)

            settings.backgroundPushEnabled = false
            #expect(!settings.backgroundPushEnabled)
            #expect(defaults.object(forKey: "settings.backgroundPushEnabled") as? Bool == false)

            let sender = RecordingSender()
            let fixture = try ModelFixture(settings: settings, sender: sender)
            defer { fixture.cleanUp() }
            let send = Task { await fixture.model.send() }
            try await Task.sleep(for: .milliseconds(50))
            #expect(store.readsWaiting == 1)
            #expect(settings.endpointRecordStatus == .loading)
            #expect(sender.count == 0)

            store.readGate = nil
            gate.signal()
            await send.value
            #expect(settings.endpointRecordStatus == .available)
            #expect(sender.count == 1, "读完后手动发送照常进行")
            #expect(!settings.backgroundPushEnabled, "延迟完成的读取不会恢复已关闭的推送")
        }
    }

    /// 保存进行中不能再次保存；正在进行的读取先结束，之后的新配置胜出。
    @Test func savesDoNotInterleaveAndALateLoadCannotOverrideANewerSave() async throws {
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(Self.draft))
            store.synchronousAccess = false

            // 第一次保存卡在读回核对上。
            let gate = DispatchSemaphore(value: 0)
            store.readGate = gate
            let first = Task { await settings.applyEndpointDraft(Self.replacement) }
            try await waitUntil { settings.isSavingEndpoint && store.readsWaiting == 1 }
            var other = Self.replacement
            other.endpoint = "https://c-receiver.example.test/hook"
            #expect(await settings.applyEndpointDraft(other) == false)
            store.readGate = nil
            gate.signal()
            #expect(await first.value)
            #expect(settings.endpointDraft == Self.replacement)
            #expect(store.records.count == 1)

            // 读不出后重试读取卡住，期间用户保存 C：保存等读取结束后再写，最终生效的是 C。
            store.readFailure = errSecInteractionNotAllowed
            let locked = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await locked.reloadEndpointRecordIfNeeded() == false)
            store.readFailure = nil
            let gate2 = DispatchSemaphore(value: 0)
            store.readGate = gate2
            let reload = Task { await locked.reloadEndpointRecordIfNeeded() }
            try await waitUntil { store.readsWaiting == 1 }
            let save = Task { await locked.applyEndpointDraft(other) }
            try await waitUntil { locked.isSavingEndpoint }
            #expect(store.readsWaiting == 1, "保存在等读取结束，尚未写入")
            store.readGate = nil
            gate2.signal()
            #expect(await reload.value)
            #expect(await save.value)
            #expect(locked.endpointDraft == other)
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await relaunched.reloadEndpointRecordIfNeeded())
            #expect(relaunched.endpointDraft == other)
            #expect(store.records.count == 1)
        }
    }

    // MARK: 地址校验与错误文案

    @Test(arguments: ["https://user:pass@receiver.example.test/hook", "https://user@receiver.example.test",
                      "https://:pass@receiver.example.test", "https://@receiver.example.test",
                      "https://receiver.example.test\\@unconfigured.test/hook"])
    func primaryAddressWithEmbeddedCredentialsIsRejected(_ address: String) async throws {
        #expect(HTTPSender.validatedURL(address) == nil)
        let draft = AppSettings.EndpointDraft(endpoint: address, backupEndpoint: "", authorizationHeader: "")
        #expect(!draft.isValid)
        try await withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(await settings.applyEndpointDraft(draft) == false)
            #expect(store.records.isEmpty)
        }
        do {
            _ = try await HTTPSender(endpoint: address, authorizationHeader: nil).send(Data("{}".utf8))
            Issue.record("Embedded credentials must be rejected before any request")
        } catch SenderError.embeddedCredentials {
            let message = SenderError.embeddedCredentials.localizedDescription
            #expect(!message.contains("pass") && !message.contains("user@"))
        }
    }

    @Test func addressErrorsShowOnlyTheHost() async {
        for address in ["http://receiver.example.test/hook?key=url-secret-456",
                        "ftp://receiver.example.test/hook?key=url-secret-456",
                        "https:///hook?key=url-secret-456"] {
            do {
                _ = try await HTTPSender(endpoint: address, authorizationHeader: Self.token).send(Data("{}".utf8))
                Issue.record("Invalid primary address must fail")
            } catch {
                let message = error.localizedDescription
                #expect(!message.contains("url-secret-456"))
                #expect(!message.contains("/hook"))
                #expect(!message.contains("kc-secret-token-123"))
            }
        }
    }

    // MARK: 真实钥匙串（测试专用 service，不碰应用记录）

    @Test func systemKeychainRoundTripUsesAfterFirstUnlockThisDeviceOnly() throws {
        let store = KeychainEndpointRecordStore(service: "cn.Teethe.HealthExporter.endpoint.tests.\(UUID())")
        defer { for id in (try? store.allIDs()) ?? [] { try? store.delete(id: id) } }
        #expect(try store.read(id: "a") == nil)
        #expect(try store.allIDs().isEmpty)
        try store.write(Data("first".utf8), id: "a")
        try store.write(Data("second".utf8), id: "a")
        try store.write(Data("other".utf8), id: "b")
        #expect(try store.read(id: "a") == Data("second".utf8))
        #expect(try Set(store.allIDs()) == ["a", "b"])

        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: store.service,
                                    kSecAttrAccount as String: store.account(for: "a"),
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        try store.delete(id: "a")
        #expect(try store.read(id: "a") == nil)
        #expect(try store.read(id: "b") == Data("other".utf8))
        try store.delete(id: "a")  // 不存在也算成功
    }

    // MARK: 辅助

    private static func editor(for settings: AppSettings) -> SettingsEditor {
        SettingsEditor(settings: settings, permissions: .init(status: { .denied }, request: { false },
                                                              isAppActive: { false }))
    }

    /// 手动发送用 settings 的地址与鉴权；后台用 currentConfiguration。两者都只能指向 A。
    private static func expectTargetsA(_ settings: AppSettings, _ delivery: BackgroundDelivery,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(settings.endpointRecordStatus == .available, sourceLocation: sourceLocation)
        #expect(settings.endpointDraft == draft, sourceLocation: sourceLocation)
        #expect(settings.backgroundPushEnabled, sourceLocation: sourceLocation)
        let configuration = delivery.currentConfiguration()
        #expect(configuration?.endpoint == primary, sourceLocation: sourceLocation)
        #expect(configuration?.authorizationHeader == token, sourceLocation: sourceLocation)
    }

    private static func encodedRecord(_ draft: AppSettings.EndpointDraft) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "endpoint": draft.endpoint,
                                                    "backupEndpoint": draft.backupEndpoint,
                                                    "authorizationHeader": draft.authorizationHeader])
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("条件在 5 秒内未满足", sourceLocation: sourceLocation)
    }

    private func expectNoSecrets(in defaults: UserDefaults, sourceLocation: SourceLocation = #_sourceLocation) {
        for key in Self.legacyKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key)", sourceLocation: sourceLocation)
        }
        let everything = String(describing: defaults.dictionaryRepresentation())
        for secret in ["kc-secret-token-123", "url-secret-456", "receiver.example.test"] {
            #expect(!everything.contains(secret), "UserDefaults 不应包含 \(secret)", sourceLocation: sourceLocation)
        }
    }

    private func withDefaults(_ body: (UserDefaults, InMemoryEndpointRecordStore) async throws -> Void) async throws {
        let suite = "EndpointKeychainTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults, InMemoryEndpointRecordStore())
    }

    private nonisolated final class RecordingSender: ExportFileSender, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }

        func send(fileAt url: URL) async throws -> SendReceipt {
            lock.withLock { calls += 1 }
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        }
    }

    @MainActor
    private struct ModelFixture {
        let fileURL: URL
        let model: ExportModel

        init(settings: AppSettings, sender: any ExportFileSender) throws {
            fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("EndpointKeychainTests-\(UUID()).json")
            try Data("{}".utf8).write(to: fileURL, options: .atomic)
            model = ExportModel(settings: settings, health: HealthKitManager(), manualSender: sender)
            model.exportFileURL = fileURL
            model.sampleCount = 1
            model.showPreview = true
        }

        func cleanUp() { try? FileManager.default.removeItem(at: fileURL) }
    }
}
