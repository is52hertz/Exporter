//
//  AppSettings.swift
//  Exporter
//
//  用户可配置项：API endpoint、可选鉴权 header、同步模式、所选指标与日期段。
//  endpoint / header / 所选指标持久化到 UserDefaults。
//

import Foundation

@MainActor
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    /// 设置页编辑值的副本；地址校验时去掉首尾空白，持久化时保留原始输入。
    nonisolated struct EndpointDraft: Equatable, Sendable {
        var endpoint: String
        var backupEndpoint: String
        var authorizationHeader: String

        var trimmedEndpoint: String { endpoint.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedBackupEndpoint: String { backupEndpoint.trimmingCharacters(in: .whitespacesAndNewlines) }
        var hasValidPrimaryEndpoint: Bool { HTTPSender.validatedURL(trimmedEndpoint) != nil }
        var validatedBackupURL: URL? { HTTPSender.validatedBackupURL(trimmedBackupEndpoint) }

        var isValid: Bool {
            let hasPrimary = !trimmedEndpoint.isEmpty
            guard !hasPrimary || hasValidPrimaryEndpoint else { return false }
            return trimmedBackupEndpoint.isEmpty || (hasPrimary && validatedBackupURL != nil)
        }
    }

    /// 三个字段共用一个观察及持久化快照，编辑副本不会通知发送方。
    private(set) var endpointDraft: EndpointDraft {
        didSet {
            if endpointDraft != oldValue { resetBackgroundNotificationStreak() }
            Self.persistEndpointDraft(endpointDraft, in: defaults)
        }
    }

    @discardableResult
    func applyEndpointDraft(_ draft: EndpointDraft) -> Bool {
        guard draft.isValid else { return false }
        if draft != endpointDraft { endpointDraft = draft }
        return true
    }

    func canEnableBackgroundPush(with draft: EndpointDraft) -> Bool {
        draft == endpointDraft && draft.hasValidPrimaryEndpoint && draft.isValid
    }

    func setBackgroundPushEnabled(_ enabled: Bool, with draft: EndpointDraft) {
        // 关闭立即生效；开启只允许使用未被草稿改动的有效已保存配置。
        guard !enabled || canEnableBackgroundPush(with: draft) else { return }
        backgroundPushEnabled = enabled
    }

    /// 设置页整页草稿：地址与鉴权、待开启的推送、通知、阈值、UUID 一起暂存，
    /// 点「完成」才写入；取消或下滑关闭直接丢弃。唯一例外是关闭推送，立即生效。
    nonisolated struct SettingsDraft: Equatable, Sendable {
        var connection: EndpointDraft
        /// 本次设置中由关到开的推送；只在「完成」时随地址一起确认。
        fileprivate(set) var enablesBackgroundPush = false
        var backgroundNotificationMode: BackgroundNotificationMode
        var largeExportThresholdDays: Int
        var includeUUID: Bool

        /// 开启推送要求草稿里有有效主地址，且整组地址可保存。
        var canEnableBackgroundPush: Bool { connection.hasValidPrimaryEndpoint && connection.isValid }
    }

    func makeSettingsDraft() -> SettingsDraft {
        SettingsDraft(connection: endpointDraft, backgroundNotificationMode: backgroundNotificationMode,
                      largeExportThresholdDays: largeExportThresholdDays, includeUUID: includeUUID)
    }

    /// 草稿点「完成」后推送是否开启，供设置页显示开关及通知选项。
    func backgroundPushEnabled(applying draft: SettingsDraft) -> Bool {
        backgroundPushEnabled || (draft.enablesBackgroundPush && draft.canEnableBackgroundPush)
    }

    /// 设置页的推送开关：开启只记入草稿；关闭立即写入，取消也不会恢复开启。
    func setBackgroundPush(_ enabled: Bool, in draft: inout SettingsDraft) {
        if enabled {
            guard !backgroundPushEnabled, draft.canEnableBackgroundPush else { return }
            draft.enablesBackgroundPush = true
        } else {
            draft.enablesBackgroundPush = false
            backgroundPushEnabled = false
        }
    }

    /// 「完成」：先保存地址，再按草稿写入其余项；推送只在本次草稿要求开启时才打开。
    @discardableResult
    func applySettingsDraft(_ draft: SettingsDraft) -> Bool {
        guard applyEndpointDraft(draft.connection) else { return false }
        largeExportThresholdDays = min(max(draft.largeExportThresholdDays, Self.largeExportThresholdRange.lowerBound),
                                       Self.largeExportThresholdRange.upperBound)
        includeUUID = draft.includeUUID
        backgroundNotificationMode = draft.backgroundNotificationMode
        if draft.enablesBackgroundPush { setBackgroundPushEnabled(true, with: draft.connection) }
        return true
    }

    // 兼容既有读写方；设置页通过 applyEndpointDraft 一次替换整组配置。
    var endpoint: String {
        get { endpointDraft.endpoint }
        set { endpointDraft.endpoint = newValue }
    }

    var backupEndpoint: String {
        get { endpointDraft.backupEndpoint }
        set { endpointDraft.backupEndpoint = newValue }
    }

    /// 最近一次服务器确认成功的地址，只保存主机名，不保存路径、查询参数或凭据。
    var lastSendReceipt: SendReceipt? {
        didSet {
            let stored = lastSendReceipt.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(stored, forKey: Keys.lastSendReceipt)
        }
    }

    var lastSendAttempt: SendAttempt? {
        didSet {
            let stored = lastSendAttempt.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(stored, forKey: Keys.lastSendAttempt)
        }
    }

    /// 可选 Authorization 头的值，如 "Bearer xxx"。
    var authorizationHeader: String {
        get { endpointDraft.authorizationHeader }
        set { endpointDraft.authorizationHeader = newValue }
    }

    var backgroundPushEnabled: Bool {
        didSet {
            guard backgroundPushEnabled != oldValue else { return }
            if backgroundPushEnabled {
                saveBackgroundFailures(0)
                // 用户重新开启即视为已复核指标选择。
                backgroundPushNeedsReview = false
            } else {
                resetBackgroundNotificationStreak()
            }
            defaults.set(backgroundPushEnabled, forKey: Keys.backgroundPushEnabled)
        }
    }

    /// 启动时无法确认之前的指标选择（旧版未保存或存储值损坏）而自动暂停了推送；
    /// 用户在设置中重新开启推送后清除。
    private(set) var backgroundPushNeedsReview: Bool {
        didSet { defaults.set(backgroundPushNeedsReview, forKey: Keys.backgroundPushNeedsReview) }
    }

    nonisolated enum BackgroundNotificationMode: String, Sendable {
        case off, failures, all
    }

    enum BackgroundNoticeKind: String, CaseIterable {
        case success, failure
    }

    var backgroundNotificationMode: BackgroundNotificationMode {
        didSet {
            guard backgroundNotificationMode != oldValue else { return }
            if backgroundNotificationMode == .off {
                resetBackgroundNotificationStreak()
            } else if oldValue == .off {
                saveBackgroundFailures(0)
            } else if backgroundNotificationMode == .failures {
                // Success-only opt-out must not reset or revoke an active failure streak.
                revokeBackgroundNotices([.success])
            }
            defaults.set(backgroundNotificationMode.rawValue, forKey: Keys.backgroundNotificationMode)
        }
    }

    // Persist only opaque generations, so an eligible notice can still present after relaunch.
    @ObservationIgnored private var backgroundNoticeRevisions: [String: String]
    @ObservationIgnored private var backgroundFailures: Int
    @ObservationIgnored var onBackgroundNoticeRevoked: (@MainActor (BackgroundNoticeKind) -> Void)?

    func backgroundNoticeRevision(for kind: BackgroundNoticeKind) -> String? {
        guard backgroundPushEnabled, backgroundNotificationMode != .off,
              kind != .success || backgroundNotificationMode == .all else { return nil }
        return backgroundNoticeRevisions[kind.rawValue]
    }

    /// 2 = eligible for a notice; 3 = this streak has already been reported.
    var backgroundFailureNoticeIsEligible: Bool { backgroundFailures == 2 }

    func recordUnconfirmedBackgroundSend() -> Bool {
        if backgroundFailures < 2 { saveBackgroundFailures(backgroundFailures + 1) }
        return backgroundFailureNoticeIsEligible
    }

    func markBackgroundFailureNoticeScheduled() { saveBackgroundFailures(3) }

    func clearBackgroundFailures() {
        revokeBackgroundNotices([.failure])
        saveBackgroundFailures(0)
    }

    func revokeBackgroundNotices(_ kinds: [BackgroundNoticeKind]) {
        for kind in kinds { backgroundNoticeRevisions[kind.rawValue] = UUID().uuidString }
        defaults.set(backgroundNoticeRevisions, forKey: Keys.backgroundNoticeRevisions)
        // Invalidate all relevant generations before issuing best-effort OS removal.
        for kind in kinds { onBackgroundNoticeRevoked?(kind) }
    }

    private func resetBackgroundNotificationStreak() {
        revokeBackgroundNotices(BackgroundNoticeKind.allCases)
        saveBackgroundFailures(0)
    }

    private func saveBackgroundFailures(_ count: Int) {
        guard backgroundFailures != count else { return }
        backgroundFailures = count
        defaults.set(count, forKey: Keys.backgroundFailures)
    }

    /// 当前选中的指标集合。
    var selectedMetrics: Set<HealthMetric> {
        didSet {
            if selectedMetrics != oldValue { resetBackgroundNotificationStreak() }
            defaults.set(selectedMetrics.map(\.rawValue), forKey: Keys.selectedMetrics)
        }
    }

    /// 同步模式（不持久化，默认增量）。
    var mode: SyncMode = .incremental

    /// 日期段模式下的起止（默认最近 7 天）。
    var rangeStart: Date
    var rangeEnd: Date

    /// 上次成功的全量增量同步时间（仅全量增量更新；局部读取不更新）。
    var lastSyncDate: Date? {
        didSet { defaults.set(lastSyncDate, forKey: Keys.lastSyncDate) }
    }

    /// 导出跨度超过该天数时弹确认（默认 3 天）。
    /// 允许范围与设置界面共用同一常量，避免加载端与控件分叉（R2）；
    /// 扩大范围（如 365 天）属产品决策，需同步修改此处与 SettingsView。
    static let largeExportThresholdRange = 1...30

    var largeExportThresholdDays: Int {
        didSet { defaults.set(largeExportThresholdDays, forKey: Keys.thresholdDays) }
    }

    /// 导出 JSON 是否包含每条样本的 HealthKit UUID（用于接收端精确去重；会显著增大文件，默认关）。
    var includeUUID: Bool {
        didSet {
            if includeUUID != oldValue { resetBackgroundNotificationStreak() }
            defaults.set(includeUUID, forKey: Keys.includeUUID)
        }
    }

    /// 是否已成功发起过一次授权请求。部分类型不出现在授权面板（地区/设备功能限制），
    /// 导致 getRequestStatusForAuthorization 永远返回 shouldRequest —— 用该标记兜底判定「已决」。
    var hasRequestedAuthorization: Bool {
        didSet { defaults.set(hasRequestedAuthorization, forKey: Keys.hasRequestedAuth) }
    }

    var hasEndpoint: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.endpointDraft = Self.loadEndpointDraft(from: defaults)
        self.lastSendReceipt = defaults.data(forKey: Keys.lastSendReceipt).flatMap {
            try? JSONDecoder().decode(SendReceipt.self, from: $0)
        }
        self.lastSendAttempt = defaults.data(forKey: Keys.lastSendAttempt).flatMap {
            try? JSONDecoder().decode(SendAttempt.self, from: $0)
        }
        self.backgroundNoticeRevisions = Self.loadBackgroundNoticeRevisions(from: defaults)
        let selection = Self.loadSelectedMetrics(from: defaults)
        var pushEnabled = defaults.bool(forKey: Keys.backgroundPushEnabled)
        var needsReview = defaults.bool(forKey: Keys.backgroundPushNeedsReview)
        if selection.needsWriteBack && selection.scopeUnconfirmed && pushEnabled {
            // 无法确认推送原来的范围：先暂停，等用户复核选择后在设置里重新开启。
            // 先落盘「需复核」：写回选择后若进程被杀，重启时看到的「已确认」选择也不会恢复推送。
            needsReview = true
            defaults.set(true, forKey: Keys.backgroundPushNeedsReview)
        }
        if needsReview && pushEnabled {
            // 需复核期间一律不推送，与推送开关的存储值无关（覆盖上次写入中断的状态）。
            pushEnabled = false
            defaults.set(false, forKey: Keys.backgroundPushEnabled)
        }
        if selection.needsWriteBack {
            // 最后才把默认 / 可读部分写成显式选择，之后重启不再走这里。
            defaults.set(selection.metrics.map(\.rawValue), forKey: Keys.selectedMetrics)
        }
        self.selectedMetrics = selection.metrics
        self.backgroundPushEnabled = pushEnabled
        self.backgroundPushNeedsReview = needsReview
        self.backgroundNotificationMode = defaults.string(forKey: Keys.backgroundNotificationMode)
            .flatMap(BackgroundNotificationMode.init(rawValue:)) ?? .off
        self.backgroundFailures = min(3, max(0, defaults.integer(forKey: Keys.backgroundFailures)))

        let now = Date()
        self.rangeEnd = now
        self.rangeStart = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? now

        self.lastSyncDate = defaults.object(forKey: Keys.lastSyncDate) as? Date
        // 夹紧到界面允许的 1...30：防御损坏 / 未来版本写入的越界存量值——
        // 0 或负数会让每次导出都弹确认、「仅最近 0 天」导出空范围；
        // 超大值则让「最近 N 天」超出用户在现有控件中能选出的范围（R2）。
        let storedThreshold = defaults.object(forKey: Keys.thresholdDays) as? Int
        self.largeExportThresholdDays = storedThreshold.map {
            min(max($0, Self.largeExportThresholdRange.lowerBound),
                Self.largeExportThresholdRange.upperBound)
        } ?? 3
        self.includeUUID = defaults.object(forKey: Keys.includeUUID) as? Bool ?? false
        self.hasRequestedAuthorization = defaults.bool(forKey: Keys.hasRequestedAuth)
    }

    /// 读取所选指标：
    /// - 无存储值且推送关闭：初装（或从未开过推送的旧版），沿用默认全选，推送本就关闭；
    /// - 无存储值但推送已开：旧版从未保存过选择，或该值丢失，无法确认推送原来的范围；
    /// - 不是字符串数组（类型损坏 / 混合类型）：只保留能识别的指标，不扩大，同样视为范围未确认；
    /// - 字符串数组：丢弃未知 id，保留已知项（只会缩小范围）；合法空数组保持为空。
    private static func loadSelectedMetrics(from defaults: UserDefaults)
        -> (metrics: Set<HealthMetric>, needsWriteBack: Bool, scopeUnconfirmed: Bool) {
        guard let stored = defaults.object(forKey: Keys.selectedMetrics) else {
            return (Set(HealthMetric.registered), true, true)
        }
        if let raw = stored as? [String] {
            return (Set(raw.compactMap(HealthMetric.init(rawValue:))), false, false)
        }
        let readable = (stored as? [Any])?.compactMap { $0 as? String } ?? []
        return (Set(readable.compactMap(HealthMetric.init(rawValue:))), true, true)
    }

    private static func loadBackgroundNoticeRevisions(from defaults: UserDefaults) -> [String: String] {
        let stored = defaults.dictionary(forKey: Keys.backgroundNoticeRevisions) as? [String: String] ?? [:]
        let revisions = Dictionary(uniqueKeysWithValues: BackgroundNoticeKind.allCases.map { kind in
            (kind.rawValue, stored[kind.rawValue].flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString)
        })
        if revisions != stored { defaults.set(revisions, forKey: Keys.backgroundNoticeRevisions) }
        return revisions
    }

    private static func loadEndpointDraft(from defaults: UserDefaults) -> EndpointDraft {
        if let stored = defaults.dictionary(forKey: Keys.endpointConfiguration),
           let endpoint = stored[Keys.endpoint] as? String,
           let backup = stored[Keys.backupEndpoint] as? String,
           let header = stored[Keys.authHeader] as? String {
            return EndpointDraft(endpoint: endpoint, backupEndpoint: backup, authorizationHeader: header)
        }

        let endpoint = defaults.string(forKey: Keys.endpoint)
        let backup = defaults.string(forKey: Keys.backupEndpoint)
        let header = defaults.string(forKey: Keys.authHeader)
        let migrated = EndpointDraft(endpoint: endpoint ?? "", backupEndpoint: backup ?? "", authorizationHeader: header ?? "")
        if endpoint != nil || backup != nil || header != nil {
            // 先写完整快照再清理旧键，避免留下旧的 Authorization 值。
            persistEndpointDraft(migrated, in: defaults)
            for key in [Keys.endpoint, Keys.backupEndpoint, Keys.authHeader] {
                defaults.removeObject(forKey: key)
            }
        }
        return migrated
    }

    private static func persistEndpointDraft(_ draft: EndpointDraft, in defaults: UserDefaults) {
        defaults.set([Keys.endpoint: draft.endpoint, Keys.backupEndpoint: draft.backupEndpoint,
                      Keys.authHeader: draft.authorizationHeader], forKey: Keys.endpointConfiguration)
    }

    private enum Keys {
        static let endpointConfiguration = "settings.endpointConfiguration"
        static let endpoint = "settings.endpoint"
        static let backupEndpoint = "settings.backupEndpoint"
        static let lastSendReceipt = "settings.lastSendReceipt"
        static let lastSendAttempt = "settings.lastSendAttempt.v1"
        static let authHeader = "settings.authHeader"
        static let backgroundPushEnabled = "settings.backgroundPushEnabled"
        static let backgroundPushNeedsReview = "settings.backgroundPushNeedsReview"
        static let backgroundNotificationMode = "settings.backgroundNotificationMode"
        static let backgroundFailures = "settings.backgroundFailures"
        static let backgroundNoticeRevisions = "settings.backgroundNoticeRevisions.v1"
        static let selectedMetrics = "settings.selectedMetrics"
        static let lastSyncDate = "settings.lastSyncDate"
        static let thresholdDays = "settings.thresholdDays"
        static let includeUUID = "settings.includeUUID"
        static let hasRequestedAuth = "settings.hasRequestedAuthorization"
    }
}
