import Foundation
import Security
@testable import Exporter

/// 内存版钥匙串，可注入读写失败与读回不一致。
@MainActor
final class InMemoryEndpointRecordStore: EndpointRecordStore {
    var data: Data?
    var readFailure: OSStatus?
    var writeFailure: OSStatus?
    var deleteFailure: OSStatus?
    /// 非 nil 时 read() 返回该值而不是实际写入的内容，模拟读回不一致。
    var readbackOverride: Data?
    private(set) var writeCount = 0
    private(set) var deleteCount = 0

    func read() throws -> Data? {
        if let readFailure { throw EndpointRecordStoreError(status: readFailure) }
        return readbackOverride ?? data
    }

    func write(_ data: Data) throws {
        writeCount += 1
        if let writeFailure { throw EndpointRecordStoreError(status: writeFailure) }
        self.data = data
    }

    func delete() throws {
        deleteCount += 1
        if let deleteFailure { throw EndpointRecordStoreError(status: deleteFailure) }
        data = nil
    }

    /// 记录里的明文字段（只在测试里解码）。
    var storedFields: [String: String]? {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object.compactMapValues { $0 as? String }
    }
}

/// 测试里每个 UserDefaults 域配一个内存钥匙串；同一个域重新打开（模拟重启）仍拿到同一份记录。
/// 测试绝不碰真实钥匙串里应用自己的记录。
@MainActor
enum TestEndpointStores {
    private static let idKey = "test.endpointRecordStoreID"
    private static var stores: [String: InMemoryEndpointRecordStore] = [:]

    static func store(for defaults: UserDefaults) -> InMemoryEndpointRecordStore {
        let id: String
        if let existing = defaults.string(forKey: idKey) {
            id = existing
        } else {
            id = UUID().uuidString
            defaults.set(id, forKey: idKey)
        }
        if let store = stores[id] { return store }
        let store = InMemoryEndpointRecordStore()
        stores[id] = store
        return store
    }
}

extension AppSettings {
    /// 既有测试沿用的构造方式：自动配上该域的内存钥匙串。
    convenience init(defaults: UserDefaults) {
        self.init(defaults: defaults, endpointStore: TestEndpointStores.store(for: defaults))
    }
}
