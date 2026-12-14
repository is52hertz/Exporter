import Foundation
import OSLog
import UserNotifications

/// Reporting does not affect sends, anchors, or their receipts. No remote notification registration.
@MainActor
final class BackgroundSendNotifications {
    nonisolated enum Authorization: Equatable, Sendable { case notDetermined, allowed, denied }

    nonisolated static let successIdentifier = "push-success"
    nonisolated static let failureIdentifier = "push-failure"

    private typealias Kind = AppSettings.BackgroundNoticeKind
    private nonisolated static let revisionKey = "noticeRevision"

    private let settings: AppSettings
    private let center: SystemCenter
    /// 每种通知一个固定 identifier、一条串行通道：撤回和添加都按排入顺序执行，且不在主线程。
    private let lanes: [Kind: NoticeLane]
    private let logger = Logger(subsystem: "cn.Teethe.Exporter", category: "BackgroundSendNotifications")

    /// 系统通知中心的三个入口。线上用 `.system`；测试注入假的（可以很慢或卡住）。
    /// 撤回是同步 XPC，通知服务慢时可能等几十秒，所以 schedule / removeNotice 只由 NoticeLane
    /// 在该类通知自己的后台串行队列上调用，绝不在主线程。
    nonisolated struct SystemCenter: Sendable {
        var authorization: @MainActor @Sendable () async -> Authorization
        /// 在通知队列上调用；completion 可在任意线程、任意时间调用一次。
        var schedule: @Sendable (UNNotificationRequest, @escaping @Sendable ((any Error)?) -> Void) -> Void
        /// 撤回尚未展示和已展示的通知。在通知队列上调用，可能阻塞。
        var removeNotice: @Sendable (String) -> Void

        static let system = SystemCenter(
            authorization: { await BackgroundSendNotifications.authorizationStatus() },
            schedule: { request, completion in
                UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
            },
            removeNotice: { identifier in
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            })
    }

    /// center 必须显式给出（线上传 `.system`），测试不会在不经意间接到真实通知中心。
    /// beforeStartingAdd 只给测试用：后台队列上、认领启动许可之前调用。
    init(settings: AppSettings, center: SystemCenter, beforeStartingAdd: (@Sendable (String) -> Void)? = nil) {
        self.settings = settings
        self.center = center
        let lanes = Dictionary(uniqueKeysWithValues: Kind.allCases.map { kind in
            (kind, NoticeLane(identifier: BackgroundSendNotifications.identifier(for: kind), center: center,
                              revocations: settings.noticeRevocations(for: kind),
                              beforeStartingAdd: beforeStartingAdd))
        })
        self.lanes = lanes
        // 关闭推送等撤销在主线程同步作废旧通知的版本号；系统撤回只排进通道，立即返回。
        settings.onBackgroundNoticeRevoked = { kind in lanes[kind]?.remove() }
    }

    /// 已排入的撤回和添加都结束后返回（测试用）。
    func noticeCallsFinished() async {
        for kind in Kind.allCases { await lanes[kind]?.idle() }
    }

