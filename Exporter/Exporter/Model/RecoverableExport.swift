import Foundation

/// 手动发送没有成功（失败或结果未确认）的那份导出文件：限时保留，可从首页重新打开，由用户手动决定是否再发。
///
/// 存在偏好设置里，所以只放文件名、总条数、字节数和主机名：不放逐项指标名、各项条数或数据起止日期
/// （这些健康明细只在受保护、不进备份的导出文件里），也不放完整地址、路径、查询参数、凭据或文件内容。
nonisolated struct RecoverableExport: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case failure
        case deliveryUnconfirmed
    }

    /// 导出目录里的文件名（容器路径可能随更新变化，不存绝对路径）。读回后须经 `ExportFileStore.isExportFileName` 校验。
    let fileName: String
    /// 最近一次标记的时间（发送没有成功的时刻），保留期从这里算。
    let keptAt: Date
    /// 最近一次发送的结果（只说这一次；文件层的重复风险见 `deliveryRisks`）。
    let outcome: Outcome
    /// 最近一次发送时主地址的主机名。旧标记只有这一项。
    let destinationHost: String?
    /// 最近一次发送时配置的主地址和备用地址主机名；旧标记为 nil。
    var sendHosts: SendHosts? = nil
    /// 最近一次实际最后尝试的是哪一处；拿不到时为 nil（只知道当时配置）。
    var attemptedRole: SendReceipt.Destination? = nil
    /// 这份文件历次「结果未确认」的发送：文件层的重复风险，确认送达或标记被清除之前一直保留，
    /// 之后的明确失败不会抹掉。旧标记为 nil，按 `outcome` 推断。
    var unconfirmedAttempts: [AttemptHosts]? = nil
    /// 未确认记录超过上限、丢掉过更早的记录：剩下的不是全部可能收到的主机。旧标记为 nil。
    var unconfirmedAttemptsTruncated: Bool? = nil
    let sampleCount: Int
    let byteCount: Int

    /// 保留时长：72 小时。到期后启动时删除（产品可另定）。
    static let retention: TimeInterval = 72 * 3600
    /// 最多记几次未确认的发送（去重后）。
    static let maxUnconfirmedAttempts = 4

    var expiresAt: Date { keptAt.addingTimeInterval(Self.retention) }

    func isExpired(at date: Date) -> Bool { date >= expiresAt }

    /// 原发送地址（最近一次发送时的配置）。旧标记只知道主地址，按「只配了主地址」看待；不知道主地址时为 nil。
    var originalSendHosts: SendHosts? {
        let hosts = sendHosts ?? destinationHost.map { SendHosts(primary: SendHosts.normalized($0), backup: nil) }
        guard let hosts, hosts.primary != nil else { return nil }
        return hosts
    }

    /// 文件层的未确认记录。
    var deliveryRisks: [AttemptHosts] {
        if let unconfirmedAttempts { return unconfirmedAttempts }
        guard outcome == .deliveryUnconfirmed else { return [] }
        return [AttemptHosts(configured: originalSendHosts ?? SendHosts(primary: nil, backup: nil), attempted: nil)]
    }

    /// 曾经结果未确认：再发可能重复。
    var hasDeliveryRisk: Bool { !deliveryRisks.isEmpty }

    /// 可能已收到这份文件的主机（去重、按出现顺序）；任何一次说不清是哪一处，
    /// 或更早的记录因超过上限被丢掉时，allKnown 为 false（不把最近几次说成全部）。
    var possibleRecipients: (hosts: [String], allKnown: Bool) {
        var hosts: [String] = []
        var allKnown = unconfirmedAttemptsTruncated != true
        for risk in deliveryRisks {
            guard let host = risk.possibleRecipient else {
                allKnown = false
                continue
            }
            if !hosts.contains(host) { hosts.append(host) }
        }
        return (hosts, allKnown && !hosts.isEmpty)
    }

    /// 合并这一次的结果：文件层的未确认记录只增不减（去重，最多 maxUnconfirmedAttempts 条）。
    func recording(_ attempt: AttemptHosts, outcome: Outcome, at date: Date,
                   sampleCount: Int, byteCount: Int) -> RecoverableExport {
        var risks = deliveryRisks
        var truncated = unconfirmedAttemptsTruncated == true
        if outcome == .deliveryUnconfirmed, !risks.contains(attempt) {
            risks.append(attempt)
            if risks.count > Self.maxUnconfirmedAttempts {
                risks = Array(risks.suffix(Self.maxUnconfirmedAttempts))
                truncated = true
            }
        }
        return RecoverableExport(fileName: fileName, keptAt: date, outcome: outcome,
                                 destinationHost: attempt.configured.primary, sendHosts: attempt.configured,
                                 attemptedRole: attempt.attempted, unconfirmedAttempts: risks,
                                 unconfirmedAttemptsTruncated: truncated ? true : nil,
                                 sampleCount: sampleCount, byteCount: byteCount)
    }

    /// 这份文件的第一条标记。
    static func first(fileName: String, attempt: AttemptHosts, outcome: Outcome, at date: Date,
                      sampleCount: Int, byteCount: Int) -> RecoverableExport {
        RecoverableExport(fileName: fileName, keptAt: date, outcome: outcome,
                          destinationHost: attempt.configured.primary, sendHosts: attempt.configured,
                          attemptedRole: attempt.attempted,
                          unconfirmedAttempts: outcome == .deliveryUnconfirmed ? [attempt] : [],
                          sampleCount: sampleCount, byteCount: byteCount)
    }
}

/// 一次手动发送用到的主机名：主地址，以及配置了备用地址时的备用地址。只有主机名。
nonisolated struct SendHosts: Codable, Equatable, Sendable {
    let primary: String?
    let backup: String?

    /// 主机名不分大小写。
    static func normalized(_ host: String) -> String { host.lowercased() }
}

/// 一次发送：当时配置的主机，以及实际最后尝试的是哪一处（拿不到时为 nil）。
nonisolated struct AttemptHosts: Codable, Equatable, Sendable {
    let configured: SendHosts
    let attempted: SendReceipt.Destination?

    /// 这一次可能已收到文件的主机：知道实际尝试的是哪一处就是那一处；
    /// 不知道但只配了主地址时就是主地址；配了备用地址又不知道是哪一处时为 nil（说不清）。
    var possibleRecipient: String? {
        switch attempted {
        case .primary?: configured.primary
        case .backup?: configured.backup
        case nil: configured.backup == nil ? configured.primary : nil
        }
    }
}

/// 当前设置里的发送地址（本次发送会用的；重发总是用当前设置，不用记下的旧地址）。
nonisolated enum CurrentSendAddress: Equatable, Sendable {
    /// 主地址有效，备用地址为空或有效。
    case valid(SendHosts)
    /// 没有填主地址。
    case unconfigured
    /// 钥匙串里的地址暂时读不出、仍在读取或旧配置损坏。
    case unreadable
    /// 填了但不合规（发送时会报出原有的地址错误）。
    case invalid
}
