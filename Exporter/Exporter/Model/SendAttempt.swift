import Foundation

/// 首页只保留一条发送结果，不保存地址、凭据、负载或服务端文本。
nonisolated struct SendAttempt: Codable, Equatable, Sendable {
    enum Outcome: Codable, Equatable, Sendable {
        case success(sampleCount: Int, destination: SendReceipt.Destination)
        /// 后台一轮分多页，主、备用地址都有送达（按既有回退规则逐页决定）：分别记条数，不关联单一主机。
        case splitSuccess(primaryCount: Int, backupCount: Int)
        case deliveryUnconfirmed
        case failure(httpStatus: Int?)

        /// 按目的地累计的条数：只送达一处时是 success，两处都有时是 splitSuccess。
        static func delivered(primaryCount: Int, backupCount: Int) -> Outcome? {
            switch (primaryCount > 0, backupCount > 0) {
            case (true, true): .splitSuccess(primaryCount: primaryCount, backupCount: backupCount)
            case (true, false): .success(sampleCount: primaryCount, destination: .primary)
            case (false, true): .success(sampleCount: backupCount, destination: .backup)
            case (false, false): nil
            }
        }

        /// 无实际 POST 的取消或配置错误不替换上一次发送结果。
        init?(sendError error: Error) {
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            switch error as? SenderError {
            case .missingEndpoint?, .invalidURL(_)?, .insecureScheme(_)?, .embeddedCredentials?, .invalidBackupEndpoint?:
                return nil
            case .unconfirmedDelivery?, .interruptedSuccessResponse(_)?, .secureConnectionFailed(_, deliveryUnconfirmed: true, _)?:
                self = .deliveryUnconfirmed
            case .httpStatus(let code)?:
                self = .failure(httpStatus: code)
            default:
                self = .failure(httpStatus: nil)
            }
        }
    }

    /// 没有最终 HTTP 状态时的固定原因（只存类别，不存地址、系统错误文本或凭据）。
    enum Reason: String, Codable, Equatable, Sendable {
        case secureConnection

        init?(sendError error: Error) {
            guard case .secureConnectionFailed? = error as? SenderError else { return nil }
            self = .secureConnection
        }
    }

    let date: Date
    let origin: SendReceipt.Origin
    let outcome: Outcome
    /// 旧存档没有这个字段；未知值按没有原因处理，不让整条记录读不出。
    let reason: Reason?

    init(date: Date, origin: SendReceipt.Origin, outcome: Outcome, reason: Reason? = nil) {
        self.date = date
        self.origin = origin
        self.outcome = outcome
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey { case date, origin, outcome, reason }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(Date.self, forKey: .date)
        origin = try container.decode(SendReceipt.Origin.self, forKey: .origin)
        outcome = try container.decode(Outcome.self, forKey: .outcome)
        reason = (try? container.decodeIfPresent(Reason.self, forKey: .reason)) ?? nil
    }

    /// 不从当前设置或不匹配的旧回执推断这次发送的主机。两处都有送达时不关联主机。
    func confirmedHost(from receipt: SendReceipt?) -> String? {
        guard case .success(_, let destination) = outcome,
              let receipt, receipt.confirmedAt == date, receipt.origin == origin,
              receipt.destination == destination, !receipt.host.isEmpty else { return nil }
        return receipt.host
    }
}
