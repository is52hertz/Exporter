//
//  FileUploadTests.swift
//  ExporterTests
//
//  08b：手动发送从导出文件上传，不把整份文件读进内存。
//  路由规则（主备回退、结果不确定不改发、HTTP 备用走直连会话、撤销检查）与内存数据完全相同。
//  传输全部注入，不联网；端到端用例只用本地 URLProtocol 替身。
//

import Foundation
import Testing
import os
@testable import Exporter

struct FileUploadSenderTests {
    private static let preHTTP = POSTAttemptSummary(metricsReports: [.init(transactions: [.init(fetchType: .networkLoad)])])

    /// 请求不带 httpBody，body 是文件本身；方法、头和主地址的短空闲时限照旧。
    @Test func fileUploadPassesTheFileAndKeepsHeaders() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let receipt = try await fixture.send { _ in .ok }
        #expect(receipt == SendReceipt(destination: .primary, host: "primary.test"))
        let call = try #require(fixture.calls.first)
        #expect(fixture.calls.count == 1)
        #expect(call.body == .file(fixture.fileURL))
        #expect(call.request.httpBody == nil)
        #expect(call.request.httpBodyStream == nil)
        #expect(call.request.httpMethod == "POST")
        #expect(call.request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(call.request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(call.request.timeoutInterval == 10)
        #expect(call.session === HTTPSender.secureSession)
    }

    /// 主地址被证明没连上：同一个文件改发备用地址一次。
    @Test func provenConnectFailureFallsBackWithTheSameFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let receipt = try await fixture.send { host in
            host == "primary.test" ? .fail(.cannotConnectToHost, Self.preHTTP) : .ok
        }
        #expect(receipt == SendReceipt(destination: .backup, host: "backup.test"))
        #expect(fixture.calls.map(\.request.url?.host) == ["primary.test", "backup.test"])
        #expect(fixture.calls.allSatisfy { $0.body == .file(fixture.fileURL) && $0.request.httpBody == nil })
    }

    /// 报告实际尝试的角色（只报，不改路由和错误分类）：主地址没连上、备用地址结果未确认时，最后尝试的是备用地址。
    @Test func attemptObserverReportsTheRolesActuallyTried() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        await #expect(throws: (any Error).self) {
            try await fixture.send { host in
                host == "primary.test" ? .fail(.cannotConnectToHost, Self.preHTTP) : .fail(.networkConnectionLost, POSTAttemptSummary())
            }
        }
        #expect(fixture.attemptedRoles == [.primary, .backup])

        let direct = try Fixture()
        defer { direct.cleanUp() }
        _ = try await direct.send { _ in .ok }
        #expect(direct.attemptedRoles == [.primary], "主地址成功时不尝试备用地址")
    }

    /// 已经看到 HTTP 往来后失败：结果不确定，不改发备用地址。
    @Test func uncertainFailureDoesNotFallBack() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let sentBody = POSTAttemptSummary(metricsReports: [.init(transactions: [
            .init(fetchType: .networkLoad, completedConnection: true, requestBodyBytes: 2)
        ])])
        do {
            _ = try await fixture.send { _ in .fail(.networkConnectionLost, sentBody) }
            Issue.record("An interrupted upload must not produce a receipt")
        } catch SenderError.unconfirmedDelivery {
        } catch {
            Issue.record("Expected unconfirmed delivery, got \(error)")
        }
        #expect(fixture.calls.count == 1)
        #expect(fixture.calls.first?.request.url?.host == "primary.test")
    }

    /// HTTP 状态失败按状态码报，不改发。
    @Test func httpStatusFailureDoesNotFallBack() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        do {
            _ = try await fixture.send { _ in .status(500) }
            Issue.record("500 must fail")
        } catch SenderError.httpStatus(let code) {
            #expect(code == 500)
        }
        #expect(fixture.calls.count == 1)
    }

    /// 局域网 HTTP 备用地址：文件上传同样走不经系统代理的直连会话。
    @Test func httpBackupUsesTheDirectSession() async throws {
        let fixture = try Fixture(backup: "http://192.168.1.9/hook")
        defer { fixture.cleanUp() }
        let receipt = try await fixture.send { host in
            host == "primary.test" ? .fail(.timedOut, Self.preHTTP) : .ok
        }
        #expect(receipt == SendReceipt(destination: .backup, host: "192.168.1.9"))
        #expect(fixture.calls.last?.session === HTTPSender.directHTTPBackupSession)
        #expect(fixture.calls.last?.body == .file(fixture.fileURL))
    }

    /// 发送许可已撤销：不发起任何上传。
    @Test func revokedPermissionStartsNoUpload() async throws {
        let authorization = POSTStartAuthorization()
        authorization.invalidate()
        let fixture = try Fixture(startAuthorization: authorization)
        defer { fixture.cleanUp() }
        await #expect(throws: CancellationError.self) {
            _ = try await fixture.send { _ in .ok }
        }
        #expect(fixture.calls.isEmpty)
    }

    /// 真实 URLSession（本地 URLProtocol 替身）：走上传任务，接收端拿到的字节与文件一致，2xx 才算成功。
    @Test func realSessionUploadsTheFileBytes() async throws {
        let content = Data(#"{"schemaVersion":3,"groups":[]}"#.utf8)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).json")
        try content.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UploadStub.self]
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let path = "/hook-\(UUID().uuidString)"
        let sender = HTTPSender(endpoint: "https://upload.test\(path)", authorizationHeader: "Bearer t", session: session)

        let receipt = try await sender.send(fileAt: fileURL)

        #expect(receipt == SendReceipt(destination: .primary, host: "upload.test"))
        #expect(UploadStub.received(path: path) == content)
        #expect(FileManager.default.fileExists(atPath: fileURL.path), "发送不删除导出文件")
    }

    // MARK: 替身

    private enum Reply: Sendable {
        case ok
        case status(Int)
        case fail(URLError.Code, POSTAttemptSummary)
    }

    private nonisolated final class Fixture: Sendable {
        struct Call: Sendable {
            let request: URLRequest
            let body: UploadBody
            let session: URLSession
        }

        let fileURL: URL
        let sender: HTTPSender
        private let log = OSAllocatedUnfairLock(initialState: [Call]())
        private let attempted = OSAllocatedUnfairLock(initialState: [SendReceipt.Destination]())

        init(backup: String = "https://backup.test/hook", startAuthorization: POSTStartAuthorization? = nil) throws {
            fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("file-upload-\(UUID().uuidString).json")
            try Data("{}".utf8).write(to: fileURL)
            let attempted = self.attempted
            sender = HTTPSender(endpoint: "https://primary.test/hook", backupEndpoint: backup,
                                authorizationHeader: " Bearer test-token ", startAuthorization: startAuthorization,
                                attemptObserver: { role in attempted.withLock { $0.append(role) } })
        }

        var calls: [Call] { log.withLock { $0 } }
        /// 发送方报告的、依次尝试的角色。
        var attemptedRoles: [SendReceipt.Destination] { attempted.withLock { $0 } }

        func send(_ reply: @escaping @Sendable (String?) -> Reply) async throws -> SendReceipt {
            try await sender.send(fileAt: fileURL) { [self] request, body, session in
                log.withLock { $0.append(Call(request: request, body: body, session: session)) }
                switch reply(request.url?.host) {
                case .ok:
                    return Self.response(204, request)
                case .status(let code):
                    return Self.response(code, request)
                case .fail(let code, let summary):
                    return .failure(URLError(code), summary)
                }
            }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: fileURL) }

        private static func response(_ status: Int, _ request: URLRequest) -> POSTOutcome {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                return .failure(URLError(.badServerResponse), POSTAttemptSummary())
            }
            return .response(response)
        }
    }

    /// 记下每个路径收到的请求体（上传任务交给 URLProtocol 的是 httpBodyStream）。
    private nonisolated final class UploadStub: URLProtocol, @unchecked Sendable {
        private static let bodies = OSAllocatedUnfairLock(initialState: [String: Data]())

        static func received(path: String) -> Data? { bodies.withLock { $0[path] } }

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "upload.test" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    body.append(buffer, count: read)
                }
                stream.close()
            }
            let received = body
            Self.bodies.withLock { $0[url.path] = received }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}

