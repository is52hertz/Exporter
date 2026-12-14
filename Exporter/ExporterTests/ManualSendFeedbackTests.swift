import Foundation
import Testing
@testable import Exporter

@MainActor
struct ManualSendFeedbackTests {
    @Test(arguments: [SendReceipt.Destination.primary, .backup])
    func confirmedSendPublishesAndPersistsDatedReceipt(destination: SendReceipt.Destination) async throws {
        let undated = SendReceipt(destination: destination, host: "receiver.example.test")
        let fixture = try Fixture(sender: StubSender { url in
            let sent = try Data(contentsOf: url)
            #expect(sent == Data("{}".utf8))
            return undated
        })
        defer { fixture.cleanUp() }
        let previousSync = Date(timeIntervalSince1970: 123)
        fixture.model.settings.lastSyncDate = previousSync
        let startedAt = Date()

        await fixture.model.send()

        let outcome = try #require(fixture.model.manualSendOutcome)
        let receipt = try #require(fixture.model.settings.lastSendReceipt)
        let confirmation = try #require(receipt.confirmedAt)
        #expect(startedAt <= confirmation && confirmation <= Date())
        #expect(receipt == undated.dated(at: confirmation))
        #expect(outcome.result == .success(sampleCount: 3, destination: destination))
        let restarted = AppSettings(defaults: try #require(UserDefaults(suiteName: fixture.suite)))
        #expect(restarted.backgroundNotificationMode == .off)
        #expect(restarted.lastSendReceipt == receipt)
        let attempt = try #require(restarted.lastSendAttempt)
        #expect(attempt == SendAttempt(date: confirmation, origin: .manual,
                                       outcome: .success(sampleCount: 3, destination: destination)))
        #expect(attempt.confirmedHost(from: restarted.lastSendReceipt) == undated.host)
        #expect(attempt.confirmedHost(from: undated) == nil)
        #expect(fixture.model.settings.lastSyncDate == previousSync)
        #expect(fixture.model.errorMessage == nil)
        #expect(!fixture.model.isSending)
    }

    @Test func retryClearsOldFeedbackRejectsDuplicateAndDoesNotOverwriteReceiptOnUnconfirmedDelivery() async throws {
        let sender = RetrySender()
        let fixture = try Fixture(sender: StubSender { _ in try await sender.respond() })
        defer { fixture.cleanUp() }
        let model = fixture.model
        sender.model = model

        await model.send()
        let first = try #require(model.manualSendOutcome)
        let receipt = try #require(model.settings.lastSendReceipt)
        let firstAttempt = try #require(model.settings.lastSendAttempt)
        let retryStartedAt = Date()
        await model.send()

        let restarted = AppSettings(defaults: try #require(UserDefaults(suiteName: fixture.suite)))
        let latest = try #require(restarted.lastSendAttempt)
        #expect(restarted.backgroundNotificationMode == .off)
        #expect(restarted.lastSendReceipt == receipt)
        #expect(latest.origin == .manual && latest.outcome == .deliveryUnconfirmed)
        #expect(retryStartedAt <= latest.date && latest.date <= Date())
        #expect(latest != firstAttempt)
        #expect(latest.confirmedHost(from: receipt) == nil)
        let uncertain = try #require(model.manualSendOutcome)
        #expect(sender.attempts == 2)
        #expect(uncertain.result == .deliveryUnconfirmed)
        #expect(uncertain.id != first.id)
        #expect(model.settings.lastSendReceipt == receipt)
        #expect(model.errorMessage == SenderError.unconfirmedDelivery.localizedDescription)
        #expect(!model.isSending)
        #expect(!model.isWorking)
        model.errorMessage = nil // Dismiss the alert; the strip remains.
        #expect(model.manualSendOutcome?.id == uncertain.id)

        await model.send()
        let next = try #require(model.manualSendOutcome)
        #expect(sender.attempts == 3)
        #expect(next.result == first.result)
        #expect(next.id != first.id && next.id != uncertain.id)
        #expect(model.errorMessage == nil)
    }

    @Test func legacyAndBackgroundReceiptsDoNotPopulatePreviewAndNewArtifactClearsManualSuccess() async throws {
        let primary = SendReceipt(destination: .primary, host: "primary.example.test")
        let fixture = try Fixture(sender: StubSender { _ in primary }, legacyReceipt: Data(
            #"{"destination":"backup","host":"old.example.test"}"#.utf8
        ))
        defer { fixture.cleanUp() }
        let model = fixture.model
        #expect(model.settings.lastSendReceipt == SendReceipt(destination: .backup, host: "old.example.test"))
        #expect(model.settings.lastSendReceipt?.confirmedAt == nil)
        #expect(model.settings.lastSendAttempt == nil)
        #expect(model.manualSendOutcome == nil)

        let background = SendReceipt(destination: .backup, host: "background.example.test").dated(at: Date())
        model.settings.lastSendReceipt = background
        #expect(model.manualSendOutcome == nil)

        await model.send()
        let receipt = try #require(model.settings.lastSendReceipt)
        #expect(model.manualSendOutcome?.result == .success(sampleCount: 3, destination: .primary))
        model.exportFileURL = fixture.fileURL.deletingLastPathComponent().appendingPathComponent("new.json")
        #expect(model.manualSendOutcome == nil)
        #expect(model.settings.lastSendReceipt == receipt)
    }

    @Test(arguments: [false, true])
    func failureStripUsesTransportClassificationWithoutChangingAlert(interruptedSuccess: Bool) async throws {
        let body = "private server response"
        let error: SenderError = interruptedSuccess
            ? .interruptedSuccessResponse(200)
            : .httpStatus(500)
        let fixture = try Fixture(sender: StubSender { _ in throw error })
        defer { fixture.cleanUp() }
        fixture.model.settings.authorizationHeader = "Bearer secret-fixture"
        let prior = SendReceipt(destination: .backup, host: "prior.example.test")
        fixture.model.settings.lastSendReceipt = prior

        await fixture.model.send()

        let outcome = try #require(fixture.model.manualSendOutcome)
        #expect(outcome.result == (interruptedSuccess ? .deliveryUnconfirmed : .failure))
        #expect(fixture.model.errorMessage == error.localizedDescription)
        let defaults = try #require(UserDefaults(suiteName: fixture.suite))
        let restarted = AppSettings(defaults: defaults)
        #expect(restarted.backgroundNotificationMode == .off)
        #expect(restarted.lastSendReceipt == prior)
        #expect(restarted.lastSendAttempt?.outcome == (interruptedSuccess ? .deliveryUnconfirmed : .failure(httpStatus: 500)))
        let stored = try #require(defaults.data(forKey: "settings.lastSendAttempt.v1"))
        let encoded = String(decoding: stored, as: UTF8.self)
        #expect(!encoded.contains(body))
        #expect(!encoded.contains("receiver.example.test"))
        #expect(!encoded.contains("secret-fixture"))
        fixture.model.errorMessage = nil
        #expect(fixture.model.manualSendOutcome?.id == outcome.id)
    }

    @Test func cancelledSendProducesNoOutcomeOrAlert() async throws {
        let fixture = try Fixture(sender: StubSender { _ in throw CancellationError() })
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(fixture.model.manualSendOutcome == nil)
        #expect(fixture.model.settings.lastSendReceipt == nil)
        #expect(fixture.model.settings.lastSendAttempt == nil)
        #expect(fixture.model.errorMessage == nil)
        #expect(!fixture.model.isSending)
    }

    @Test func taskCancelledBeforeManualSendDoesNotReachSender() async throws {
        let fixture = try Fixture(sender: StubSender { _ in
            Issue.record("A cancelled send must not reach the sender")
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        })
        defer { fixture.cleanUp() }
        let task = Task { await fixture.model.send() }
        task.cancel()
        await task.value

        #expect(fixture.model.settings.lastSendAttempt == nil)
        #expect(fixture.model.settings.lastSendReceipt == nil)
    }

    @Test(arguments: [false, true])
    func emptyOrMissingArtifactDoesNotReplaceAttempt(missing: Bool) async throws {
        let fixture = try Fixture(sender: StubSender { _ in
            Issue.record("An empty or unreadable artifact must not reach the sender")
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        })
        defer { fixture.cleanUp() }
        let prior = SendAttempt(date: Date(timeIntervalSince1970: 123), origin: .background,
                                outcome: .deliveryUnconfirmed)
        fixture.model.settings.lastSendAttempt = prior
        let priorReceipt = SendReceipt(destination: .primary, host: "prior.example.test")
            .dated(at: Date(timeIntervalSince1970: 100))
        fixture.model.settings.lastSendReceipt = priorReceipt
        if missing {
            try FileManager.default.removeItem(at: fixture.fileURL)
        } else {
            try Data().write(to: fixture.fileURL, options: .atomic)
        }

        await fixture.model.send()

        // 不发请求（传输里的 Issue.record 守着），不覆盖上次发送记录和收据，重启后也一样。
        #expect(fixture.model.settings.lastSendAttempt == prior)
        #expect(fixture.model.settings.lastSendReceipt == priorReceipt)
        let restarted = AppSettings(defaults: try #require(UserDefaults(suiteName: fixture.suite)))
        #expect(restarted.lastSendAttempt == prior)
        #expect(restarted.lastSendReceipt == priorReceipt)
        // 发送前就失败：给出各自的原因（空文件提示重新导出），不静默返回，也不说「文件已保留」。
        #expect(fixture.model.errorMessage == (missing ? RecoveryCopy.unreadableFile : RecoveryCopy.emptyFile))
        if !missing {
            #expect(RecoveryCopy.emptyFile.contains("重新导出"))
        }
        // 提示在预览里弹出（预览仍开着），不当成发送失败，也不留待恢复标记。
        #expect(fixture.model.showPreview)
        #expect(fixture.model.manualSendOutcome == nil)
        #expect(fixture.model.settings.recoverableExport == nil)
        #expect(!fixture.model.isSending)
        #expect(!fixture.model.isWorking)
    }

    @Test(arguments: [false, true])
    func closingPreviewWhileSendingSuppressesPreviewFeedbackButPersistsAttempt(confirmed: Bool) async throws {
        let sender = ClosingSender()
        let fixture = try Fixture(sender: StubSender { _ in try await sender.respond(confirmed: confirmed) })
        defer { fixture.cleanUp() }
        sender.model = fixture.model

        await fixture.model.send()

        #expect(!fixture.model.showPreview)
        #expect(fixture.model.manualSendOutcome == nil)
        #expect(fixture.model.errorMessage == nil)
        #expect((fixture.model.settings.lastSendReceipt?.confirmedAt != nil) == confirmed)
        let restarted = AppSettings(defaults: try #require(UserDefaults(suiteName: fixture.suite)))
        #expect(restarted.lastSendAttempt?.outcome == (confirmed ? .success(sampleCount: 3, destination: .primary) : .deliveryUnconfirmed))
        fixture.model.showPreview = true
        #expect(fixture.model.manualSendOutcome == nil)
    }

    @MainActor
    private final class ClosingSender {
        weak var model: ExportModel?

        func respond(confirmed: Bool) throws -> SendReceipt {
            let model = try #require(self.model)
            #expect(model.isSending)
            model.showPreview = false
            guard confirmed else { throw SenderError.unconfirmedDelivery }
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        }
    }

    private nonisolated struct StubSender: ExportFileSender {
        let respond: @Sendable (URL) async throws -> SendReceipt

        func send(fileAt url: URL) async throws -> SendReceipt {
            try await respond(url)
        }
    }

    @MainActor
    private final class RetrySender {
        weak var model: ExportModel?
        private(set) var attempts = 0

        func respond() async throws -> SendReceipt {
            attempts += 1
            if attempts == 2 {
                let model = try #require(self.model)
                #expect(model.isSending)
                #expect(model.manualSendOutcome == nil)
                await model.send() // Simulates a second tap while the transport is awaiting confirmation.
                throw SenderError.unconfirmedDelivery
            }
            return SendReceipt(destination: .primary, host: "receiver.example.test")
        }
    }

    @MainActor
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let fileURL: URL
        let model: ExportModel

        init(sender: any ExportFileSender, legacyReceipt: Data? = nil) throws {
            let suite = "ManualSendFeedbackTests-\(UUID())"
            let fileURL = try ExportFileStore.makeTestExportFile(tag: "ManualSendFeedbackTests")
            let defaults = try #require(UserDefaults(suiteName: suite))
            if let legacyReceipt {
                defaults.set(legacyReceipt, forKey: "settings.lastSendReceipt")
            }
            let settings = AppSettings(defaults: defaults)
            settings.endpoint = "https://receiver.example.test/health"
            let model = ExportModel(settings: settings, health: HealthKitManager(), manualSender: sender)
            model.exportFileURL = fileURL
            model.sampleCount = 3
            model.showPreview = true
            self.suite = suite
            self.defaults = defaults
            self.fileURL = fileURL
            self.model = model
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: fileURL)
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
