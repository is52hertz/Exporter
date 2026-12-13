import Foundation
import Testing
@testable import Exporter

struct ResponseLimitTests {
    // MARK: 摘要

    @Test func chineseSummaryIsCutOnACharacterBoundary() throws {
        let body = String(repeating: "服务器内部错误", count: 60)  // 420 个汉字
        let summary = try #require(ResponseSummary.make(from: Data(body.utf8)))
        #expect(summary.count == ResponseSummary.maxCharacters + 1)
        #expect(summary.hasSuffix("…"))
        #expect(body.hasPrefix(String(summary.dropLast())))
        #expect(!summary.contains("\u{FFFD}"))
    }

    @Test func emojiClustersAreNotSplit() throws {
        let family = "👨‍👩‍👧‍👦"
        let body = "错" + String(repeating: family, count: 300)
        let summary = try #require(ResponseSummary.make(from: Data(body.utf8)))
        #expect(summary.count <= ResponseSummary.maxCharacters + 1)
        #expect(summary.dropFirst().dropLast().allSatisfy { String($0) == family })
    }

    @Test func byteCapInsideAMultibyteCharacterLeavesNoReplacementCharacter() throws {
        // 1366 × 3 字节 > 4096，字节上限会切在一个汉字中间。
        let body = Data(String(repeating: "汉", count: 1366).utf8)
        #expect(body.count > ResponseSummary.maxRetainedBytes)
        let summary = try #require(ResponseSummary.make(from: body.prefix(ResponseSummary.maxRetainedBytes)))
        #expect(!summary.contains("\u{FFFD}"))
        #expect(summary.count == ResponseSummary.maxCharacters + 1)
    }

    @Test func controlAndBidiCharactersAreStripped() throws {
        let body = "bad\u{0}\u{7}request\r\n\tline\u{202E}two\u{2028}end\u{1B}[31m"
        let summary = try #require(ResponseSummary.make(from: Data(body.utf8)))
        #expect(summary.unicodeScalars.allSatisfy { scalar in
            let category = scalar.properties.generalCategory
            return category != .control && category != .format
                && category != .lineSeparator && category != .paragraphSeparator
        })
        #expect(summary == "bad request linetwo end [31m")
        #expect(ResponseSummary.make(from: Data(" \r\n\t".utf8)) == nil)
        #expect(ResponseSummary.make(from: Data()) == nil)
    }

    // MARK: 传输层

    @Test func delegateDiscardsSuccessBodyAndCapsErrorBody() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://delegate.test/hook"))
        let chunk = Data(repeating: 0x41, count: 64 * 1024)

        for (status, expected) in [(200, 0), (204, 0), (500, ResponseSummary.maxRetainedBytes)] {
            let task = session.dataTask(with: url)
            defer { task.cancel() }
            let delegate = NoRedirectDelegate(recordsPostEvidence: true)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
            for _ in 0..<32 { delegate.urlSession(session, dataTask: task, didReceive: chunk) }
            #expect(delegate.retainedResponseBodyBytes == expected, "status \(status)")
        }
    }

    @Test func largeMultiChunkSuccessIsConsumedAndConfirmed() async throws {
        let receipt = try await Self.sender(host: "large-ok.test").send(Data("{}".utf8))
        #expect(receipt.destination == .primary)
        #expect(receipt.host == "large-ok.test")
    }

    @Test func largeMultiChunkFailureShowsOnlyStatusAndShortSummary() async throws {
        do {
            _ = try await Self.sender(host: "large-fail.test").send(Data("{}".utf8))
            Issue.record("500 must fail")
        } catch SenderError.httpStatus(let status, let body) {
            #expect(status == 500)
            let summary = try #require(body)
            #expect(summary.count == ResponseSummary.maxCharacters + 1)
            #expect(summary.hasPrefix("错误详情"))
            #expect(!summary.contains("\u{FFFD}"))
            let message = SenderError.httpStatus(status, body: body).localizedDescription
            #expect(message.count < 260)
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

    private static func sender(host: String) -> HTTPSender {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedStub.self]
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        return HTTPSender(endpoint: "https://\(host)/hook", authorizationHeader: "Bearer stub-token", session: session)
    }

    /// 分多块返回大响应；按主机名选择场景，便于并行测试。
    private nonisolated final class ChunkedStub: URLProtocol, @unchecked Sendable {
        private static let hosts: Set<String> = ["large-ok.test", "large-fail.test", "interrupted-ok.test"]

        override class func canInit(with request: URLRequest) -> Bool { hosts.contains(request.url?.host ?? "") }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let status = host == "large-fail.test" ? 500 : 200
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let text = String(repeating: "错误详情：数据库连接超时。\n", count: 2000)  // ≈ 76 KB
            let chunk = Data(text.utf8)
            let chunks = host == "interrupted-ok.test" ? 2 : 24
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
