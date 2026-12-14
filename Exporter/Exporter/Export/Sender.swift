//
//  Sender.swift
//  Exporter
//
//  可插拔的 JSON 发送层。
//

import CFNetwork
import Darwin
import Foundation
import os

/// 将已编码的 JSON 负载发送到目的地（后台推送：每页有上限，留在内存）。
nonisolated protocol ExportSender: Sendable {
    func send(_ data: Data) async throws -> SendReceipt
}

/// 手动发送：直接从已写好的导出文件上传（URLSession 按需读取文件），不把整份文件读进内存。
nonisolated protocol ExportFileSender: Sendable {
    func send(fileAt url: URL) async throws -> SendReceipt
}

/// 一次 POST 的请求体：内存里的数据（后台分页）或已落盘的导出文件（手动发送）。
nonisolated enum UploadBody: Sendable, Equatable {
    case data(Data)
    case file(URL)
}

nonisolated struct SendReceipt: Codable, Equatable, Sendable {
    enum Destination: String, Codable, Sendable { case primary, backup }
    enum Origin: String, Codable, Sendable { case manual, background }

    let destination: Destination
    let host: String
    // Older saved receipts have no confirmation time or origin.
    let confirmedAt: Date?
    let origin: Origin?

    init(destination: Destination, host: String, confirmedAt: Date? = nil, origin: Origin? = nil) {
        self.destination = destination
        self.host = host
        self.confirmedAt = confirmedAt
        self.origin = origin
    }

    func dated(at date: Date, origin: Origin = .manual) -> Self {
        Self(destination: destination, host: host, confirmedAt: date, origin: origin)
    }
}

/// 错误文案只带主机名，不回显完整地址（路径、查询参数可能含密钥）或 Authorization 头。
nonisolated enum SenderError: LocalizedError {
    case missingEndpoint
    case invalidURL(host: String?)
    case insecureScheme(host: String?)
    case embeddedCredentials
    case invalidBackupEndpoint
    case unconfirmedDelivery
    /// TLS 握手或证书失败，没有最终 HTTP 状态。只带固定原因，不带系统错误文本或地址。
    /// destination：出错的是主地址还是改发后的备用地址，避免备用证书出错时误导去查主地址。
    /// deliveryUnconfirmed：没有「未建立连接」的证据时仍按结果未确认处理（接收端可能已收到，再发可能重复）。
    /// backupConfigured：主地址出错时是否配置了备用地址，用于决定提示里是否注明「没有改发备用地址」。
    case secureConnectionFailed(destination: SendReceipt.Destination, deliveryUnconfirmed: Bool, backupConfigured: Bool)
    case interruptedSuccessResponse(Int)
    /// 只带状态码：响应体可能回显查询参数、短凭据、路径或健康数据片段，过滤无法保证安全，一律不保留、不显示。
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "未配置 API endpoint。"
        case .invalidURL(let host):
            return "主地址不是合法的 https 地址\(Self.hostNote(host))。"
        case .insecureScheme(let host):
            return "主地址必须使用 https\(Self.hostNote(host))。"
        case .embeddedCredentials:
            return "地址里不能包含用户名或密码，请改用 Authorization 头。"
        case .invalidBackupEndpoint:
            return "备用地址无效。请使用 https://；http:// 只能用于局域网地址。"
        case .unconfirmedDelivery:
            return "发送结果未确认。接收端可能已经收到数据，请确认后再决定是否重发。"
        case .secureConnectionFailed(destination: .primary, deliveryUnconfirmed: false, backupConfigured: true):
            return "与主地址的安全连接或证书出错，数据未发送，也没有改发备用地址。请检查主地址的服务器证书。"
        case .secureConnectionFailed(destination: .primary, deliveryUnconfirmed: false, backupConfigured: false):
            return "与主地址的安全连接或证书出错，数据未发送。请检查主地址的服务器证书。"
        case .secureConnectionFailed(destination: .primary, deliveryUnconfirmed: true, backupConfigured: true):
            return "与主地址的安全连接或证书出错，没有改发备用地址。发送结果未确认，接收端可能已经收到数据，请确认后再决定是否重发。"
        case .secureConnectionFailed(destination: .primary, deliveryUnconfirmed: true, backupConfigured: false):
            return "与主地址的安全连接或证书出错。发送结果未确认，接收端可能已经收到数据，请确认后再决定是否重发。"
        case .secureConnectionFailed(destination: .backup, deliveryUnconfirmed: false, _):
            return "主地址连不上，改发备用地址时安全连接或证书出错，数据未发送。请检查备用地址的服务器证书。"
        case .secureConnectionFailed(destination: .backup, deliveryUnconfirmed: true, _):
            return "主地址连不上，改发备用地址时安全连接或证书出错。发送结果未确认，备用接收端可能已经收到数据，请确认后再决定是否重发。"
        case .interruptedSuccessResponse(let code):
            return "服务器返回 \(code)，但响应未接收完整。请在接收端确认后再决定是否重发。"
        case .httpStatus(let code):
            return "服务器返回 \(code)。\(Self.statusAdvice(code))"
        }
    }

    /// 按状态码给固定的本地建议，不引用服务器返回的任何文字。
    static func statusAdvice(_ code: Int) -> String {
        switch code {
        case 401, 403: return "请检查 Authorization 头是否正确。"
        case 404: return "请检查主地址的路径是否正确。"
        case 413: return "数据量超过接收端限制，可缩短时间段或减少指标后重试。"
        case 429: return "接收端请求过于频繁，请稍后重试。"
        case 300...399: return "接收端要求重定向，为保护数据未跟随，请填写最终地址。"
        case 500...599: return "接收端出错，请稍后重试或检查接收端日志。"
        default: return "请检查接收端的配置。"
        }
    }

    private static func hostNote(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "" }
        return "（\(host)）"
    }
}

