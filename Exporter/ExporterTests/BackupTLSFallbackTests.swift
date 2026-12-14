import Foundation
import Testing
@testable import Exporter

/// 主地址证书 / TLS 失败：不改发备用地址，报给用户。
let primaryTLSFailureCodes: [URLError.Code] = [.secureConnectionFailed, .serverCertificateHasBadDate,
                                               .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                                               .serverCertificateNotYetValid, .clientCertificateRejected,
                                               .clientCertificateRequired]

/// 主地址在接受任何请求字节前就不可达：有「未建立连接」证据时仍改发备用地址。
let preservedFallbackCodes: [URLError.Code] = [.timedOut, .cannotConnectToHost, .cannotFindHost,
                                               .dnsLookupFailed, .notConnectedToInternet]

/// 连接前失败的证据：唯一一笔全新的 networkLoad，没有任何连接或 HTTP 活动。
let manualPreconnectEvidence = POSTAttemptSummary(metricsReports: [.init(transactions: [.init(fetchType: .networkLoad)])])

/// 手动发送（预览里「发送到 API」，从文件上传）：真实 HTTPSender 路由，只替换传输层。
@MainActor
struct ManualBackupTLSTests {
    @Test(arguments: primaryTLSFailureCodes, ["", "https://backup.example.test/hook", "http://192.168.1.9/hook"])
    func certificateFailureOnPrimaryNeverReachesBackupAndIsShown(_ code: URLError.Code, backup: String) async throws {
        let fixture = try Fixture(primaryFailure: code, backup: backup)
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(await fixture.transport.hosts == ["primary.example.test"], "备用主机不能收到任何请求")
        #expect(fixture.model.manualSendOutcome?.result == .failure)
        let hasBackup = !backup.isEmpty
        let expected = hasBackup
            ? "与主地址的安全连接或证书出错，数据未发送，也没有改发备用地址。请检查主地址的服务器证书。"
            : "与主地址的安全连接或证书出错，数据未发送。请检查主地址的服务器证书。"
        #expect(fixture.model.errorMessage == expected)
        #expect(fixture.model.errorMessage
                == SenderError.secureConnectionFailed(destination: .primary, deliveryUnconfirmed: false,
                                                      backupConfigured: hasBackup).localizedDescription)
        for settings in [fixture.model.settings, try fixture.restartedSettings()] {
            let attempt = try #require(settings.lastSendAttempt)
            #expect(attempt.origin == .manual)
            #expect(attempt.outcome == .failure(httpStatus: nil))
            #expect(attempt.reason == .secureConnection, "重启后原因仍在")
            #expect(settings.lastSendReceipt == nil)
        }
    }

    /// 没有「未建立连接」证据的证书失败：仍是结果未确认（提示可能重复），同时显示证书原因；不改发。
    @Test(arguments: primaryTLSFailureCodes, ["", "http://192.168.1.9/hook"])
    func unprovenCertificateFailureStaysUnconfirmedWithReason(_ code: URLError.Code, backup: String) async throws {
        let evidence = POSTAttemptSummary(metricsReports: [.init(transactions: [
            .init(fetchType: .networkLoad, completedConnection: true, startedSecureConnection: true)
        ])])
        let fixture = try Fixture(primaryFailure: code, backup: backup, evidence: evidence)
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(await fixture.transport.hosts == ["primary.example.test"])
        #expect(fixture.model.manualSendOutcome?.result == .deliveryUnconfirmed)
        let hasBackup = !backup.isEmpty
        let expected = hasBackup
            ? "与主地址的安全连接或证书出错，没有改发备用地址。发送结果未确认，接收端可能已经收到数据，请确认后再决定是否重发。"
            : "与主地址的安全连接或证书出错。发送结果未确认，接收端可能已经收到数据，请确认后再决定是否重发。"
        #expect(fixture.model.errorMessage == expected)
        #expect(fixture.model.errorMessage
                == SenderError.secureConnectionFailed(destination: .primary, deliveryUnconfirmed: true,
                                                      backupConfigured: hasBackup).localizedDescription)
        for settings in [fixture.model.settings, try fixture.restartedSettings()] {
            let attempt = try #require(settings.lastSendAttempt)
            #expect(attempt.outcome == .deliveryUnconfirmed)
            #expect(attempt.reason == .secureConnection)
        }
    }

    /// 已开始 TLS 握手后超时：不改发备用地址，按原超时报错（不是证书原因）。
    @Test func handshakeStartedTimeoutNeverReachesBackup() async throws {
        let evidence = POSTAttemptSummary(metricsReports: [.init(transactions: [
            .init(fetchType: .networkLoad, startedSecureConnection: true)
        ])])
        let fixture = try Fixture(primaryFailure: .timedOut, backup: "http://192.168.1.9/hook", evidence: evidence)
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(await fixture.transport.hosts == ["primary.example.test"])
        #expect(fixture.model.manualSendOutcome?.result == .failure)
        #expect(fixture.model.errorMessage == URLError(.timedOut).localizedDescription)
        #expect(fixture.model.settings.lastSendAttempt?.outcome == .failure(httpStatus: nil))
        #expect(fixture.model.settings.lastSendAttempt?.reason == nil)
    }

    @Test(arguments: preservedFallbackCodes)
    func unreachablePrimaryStillFallsBackToBackup(_ code: URLError.Code) async throws {
        let fixture = try Fixture(primaryFailure: code, backup: "https://backup.example.test/hook")
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(await fixture.transport.hosts == ["primary.example.test", "backup.example.test"])
        #expect(fixture.model.manualSendOutcome?.result == .success(sampleCount: 2, destination: .backup))
        #expect(fixture.model.errorMessage == nil)
        #expect(fixture.model.settings.lastSendReceipt?.destination == .backup)
    }

    /// 主地址连不上、改发 HTTPS 备用地址后备用自身证书出错（有「未建立连接」证据）：
    /// 恰好尝试主→备各一次，弹窗点明备用地址证书、不误导查主地址，记录失败与证书原因并保留文件。
    @Test func backupCertificateFailureAfterFallbackPointsToBackup() async throws {
        let fixture = try Fixture(primaryFailure: .cannotConnectToHost, backup: "https://backup.example.test/hook",
                                  backupFailure: .serverCertificateUntrusted, backupEvidence: manualPreconnectEvidence)
        defer { fixture.cleanUp() }

        await fixture.model.send()

        #expect(await fixture.transport.hosts == ["primary.example.test", "backup.example.test"])
        #expect(fixture.model.manualSendOutcome?.result == .failure)
        let message = try #require(fixture.model.errorMessage)
        #expect(message == "主地址连不上，改发备用地址时安全连接或证书出错，数据未发送。请检查备用地址的服务器证书。")
        #expect(!message.contains("主地址的服务器证书"))
        #expect(!message.contains("没有改发备用地址"))
        #expect(!message.contains("backup.example.test"))
        #expect(!message.contains("Bearer"))
        for settings in [fixture.model.settings, try fixture.restartedSettings()] {
            let attempt = try #require(settings.lastSendAttempt)
            #expect(attempt.origin == .manual)
            #expect(attempt.outcome == .failure(httpStatus: nil))
            #expect(attempt.reason == .secureConnection)
            #expect(settings.lastSendReceipt == nil)
            let kept = try #require(settings.recoverableExport)
            #expect(kept.outcome == .failure)
            #expect(!kept.hasDeliveryRisk)
        }
    }

    /// 主地址连不上、改发 HTTPS 备用地址后备用证书出错且无「未建立连接」证据：
    /// 恰好尝试主→备各一次，弹窗点明备用接收端、保留未确认与重复风险，文件保留为未确认状态。
    @Test func unprovenBackupCertificateFailureAfterFallbackStaysUnconfirmedAndPointsToBackup() async throws {
        let unprovenEvidence = POSTAttemptSummary(metricsReports: [.init(transactions: [
            .init(fetchType: .networkLoad, completedConnection: true, startedSecureConnection: true)
        ])])
        for backupEvidence in [POSTAttemptSummary(), unprovenEvidence] {
            let fixture = try Fixture(primaryFailure: .cannotConnectToHost, backup: "https://backup.example.test/hook",
                                      backupFailure: .serverCertificateUntrusted, backupEvidence: backupEvidence)
            defer { fixture.cleanUp() }

            await fixture.model.send()

            #expect(await fixture.transport.hosts == ["primary.example.test", "backup.example.test"])
            #expect(fixture.model.manualSendOutcome?.result == .deliveryUnconfirmed)
            let message = try #require(fixture.model.errorMessage)
            #expect(message == "主地址连不上，改发备用地址时安全连接或证书出错。发送结果未确认，备用接收端可能已经收到数据，请确认后再决定是否重发。")
            #expect(!message.contains("主地址的服务器证书"))
            #expect(!message.contains("没有改发备用地址"))
            #expect(!message.contains("backup.example.test"))
            #expect(!message.contains("Bearer"))
            for settings in [fixture.model.settings, try fixture.restartedSettings()] {
                let attempt = try #require(settings.lastSendAttempt)
                #expect(attempt.origin == .manual)
                #expect(attempt.outcome == .deliveryUnconfirmed)
                #expect(attempt.reason == .secureConnection)
                #expect(settings.lastSendReceipt == nil)
                let kept = try #require(settings.recoverableExport)
                #expect(kept.outcome == .deliveryUnconfirmed)
                #expect(kept.hasDeliveryRisk)
            }
        }
    }

    /// 记录每个请求的主机：主地址按给定错误失败（带「未建立连接」证据），备用地址默认 204 或按给定错误失败。
    actor Transport {
        let primaryFailure: URLError.Code
        let evidence: POSTAttemptSummary
        let backupFailure: URLError.Code?
        let backupEvidence: POSTAttemptSummary
        private(set) var hosts: [String] = []

        init(primaryFailure: URLError.Code, evidence: POSTAttemptSummary,
             backupFailure: URLError.Code? = nil, backupEvidence: POSTAttemptSummary = POSTAttemptSummary()) {
            self.primaryFailure = primaryFailure
            self.evidence = evidence
            self.backupFailure = backupFailure
            self.backupEvidence = backupEvidence
        }

        func attempt(_ request: URLRequest) -> POSTOutcome {
            let host = request.url?.host ?? ""
            hosts.append(host)
            if host == "primary.example.test" {
                return .failure(URLError(primaryFailure), evidence)
            }
            if let backupFailure {
                return .failure(URLError(backupFailure), backupEvidence)
            }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil) else {
                return .failure(URLError(.badServerResponse), POSTAttemptSummary())
            }
            return .response(response)
        }
    }

    private nonisolated struct RoutedFileSender: ExportFileSender {
        let sender: HTTPSender
        let transport: Transport

        func send(fileAt url: URL) async throws -> SendReceipt {
            try await sender.send(fileAt: url) { request, _, _ in await transport.attempt(request) }
        }
    }

    @MainActor
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let fileURL: URL
        let model: ExportModel
        let transport: Transport

        init(primaryFailure: URLError.Code, backup: String,
             evidence: POSTAttemptSummary = manualPreconnectEvidence,
             backupFailure: URLError.Code? = nil,
             backupEvidence: POSTAttemptSummary = POSTAttemptSummary()) throws {
            let suite = "ManualBackupTLSTests-\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let fileURL = try ExportFileStore.makeTestExportFile(tag: "ManualBackupTLSTests")
            let settings = AppSettings(defaults: defaults)
            settings.endpoint = "https://primary.example.test/hook"
            settings.backupEndpoint = backup
            let transport = Transport(primaryFailure: primaryFailure, evidence: evidence,
                                      backupFailure: backupFailure, backupEvidence: backupEvidence)
            let sender = RoutedFileSender(sender: HTTPSender(endpoint: settings.endpoint, backupEndpoint: settings.backupEndpoint,
                                                             authorizationHeader: "Bearer test"),
                                          transport: transport)
            let model = ExportModel(settings: settings, health: HealthKitManager(), manualSender: sender)
            model.exportFileURL = fileURL
            model.sampleCount = 2
            model.showPreview = true
            self.suite = suite
            self.defaults = defaults
            self.fileURL = fileURL
            self.model = model
            self.transport = transport
        }

        func restartedSettings() throws -> AppSettings {
            AppSettings(defaults: try #require(UserDefaults(suiteName: suite)))
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: fileURL)
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
