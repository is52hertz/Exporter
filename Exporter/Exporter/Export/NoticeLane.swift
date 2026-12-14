import Foundation
import UserNotifications

/// 一个固定 identifier 的系统通知调用按入队顺序逐个执行：前一个撤回或添加真正返回之后，
/// 下一个才开始，所以撤回不会删掉之后才加的新通知，新通知也不会被之前的撤回漏掉。
/// 排队在主线程上同步完成（调用顺序即执行顺序）；系统调用本身在这个 identifier 的后台串行队列上。
@MainActor
final class NoticeLane {
    private let identifier: String
    private let center: BackgroundSendNotifications.SystemCenter
    private let revocations: AppSettings.NoticeRevocations
    private let beforeStartingAdd: (@Sendable (String) -> Void)?
    private let queue: DispatchQueue
    private var tail: Turn?
    /// 已派发给后台队列、回调还没回来的添加。
    private var addsInFlight = 0

    init(identifier: String, center: BackgroundSendNotifications.SystemCenter,
         revocations: AppSettings.NoticeRevocations, beforeStartingAdd: (@Sendable (String) -> Void)? = nil) {
        self.identifier = identifier
        self.center = center
        self.revocations = revocations
        self.beforeStartingAdd = beforeStartingAdd
        queue = DispatchQueue(label: "cn.Teethe.HealthExporter.notice.\(identifier)", qos: .utility)
    }

    /// 撤销：排入一次撤回后立即返回，不等系统调用。
    /// 有添加已交出、回调还没回来（系统可能已经展示）时，另外在后台队列上尽力先撤一次，
    /// 不用等那个回调；排队的那次撤回照样在添加返回之后、任何后续添加之前执行。
    func remove() {
        if addsInFlight > 0 {
            let center = self.center
            let identifier = self.identifier
            queue.async { center.removeNotice(identifier) }
        }
        let (previous, turn) = takeTurn()
        Task {
            await previous?.finished()
            await self.removeNow()
            turn.finish()
        }
    }

    /// 排到之前的所有调用都结束后，在调用方的任务里执行 body（取消状态照常可见）；
    /// body 结束之前，之后排入的调用都不会开始。body 里用 add 添加通知、用 removeNow 撤回。
    func withTurn<T>(_ body: () async throws -> T) async rethrows -> T {
        let (previous, turn) = takeTurn()
        defer { turn.finish() }
        await previous?.finished()
        return try await body()
    }

    /// 只在 withTurn 里调用。后台队列真正要交给系统时，先核对并认领启动许可：
    /// 这一类通知自 revocationsSeen 之后没有被撤销，且（有 permit 时）本轮仍有效、未过单调时钟期限。
    /// 许可失效就不调用系统，返回 false。已经交给系统的添加等它真正返回（迟到也等），返回 true，
    /// 之前不放行后面的调用。
    func add(_ request: UNNotificationRequest, revocationsSeen: Int,
             permit: POSTStartAuthorization?) async throws -> Bool {
        let center = self.center
        let identifier = self.identifier
        let revocations = self.revocations
        let beforeStartingAdd = self.beforeStartingAdd
        let sealed = SealedRequest(request: request)
        addsInFlight += 1
        defer { addsInFlight -= 1 }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
            queue.async {
                beforeStartingAdd?(identifier)
                // 只在检查时持锁，不跨系统调用。认领之后才失效的，走添加返回后的迟到撤回。
                let unrevoked: @Sendable () -> Bool = { revocations.current == revocationsSeen }
                let claimed = permit.map { $0.withValidPermission(unrevoked) ?? false } ?? unrevoked()
                guard claimed else {
                    continuation.resume(returning: false)
                    return
                }
                center.schedule(sealed.request) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: true)
                    }
                }
            }
        }
    }

    /// 只在 withTurn 里调用：撤回并等它返回，之后的调用才会开始。
    func removeNow() async {
        let center = self.center
        let identifier = self.identifier
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                center.removeNotice(identifier)
                continuation.resume()
            }
        }
    }

    /// 已排入的调用都结束后返回（测试用来等后台撤回完成）。
    func idle() async {
        while let tail, !tail.isFinished { await tail.finished() }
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
