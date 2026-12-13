//
//  RecoveryCopy.swift
//  Exporter
//
//  保留文件的再发与恢复相关文案（Ato 652 地址确认、Sol 654 风险提示与文件校验）。
//  逐字取自 .airbuild/review/batch2-tail/copy-final-r2.md，集中在这里便于替换。
//

import Foundation

nonisolated enum RecoveryCopy {
    // MARK: 通用

    /// 主机列表：仅主地址写主机名；有备用地址时「primary（备用地址 backup）」。
    static func hosts(_ hosts: SendHosts) -> String {
        let primary = hosts.primary ?? ""
        guard let backup = hosts.backup else { return primary }
        return "\(primary)（备用地址 \(backup)）"
    }

    /// 可能已收到的主机，按顿号连接。
    static func recipients(_ hosts: [String]) -> String { hosts.joined(separator: "、") }

    // MARK: 3. 预览：发送失败 / 未确认后的反馈

    static let fileKept = "文件已保留，可点右上角分享保存，或稍后在首页重新打开；也可改选「指定时间段」重新导出。"

    /// 本次明确失败、但这份文件之前曾未确认送达时追加。
    static func priorRiskLine(_ kept: RecoverableExport) -> String {
        let (hosts, allKnown) = kept.possibleRecipients
        return allKnown
            ? "这份文件之前在 \(recipients(hosts)) 未确认送达，再发可能重复。"
            : "这份文件之前曾未确认送达，再发可能重复。"
    }

    // MARK: 4. 首页保留文件入口

    static func homeTitle(_ kept: RecoverableExport) -> String {
        kept.hasDeliveryRisk ? "上次未确认送达的文件" : "上次发送失败的文件"
    }

    static func homeSubtitle(_ kept: RecoverableExport) -> String {
        let count = "\(kept.sampleCount) 条样本"
        guard kept.hasDeliveryRisk else {
            guard let original = kept.originalSendHosts else { return count }
            return "\(count) · 原发送地址 \(hosts(original))"
        }
        let risks = kept.deliveryRisks
        let (recipientHosts, allKnown) = kept.possibleRecipients
        if allKnown {
            // 单一原主地址、没有备用地址：直接写主机名。
            if recipientHosts.count == 1,
               risks.allSatisfy({ $0.configured.backup == nil && $0.configured.primary == recipientHosts[0] }) {
                return "\(count) · 原发送地址 \(recipientHosts[0])"
            }
            return "\(count) · 可能已发往 \(recipients(recipientHosts))"
        }
        // 只知道当时配置、不知道是哪一方。
        if let configured = risks.first(where: { $0.possibleRecipient == nil && $0.configured.primary != nil })?.configured {
            return "\(count) · 原配置 \(hosts(configured))"
        }
        return count
    }

    static func keptUntil(_ dateText: String) -> String { "保留到 \(dateText)" }

    // MARK: 5. 重新打开的预览

    static func reopenedStatus(_ kept: RecoverableExport) -> String {
        guard kept.hasDeliveryRisk else { return "上次发送失败的文件" }
        let (recipientHosts, allKnown) = kept.possibleRecipients
        return allKnown
            ? "上次未确认送达的文件 · 可能已发往 \(recipients(recipientHosts)) · 再发可能重复"
            : "上次未确认送达的文件 · 再发可能重复"
    }

    /// 地址行：按当前设置与原配置对比。当前地址不合规时不显示（发送时报出原有的地址错误）。
    static func addressLines(original: SendHosts?, current: CurrentSendAddress) -> [String] {
        switch current {
        case .valid(let currentHosts):
            let destination = "本次将发送到：\(hosts(currentHosts))"
            guard let original else { return ["原发送地址未知", destination] }
            return original == currentHosts ? [destination] : ["原发送地址：\(hosts(original))", destination]
        case .unconfigured:
            return (original.map { ["原发送地址：\(hosts($0))"] } ?? []) + ["当前未配置发送地址"]
        case .unreadable:
            return (original.map { ["原发送地址：\(hosts($0))"] } ?? []) + ["暂时无法读取当前发送地址"]
        case .invalid:
            return original.map { ["原发送地址：\(hosts($0))"] } ?? []
        }
    }

    // MARK: 6. 重发地址确认

    static func confirmTitle(originalKnown: Bool) -> String {
        originalKnown ? "发送地址已更改" : "确认发送地址"
    }

    static func confirmMessage(original: SendHosts?, current: SendHosts, kept: RecoverableExport?) -> String {
        let first = original.map { "原发送地址：\(hosts($0))" } ?? "无法确认原发送地址。"
        let second = "本次将发送到：\(hosts(current))"
        let question: String
        if let kept, kept.hasDeliveryRisk {
            let (recipientHosts, allKnown) = kept.possibleRecipients
            question = allKnown
                ? "这份文件之前在 \(recipients(recipientHosts)) 未确认送达，再发可能导致重复。确认发送到当前地址吗？"
                : "这份文件之前曾未确认送达，再发可能导致重复。确认发送到当前地址吗？"
        } else {
            question = "确认发送到当前地址吗？"
        }
        return [first, second, question].joined(separator: "\n")
    }

    static let confirmButton = "确认发送"
    static let cancelButton = "取消"

    // MARK: 7. 文件校验

    static let recoverableMissing = "上次保留的文件已不在，可改选「指定时间段」重新导出。"
    static let recoverableUnreadable = "暂时无法读取这份保留的文件，请稍后重试。"
    static let recoverableDamaged = "这份保留的文件已损坏或不完整，无法发送，请改选「指定时间段」重新导出。"
    static let emptyFile = "导出的文件为空，无法发送，请重新导出后再试。"
    static let unreadableFile = "无法读取导出的文件，请重新导出后再试。"
}
