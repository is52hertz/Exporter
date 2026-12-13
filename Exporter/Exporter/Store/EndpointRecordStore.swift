//
//  EndpointRecordStore.swift
//  Exporter
//
//  地址与 Authorization 头的绑定记录存放在本机钥匙串。
//  每次保存写入一条新的候选项（按 id 区分），读回核对后才由 AppSettings 切换 UserDefaults 里
//  非敏感的「当前生效 id」。核对失败时原来生效的那一项从未被改动。
//  钥匙串读写都在 EndpointRecordVault 的串行队列上执行，不占主线程。
//

import Foundation
import Security

/// 钥匙串操作失败（含 errSecInteractionNotAllowed 等锁屏不可读状态）。
nonisolated struct EndpointRecordStoreError: Error, Equatable, Sendable {
    let status: OSStatus
}

nonisolated protocol EndpointRecordStore: Sendable {
    /// 返回该 id 的记录；不存在时返回 nil，其余失败抛错。
    func read(id: String) throws -> Data?
    func write(_ data: Data, id: String) throws
    /// 删除记录；本来就不存在也算成功。
    func delete(id: String) throws
    /// 本应用保存过的全部记录 id，用于清理未生效的候选项和被替换的旧项。
    func allIDs() throws -> [String]
    /// 内存实现可在主线程直接读取启动配置；钥匙串必须走后台队列。
    var supportsSynchronousAccess: Bool { get }
}

extension EndpointRecordStore {
    nonisolated var supportsSynchronousAccess: Bool { false }
}

/// kSecClassGenericPassword；每条记录一个 account，地址与鉴权放在同一个值里，永远一起读写。
nonisolated struct KeychainEndpointRecordStore: EndpointRecordStore {
    static let defaultService = "cn.Teethe.HealthExporter.endpoint"
    private static let accountPrefix = "endpointConfiguration."

    let service: String

    init(service: String = Self.defaultService) {
        self.service = service
    }

    // 可访问时点：AfterFirstUnlockThisDeviceOnly。
    // - HealthKit 后台投送会在锁屏时唤醒应用；WhenUnlocked 类在锁屏时读取会失败，后台推送将全部停摆。
    //   开机后首次解锁之前，HealthKit 数据本身也不可读，所以 AfterFirstUnlock 已覆盖实际的后台唤醒时段。
    // - ThisDeviceOnly：不进入 iCloud 钥匙串，也不随备份迁移到其他设备；换机需要重新填写。
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    func account(for id: String) -> String { Self.accountPrefix + id }

    private func query(id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account(for: id)]
    }

    func read(id: String) throws -> Data? {
        var query = query(id: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw EndpointRecordStoreError(status: errSecDecode) }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw EndpointRecordStoreError(status: status)
        }
    }

    func write(_ data: Data, id: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: Self.accessibility]
        var status = SecItemUpdate(query(id: id) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(id: id)
            add.merge(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw EndpointRecordStoreError(status: status) }
    }

    func delete(id: String) throws {
        let status = SecItemDelete(query(id: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EndpointRecordStoreError(status: status)
        }
    }

    func allIDs() throws -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            let items = result as? [[String: Any]] ?? []
            return items.compactMap { $0[kSecAttrAccount as String] as? String }
                .filter { $0.hasPrefix(Self.accountPrefix) }
                .map { String($0.dropFirst(Self.accountPrefix.count)) }
        case errSecItemNotFound:
            return []
        default:
            throw EndpointRecordStoreError(status: status)
        }
    }
}

/// 钥匙串记录格式：一个 JSON 值同时包含主地址、备用地址与鉴权头，三者不会分开写入或读出。
nonisolated struct EndpointRecord: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = EndpointRecord.currentVersion
    var endpoint: String
    var backupEndpoint: String
    var authorizationHeader: String

    init(_ draft: AppSettings.EndpointDraft) {
        endpoint = draft.endpoint
        backupEndpoint = draft.backupEndpoint
        authorizationHeader = draft.authorizationHeader
    }

    var draft: AppSettings.EndpointDraft {
        AppSettings.EndpointDraft(endpoint: endpoint, backupEndpoint: backupEndpoint, authorizationHeader: authorizationHeader)
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// 先只看版本号：未知版本（如更新的 App 写入）不能当作 v1 使用。
    static func decode(_ data: Data) -> EndpointRecord? {
        struct Probe: Decodable { let version: Int }
        guard let probe = try? JSONDecoder().decode(Probe.self, from: data), probe.version == currentVersion,
              let record = try? JSONDecoder().decode(EndpointRecord.self, from: data) else { return nil }
        return record
    }
}

