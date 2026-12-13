import Foundation
import Security
import Testing
@testable import Exporter

@MainActor
struct EndpointKeychainTests {
    private static let token = "Bearer kc-secret-token-123"
    private static let primary = "https://receiver.example.test/hook?key=url-secret-456"
    private static let backup = "http://192.168.1.20/hook"
    private static let draft = AppSettings.EndpointDraft(endpoint: primary, backupEndpoint: backup,
                                                         authorizationHeader: token)
    private static let legacyKeys = ["settings.endpointConfiguration", "settings.endpoint",
                                     "settings.backupEndpoint", "settings.authHeader"]

    // MARK: 保存、重启、改址、清空

    @Test func freshConfigurationIsStoredAsOneBoundRecordAndReloadsAfterRelaunch() throws {
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .available)
            #expect(settings.applyEndpointDraft(Self.draft))

            #expect(store.storedFields?["endpoint"] == Self.primary)
            #expect(store.storedFields?["backupEndpoint"] == Self.backup)
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            expectNoSecrets(in: defaults)

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpointDraft == Self.draft)
            #expect(relaunched.authorizationHeader == Self.token)
        }
    }

    @Test func changingTheAddressRewritesTheWholeRecord() throws {
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.applyEndpointDraft(Self.draft))
            var moved = Self.draft
            moved.endpoint = "https://new-receiver.example.test/hook"
            moved.backupEndpoint = ""
            #expect(settings.applyEndpointDraft(moved))

            #expect(store.storedFields?["endpoint"] == moved.endpoint)
            #expect(store.storedFields?["backupEndpoint"] == "")
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == moved)
            expectNoSecrets(in: defaults)
        }
    }

    @Test func clearingTheEndpointDeletesTheKeychainRecord() throws {
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.applyEndpointDraft(Self.draft))
            let empty = AppSettings.EndpointDraft(endpoint: "", backupEndpoint: "", authorizationHeader: "")
            #expect(settings.applyEndpointDraft(empty))

            #expect(store.data == nil)
            #expect(!settings.hasEndpoint)
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(relaunched.endpointRecordStatus == .available)
            #expect(relaunched.endpointDraft == empty)
            expectNoSecrets(in: defaults)
        }
    }

    @Test func failedDeleteOnClearStillStopsUsingTheRecordAndIsRetriedAtLaunch() throws {
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.applyEndpointDraft(Self.draft))
            store.deleteFailure = errSecInteractionNotAllowed
            settings.endpoint = ""
            settings.backupEndpoint = ""
            settings.authorizationHeader = ""
            #expect(!settings.hasEndpoint)
            #expect(store.data != nil)

            store.deleteFailure = nil
            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(store.data == nil)
            #expect(relaunched.endpoint.isEmpty && relaunched.authorizationHeader.isEmpty)
            #expect(relaunched.endpointRecordStatus == .available)
        }
    }

    @Test func leftoverRecordFromAPreviousInstallIsNotRevived() throws {
        try withDefaults { defaults, store in
            let previous = AppSettings(defaults: defaults, endpointStore: store)
            #expect(previous.applyEndpointDraft(Self.draft))
            let reinstalledSuite = "EndpointKeychainTests.reinstall.\(UUID())"
            let reinstalled = try #require(UserDefaults(suiteName: reinstalledSuite))
            defer { reinstalled.removePersistentDomain(forName: reinstalledSuite) }
            let fresh = AppSettings(defaults: reinstalled, endpointStore: store)
            #expect(fresh.endpointDraft.endpoint.isEmpty)
            #expect(fresh.authorizationHeader.isEmpty)
            #expect(store.data == nil)
        }
    }

    @Test func failedKeychainWriteKeepsThePreviousConfiguration() throws {
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.applyEndpointDraft(Self.draft))
            store.writeFailure = errSecInteractionNotAllowed
            var edited = Self.draft
            edited.authorizationHeader = "Bearer replacement"
            #expect(!settings.applyEndpointDraft(edited))
            #expect(settings.endpointSaveFailed)
            #expect(settings.endpointDraft == Self.draft)
            store.writeFailure = nil
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.draft)
        }
    }

    // MARK: 设置页「完成」（整页草稿）

    @Test(arguments: [false, true])
    func keychainSaveFailureOnDoneDoesNotEnablePushOrApplyOtherItems(hasSavedAddress: Bool) throws {
        try withDefaults { defaults, store in
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            if hasSavedAddress { #expect(settings.applyEndpointDraft(Self.draft)) }
            let savedDraft = settings.endpointDraft
            let savedRecord = store.data

            // 走设置页实际使用的 SettingsEditor；权限查询用不会被调用的假实现。
            let editor = SettingsEditor(settings: settings, permissions: .init(
                status: { .denied }, request: { false }, isAppActive: { false }))
            editor.draft.connection = Self.draft
            editor.draft.connection.authorizationHeader = "Bearer replacement-token"
            editor.draft.largeExportThresholdDays = 9
            editor.draft.includeUUID = true
            editor.setBackgroundPush(true)
            #expect(editor.pushEnabled)
            #expect(editor.canSave)

            store.writeFailure = errSecInteractionNotAllowed
            #expect(!editor.save())  // 设置页停留，不 dismiss
            #expect(settings.endpointSaveFailed)  // 设置页显示「未能保存到钥匙串…」
            #expect(!settings.backgroundPushEnabled)
            #expect(settings.endpointDraft == savedDraft)
            #expect(settings.largeExportThresholdDays == 3)
            #expect(!settings.includeUUID)
            #expect(store.data == savedRecord)

            let relaunched = AppSettings(defaults: defaults, endpointStore: store)
            #expect(!relaunched.backgroundPushEnabled)
            #expect(relaunched.endpointDraft == savedDraft)

            // 解锁后再点「完成」：地址先保存成功，推送随之开启。
            store.writeFailure = nil
            #expect(editor.save())
            #expect(!settings.endpointSaveFailed)
            #expect(settings.backgroundPushEnabled)
            #expect(settings.largeExportThresholdDays == 9 && settings.includeUUID)
            #expect(store.storedFields?["authorizationHeader"] == "Bearer replacement-token")
            #expect(AppSettings(defaults: defaults, endpointStore: store).backgroundPushEnabled)
        }
    }

    // MARK: 迁移

    @Test func migratesLegacyDictionaryThenDeletesThePlaintextValues() throws {
        try withDefaults { defaults, store in
            defaults.set(["settings.endpoint": Self.primary, "settings.backupEndpoint": Self.backup,
                          "settings.authHeader": Self.token], forKey: "settings.endpointConfiguration")
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.endpointRecordStatus == .available)
            #expect(settings.endpointDraft == Self.draft)
            #expect(store.storedFields?["authorizationHeader"] == Self.token)
            for key in Self.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
            expectNoSecrets(in: defaults)
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == Self.draft)
        }
    }

    @Test func readbackMismatchKeepsLegacyValuesAndBlocksSendingUntilMigrationSucceeds() async throws {
        try await withDefaultsAsync { defaults, store in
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

    @Test func failedMigrationWriteKeepsLegacyValuesAndCanBeRetriedInProcess() throws {
        try withDefaults { defaults, store in
            defaults.set(["settings.endpoint": Self.primary, "settings.backupEndpoint": "",
                          "settings.authHeader": Self.token], forKey: "settings.endpointConfiguration")
            store.writeFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.isEndpointRecordUnavailable)
            #expect(settings.hasEndpoint)  // 让发送入口报读取失败，而不是「未配置」
            #expect(defaults.dictionary(forKey: "settings.endpointConfiguration") != nil)
            #expect(!settings.reloadEndpointRecordIfUnavailable())

            store.writeFailure = nil
            #expect(settings.reloadEndpointRecordIfUnavailable())
            #expect(settings.endpoint == Self.primary && settings.authorizationHeader == Self.token)
            #expect(defaults.object(forKey: "settings.endpointConfiguration") == nil)
        }
    }

    @Test func savingNewSettingsAfterAFailedMigrationRetiresTheLegacyValues() throws {
        try withDefaults { defaults, store in
            defaults.set(Self.primary, forKey: "settings.endpoint")
            store.writeFailure = errSecInteractionNotAllowed
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            store.writeFailure = nil
            let replacement = AppSettings.EndpointDraft(endpoint: "https://replacement.example.test/hook",
                                                        backupEndpoint: "", authorizationHeader: "Bearer new")
            #expect(settings.applyEndpointDraft(replacement))
            #expect(defaults.object(forKey: "settings.endpoint") == nil)
            // 旧值不会在下次启动时覆盖用户刚保存的新配置。
            #expect(AppSettings(defaults: defaults, endpointStore: store).endpointDraft == replacement)
        }
    }

    // MARK: 读取失败停止发送

    @Test func keychainReadFailureBlocksManualAndBackgroundSending() async throws {
        try await withDefaultsAsync { defaults, store in
            let saved = AppSettings(defaults: defaults, endpointStore: store)
            #expect(saved.applyEndpointDraft(Self.draft))
            saved.setBackgroundPushEnabled(true, with: saved.endpointDraft)
            #expect(saved.backgroundPushEnabled)

            store.readFailure = errSecInteractionNotAllowed
            let locked = AppSettings(defaults: defaults, endpointStore: store)
            #expect(locked.endpointRecordStatus == .unavailable)
            #expect(locked.backgroundPushEnabled)
            #expect(locked.endpoint.isEmpty && locked.backupEndpoint.isEmpty && locked.authorizationHeader.isEmpty)
            #expect(BackgroundDelivery(settings: locked, health: HealthKitManager()).currentConfiguration() == nil)
            // 「完成」不改动时不能用空值覆盖锁住的记录。
            #expect(locked.applyEndpointDraft(locked.endpointDraft))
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

    @Test func corruptRecordIsTreatedAsUnavailable() throws {
        try withDefaults { defaults, store in
            #expect(AppSettings(defaults: defaults, endpointStore: store).applyEndpointDraft(Self.draft))
            store.data = Data("not json".utf8)
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(settings.isEndpointRecordUnavailable)
            #expect(settings.endpoint.isEmpty && settings.authorizationHeader.isEmpty)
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
        try withDefaults { defaults, store in
            let settings = AppSettings(defaults: defaults, endpointStore: store)
            #expect(!settings.applyEndpointDraft(draft))
            #expect(store.data == nil)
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

    @Test func httpFailureSummaryRedactsEchoedTokenAndAddress() async throws {
        let token = Self.token
        let primary = Self.primary
        let sender = HTTPSender(endpoint: primary, authorizationHeader: " \(token) ")
        do {
            _ = try await sender.send(Data("{}".utf8)) { request, _ in
                let echo = "invalid credentials: \(token) for \(primary) token=kc-secret-token-123"
                let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return .response(Data(echo.utf8), response)
            }
            Issue.record("401 must fail")
        } catch SenderError.httpStatus(let status, let body) {
            #expect(status == 401)
            let message = SenderError.httpStatus(status, body: body).localizedDescription
            #expect(message.contains("401"))
            #expect(!message.contains("kc-secret-token-123"))
            #expect(!message.contains("url-secret-456"))
            #expect(!message.contains("receiver.example.test/hook"))
        }
    }

    // MARK: 真实钥匙串（测试专用 service，不碰应用记录）

    @Test func systemKeychainRoundTripUsesAfterFirstUnlockThisDeviceOnly() throws {
        let store = KeychainEndpointRecordStore(service: "cn.Teethe.HealthExporter.endpoint.tests.\(UUID())")
        defer { try? store.delete() }
        #expect(try store.read() == nil)
        try store.write(Data("first".utf8))
        try store.write(Data("second".utf8))
        #expect(try store.read() == Data("second".utf8))

        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: store.service,
                                    kSecAttrAccount as String: store.account,
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        try store.delete()
        #expect(try store.read() == nil)
        try store.delete()  // 不存在也算成功
    }

    // MARK: 辅助

    private static func encodedRecord(_ draft: AppSettings.EndpointDraft) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "endpoint": draft.endpoint,
                                                    "backupEndpoint": draft.backupEndpoint,
                                                    "authorizationHeader": draft.authorizationHeader])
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

    private func withDefaults(_ body: (UserDefaults, InMemoryEndpointRecordStore) throws -> Void) throws {
        let suite = "EndpointKeychainTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, InMemoryEndpointRecordStore())
    }

    private func withDefaultsAsync(_ body: (UserDefaults, InMemoryEndpointRecordStore) async throws -> Void) async throws {
        let suite = "EndpointKeychainTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults, InMemoryEndpointRecordStore())
    }

    private nonisolated final class RecordingSender: ExportSender, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }

        func send(_ data: Data) async throws -> SendReceipt {
            lock.withLock { calls += 1 }
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        }
    }

    @MainActor
    private struct ModelFixture {
        let fileURL: URL
        let model: ExportModel

        init(settings: AppSettings, sender: any ExportSender) throws {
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
