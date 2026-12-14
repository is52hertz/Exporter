//
//  AppSettings.swift
//  Exporter
//
//  用户可配置项：API endpoint、可选鉴权 header、同步模式、所选指标与日期段。
//  地址与鉴权头作为一条绑定记录存放在本机钥匙串（见 EndpointRecordStore），
//  UserDefaults 只保存非敏感的「当前生效记录 id」；其余偏好（所选指标等）持久化到 UserDefaults。
//

import Foundation
import os

@MainActor
@Observable
final class AppSettings {
    private let defaults: UserDefaults
    private let endpointStore: any EndpointRecordStore
    private let endpointVault: EndpointRecordVault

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

        static let empty = EndpointDraft(endpoint: "", backupEndpoint: "", authorizationHeader: "")
    }

    /// 三个字段共用一个观察及持久化快照，编辑副本不会通知发送方。
    /// 只有钥匙串写入并读回核对成功、生效 id 切换之后才替换，内存值与生效记录始终一致。
    private(set) var endpointDraft: EndpointDraft

    /// 钥匙串记录状态；只有 available 时才允许手动或后台发送。
    enum EndpointRecordStatus: Equatable {
        /// 启动时正在后台读取钥匙串，读完之前不发送。
        case loading
        case available
        /// 已配置但读不出（锁屏时 errSecInteractionNotAllowed、记录缺失或损坏、未知版本），或旧配置迁移未完成。
        /// 此时手动与后台发送都停止，不退回无鉴权发送，也不拿旧值与新值拼凑地址。
        case unavailable
        /// 旧版本的明文配置格式不对：原值保留，不拼装、不迁移，等用户在设置中重新填写。
        case legacyCorrupt
    }

    private(set) var endpointRecordStatus: EndpointRecordStatus
    /// 最近一次保存地址与鉴权是否因钥匙串失败而未生效（原生效记录不受影响）。
    private(set) var endpointSaveFailed = false
    /// 正在写入并核对新记录；期间不能再次保存，也不重新读取。
    private(set) var isSavingEndpoint = false
    /// 每次切换生效 id 加一。读取结果只在期间没有新的提交时才采用，延迟完成的读取不会覆盖后来的保存。
    @ObservationIgnored private var endpointCommitGeneration = 0
    @ObservationIgnored private var endpointLoadTask: Task<Bool, Never>?
    /// 每次关闭推送加一。保存期间用户关闭了推送，保存完成后不会按旧草稿重新开启。
    @ObservationIgnored private var backgroundPushDisableGeneration = 0

    var isEndpointRecordUnavailable: Bool { endpointRecordStatus != .available }
    /// 读取或保存进行中时不能「完成」，避免与后台的钥匙串操作交错。
    var canSaveEndpoint: Bool { endpointRecordStatus != .loading && !isSavingEndpoint }

    static let endpointRecordUnavailableMessage =
        "无法读取钥匙串中保存的地址和鉴权信息（设备锁定时可能读不到），已停止发送。请解锁后重试；若仍失败，请在设置中重新填写。"
    static let endpointRecordLoadingMessage = "正在读取钥匙串中保存的地址和鉴权信息，请稍后再试。"
    static let legacyEndpointCorruptMessage =
        "旧版本保存的地址配置已损坏，无法自动迁移，已停止发送。请在设置中重新填写地址和 Authorization 头。"

    /// 不能发送时给用户看的原因；可用时为 nil。
    var endpointRecordMessage: String? {
        switch endpointRecordStatus {
        case .available: nil
        case .loading: Self.endpointRecordLoadingMessage
        case .unavailable: Self.endpointRecordUnavailableMessage
        case .legacyCorrupt: Self.legacyEndpointCorruptMessage
        }
    }

    @discardableResult
    func applyEndpointDraft(_ draft: EndpointDraft) async -> Bool {
        guard draft.isValid else { return false }
        // 未改动时不写入：记录暂时不可读时，空草稿也不能覆盖钥匙串里的原配置。
        guard draft != endpointDraft else { return true }
        return await storeEndpointDraft(draft)
    }

    func canEnableBackgroundPush(with draft: EndpointDraft) -> Bool {
        endpointRecordStatus == .available && draft == endpointDraft && draft.hasValidPrimaryEndpoint && draft.isValid
    }

    /// 记录不可读时在后台重试读取（及未完成的迁移）；启动读取未完成时等它结束。返回记录当前是否可用。
    /// 保存进行中不重新读取；旧配置损坏需要用户重新填写，也不重试。
    @discardableResult
    func reloadEndpointRecordIfNeeded() async -> Bool {
        if let endpointLoadTask { return await endpointLoadTask.value }
        guard endpointRecordStatus == .unavailable, !isSavingEndpoint else { return endpointRecordStatus == .available }
        return await startEndpointLoad().value
    }

    /// 写入独立的候选项并读回核对，成功后才切换生效 id；任何一步失败，原生效记录保持完整且继续使用。
    private func storeEndpointDraft(_ draft: EndpointDraft) async -> Bool {
        switch await prepareEndpointCandidate(draft) {
        case .failed: return false
        case .unchanged: return true
        case .ready(let id):
            commitEndpointRecord(id: id, draft: draft)
            await finishEndpointSave(keeping: id)
            return true
        }
    }

    private enum EndpointCandidate {
        case unchanged
        case failed
        /// 已核对的候选项 id（"" 表示清空）。此时 isSavingEndpoint 仍为 true，
        /// 调用方须在同一段同步代码里 commitEndpointRecord，然后 finishEndpointSave。
        case ready(String)
    }

    /// 保存的前半段：等进行中的读取结束，写入候选项并读回核对。不改动生效 id 和内存配置。
    private func prepareEndpointCandidate(_ draft: EndpointDraft) async -> EndpointCandidate {
        guard !isSavingEndpoint else { return .failed }
        isSavingEndpoint = true
        // 启动读取的清理与本次写入不能交错：先等读取结束。
        if let endpointLoadTask { _ = await endpointLoadTask.value }
        guard draft != endpointDraft else {
            isSavingEndpoint = false
            return .unchanged
        }
        guard draft != .empty else { return .ready("") }
        guard let id = await endpointVault.writeCandidate(draft) else {
            endpointSaveFailed = true
            isSavingEndpoint = false
            return .failed
        }
        return .ready(id)
    }

    /// 保存的后半段：切换之后才删除被替换的旧项；删除失败只会留下不再被读取的残留，下次启动时清理。
    /// 清理期间仍算保存中，下一次保存不会与它交错。
    private func finishEndpointSave(keeping id: String) async {
        defer { isSavingEndpoint = false }
        await endpointVault.removeAll(except: id.isEmpty ? nil : id)
    }

    /// 只用于支持同步访问的存储（测试用内存实现）；钥匙串存储必须走 applyEndpointDraft。
    @discardableResult
    func applyEndpointDraftSynchronously(_ draft: EndpointDraft) -> Bool {
        guard draft.isValid else { return false }
        return storeEndpointDraftSynchronously(draft)
    }

    @discardableResult
    private func storeEndpointDraftSynchronously(_ draft: EndpointDraft) -> Bool {
        guard draft != endpointDraft else { return true }
        guard endpointStore.supportsSynchronousAccess, !isSavingEndpoint, endpointLoadTask == nil else {
            assertionFailure("钥匙串读写不能在主线程同步执行")
            return false
        }
        var id = ""
        if draft != .empty {
            guard let written = EndpointRecordVault.performWriteCandidate(store: endpointStore, draft: draft) else {
                endpointSaveFailed = true
                return false
            }
            id = written
        }
        commitEndpointRecord(id: id, draft: draft)
        EndpointRecordVault.performRemoveAll(store: endpointStore, except: id.isEmpty ? nil : id)
        return true
    }

    /// 切换生效 id（"" 表示已确认的空配置）。这是唯一让新记录生效的一步，之后才清理旧明文值。
    private func commitEndpointRecord(id: String, draft: EndpointDraft) {
        defaults.set(id, forKey: Keys.activeEndpointRecordID)
        Self.removeLegacyEndpointKeys(in: defaults)
        endpointCommitGeneration += 1
        endpointSaveFailed = false
        let changed = draft != endpointDraft
        endpointDraft = draft
        endpointRecordStatus = .available
        if changed { resetBackgroundNotificationStreak() }
    }

    @discardableResult
    private func startEndpointLoad() -> Task<Bool, Never> {
        let generation = endpointCommitGeneration
        let pointer = activeEndpointRecordPointer()
        let legacy = Self.legacyEndpointConfiguration(in: defaults)
        let vault = endpointVault
        let task = Task { [weak self] () -> Bool in
            let outcome: EndpointRecordLoadOutcome
            if let activeID = pointer {
                outcome = await vault.load(activeID: activeID, legacy: legacy)
            } else {
                // 生效 id 不是字符串（存储值损坏）：无法确认生效记录，停止发送。
                outcome = .unavailable
            }
            guard let self else { return false }
            return self.finishEndpointLoad(outcome, generation: generation)
        }
        endpointLoadTask = task
        return task
    }

    /// 外层 nil：生效 id 的存储值损坏；内层 nil：从未提交过。
    private func activeEndpointRecordPointer() -> String?? {
        guard let stored = defaults.object(forKey: Keys.activeEndpointRecordID) else { return .some(nil) }
        guard let id = stored as? String else { return nil }
        return .some(id)
    }

    @discardableResult
    private func finishEndpointLoad(_ outcome: EndpointRecordLoadOutcome, generation: Int) -> Bool {
        endpointLoadTask = nil
        // 读取期间已经保存了新配置：结果作废，以新配置为准（未切换的迁移候选项会在下次清理时删除）。
        guard generation == endpointCommitGeneration else { return endpointRecordStatus == .available }
        // 已提交过：残留的旧明文值（清理中途被中断）不再读取，直接删除；生效记录读不出时也不拿它们重新迁移。
        if defaults.object(forKey: Keys.activeEndpointRecordID) != nil { Self.removeLegacyEndpointKeys(in: defaults) }
        switch outcome {
        case .loaded(let draft):
            endpointDraft = draft
            endpointRecordStatus = .available
        case .migrated(let draft, let id):
            // 先切换生效 id，再删除旧值：中途被杀也不会再从旧值迁移。
            defaults.set(id, forKey: Keys.activeEndpointRecordID)
            Self.removeLegacyEndpointKeys(in: defaults)
            endpointDraft = draft
            endpointRecordStatus = .available
        case .migratedEmpty:
            defaults.set("", forKey: Keys.activeEndpointRecordID)
            Self.removeLegacyEndpointKeys(in: defaults)
            endpointDraft = .empty
            endpointRecordStatus = .available
        case .unavailable:
            endpointDraft = .empty
            endpointRecordStatus = .unavailable
        case .legacyCorrupt:
            endpointDraft = .empty
            endpointRecordStatus = .legacyCorrupt
        }
        return endpointRecordStatus == .available
    }

    func setBackgroundPushEnabled(_ enabled: Bool, with draft: EndpointDraft) {
        // 关闭立即生效；开启只允许使用未被草稿改动的有效已保存配置。
        guard !enabled || canEnableBackgroundPush(with: draft) else { return }
        backgroundPushEnabled = enabled
    }

    /// 设置页整页草稿：地址与鉴权、待开启的推送、通知、阈值、UUID 一起暂存，
    /// 点「完成」才写入；取消或下滑关闭直接丢弃。唯一例外是关闭推送，立即生效。
    nonisolated struct SettingsDraft: Equatable, Sendable {
        var connection: EndpointDraft {
            didSet { if connection != oldValue { connectionEdited = true } }
        }
        /// 用户是否改过地址 / 鉴权（改回原值也算）。没改过时「完成」不写钥匙串：
        /// 打开设置时记录读不出、字段为空，即使之后记录恢复且刷新事件还没到，也不会用空白覆盖恢复的配置。
        fileprivate(set) var connectionEdited = false
        /// 本次设置中由关到开的推送；只在「完成」时随地址一起确认。
        fileprivate(set) var enablesBackgroundPush = false
        /// 草稿所依据的已保存地址：打开设置时的值，记录恢复时无条件更新（见 refreshSavedConnection）。
        fileprivate(set) var savedConnection: EndpointDraft?
        var backgroundNotificationMode: BackgroundNotificationMode
        var largeExportThresholdDays: Int
        var includeUUID: Bool

        /// 开启推送要求草稿里有有效主地址，且整组地址可保存。
        var canEnableBackgroundPush: Bool { connection.hasValidPrimaryEndpoint && connection.isValid }
    }

    func makeSettingsDraft() -> SettingsDraft {
        var draft = SettingsDraft(connection: endpointDraft, backgroundNotificationMode: backgroundNotificationMode,
                                  largeExportThresholdDays: largeExportThresholdDays, includeUUID: includeUUID)
        draft.savedConnection = endpointDraft
        return draft
    }

    /// 设置页打开期间记录读取完成：比较基线一律换成刚读出的配置；
    /// 用户没动过地址时输入框也换成它，动过则保留用户输入（之后清空再「完成」会真正清掉恢复的配置）。
    func refreshSavedConnection(in draft: inout SettingsDraft) {
        guard draft.savedConnection != endpointDraft else { return }
        draft.savedConnection = endpointDraft
        if !draft.connectionEdited {
            draft.connection = endpointDraft
            draft.connectionEdited = false
        }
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
    func applySettingsDraft(_ draft: SettingsDraft) async -> Bool {
        let disableGeneration = backgroundPushDisableGeneration
        guard draft.connection.isValid else { return false }
        // 前半段（可 await）：地址与鉴权写入候选项并读回核对；失败时其余项不写入，推送也不会开启。
        var candidateID: String?
        if draft.connectionEdited {
            switch await prepareEndpointCandidate(draft.connection) {
            case .failed: return false
            case .unchanged: break
            case .ready(let id): candidateID = id
            }
        } else {
            guard canSaveEndpoint else { return false }
        }

        // 后半段：整页在主线程一次提交，中间没有 await，后台配置不会看到「新地址 + 旧选项」。
        // 先落盘「整页提交中」标记、最后撤销：若进程在这几次写入之间退出，下次启动按未完成处理并暂停推送。
        defaults.set(true, forKey: Keys.settingsCommitPending)
        if let candidateID { commitEndpointRecord(id: candidateID, draft: draft.connection) }
        largeExportThresholdDays = min(max(draft.largeExportThresholdDays, Self.largeExportThresholdRange.lowerBound),
                                       Self.largeExportThresholdRange.upperBound)
        includeUUID = draft.includeUUID
        backgroundNotificationMode = draft.backgroundNotificationMode
        // 保存期间关闭过推送：以关闭为准，不按旧草稿重新开启。
        if draft.enablesBackgroundPush, disableGeneration == backgroundPushDisableGeneration {
            setBackgroundPushEnabled(true, with: draft.connection)
        }
        defaults.removeObject(forKey: Keys.settingsCommitPending)

        // 提交完成后再清理被替换的旧记录。
        if let candidateID { await finishEndpointSave(keeping: candidateID) }
        return true
    }

    // 兼容既有读写方（仅测试用的同步存储）；设置页通过 applySettingsDraft 一次替换整组配置。
    var endpoint: String {
        get { endpointDraft.endpoint }
        set {
            var draft = endpointDraft
            draft.endpoint = newValue
            storeEndpointDraftSynchronously(draft)
        }
    }

    var backupEndpoint: String {
        get { endpointDraft.backupEndpoint }
        set {
            var draft = endpointDraft
            draft.backupEndpoint = newValue
            storeEndpointDraftSynchronously(draft)
        }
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

    /// 手动发送没有成功、限时保留以便重新打开的导出文件（只存文件名、摘要和原发送目标主机名）。
    var recoverableExport: RecoverableExport? {
        didSet {
            guard recoverableExport != oldValue else { return }
            let stored = recoverableExport.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(stored, forKey: Keys.recoverableExport)
        }
    }

    /// 后台读取健康数据的状态（上次成功读取 / 暂时读不出），与发送结果分开，不产生发送记录。
    var backgroundReadStatus: BackgroundReadStatus {
        didSet {
            guard backgroundReadStatus != oldValue else { return }
            let stored = try? JSONEncoder().encode(backgroundReadStatus)
            defaults.set(stored, forKey: Keys.backgroundReadStatus)
        }
    }

    /// 可选 Authorization 头的值，如 "Bearer xxx"。
    var authorizationHeader: String {
        get { endpointDraft.authorizationHeader }
        set {
            var draft = endpointDraft
            draft.authorizationHeader = newValue
            storeEndpointDraftSynchronously(draft)
        }
    }

    var backgroundPushEnabled: Bool {
        didSet {
            guard backgroundPushEnabled != oldValue else { return }
            if backgroundPushEnabled {
                saveBackgroundFailures(0)
                // 用户重新开启即视为已复核指标选择。
                backgroundPushNeedsReview = false
            } else {
                backgroundPushDisableGeneration += 1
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

    /// 某类通知被撤销（用户改设置、推送关闭、恢复成功等）的次数，线程安全，只在本进程内有意义。
    /// 通知的后台队列在交给系统之前核对它；retireBackgroundNotice 不计入。
    nonisolated final class NoticeRevocations: Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)

        var current: Int { count.withLock { $0 } }

        fileprivate func increment() {
            count.withLock { $0 += 1 }
        }
    }

    private let successRevocations = NoticeRevocations()
    private let failureRevocations = NoticeRevocations()

    func noticeRevocations(for kind: BackgroundNoticeKind) -> NoticeRevocations {
        switch kind {
        case .success: successRevocations
        case .failure: failureRevocations
        }
    }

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
        for kind in kinds {
            backgroundNoticeRevisions[kind.rawValue] = UUID().uuidString
            noticeRevocations(for: kind).increment()
        }
        defaults.set(backgroundNoticeRevisions, forKey: Keys.backgroundNoticeRevisions)
        // Invalidate all relevant generations before issuing best-effort OS removal.
        for kind in kinds { onBackgroundNoticeRevoked?(kind) }
    }

    /// 只作废这一类通知当前的展示版本，不算撤销：用于旧推送轮超时后才加进系统的那一条。
    /// 之后仍有效的新结果换用新版本照常通知；系统撤回由调用方在同一通道里、新添加之前完成。
    func retireBackgroundNotice(_ kind: BackgroundNoticeKind) {
        backgroundNoticeRevisions[kind.rawValue] = UUID().uuidString
        defaults.set(backgroundNoticeRevisions, forKey: Keys.backgroundNoticeRevisions)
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

    /// 导出 JSON 是否包含每条样本的 HealthKit UUID（用于接收端精确去重；会增大文件）。
    /// 默认开：没有存储值（新安装、从未保存过此项）时为开。旧版本存下的关在升级后由一次性迁移改为开，
    /// 之后存下的值（含关）原样保留。
    nonisolated static let includeUUIDDefault = true

    /// 一次性迁移（v1）：升级后首次启动时，把旧版本存下的「关」改为开，然后记下已迁移。
    /// 没有存储值或已是开时也只记标记。只执行一次：之后用户再关掉会一直保持关，以后升级也不再改。
    /// 先写值、后写标记：两次写入之间进程退出时，下次启动重做一遍，结果相同。
    static func migrateIncludeUUIDIfNeeded(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: Keys.includeUUIDMigrationV1) else { return }
        if defaults.object(forKey: Keys.includeUUID) as? Bool == false {
            // 与平时改 UUID 一样作废旧配置的通知状态：清掉连续失败计数，丢弃展示版本（构造时会重新生成）。
            // 只在真的从关改开时做，之后的普通启动不再清。
            defaults.set(0, forKey: Keys.backgroundFailures)
            defaults.removeObject(forKey: Keys.backgroundNoticeRevisions)
            defaults.set(true, forKey: Keys.includeUUID)
        }
        defaults.set(true, forKey: Keys.includeUUIDMigrationV1)
    }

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

    /// 已配置主地址；记录读取中、暂时不可读或旧配置损坏也算已配置，这样发送入口会报出原因而不是「未配置」。
    var hasEndpoint: Bool {
        endpointRecordStatus != .available || !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    convenience init() {
        self.init(defaults: .standard, endpointStore: KeychainEndpointRecordStore())
    }

    init(defaults: UserDefaults, endpointStore: any EndpointRecordStore) {
        // 最先执行：前台和后台启动都先构造设置，导出与后台推送读到的已是迁移后的值。
        Self.migrateIncludeUUIDIfNeeded(in: defaults)
        self.defaults = defaults
        self.endpointStore = endpointStore
        self.endpointVault = EndpointRecordVault(store: endpointStore)
        self.endpointDraft = .empty
        self.endpointRecordStatus = .loading
        self.lastSendReceipt = defaults.data(forKey: Keys.lastSendReceipt).flatMap {
            try? JSONDecoder().decode(SendReceipt.self, from: $0)
        }
        self.lastSendAttempt = defaults.data(forKey: Keys.lastSendAttempt).flatMap {
            try? JSONDecoder().decode(SendAttempt.self, from: $0)
        }
        self.recoverableExport = defaults.data(forKey: Keys.recoverableExport).flatMap {
            try? JSONDecoder().decode(RecoverableExport.self, from: $0)
        }
        self.backgroundReadStatus = defaults.data(forKey: Keys.backgroundReadStatus).flatMap {
            try? JSONDecoder().decode(BackgroundReadStatus.self, from: $0)
        } ?? .initial
        self.backgroundNoticeRevisions = Self.loadBackgroundNoticeRevisions(from: defaults)
        let selection = Self.loadSelectedMetrics(from: defaults)
        var pushEnabled = defaults.bool(forKey: Keys.backgroundPushEnabled)
        if defaults.object(forKey: Keys.settingsCommitPending) != nil {
            // 上次「完成」在整页提交途中退出：地址与 UUID 等选项可能只写了一部分，
            // 不能确认后台该带哪些选项发往哪个地址，先暂停推送，等用户在设置里重新开启。
            pushEnabled = false
            defaults.set(false, forKey: Keys.backgroundPushEnabled)
            defaults.removeObject(forKey: Keys.settingsCommitPending)
        }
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
        self.includeUUID = defaults.object(forKey: Keys.includeUUID) as? Bool ?? Self.includeUUIDDefault
        self.hasRequestedAuthorization = defaults.bool(forKey: Keys.hasRequestedAuth)

        if endpointStore.supportsSynchronousAccess {
            // 测试用内存存储：同步读完，构造后即可用。
            var outcome = EndpointRecordLoadOutcome.unavailable
            if let activeID = activeEndpointRecordPointer() {
                outcome = EndpointRecordVault.performLoadAndCleanup(store: endpointStore, activeID: activeID,
                                                                    legacy: Self.legacyEndpointConfiguration(in: defaults))
            }
            finishEndpointLoad(outcome, generation: endpointCommitGeneration)
        } else {
            // 钥匙串在后台串行队列读取，不阻塞启动；读完之前状态为 loading，不发送。
            startEndpointLoad()
        }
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

    /// 旧版本写在 UserDefaults 里的明文配置：先是三个独立键，后来是一份字典快照。
    /// 只在从未提交过钥匙串记录（没有生效 id）时使用。
    private static func legacyEndpointConfiguration(in defaults: UserDefaults) -> LegacyEndpointConfiguration {
        if let stored = defaults.object(forKey: Keys.endpointConfiguration) {
            // 有字典快照就只认字典；格式不对时保留原值并提示，不退回拼装更早的独立键。
            guard let dictionary = stored as? [String: Any],
                  let endpoint = dictionary[Keys.endpoint] as? String,
                  let backup = dictionary[Keys.backupEndpoint] as? String,
                  let header = dictionary[Keys.authHeader] as? String else { return .corrupt }
            return .valid(EndpointDraft(endpoint: endpoint, backupEndpoint: backup, authorizationHeader: header))
        }
        // 更早的版本逐项保存，未填写的项可以不存在（如只填了主地址）；存在但不是字符串则视为损坏。
        let values = [Keys.endpoint, Keys.backupEndpoint, Keys.authHeader].map { defaults.object(forKey: $0) }
        guard values.contains(where: { $0 != nil }) else { return .none }
        guard values.allSatisfy({ $0 == nil || $0 is String }) else { return .corrupt }
        let strings = values.map { $0 as? String ?? "" }
        return .valid(EndpointDraft(endpoint: strings[0], backupEndpoint: strings[1], authorizationHeader: strings[2]))
    }

    private static func removeLegacyEndpointKeys(in defaults: UserDefaults) {
        for key in [Keys.endpointConfiguration, Keys.endpoint, Keys.backupEndpoint, Keys.authHeader] {
            defaults.removeObject(forKey: key)
        }
    }

    private enum Keys {
        /// 当前生效的钥匙串记录 id，不含地址或凭据。不存在：从未提交（可迁移旧值）；""：已确认的空配置。
        static let activeEndpointRecordID = "settings.activeEndpointRecordID.v1"
        /// 「完成」整页提交进行中；启动时仍存在说明上次提交被中断。
        static let settingsCommitPending = "settings.commitPending.v1"
        // 以下四个是旧版本的明文键，仅用于迁移与清理。
        static let endpointConfiguration = "settings.endpointConfiguration"
        static let endpoint = "settings.endpoint"
        static let backupEndpoint = "settings.backupEndpoint"
        static let lastSendReceipt = "settings.lastSendReceipt"
        static let lastSendAttempt = "settings.lastSendAttempt.v1"
        static let backgroundReadStatus = "settings.backgroundReadStatus.v1"
        static let recoverableExport = "settings.recoverableExport.v1"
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
        static let includeUUIDMigrationV1 = "settings.includeUUIDMigration.v1"
        static let hasRequestedAuth = "settings.hasRequestedAuthorization"
    }
}
