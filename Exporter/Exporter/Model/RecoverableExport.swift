import Foundation

/// 手动发送没有成功（失败或结果未确认）的那份导出文件：限时保留，可从首页重新打开，由用户手动决定是否再发。
/// 只保存文件名、摘要和原发送目标的主机名，不保存完整地址、凭据或文件内容。
nonisolated struct RecoverableExport: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case failure
        case deliveryUnconfirmed
    }

    struct MetricCount: Codable, Equatable, Sendable {
        let type: String
        let count: Int
    }

    /// 导出目录里的文件名（容器路径可能随更新变化，不存绝对路径）。
    let fileName: String
    /// 标记为待恢复的时间（发送没有成功的时刻），保留期从这里算。
    let keptAt: Date
    let outcome: Outcome
    /// 原发送地址（当时主地址的主机名）。
    let destinationHost: String?
    let sampleCount: Int
    let byteCount: Int
    let metricCounts: [MetricCount]
    let dataStart: Date?
    let dataEnd: Date?

    /// 保留时长：72 小时。到期后启动时删除（产品可另定）。
    static let retention: TimeInterval = 72 * 3600

    var expiresAt: Date { keptAt.addingTimeInterval(Self.retention) }

    func isExpired(at date: Date) -> Bool { date >= expiresAt }
}
