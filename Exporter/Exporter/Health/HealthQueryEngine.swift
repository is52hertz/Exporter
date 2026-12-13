//
//  HealthQueryEngine.swift
//  Exporter
//
//  样本查询的启动 / 停止（可注入），以及把回调式查询收成「只结束一次」的闸门。
//  线上实现直接执行 HKQuery；单测注入假实现，可阻塞查询、取消后再迟到回调。
//

import Foundation
#if canImport(HealthKit)
import HealthKit

/// 停止一个已启动的查询。
typealias HealthQueryStop = @Sendable () -> Void

/// HealthKit 样本查询的启动与停止。结果回调可能一次也不来（查询已停止），也可能来多次；
/// 调用方（`HealthKitManager.runOnce`）只认第一次。
nonisolated struct HealthQueryEngine: Sendable {
    typealias SampleCompletion = @Sendable (Result<[HKSample], Error>) -> Void
    /// 增量查询结果：样本、同一批里的删除记录数（limit 同时计入两者）、新 anchor。
    typealias AnchoredBatch = (samples: [HKSample], deletedCount: Int, anchor: HKQueryAnchor?)
    typealias AnchoredCompletion = @Sendable (Result<AnchoredBatch, Error>) -> Void

    var sampleQuery: @Sendable (_ type: HKSampleType, _ predicate: NSPredicate?, _ limit: Int,
                                _ sort: [NSSortDescriptor], _ completion: @escaping SampleCompletion) -> HealthQueryStop
    /// limit 为 HKObjectQueryNoLimit 时读完整个增量（手动导出）；估算条数时传有限值。
    var anchoredQuery: @Sendable (_ type: HKSampleType, _ predicate: NSPredicate?, _ anchor: HKQueryAnchor?,
                                  _ limit: Int, _ completion: @escaping AnchoredCompletion) -> HealthQueryStop

    static func live(_ store: HKHealthStore) -> HealthQueryEngine {
        HealthQueryEngine(
            sampleQuery: { type, predicate, limit, sort, completion in
                let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                          limit: limit, sortDescriptors: sort) { _, samples, error in
                    if let error {
                        completion(.failure(error))
                    } else {
                        completion(.success(samples ?? []))
                    }
                }
                store.execute(query)
                return { store.stop(query) }
            },
            anchoredQuery: { type, predicate, anchor, limit, completion in
                let query = HKAnchoredObjectQuery(type: type, predicate: predicate, anchor: anchor,
                                                  limit: limit) { _, samples, deleted, newAnchor, error in
                    if let error {
                        completion(.failure(error))
                    } else {
                        completion(.success((samples ?? [], deleted?.count ?? 0, newAnchor)))
                    }
                }
                store.execute(query)
                return { store.stop(query) }
            })
    }
}

/// 一次查询的收尾闸门：正常结果、取消、停止后的迟到回调、重复回调里只有第一个能恢复 continuation。
/// 取消时若查询已启动就停止它；启动发生在取消之后（竞态）也会立刻停止。
nonisolated final class QueryCompletionGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var stop: HealthQueryStop?
    private var finished = false
    private var cancelled = false

    /// 登记 continuation；已取消时直接以取消结束并返回 false（调用方不得再启动查询）。
    func begin(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    /// 记下已启动查询的停止动作。
    func started(_ stop: @escaping HealthQueryStop) {
        lock.lock()
        if cancelled {
            lock.unlock()
            stop()
            return
        }
        if !finished { self.stop = stop }
        lock.unlock()
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        stop = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let stop = self.stop
        self.stop = nil
        var continuation: CheckedContinuation<Value, Error>?
        if !finished {
            finished = true
            continuation = self.continuation
            self.continuation = nil
        }
        lock.unlock()
        stop?()
        continuation?.resume(throwing: CancellationError())
    }
}
#endif
