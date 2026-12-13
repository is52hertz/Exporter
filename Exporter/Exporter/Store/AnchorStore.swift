//
//  AnchorStore.swift
//  Exporter
//
//  每个指标的增量查询 anchor 持久化（UserDefaults + 安全归档）。
//  保存 anchor 时同时记下该指标的进度时间，大导出确认按所选指标中最旧的进度判断。
//

import Foundation
#if canImport(HealthKit)
import HealthKit

nonisolated struct AnchorStore {
    private let defaults: UserDefaults
    private let keyPrefix: String

    init(defaults: UserDefaults = .standard, keyPrefix: String = "anchor") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
    }

    private func key(for metric: HealthMetric) -> String { "\(keyPrefix).\(metric.rawValue)" }
    private func dateKey(for metric: HealthMetric) -> String { "\(keyPrefix)Date.\(metric.rawValue)" }

    func anchor(for metric: HealthMetric) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: key(for: metric)) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    /// 该指标的进度状态。
    enum Progress: Equatable {
        /// 没有可用的 anchor（从未保存，或解档失败）：读取会从头开始。
        case none
        /// anchor 有效但没有记录时间（旧版本保存的）：读取仍从该 anchor 起，只是不知道上次同步是什么时候。
        case undated
        /// anchor 有效，带读取时间。
        case dated(Date)
    }

    func progress(for metric: HealthMetric) -> Progress {
        guard anchor(for: metric) != nil else { return .none }
        if let date = defaults.object(forKey: dateKey(for: metric)) as? Date { return .dated(date) }
        return .undated
    }

    /// 该指标有效进度对应的读取时间；没有可用 anchor 或没有记录时间时为 nil。
    func progressDate(for metric: HealthMetric) -> Date? {
        if case .dated(let date) = progress(for: metric) { return date }
        return nil
    }

    func save(_ anchor: HKQueryAnchor, for metric: HealthMetric, readAt date: Date = Date()) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor,
                                                           requiringSecureCoding: true) else { return }
        saveArchivedAnchor(data, for: metric, readAt: date)
    }

    /// 保存已归档的 anchor 数据（用于延迟提交：查询时归档，确认后才落盘），同时记下这份进度的读取时间。
    func saveArchivedAnchor(_ data: Data, for metric: HealthMetric, readAt date: Date = Date()) {
        defaults.set(data, forKey: key(for: metric))
        defaults.set(date, forKey: dateKey(for: metric))
    }

    /// 将 anchor 归档为 Data，便于跨任务边界传递（Sendable）。
    static func archive(_ anchor: HKQueryAnchor) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    }

    func reset(_ metric: HealthMetric) {
        defaults.removeObject(forKey: key(for: metric))
        defaults.removeObject(forKey: dateKey(for: metric))
    }

    func resetAll() {
        HealthMetric.registered.forEach(reset)
    }
}
#endif
