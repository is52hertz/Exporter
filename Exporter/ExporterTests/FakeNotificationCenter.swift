import Foundation
import UserNotifications
@testable import Exporter

/// 测试用的通知中心：不碰真实的通知服务，按调用顺序记录事件。撤回可以卡住（模拟通知服务很慢），
/// 添加可以由测试挂起或失败。schedule / removeNotice 从通知的后台队列进来，所以记录都加锁。
///
/// 事件：`authorization`、`add:<id>`、`add-failed:<id>`、`remove-start:<id>`、`remove:<id>`（撤回返回）。
nonisolated final class FakeNotificationCenter: @unchecked Sendable {
    typealias Authorization = BackgroundSendNotifications.Authorization

    private let condition = NSCondition()
    private var recorded: [String] = []
    private var added: [UNNotificationRequest] = []
    /// 模拟器上的应用从没被授权过通知，默认与之一致。
    private var currentAuthorization: Authorization = .notDetermined
    private var checks = 0
    private var failing = false
    private var removalsHeld = false
    private var removalOnMain = false
    private var addHook: (@MainActor @Sendable (UNNotificationRequest) async -> Void)?
    private var authorizationHook: (@MainActor @Sendable () async -> Void)?
    private var watchers: [(event: String, count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var authorization: Authorization {
        get { condition.withLock { currentAuthorization } }
        set { condition.withLock { currentAuthorization = newValue } }
    }

    var authorizationChecks: Int { condition.withLock { checks } }

    /// 为真时添加立即以错误返回，不记入 requests。
    var failAdds: Bool {
        get { condition.withLock { failing } }
        set { condition.withLock { failing = newValue } }
    }

    /// 添加在返回之前先在主线程执行它（可以挂起）。
    var onAdd: (@MainActor @Sendable (UNNotificationRequest) async -> Void)? {
        get { condition.withLock { addHook } }
        set { condition.withLock { addHook = newValue } }
    }

    /// 权限查询返回之前在主线程执行（可以挂起）。
    var onAuthorization: (@MainActor @Sendable () async -> Void)? {
        get { condition.withLock { authorizationHook } }
        set { condition.withLock { authorizationHook = newValue } }
    }

    var events: [String] { condition.withLock { recorded } }
    /// 已安排的请求（不含失败的）。
    var scheduled: [UNNotificationRequest] { condition.withLock { added } }
    /// 已经返回的撤回，按返回顺序。
    var removed: [String] {
        events.compactMap { $0.hasPrefix("remove:") ? String($0.dropFirst("remove:".count)) : nil }
    }
    /// 有没有撤回是在主线程上执行的。
    var removalRanOnMainThread: Bool { condition.withLock { removalOnMain } }

    /// 某个 identifier 的事件序列（去掉 identifier）。
    func events(for identifier: String) -> [String] {
        events.compactMap { event in
            guard let separator = event.firstIndex(of: ":"),
                  event[event.index(after: separator)...] == identifier else { return nil }
            return String(event[..<separator])
        }
    }

    /// 清空事件和已添加的请求（之后的断言只看新调用）。
    func clearEvents() {
        condition.withLock {
            recorded.removeAll()
            added.removeAll()
        }
    }

    /// 之后的撤回进入后卡住，直到 releaseRemovals()（最多 60 秒，测试失败时也不会永久占住线程）。
    func holdRemovals() {
        condition.withLock { removalsHeld = true }
    }

    func releaseRemovals() {
        condition.withLock {
            removalsHeld = false
            condition.broadcast()
        }
    }

    /// 等到 event 累计出现 count 次（不轮询）。
    func until(_ event: String, count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            condition.withLock {
                if recorded.filter({ $0 == event }).count >= count {
                    continuation.resume()
                } else {
                    watchers.append((event, count, continuation))
                }
            }
        }
    }

    /// 注入 BackgroundSendNotifications / BackgroundDelivery.Environment 的入口。
    var center: BackgroundSendNotifications.SystemCenter {
        .init(authorization: { [self] in await authorizationStatus() },
              schedule: { [self] request, completion in add(request, completion: completion) },
              removeNotice: { [self] identifier in removeNotice(identifier) })
    }

    private func authorizationStatus() async -> Authorization {
        let hook = condition.withLock {
            checks += 1
            record("authorization")
            return authorizationHook
        }
        if let hook { await hook() }
        return authorization
    }

    private func add(_ request: UNNotificationRequest, completion: @escaping @Sendable ((any Error)?) -> Void) {
        let identifier = request.identifier
        let (fail, hook) = condition.withLock { () -> (Bool, (@MainActor @Sendable (UNNotificationRequest) async -> Void)?) in
            if failing {
                record("add-failed:\(identifier)")
            } else {
                added.append(request)
                record("add:\(identifier)")
            }
            return (failing, addHook)
        }
        if fail {
            completion(CocoaError(.fileWriteUnknown))
            return
        }
        Task { @MainActor in
            await hook?(request)
            completion(nil)
        }
    }

    private func removeNotice(_ identifier: String) {
        condition.lock()
        defer { condition.unlock() }
        if Thread.isMainThread { removalOnMain = true }
        record("remove-start:\(identifier)")
        let limit = Date().addingTimeInterval(60)
        while removalsHeld, condition.wait(until: limit) {}
        record("remove:\(identifier)")
    }

    /// 调用方持有锁。
    private func record(_ event: String) {
        recorded.append(event)
        let ready = watchers.filter { watcher in recorded.filter { $0 == watcher.event }.count >= watcher.count }
        watchers.removeAll { watcher in recorded.filter { $0 == watcher.event }.count >= watcher.count }
        ready.forEach { $0.continuation.resume() }
    }
}

extension BackgroundDelivery.Environment {
    /// 测试的起点环境：通知中心换成假的，其余仍为 nil（线上实现）。
    @MainActor static func forTests(_ notifications: FakeNotificationCenter? = nil) -> Self {
        var environment = Self()
        environment.notificationCenter = (notifications ?? FakeNotificationCenter()).center
        return environment
    }
}

extension BackgroundDelivery {
    /// 测试里不带 environment 的构造都走这里（应用里的构造要求显式 environment），接假通知中心。
    @MainActor convenience init(settings: AppSettings, health: HealthKitManager) {
        self.init(settings: settings, health: health, environment: .forTests())
    }
}