/// 手动发送经模型走文件上传：发送的是当前导出文件本身，上传期间文件一直在。
@MainActor
struct ManualFileUploadModelTests {
    @Test func manualSendUploadsTheExportFileItself() async throws {
        let suite = "ManualFileUploadModelTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let fileURL = try ExportFileStore.makeTestExportFile(Data("{\"rows\":[]}".utf8), tag: "ManualFileUploadModelTests")
        defer {
            try? FileManager.default.removeItem(at: fileURL)
            defaults.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.endpoint = "https://receiver.example.test/health"
        let probe = UploadProbe()
        let sender = ProbedSender(sender: HTTPSender(endpoint: settings.endpoint, authorizationHeader: nil), probe: probe)
        let model = ExportModel(settings: settings, health: HealthKitManager(), manualSender: sender)
        model.exportFileURL = fileURL
        model.sampleCount = 1
        model.showPreview = true

        await model.send()

        let seen = probe.seen
        #expect(seen.count == 1)
        #expect(seen.first?.body == .file(fileURL))
        #expect(seen.first?.hadHTTPBody == false)
        #expect(seen.first?.fileExisted == true, "上传期间文件存在")
        #expect(model.manualSendOutcome?.result == .success(sampleCount: 1, destination: .primary))
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    private nonisolated final class UploadProbe: Sendable {
        struct Seen: Sendable {
            let body: UploadBody
            let hadHTTPBody: Bool
            let fileExisted: Bool
        }

        private let log = OSAllocatedUnfairLock(initialState: [Seen]())
        var seen: [Seen] { log.withLock { $0 } }

        func record(_ request: URLRequest, _ body: UploadBody) -> POSTOutcome {
            var exists = false
            if case .file(let url) = body { exists = FileManager.default.fileExists(atPath: url.path) }
            let existed = exists
            log.withLock { $0.append(Seen(body: body, hadHTTPBody: request.httpBody != nil, fileExisted: existed)) }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                return .failure(URLError(.badServerResponse), POSTAttemptSummary())
            }
            return .response(response)
        }
    }

    private nonisolated struct ProbedSender: ExportFileSender {
        let sender: HTTPSender
        let probe: UploadProbe

        func send(fileAt url: URL) async throws -> SendReceipt {
            try await sender.send(fileAt: url) { request, body, _ in probe.record(request, body) }
        }
    }
}