/// UserDefaults 里旧版本的明文配置（只在从未提交过钥匙串记录时读取）。
nonisolated enum LegacyEndpointConfiguration: Equatable, Sendable {
    case none
    case valid(AppSettings.EndpointDraft)
    /// 存在但格式不对：保留原值并提示，不拼装、不迁移。
    case corrupt
}

/// 启动 / 重试读取的结果。
nonisolated enum EndpointRecordLoadOutcome: Equatable, Sendable {
    /// 当前生效的记录（pointer 为 "" 时是已确认的空配置）。
    case loaded(AppSettings.EndpointDraft)
    /// 旧值已写入钥匙串并核对，等待主线程切换生效 id 后删除旧值。
    case migrated(AppSettings.EndpointDraft, id: String)
    /// 旧的空配置：无需写钥匙串，直接提交空配置。
    case migratedEmpty
    /// 已配置但读不出（锁屏、缺失、损坏、未知版本）或迁移未完成：停止发送。
    case unavailable
    case legacyCorrupt
}

/// 钥匙串读写的串行后台执行单元：所有操作按提交顺序逐个执行，不会交错，也不占主线程。
actor EndpointRecordVault {
    private let queue = DispatchSerialQueue(label: "cn.Teethe.HealthExporter.endpoint-record")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let store: any EndpointRecordStore

    init(store: any EndpointRecordStore) {
        self.store = store
    }

    /// 读取生效记录（或迁移旧值），成功后顺带删除其余记录；读不出时不做任何删除。
    func load(activeID: String?, legacy: LegacyEndpointConfiguration) -> EndpointRecordLoadOutcome {
        Self.performLoadAndCleanup(store: store, activeID: activeID, legacy: legacy)
    }

    /// 写入新的候选项并读回核对；成功返回其 id。失败时尽量删掉候选项，原生效项不受影响。
    func writeCandidate(_ draft: AppSettings.EndpointDraft) -> String? {
        Self.performWriteCandidate(store: store, draft: draft)
    }

    func delete(id: String) {
        try? store.delete(id: id)
    }

    /// 删除除 keep 以外的全部记录（未切换生效的候选项、被替换的旧项、重装前的残留）。
    func removeAll(except keep: String?) {
        Self.performRemoveAll(store: store, except: keep)
    }

    nonisolated static func performLoadAndCleanup(store: any EndpointRecordStore, activeID: String?,
                                                  legacy: LegacyEndpointConfiguration) -> EndpointRecordLoadOutcome {
        let outcome = performLoad(store: store, activeID: activeID, legacy: legacy)
        switch outcome {
        case .loaded:
            // 未切换生效的候选项（写入后、切换前被中断）、被替换的旧项、重装前的残留。
            performRemoveAll(store: store, except: activeID.flatMap { $0.isEmpty ? nil : $0 })
        case .migrated(_, let id):
            performRemoveAll(store: store, except: id)
        case .migratedEmpty:
            performRemoveAll(store: store, except: nil)
        case .unavailable, .legacyCorrupt:
            break
        }
        return outcome
    }

    nonisolated static func performLoad(store: any EndpointRecordStore, activeID: String?,
                                        legacy: LegacyEndpointConfiguration) -> EndpointRecordLoadOutcome {
        if let activeID {
            // 已提交过：只认生效 id 指向的记录，残留的旧明文值一概不读。
            guard !activeID.isEmpty else { return .loaded(AppSettings.EndpointDraft.empty) }
            guard let data = try? store.read(id: activeID), let record = EndpointRecord.decode(data) else {
                return .unavailable
            }
            return .loaded(record.draft)
        }
        switch legacy {
        case .none:
            return .loaded(AppSettings.EndpointDraft.empty)
        case .corrupt:
            return .legacyCorrupt
        case .valid(let draft):
            guard draft != .empty else { return .migratedEmpty }
            guard let id = performWriteCandidate(store: store, draft: draft) else { return .unavailable }
            return .migrated(draft, id: id)
        }
    }

    nonisolated static func performWriteCandidate(store: any EndpointRecordStore,
                                                  draft: AppSettings.EndpointDraft) -> String? {
        let id = UUID().uuidString
        let record = EndpointRecord(draft)
        do {
            try store.write(record.encoded(), id: id)
            guard let data = try store.read(id: id), EndpointRecord.decode(data) == record else {
                try? store.delete(id: id)
                return nil
            }
            return id
        } catch {
            try? store.delete(id: id)
            return nil
        }
    }

    nonisolated static func performRemoveAll(store: any EndpointRecordStore, except keep: String?) {
        guard let ids = try? store.allIDs() else { return }
        for id in ids where id != keep { try? store.delete(id: id) }
    }
}