    static func authorizationStatus() async -> Authorization {
        let state = await UNUserNotificationCenter.current().notificationSettings()
        switch state.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .authorized, .provisional, .ephemeral:
            return state.alertSetting == .enabled || state.notificationCenterSetting == .enabled || state.lockScreenSetting == .enabled
                ? .allowed : .denied
        default: return .denied
        }
    }

    static func requestAuthorization() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// isLive：这次通知所属的推送轮是否仍有效（含单调时钟期限）。期限的计时任务可能晚于期限才运行，
    /// 所以每次异步等待之后（查询权限、排到通道）都重新核对。
    /// startPermit：同一轮的线程安全启动许可（轮结束或配置变化时作废，并核对单调时钟期限），
    /// 后台队列真正交给系统之前再认领一次；失效就不调用系统、不记为已通知。
    /// 系统添加返回时才发现本轮已结束：只作废这一条并在通道里撤回，不算撤销，之后仍有效的新结果照常通知。
    func report(_ result: BackgroundPush.ResultNotice, isLive: @escaping @MainActor () -> Bool = { true },
                startPermit: POSTStartAuthorization? = nil) async {
        guard settings.backgroundPushEnabled, !Task.isCancelled, isLive() else { return }
        let kind: Kind
        switch result {
        case .success, .splitSuccess:
            settings.clearBackgroundFailures()
            kind = .success
        case .notConfirmed:
            guard settings.backgroundNotificationMode != .off,
                  settings.recordUnconfirmedBackgroundSend() else { return }
            kind = .failure
        }

        // 记下此刻的撤销次数：之后用户改设置、关推送、恢复成功等撤销会让这次结果作废；
        // 旧推送轮清理自己迟到的通知（retire）不算撤销。
        let revocations = settings.noticeRevocations(for: kind)
        let seen = revocations.current
        guard settings.backgroundNoticeRevision(for: kind) != nil,
              await center.authorization() == .allowed, isUnrevoked(revocations, since: seen), isLive(),
              let lane = lanes[kind] else { return }
        do {
            // 固定 identifier：排在之前同类的撤回和添加之后（包括很久才返回的系统调用），
            // 轮到时再核对撤销、本轮是否仍有效（任务未取消且 isLive）和失败是否已通知过。
            // 推送轮的收尾不等这里：期限一到就结束，这里迟到的结果按下面的规则处理。
            try await lane.withTurn {
                // 用此刻的展示版本：前面旧轮的清理可能刚换过它，那不影响这次结果。
                guard isUnrevoked(revocations, since: seen), isLive(),
                      let revision = settings.backgroundNoticeRevision(for: kind),
                      kind != .failure || settings.backgroundFailureNoticeIsEligible else { return }
                let request = Self.request(for: result, kind: kind, revision: revision)
                // 启动许可在后台队列交给系统前失效：系统没收到，什么都不用撤。
                guard try await lane.add(request, revocationsSeen: seen, permit: startPermit) else { return }
                // 添加期间被撤销：撤销时排入的系统撤回在这次添加之后执行，这里不用再撤。
                guard revocations.current == seen else { return }
                if Task.isCancelled || !isLive() {
                    // 本轮已结束才返回：作废这一条的展示版本，并在让出通道之前撤回，
                    // 所以排在后面的新结果先等这次撤回返回，再用新版本添加。不把失败记为已通知。
                    settings.retireBackgroundNotice(kind)
                    await lane.removeNow()
                } else if kind == .failure {
                    settings.markBackgroundFailureNoticeScheduled()
                }
            }
        } catch {
            // Do not include the system error, which can carry request details.
            logger.error("Could not schedule the local background send notification.")
        }
    }

    private func isUnrevoked(_ revocations: AppSettings.NoticeRevocations, since seen: Int) -> Bool {
        !Task.isCancelled && revocations.current == seen
    }

    private static func identifier(for kind: Kind) -> String {
        switch kind {
        case .success: successIdentifier
        case .failure: failureIdentifier
        }
    }

    nonisolated static func revision(in request: UNNotificationRequest) -> String? {
        request.content.userInfo[revisionKey] as? String
    }

    static func presentationOptions(for identifier: String, revision: String?,
                                    settings: AppSettings) -> UNNotificationPresentationOptions {
        guard let revision else { return [] }
        switch identifier {
        case successIdentifier where settings.backgroundNoticeRevision(for: .success) == revision:
            return [.list]
        case failureIdentifier where settings.backgroundNoticeRevision(for: .failure) == revision:
            return [.banner, .list, .sound]
        default:
            return []
        }
    }

    private static func request(for result: BackgroundPush.ResultNotice, kind: Kind, revision: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "exporter.push"
        content.userInfo = [revisionKey: revision]
        switch result {
        case .success(let count, let destination):
            content.interruptionLevel = .passive
            content.title = String(localized: "后台推送完成")
            switch destination {
            case .primary:
                content.body = String(localized: "已发送 \(count) 条样本 · 主地址")
            case .backup:
                content.body = String(localized: "已发送 \(count) 条样本 · 备用地址")
            }
        case .splitSuccess(let primary, let backup):
            content.interruptionLevel = .passive
            content.title = String(localized: "后台推送完成")
            content.body = String(localized: "已发送 \(primary + backup) 条样本 · 主地址 \(primary) 条 · 备用地址 \(backup) 条")
        case .notConfirmed:
            content.interruptionLevel = .active
            content.sound = .default
            content.title = String(localized: "后台推送未确认送达")
            content.body = String(localized: "连续两次推送未确认送达。请先到接收端查看。")
        }
        // Immediate, one identifier per result kind. Metadata is only an opaque generation.
        return UNNotificationRequest(identifier: identifier(for: kind), content: content, trigger: nil)
    }
}
