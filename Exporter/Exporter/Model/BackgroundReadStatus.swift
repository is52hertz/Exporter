import Foundation

/// 后台推送读取健康数据的状态，与发送结果分开记录。只保存时间、计数和是否订阅成功，
/// 不保存指标名、样本或地址。
nonisolated struct BackgroundReadStatus: Codable, Equatable, Sendable {
    /// 本轮读取中出了非授权类错误的范围。
    enum Unreadable: Codable, Equatable, Sendable {
        /// 一项都没读出来（如设备锁定、健康数据库不可用）。
        case all
        /// 部分指标读不出，其余已读取（也已按页发送）。
        case partial(count: Int)
    }

    /// 最近一次所有指标都读取成功（不论有没有新数据、发没发送）的时间。
    var lastSuccessfulRead: Date?
    /// 最近一次读取失败的范围；nil 表示最近一次读取没有出错。
    var unreadable: Unreadable?
    /// 有指标未能订阅后台更新（enableBackgroundDelivery 失败），解锁或应用激活时重试。
    var registrationFailed = false

    static let initial = BackgroundReadStatus()

    var needsAttention: Bool { unreadable != nil || registrationFailed }

    /// 记录一次读取结果。读不出时保留上次成功读取的时间。
    mutating func recordRead(_ unreadable: Unreadable?, at date: Date) {
        if unreadable == nil { lastSuccessfulRead = date }
        self.unreadable = unreadable
    }
}
