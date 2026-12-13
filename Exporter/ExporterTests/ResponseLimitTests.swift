import Foundation
import Testing
@testable import Exporter

struct ResponseLimitTests {
    // MARK: 传输层

    @Test func delegateReadsButNeverKeepsAnyResponseBody() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://delegate.test/hook"))
        let chunk = Data(repeating: 0x41, count: 64 * 1024)

        for status in [200, 204, 401, 500] {
            let task = session.dataTask(with: url)
            defer { task.cancel() }
            let delegate = NoRedirectDelegate(recordsPostEvidence: true)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
            for _ in 0..<32 { delegate.urlSession(session, dataTask: task, didReceive: chunk) }
            // 只计数，不保存内容。
            #expect(delegate.discardedResponseBodyBytes == 32 * chunk.count, "status \(status)")
        }
    }

    // MARK: 失败文案只含状态码和本地建议

    @Test(arguments: zip([401, 403, 404, 413, 500, 503, 418],
                         ["Authorization", "Authorization", "路径", "日期段", "稍后重试", "稍后重试", "接收端的配置"]))
    func statusMessagesUseFixedLocalAdvice(_ status: Int, _ hint: String) {
        let message = SenderError.httpStatus(status).localizedDescription
        #expect(message.hasPrefix("服务器返回 \(status)。"))
        #expect(message.contains(hint))
    }

    /// 服务器只回显查询参数值、短令牌、路径或健康字段时，过滤完整字符串挡不住；现在响应体根本不进文案。
    @Test func echoedFragmentsNeverReachTheErrorMessage() async throws {
        do {
            _ = try await Self.sender(host: "echo-fail.test", query: "?key=q9", token: "Bearer t1")
                .send(Data("{}".utf8))
            Issue.record("401 must fail")
        } catch let error as SenderError {
            guard case .httpStatus(let status) = error else { throw error }
            #expect(status == 401)
            let message = error.localizedDescription
            #expect(message == "服务器返回 401。" + SenderError.statusAdvice(401))
            for fragment in Self.echoFragments { #expect(!message.contains(fragment), "\(fragment)") }
        }
    }

    @Test func largeMultiChunkSuccessIsConsumedAndConfirmed() async throws {
        let receipt = try await Self.sender(host: "large-ok.test").send(Data("{}".utf8))
        #expect(receipt.destination == .primary)
        #expect(receipt.host == "large-ok.test")
    }

    @Test func largeMultiChunkFailureShowsOnlyTheStatus() async throws {
        do {
            _ = try await Self.sender(host: "large-fail.test").send(Data("{}".utf8))
            Issue.record("500 must fail")
        } catch let error as SenderError {
            guard case .httpStatus(let status) = error else { throw error }
            #expect(status == 500)
            #expect(!error.localizedDescription.contains("错误详情"))
            #expect(error.localizedDescription == "服务器返回 500。" + SenderError.statusAdvice(500))
        }
    }

    @Test func successStatusFollowedByInterruptedBodyIsNotASuccess() async throws {
        do {
            let receipt = try await Self.sender(host: "interrupted-ok.test").send(Data("{}".utf8))
            Issue.record("An interrupted 200 response must not produce a receipt: \(receipt)")
        } catch SenderError.interruptedSuccessResponse(let status) {
            #expect(status == 200)
        } catch SenderError.unconfirmedDelivery {
            // URLProtocol 未必提供含状态码的事务指标；同样不能算作成功，也不能改发。
        }
    }

    /// 回显片段：查询参数值、短令牌、路径、健康数据字段。
    private nonisolated static let echoFragments = ["q9", "t1", "/hook", "heartRate", "72 bpm", "HKQuantityTypeIdentifier"]

    private static func sender(host: String, query: String = "", token: String = "Bearer stub-token") -> HTTPSender {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedStub.self]
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        return HTTPSender(endpoint: "https://\(host)/hook\(query)", authorizationHeader: token, session: session)
    }

    /// 分多块返回大响应；按主机名选择场景，便于并行测试。
    private nonisolated final class ChunkedStub: URLProtocol, @unchecked Sendable {
        private static let hosts: Set<String> = ["large-ok.test", "large-fail.test", "interrupted-ok.test", "echo-fail.test"]

        override class func canInit(with request: URLRequest) -> Bool { hosts.contains(request.url?.host ?? "") }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let status = switch host {
            case "large-fail.test": 500
            case "echo-fail.test": 401
            default: 200
            }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let text = host == "echo-fail.test"
                ? "invalid q9 t1 at /hook {\"type\":\"HKQuantityTypeIdentifier.heartRate\",\"value\":\"72 bpm\"}"
                : String(repeating: "错误详情：数据库连接超时。\n", count: 2000)  // ≈ 76 KB
            let chunk = Data(text.utf8)
            let chunks = switch host {
            case "interrupted-ok.test": 2
            case "echo-fail.test": 1
            default: 24
            }
            for _ in 0..<chunks { client?.urlProtocol(self, didLoad: chunk) }
            if host == "interrupted-ok.test" {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {}
    }
}