/// Serializes revocation with the synchronous start of any POST using this configuration.
/// With a deadline, the permission also lapses once the monotonic clock reaches it, even if
/// nothing has called invalidate() yet (a late watchdog must not let a request start).
nonisolated final class POSTStartAuthorization: Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    private let deadline: ContinuousClock.Instant?
    private let now: @Sendable () -> ContinuousClock.Instant

    init(deadline: ContinuousClock.Instant? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.deadline = deadline
        self.now = now
    }

    func invalidate() {
        valid.withLock { $0 = false }
    }

    func withValidPermission<T: Sendable>(_ action: @Sendable () -> T) -> T? {
        valid.withLock { valid in
            guard valid else { return nil }
            if let deadline, now() >= deadline { return nil }
            return action()
        }
    }
}

/// 通过 HTTP POST 发送 JSON。地址与可选 Authorization 头来自 AppSettings。
nonisolated struct HTTPSender: ExportSender, ExportFileSender {
    let endpoint: String
    let backupEndpoint: String
    let authorizationHeader: String?
    let session: URLSession
    private let startAuthorization: POSTStartAuthorization?
    /// 每次要向某一处发起 POST 前调用（主地址、回退时的备用地址），用来记下实际最后尝试的是哪一处。
    /// 只报角色，不改变路由、回退或错误分类。
    private let attemptObserver: (@Sendable (SendReceipt.Destination) -> Void)?

    init(endpoint: String, backupEndpoint: String = "", authorizationHeader: String?,
         session: URLSession = HTTPSender.secureSession, startAuthorization: POSTStartAuthorization? = nil,
         attemptObserver: (@Sendable (SendReceipt.Destination) -> Void)? = nil) {
        self.endpoint = endpoint
        self.backupEndpoint = backupEndpoint
        self.authorizationHeader = authorizationHeader
        self.session = session
        self.startAuthorization = startAuthorization
        self.attemptObserver = attemptObserver
    }

    /// 保留手动与后台的共享会话和各自的时限。
    static let secureSession = makeSession(background: false, directHTTP: false)
    static let backgroundSession = makeSession(background: true, directHTTP: false)
    static let directHTTPBackupSession = makeSession(background: false, directHTTP: true)
    static let directHTTPBackgroundBackupSession = makeSession(background: true, directHTTP: true)

    private static func makeSession(background: Bool, directHTTP: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        if background {
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
        }
        if directHTTP {
            // Explicitly disable app-session proxies and PAC. Use the public proxy-dictionary
            // key strings where the corresponding CFNetwork constants are macOS-only.
            // This does not control OS/network routing or resolution of a configured .local name.
            config.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable as String: 0,
                                                kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
                                                "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        }
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    /// 只接受带主机名的 https 地址；其余（http、无主机、其他协议、内嵌用户名或密码）一律拒绝。
    static func validatedURL(_ s: String) -> URL? {
        guard let url = URL(string: s), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, !hasEmbeddedCredentials(s) else { return nil }
        return url
    }

    /// 与备用地址同一规则：地址的 authority 部分不得出现 user:password@。
    static func hasEmbeddedCredentials(_ s: String) -> Bool {
        if let url = URL(string: s), url.user != nil || url.password != nil { return true }
        guard let delimiter = s.range(of: "://") else { return false }
        return s[delimiter.upperBound...].prefix { !"/?#".contains($0) }.contains("@")
    }

    static func validatedBackupURL(_ s: String) -> URL? {
        BackupEndpointPolicy.validatedURL(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    func send(_ data: Data) async throws -> SendReceipt {
        try await upload(.data(data))
    }

    /// 从文件上传（uploadTask(with:fromFile:)）。主备回退、结果不确定的判定、拒绝重定向、会话与时限都与内存数据相同。
    /// 调用方须保证上传期间文件不被删除。
    @discardableResult
    func send(fileAt url: URL) async throws -> SendReceipt {
        try await upload(.file(url))
    }

    private func upload(_ body: UploadBody) async throws -> SendReceipt {
        let startAuthorization = self.startAuthorization
        return try await route(body) { request, body, session in
            await Self.perform(request, body: body, session: session, startAuthorization: startAuthorization)
        }
    }

    /// Injectable transport for testing the actual routing and retry policy without networking.
    func send(_ data: Data, attempt: @Sendable (URLRequest, URLSession) async -> POSTOutcome) async throws -> SendReceipt {
        try await upload(.data(data)) { request, _, session in await attempt(request, session) }
    }

    /// Injectable transport for file uploads. The request carries no httpBody; the body is passed separately.
    func send(fileAt url: URL,
              attempt: @Sendable (URLRequest, UploadBody, URLSession) async -> POSTOutcome) async throws -> SendReceipt {
        try await upload(.file(url), attempt: attempt)
    }

    private func upload(_ body: UploadBody,
                        attempt: @Sendable (URLRequest, UploadBody, URLSession) async -> POSTOutcome) async throws -> SendReceipt {
        let startAuthorization = self.startAuthorization
        return try await route(body) { request, body, session in
            if let startAuthorization, startAuthorization.withValidPermission({ true }) == nil { return .notStarted }
            return await attempt(request, body, session)
        }
    }

    private func route(_ body: UploadBody,
                       attempt: @Sendable (URLRequest, UploadBody, URLSession) async -> POSTOutcome) async throws -> SendReceipt {
        try Task.checkCancellation()
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SenderError.missingEndpoint }
        guard let primary = Self.validatedURL(trimmed) else {
            if Self.hasEmbeddedCredentials(trimmed) { throw SenderError.embeddedCredentials }
            let parsed = URL(string: trimmed)
            let host = parsed?.host.map(unbracketedHost)
            if let parsed, parsed.scheme != nil, parsed.scheme?.lowercased() != "https" {
                throw SenderError.insecureScheme(host: host)
            }
            throw SenderError.invalidURL(host: host)
        }

        let backup = backupEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let backupURL: URL?
        if backup.isEmpty {
            backupURL = nil
        } else {
            guard let validated = Self.validatedBackupURL(backup) else { throw SenderError.invalidBackupEndpoint }
            backupURL = validated
        }

        attemptObserver?(.primary)
        let primaryOutcome = await attempt(request(for: primary, body: body, shortIdleTimeout: backupURL != nil), body, session)
        if let backupURL, !Task.isCancelled,
           case .failure(let error, let evidence) = primaryOutcome,
           evidence.provesNeverConnected, !evidence.startedSecureConnection, Self.isConnectError(error) {
            // 只在路由这里看「已开始 TLS 握手」：主地址已接受连接并进入握手，之后的超时不算「主地址不可达」，
            // 不改发备用地址。送达分类（finish）不受影响。
            let backupSession: URLSession
            if backupURL.scheme?.lowercased() == "http" {
                backupSession = session === Self.backgroundSession
                    ? Self.directHTTPBackgroundBackupSession : Self.directHTTPBackupSession
            } else {
                backupSession = session
            }
            try Task.checkCancellation()
            attemptObserver?(.backup)
            let backupOutcome = await attempt(request(for: backupURL, body: body), body, backupSession)
            return try Self.finish(backupOutcome, at: backupURL, destination: .backup, backupConfigured: false)
        }
        return try Self.finish(primaryOutcome, at: primary, destination: .primary, backupConfigured: backupURL != nil)
    }

    private func request(for url: URL, body: UploadBody, shortIdleTimeout: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        if shortIdleTimeout { request.timeoutInterval = 10 }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let header = authorizationHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        // 文件上传不设 httpBody：由 uploadTask 从文件读取（长度按文件大小）。
        if case .data(let data) = body { request.httpBody = data }
        return request
    }

    private static func perform(_ request: URLRequest, body: UploadBody, session: URLSession,
                                startAuthorization: POSTStartAuthorization?) async -> POSTOutcome {
        let delegate = NoRedirectDelegate(recordsPostEvidence: true)
        // 上传任务是数据任务的子类：同一套代理回调（证据收集、拒绝重定向、读完即丢弃响应体）都照常生效。
        let task: URLSessionDataTask
        switch body {
        case .data: task = session.dataTask(with: request)
        case .file(let url): task = session.uploadTask(with: request, fromFile: url)
        }
        task.delegate = delegate
        return await withTaskCancellationHandler {
            let resume: @Sendable () -> Bool = {
                guard !Task.isCancelled else { return false }
                task.resume()
                return true
            }
            // Revocation and resume have a single ordering point. Never await inside the gate.
            let started: Bool
            if let startAuthorization {
                started = startAuthorization.withValidPermission(resume) == true
            } else {
                started = resume()
            }
            guard started else {
                task.cancel()
                return .notStarted
            }
            return await delegate.waitForCompletion()
        } onCancel: {
            task.cancel()
        }
    }

    private static func finish(_ outcome: POSTOutcome, at url: URL, destination: SendReceipt.Destination,
                               backupConfigured: Bool) throws -> SendReceipt {
        switch outcome {
        case .notStarted:
            throw CancellationError()
        case .response(let response):
            // 只有完整收完响应（传输无错误结束）才会走到这里，2xx 才算成功。
            guard let http = response as? HTTPURLResponse else { throw SenderError.unconfirmedDelivery }
            guard (200...299).contains(http.statusCode) else {
                throw SenderError.httpStatus(http.statusCode)
            }
            return SendReceipt(destination: destination, host: unbracketedHost(url.host ?? ""))
        case .failure(let error, let evidence):
            if let status = evidence.finalHTTPStatus {
                if (200...299).contains(status) { throw SenderError.interruptedSuccessResponse(status) }
                throw SenderError.httpStatus(status)
            }
            let code = (error as? URLError)?.code
            if evidence.provesNeverConnected {
                if Task.isCancelled || error is CancellationError || code == .cancelled { throw CancellationError() }
                // 证书 / TLS 失败带固定原因报给用户，不是改发备用地址的理由。
                if Self.isTLSError(error) {
                    throw SenderError.secureConnectionFailed(destination: destination, deliveryUnconfirmed: false,
                                                             backupConfigured: backupConfigured)
                }
                if Self.isConnectError(error) { throw error }
            }
            // ATS is a local platform policy denial, not a connection failure or a retry reason.
            if code == .appTransportSecurityRequiresSecureConnection && !evidence.observedHTTP { throw error }
            // 没有证据：仍是结果未确认（保留重复风险提示），同时带上安全连接 / 证书错误的原因。
            if Self.isTLSError(error) {
                throw SenderError.secureConnectionFailed(destination: destination, deliveryUnconfirmed: true,
                                                         backupConfigured: backupConfigured)
            }
            throw SenderError.unconfirmedDelivery
        }
    }

    /// 可以改发备用地址的错误：主地址在接受任何请求字节之前就不可达（还须有「未建立连接」的传输证据）。
    /// 证书 / TLS 失败不在其中：主地址可达但身份未通过验证，改发备用会绕过这次验证失败。
    private static func isConnectError(_ error: Error) -> Bool {
        switch (error as? URLError)?.code {
        case .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet:
            return true
        default: return false
        }
    }

    /// 主地址的 TLS 握手或证书失败：报给用户，不改发备用地址。
    private static func isTLSError(_ error: Error) -> Bool {
        switch (error as? URLError)?.code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            return true
        default: return false
        }
    }
}

nonisolated enum POSTOutcome: Sendable {
    case notStarted
    /// 传输完整结束后的响应。响应体读完即丢弃，成功与失败都不保留。
    case response(URLResponse)
    case failure(Error, POSTAttemptSummary)
}

/// Raw observations for one POST. Both URLSession and the injectable transport use this aggregation.
nonisolated struct POSTAttemptSummary: Sendable {
    struct Transaction: Sendable {
        var fetchType: URLSessionTaskMetrics.ResourceFetchType = .unknown
        var reusedConnection = false
        var completedConnection = false
        /// 已开始 TLS 握手（secureConnectionStartDate 有值），不论握手是否完成。
        var startedSecureConnection = false
        var httpTiming = false
        var requestHeaderBytes: Int64 = 0
        var requestBodyBytes: Int64 = 0
        var responseHeaderBytes: Int64 = 0
        var responseBodyBytes: Int64 = 0
        var response: URLResponse?

        fileprivate var observedHTTP: Bool {
            response != nil || httpTiming || requestHeaderBytes != 0 || requestBodyBytes != 0
                || responseHeaderBytes != 0 || responseBodyBytes != 0
        }
    }

    struct MetricsReport: Sendable {
        var transactions: [Transaction]
        var redirectCount = 0
    }

    var metricsReports: [MetricsReport] = []
    var receivedResponseCallback = false
    var sentBodyProgress = false
    var taskHadResponse = false
    var taskBytesSent: Int64 = 0
    var taskBytesReceived: Int64 = 0

    fileprivate var observedHTTP: Bool {
        receivedResponseCallback || sentBodyProgress || taskHadResponse || taskBytesSent != 0 || taskBytesReceived != 0
            || metricsReports.contains { $0.redirectCount != 0 || $0.transactions.contains(where: \.observedHTTP) }
    }

    /// 任一事务已开始 TLS 握手：只用于路由（不改发备用地址），不参与送达判断。
    fileprivate var startedSecureConnection: Bool {
        metricsReports.contains { $0.transactions.contains(where: \.startedSecureConnection) }
    }

    fileprivate var finalHTTPStatus: Int? {
        // The task's response and callbacks can refer to an earlier transaction (e.g. a 401
        // before an authentication retry). Only the final transaction can identify its status.
        guard metricsReports.count == 1,
              let response = metricsReports[0].transactions.last?.response as? HTTPURLResponse,
              response.statusCode >= 200 else { return nil }
        return response.statusCode
    }

    fileprivate var provesNeverConnected: Bool {
        guard metricsReports.count == 1, !observedHTTP else { return false }
        let transactions = metricsReports[0].transactions
        return !transactions.isEmpty && transactions.allSatisfy {
            $0.fetchType == .networkLoad && !$0.reusedConnection && !$0.completedConnection
        }
    }
}

private nonisolated func unbracketedHost(_ host: String) -> String {
    if host.first == "[", host.last == "]" { return String(host.dropFirst().dropLast()) }
    return host
}

private nonisolated enum BackupEndpointPolicy {
    static func validatedURL(_ s: String) -> URL? {
        // Validate the original authority as well as Foundation's parsed host. This prevents
        // encoded host/userinfo, zone IDs and lenient parsing of ambiguous numeric addresses.
        guard let delimiter = s.range(of: "://") else { return nil }
        let scheme = s[..<delimiter.lowerBound].lowercased()
        guard scheme == "https" || scheme == "http" else { return nil }
        let authority = s[delimiter.upperBound...].prefix { !"/?#".contains($0) }
        let rawHost: Substring
        let portSuffix: Substring
        let isIPv6 = authority.first == "["
        if isIPv6 {
            guard let closingBracket = authority.firstIndex(of: "]") else { return nil }
            rawHost = authority[authority.index(after: authority.startIndex)..<closingBracket]
            portSuffix = authority[authority.index(after: closingBracket)...]
        } else {
            rawHost = authority.prefix { $0 != ":" }
            portSuffix = authority.dropFirst(rawHost.count)
        }
        if !portSuffix.isEmpty {
            let digits = portSuffix.dropFirst()
            guard portSuffix.first == ":", !digits.isEmpty, digits.utf8.allSatisfy(isDigit),
                  let port = UInt16(digits), port != 0 else { return nil }
        }

        let originalHost = String(rawHost)
        guard !originalHost.isEmpty, let url = URL(string: s), url.user == nil, url.password == nil else { return nil }
        let host: String
        if originalHost.utf8.allSatisfy({ (33...126).contains($0) }) {
            // Keep the existing literal/ASCII path, including already-encoded IDNA labels.
            guard let parsedHost = url.host else { return nil }
            host = unbracketedHost(parsedHost)
            guard host.lowercased() == originalHost.lowercased() else { return nil }
        } else {
            // URL's percent-encoded host accessor can convert A-labels back to escaped Unicode.
            // URLComponents.encodedHost instead retains the ASCII IDNA labels used on the wire.
            guard scheme == "https", !isIPv6,
                  originalHost.utf8.allSatisfy({ $0 >= 128 || isAlphanumeric($0) || $0 == 45 || $0 == 46 }),
                  let asciiHost = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost,
                  originalHost.filter({ $0 == "." }).count == asciiHost.filter({ $0 == "." }).count,
                  asciiHost.lowercased().split(separator: ".").contains(where: { $0.hasPrefix("xn--") }) else { return nil }
            // Reject numeric address spellings disguised with compatibility characters, even
            // if this version of Foundation encoded those characters rather than mapping them.
            let compatible = originalHost.precomposedStringWithCompatibilityMapping
            guard let last = compatible.split(separator: ".").last, !isNumericAddressSuffix(last) else { return nil }
            host = asciiHost
        }

        let isLocal: Bool
        if isIPv6 {
            var address = in6_addr()
            guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
            isLocal = withUnsafeBytes(of: &address) { bytes in
                (bytes[0] & 0xfe) == 0xfc || (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80)
            }
        } else {
            var address = in_addr()
            if host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 {
                // Reject leading zeros even on platforms whose inet_pton accepts them.
                guard host.split(separator: ".").allSatisfy({ $0.count == 1 || $0.first != "0" }) else { return nil }
                let bits = UInt32(bigEndian: address.s_addr)
                isLocal = bits >> 24 == 10 || bits >> 20 == 0xac1 || bits >> 16 == 0xc0a8 || bits >> 16 == 0xa9fe
            } else {
                let dns = host.hasSuffix(".") ? host.dropLast() : host[...]
                let labels = dns.split(separator: ".", omittingEmptySubsequences: false)
                guard dns.utf8.count <= 253, labels.allSatisfy(isDNSLabel), let last = labels.last else { return nil }
                // Legacy inet_aton/URL syntaxes can treat numeric or hex-suffixed names as IPs
                // (e.g. 192.168.1, 3232235777, 0300.0250.1.1 or 0xc0a80101).
                guard !isNumericAddressSuffix(last) else { return nil }
                isLocal = labels.count >= 2 && last.lowercased() == "local"
            }
        }
        return scheme == "https" || isLocal ? url : nil
    }

    private static func isDNSLabel(_ label: Substring) -> Bool {
        let bytes = label.utf8
        guard (1...63).contains(bytes.count), let first = bytes.first, let last = bytes.last,
              isAlphanumeric(first), isAlphanumeric(last) else { return false }
        return bytes.allSatisfy { isAlphanumeric($0) || $0 == 45 }
    }

    private static func isNumericAddressSuffix(_ label: Substring) -> Bool {
        let lower = label.lowercased()
        return lower.utf8.allSatisfy(isDigit) || (lower.hasPrefix("0x") && lower.utf8.dropFirst(2).allSatisfy(isHexDigit))
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    private static func isHexDigit(_ byte: UInt8) -> Bool { isDigit(byte) || (97...102).contains(byte) }
    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isDigit(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

/// Refuse every redirect and optionally collect per-task evidence before async completion.
nonisolated final class NoRedirectDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private enum Completion: Sendable {
        case pending
        case waiting(CheckedContinuation<POSTOutcome, Never>)
        case finished(POSTOutcome)
    }

    private struct State: Sendable {
        var summary = POSTAttemptSummary()
        /// 已读取并丢弃的响应体字节数（测试用）；响应体本身从不保存。
        var discardedBodyBytes = 0
        var completion: Completion = .pending

        mutating func observe(_ task: URLSessionTask) {
            summary.taskHadResponse = summary.taskHadResponse || task.response != nil
            let sent = task.countOfBytesSent
            let received = task.countOfBytesReceived
            if sent != 0 { summary.taskBytesSent = sent }
            if received != 0 { summary.taskBytesReceived = received }
        }
    }

    private let recordsPostEvidence: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(recordsPostEvidence: Bool = false) {
        self.recordsPostEvidence = recordsPostEvidence
        super.init()
    }

    static func shouldFollow(to url: URL?) -> Bool { false }

    fileprivate func waitForCompletion() async -> POSTOutcome {
        await withCheckedContinuation { continuation in
            // A fast response or cancellation may finish before the waiter is installed.
            let finished = state.withLock { state -> POSTOutcome? in
                if case .finished(let outcome) = state.completion { return outcome }
                state.completion = .waiting(continuation)
                return nil
            }
            if let finished { continuation.resume(returning: finished) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if recordsPostEvidence { state.withLock { $0.summary.receivedResponseCallback = true } }
        completionHandler(Self.shouldFollow(to: request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceiveInformationalResponse response: HTTPURLResponse) {
        if recordsPostEvidence { state.withLock { $0.summary.receivedResponseCallback = true } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if recordsPostEvidence && (bytesSent > 0 || totalBytesSent > 0) {
            state.withLock { $0.summary.sentBodyProgress = true }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if recordsPostEvidence { state.withLock { $0.summary.receivedResponseCallback = true } }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard recordsPostEvidence, !data.isEmpty else { return }
        state.withLock {
            $0.summary.receivedResponseCallback = true
            // 响应照常读完，成功与否等传输结束再判断；内容不累计、不保留，只记字节数。
            $0.discardedBodyBytes += data.count
        }
    }

    /// 测试用：已读取并丢弃的响应体字节数。
    var discardedResponseBodyBytes: Int { state.withLock { $0.discardedBodyBytes } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard recordsPostEvidence else { return }
        let transactions = metrics.transactionMetrics.map { transaction in
            POSTAttemptSummary.Transaction(
                fetchType: transaction.resourceFetchType,
                reusedConnection: transaction.isReusedConnection,
                completedConnection: transaction.connectEndDate != nil || transaction.secureConnectionEndDate != nil,
                startedSecureConnection: transaction.secureConnectionStartDate != nil,
                httpTiming: transaction.requestStartDate != nil || transaction.requestEndDate != nil
                    || transaction.responseStartDate != nil || transaction.responseEndDate != nil,
                requestHeaderBytes: transaction.countOfRequestHeaderBytesSent,
                requestBodyBytes: transaction.countOfRequestBodyBytesSent,
                responseHeaderBytes: transaction.countOfResponseHeaderBytesReceived,
                responseBodyBytes: transaction.countOfResponseBodyBytesReceived,
                response: transaction.response)
        }
        state.withLock {
            $0.observe(task)
            $0.summary.metricsReports.append(.init(transactions: transactions, redirectCount: metrics.redirectCount))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard recordsPostEvidence else { return }
        let toResume = state.withLock { state -> (CheckedContinuation<POSTOutcome, Never>, POSTOutcome)? in
            if case .finished = state.completion { return nil }
            state.observe(task)
            let outcome: POSTOutcome
            if let error {
                outcome = .failure(error, state.summary)
            } else if let response = task.response {
                outcome = .response(response)
            } else {
                outcome = .failure(URLError(.badServerResponse), state.summary)
            }
            let previous = state.completion
            state.completion = .finished(outcome)
            if case .waiting(let continuation) = previous { return (continuation, outcome) }
            return nil
        }
        if let (continuation, outcome) = toResume { continuation.resume(returning: outcome) }
    }
}
