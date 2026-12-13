import Foundation
import UserNotifications

/// 一个固定 identifier 的系统通知调用按入队顺序逐个执行：前一个撤回或添加真正返回之后，
/// 下一个才开始，所以撤回不会删掉之后才加的新通知，新通知也不会被之前的撤回漏掉。
/// 排队在主线程上同步完成（调用顺序即执行顺序）；系统调用本身在这个 identifier 的后台串行队列上。
@MainActor
final class NoticeLane {
    private let identifier: String
    private let center: BackgroundSendNotifications.SystemCenter
    private let queue: DispatchQueue
    private var tail: Turn?

    init(identifier: String, center: BackgroundSendNotifications.SystemCenter) {
        self.identifier = identifier
        self.center = center
        queue = DispatchQueue(label: "cn.Teethe.HealthExporter.notice.\(identifier)", qos: .utility)
    }

    /// 排入一次撤回后立即返回，不等系统调用。
    func remove() {
        let (previous, turn) = takeTurn()
        Task {
            await previous?.finished()
            await self.removeNow()
            turn.finish()
        }
    }

    /// 排到之前的所有调用都结束后，在调用方的任务里执行 body（取消状态照常可见）；
    /// body 结束之前，之后排入的调用都不会开始。body 里用 add 添加通知。
    func withTurn<T>(_ body: () async throws -> T) async rethrows -> T {
        let (previous, turn) = takeTurn()
        defer { turn.finish() }
        await previous?.finished()
        return try await body()
    }

    /// 只在 withTurn 里调用：等系统添加真正返回（迟到也等），之前不放行后面的调用。
    func add(_ request: UNNotificationRequest) async throws {
        let center = self.center
        let sealed = SealedRequest(request: request)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                center.schedule(sealed.request) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// 已排入的调用都结束后返回（测试用来等后台撤回完成）。
    func idle() async {
        while let tail, !tail.isFinished { await tail.finished() }
    }

    private func removeNow() async {
        let center = self.center
        let identifier = self.identifier
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                center.removeNotice(identifier)
                continuation.resume()
            }
        }
    }

    private func takeTurn() -> (previous: Turn?, turn: Turn) {
        let previous = tail
        let turn = Turn()
        tail = turn
        return (previous, turn)
    }

    /// UNNotificationRequest 创建后不可变（系统也跨线程传递它），只原样交给系统队列。
    private nonisolated struct SealedRequest: @unchecked Sendable {
        let request: UNNotificationRequest
    }

    @MainActor
    private final class Turn {
        private(set) var isFinished = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func finished() async {
            guard !isFinished else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func finish() {
            isFinished = true
            let waiters = self.waiters
            self.waiters = []
            waiters.forEach { $0.resume() }
        }
    }
}
