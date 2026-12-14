import Foundation
import UserNotifications
@testable import Exporter

/// 测试用的通知中心：只记录，不碰真实的通知服务。
/// 新克隆的模拟器上，通知服务第一次回复可能要几十秒，撤回又是主线程上的同步调用，
/// 期间所有 MainActor 测试都会停住（见 batch2-pr4 notes 第三轮的采样）。
@MainActor
final class FakeNotificationCenter {
    /// 模拟器上的应用从没被授权过通知，默认与之一致。
    var authorization: BackgroundSendNotifications.Authorization = .notDetermined
    private(set) var scheduled: [UNNotificationRequest] = []
    private(set) var removed: [String] = []

    var center: BackgroundSendNotifications.SystemCenter {
        .init(authorization: { [self] in authorization },
              schedule: { [self] request in scheduled.append(request) },
              removeNotice: { [self] identifier in removed.append(identifier) })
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
