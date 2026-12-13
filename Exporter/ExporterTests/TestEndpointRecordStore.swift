import Foundation
import Security
@testable import Exporter

/// 内存版钥匙串，可注入读写失败、读回不一致和慢读取。
/// 钥匙串后台队列会调用它，所有状态都加锁。
nonisolated final class InMemoryEndpointRecordStore: EndpointRecordStore, @unchecked Sendable {
    private struct State {
        var records: [String: Data] = [:]
        var readFailure: OSStatus?
        var writeFailure: OSStatus?
        var deleteFailure: OSStatus?
        var readbackOverride: Data?
        var readGate: DispatchSemaphore?
        var synchronousAccess = true
        var writeCount = 0
        var deleteCount = 0
        var readCount = 0
        var readsWaiting = 0
        var cleanupGate: DispatchSemaphore?
        var cleanupsWaiting = 0
    }

    private let lock = NSLock()
    private var state = State()

    private func locked<T>(_ body: (inout State) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    /// 按 id 保存的全部记录。
    var records: [String: Data] {
        get { locked { $0.records } }
        set { locked { $0.records = newValue } }
    }
    var readFailure: OSStatus? {
        get { locked { $0.readFailure } }
        set { locked { $0.readFailure = newValue } }
    }
    var writeFailure: OSStatus? {
        get { locked { $0.writeFailure } }
        set { locked { $0.writeFailure = newValue } }
    }
    var deleteFailure: OSStatus? {
        get { locked { $0.deleteFailure } }
        set { locked { $0.deleteFailure = newValue } }
    }
    /// 非 nil 时读取已存在的记录返回该值而不是实际写入的内容，模拟读回不一致。
    var readbackOverride: Data? {
        get { locked { $0.readbackOverride } }
        set { locked { $0.readbackOverride = newValue } }
    }
    /// 非 nil 时每次读取先等待该信号量（阻塞的是钥匙串后台队列），模拟慢读取。
    var readGate: DispatchSemaphore? {
        get { locked { $0.readGate } }
        set { locked { $0.readGate = newValue } }
    }
    /// 非 nil 时下一次 allIDs()（保存或读取后的清理）先等待该信号量；只拦一次。
    var cleanupGate: DispatchSemaphore? {
        get { locked { $0.cleanupGate } }
        set { locked { $0.cleanupGate = newValue } }
    }
    /// 正卡在 cleanupGate 上的清理数。
    var cleanupsWaiting: Int { locked { $0.cleanupsWaiting } }
    /// false 时 AppSettings 走与真实钥匙串相同的后台读取路径。
    var synchronousAccess: Bool {
        get { locked { $0.synchronousAccess } }
        set { locked { $0.synchronousAccess = newValue } }
    }
    var writeCount: Int { locked { $0.writeCount } }
    var deleteCount: Int { locked { $0.deleteCount } }
    var readCount: Int { locked { $0.readCount } }
    /// 正卡在 readGate 上的读取数。
    var readsWaiting: Int { locked { $0.readsWaiting } }

    var supportsSynchronousAccess: Bool { synchronousAccess }

    func read(id: String) throws -> Data? {
        if let gate = locked({ state -> DispatchSemaphore? in
            if state.readGate != nil { state.readsWaiting += 1 }
            return state.readGate
        }) {
            gate.wait()
            locked { $0.readsWaiting -= 1 }
        }
        return try locked { state in
            state.readCount += 1
            if let failure = state.readFailure { throw EndpointRecordStoreError(status: failure) }
            guard let data = state.records[id] else { return nil }
            return state.readbackOverride ?? data
        }
    }

    func write(_ data: Data, id: String) throws {
        try locked { state in
            state.writeCount += 1
            if let failure = state.writeFailure { throw EndpointRecordStoreError(status: failure) }
            state.records[id] = data
        }
    }

    func delete(id: String) throws {
        try locked { state in
            state.deleteCount += 1
            if let failure = state.deleteFailure { throw EndpointRecordStoreError(status: failure) }
            state.records[id] = nil
        }
    }

    func allIDs() throws -> [String] {
        if let gate = locked({ state -> DispatchSemaphore? in
            defer { state.cleanupGate = nil }
            if state.cleanupGate != nil { state.cleanupsWaiting += 1 }
            return state.cleanupGate
        }) {
            gate.wait()
            locked { $0.cleanupsWaiting -= 1 }
        }
        return try locked { state in
            if let failure = state.readFailure { throw EndpointRecordStoreError(status: failure) }
            return Array(state.records.keys)
        }
    }

    /// 唯一一条记录（没有或多于一条时为 nil）。
    var data: Data? {
        let records = records
        return records.count == 1 ? records.values.first : nil
    }

    /// 唯一一条记录里的明文字段（只在测试里解码）。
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

extension ExportFileStore {
    /// 测试用：在导出目录里写一份名字合法的导出文件（手动上传只接受导出目录里名字合法的普通文件）。
    static func makeTestExportFile(_ data: Data = Data("{}".utf8), in store: ExportFileStore = .live,
                                   tag: String = "test") throws -> URL {
        let directory = try store.prepareDirectory()
        let url = directory.appendingPathComponent("HealthExport-\(tag)-\(UUID().uuidString).json")
        try data.write(to: url, options: .atomic)
        return url
    }
}
