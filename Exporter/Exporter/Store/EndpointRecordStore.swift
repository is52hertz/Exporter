//
//  EndpointRecordStore.swift
//  Exporter
//
//  地址与 Authorization 头的绑定记录存放在本机钥匙串。协议只处理不透明字节，
//  记录格式由 AppSettings 负责；测试用内存实现替换。
//

import Foundation
import Security

/// 钥匙串操作失败（含 errSecInteractionNotAllowed 等锁屏不可读状态）。
nonisolated struct EndpointRecordStoreError: Error, Equatable, Sendable {
    let status: OSStatus
}

protocol EndpointRecordStore {
    /// 返回已保存的记录；不存在时返回 nil，其余失败抛错。
    func read() throws -> Data?
    func write(_ data: Data) throws
    /// 删除记录；记录本来就不存在也算成功。
    func delete() throws
}

/// 一条 kSecClassGenericPassword 项，地址与鉴权放在同一个值里，永远一起读写。
struct KeychainEndpointRecordStore: EndpointRecordStore {
    static let defaultService = "cn.Teethe.HealthExporter.endpoint"
    static let defaultAccount = "endpointConfiguration.v1"

    let service: String
    let account: String

    init(service: String = Self.defaultService, account: String = Self.defaultAccount) {
        self.service = service
        self.account = account
    }

    // 可访问时点：AfterFirstUnlockThisDeviceOnly。
    // - HealthKit 后台投送会在锁屏时唤醒应用；WhenUnlocked 类在锁屏时读取会失败，后台推送将全部停摆。
    //   开机后首次解锁之前，HealthKit 数据本身也不可读，所以 AfterFirstUnlock 已覆盖实际的后台唤醒时段。
    // - ThisDeviceOnly：不进入 iCloud 钥匙串，也不随备份迁移到其他设备；换机需要重新填写。
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read() throws -> Data? {
        var query = baseQuery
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

    func write(_ data: Data) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: Self.accessibility]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery
            add.merge(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw EndpointRecordStoreError(status: status) }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EndpointRecordStoreError(status: status)
        }
    }
}
