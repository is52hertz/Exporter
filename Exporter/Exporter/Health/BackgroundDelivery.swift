import HealthKit
import OSLog
import UIKit

@MainActor
final class BackgroundDelivery {
    private let settings: AppSettings
    private let health: HealthKitManager
    private let notifications: BackgroundSendNotifications
    private let defaults = UserDefaults.standard
    private let registrationKey = "backgroundDelivery.metrics"
    private let logger = Logger(subsystem: "cn.Teethe.HealthExporter", category: "BackgroundDelivery")
    private var observers: [HealthMetric: HKObserverQuery] = [:]
    private var configuration: BackgroundPush.Configuration?
    private var configurationNeedsRefresh = false
    private var registrations = Set<HealthMetric>()
    private var enabledThisLaunch = Set<HealthMetric>()
    private var registrationWorker: Task<Void, Never>?
    private var registrationsChanged = false
    /// 保护数据可用 / 应用激活时重试读取钥匙串的通知观察者。
    nonisolated(unsafe) private var recoveryObservers: [NSObjectProtocol] = []

    private lazy var push = BackgroundPush(
        configuration: { [weak self] in
            guard let self, !self.configurationNeedsRefresh else { return nil }
            return self.configuration
        },
        fetchPage: { [health] metrics, limit in
            try await health.fetchBackgroundPage(metrics: metrics, limit: limit)
        },
        sender: { config, startAuthorization in BackgroundDelivery.makeSender(config, startAuthorization: startAuthorization) },
        commit: { [health, settings] outcome, receipt in
            health.commit(outcome, background: true)
            settings.lastSendReceipt = receipt
        },
        recordAttempt: { [settings] attempt in settings.lastSendAttempt = attempt },
        recordRead: { [settings] unreadable, date in settings.backgroundReadStatus.recordRead(unreadable, at: date) },
        report: { [notifications] result in await notifications.report(result) },
        device: .init(model: UIDevice.current.model,
                      os: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"))

    /// 后台推送与手动发送共用 HTTPSender 的地址校验、备用地址逻辑及重定向限制。
    /// 后台使用全进程共用的 HTTPSender.backgroundSession。
    nonisolated static func makeSender(_ config: BackgroundPush.Configuration,
                                       startAuthorization: POSTStartAuthorization? = nil) -> HTTPSender {
        HTTPSender(endpoint: config.endpoint, backupEndpoint: config.backupEndpoint,
                   authorizationHeader: config.authorizationHeader, session: HTTPSender.backgroundSession,
                   startAuthorization: startAuthorization)
    }

    init(settings: AppSettings, health: HealthKitManager) {
        self.settings = settings
        self.health = health
        self.notifications = BackgroundSendNotifications(settings: settings)
        registrations = Set((defaults.stringArray(forKey: registrationKey) ?? []).compactMap(HealthMetric.init(rawValue:)))
        // 钥匙串记录读不出时，不依赖观察回调或用户操作，在保护数据可用或应用激活时独立重试。
        // 恢复后由配置跟踪重新计算推送配置，按当时的开关、待复核状态和地址决定是否发送。
        recoveryObservers = [UIApplication.protectedDataDidBecomeAvailableNotification,
                             UIApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retryEndpointRecordIfNeeded()
                    self?.retryBackgroundReadIfNeeded()
                }
            }
        }
    }

    deinit {
        for observer in recoveryObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// 记录读不出时在后台重试读取；读取或保存进行中、记录可用时什么也不做。
    func retryEndpointRecordIfNeeded() {
        guard settings.endpointRecordStatus == .unavailable else { return }
        Task { [settings] in await settings.reloadEndpointRecordIfNeeded() }
    }

    /// 上次后台读不出健康数据（如设备锁定）或订阅更新失败时，在保护数据可用或应用激活时重试；
    /// 进度一直保留，重试读取仍走同一推送队列和发送许可，不额外产生发送记录。
    func retryBackgroundReadIfNeeded() {
        let status = settings.backgroundReadStatus
        if status.registrationFailed, !observers.isEmpty {
            registrationsChanged = true
            if registrationWorker == nil {
                registrationWorker = Task { await reconcileRegistrations() }
            }
        }
        guard status.unreadable != nil, settings.endpointRecordStatus == .available else { return }
        refreshSettingsIfNeeded()
        push.notify(completion: {})
    }

    func start() {
        guard health.isHealthDataAvailable else { return }
        applySettings()
    }

    /// 发送许可：只有钥匙串记录可用、地址有效时才有配置。
    func currentConfiguration() -> BackgroundPush.Configuration? {
        // 钥匙串里的地址与鉴权读取中、读不出或旧配置损坏时不推送（此时地址本就为空，这里显式挡住）。
        guard let metrics = observationScope(), settings.endpointRecordStatus == .available else { return nil }
        let endpoint = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let backupEndpoint = settings.backupEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HTTPSender.validatedURL(endpoint) != nil,
              backupEndpoint.isEmpty || HTTPSender.validatedBackupURL(backupEndpoint) != nil else { return nil }
        return .init(metrics: metrics, endpoint: endpoint, backupEndpoint: backupEndpoint,
                     authorizationHeader: settings.authorizationHeader, includeUUID: settings.includeUUID)
    }

    /// 观察范围：与发送许可分开。推送开着、范围已确认时，即使钥匙串暂时读不出也保留唤醒入口，
    /// 唤醒时不读取健康数据、不发送；记录可用但地址无效时不观察。
    func observationScope() -> [HealthMetric]? {
        // 指标范围待复核时不推送，即使开关的存储值仍为开。
        guard settings.backgroundPushEnabled, !settings.backgroundPushNeedsReview else { return nil }
        if settings.endpointRecordStatus == .available {
            let endpoint = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard HTTPSender.validatedURL(endpoint) != nil else { return nil }
        }
        let metrics = HealthMetric.registered.filter {
            settings.selectedMetrics.contains($0) && HealthKitManager.supportsBackgroundPush($0)
        }
        return metrics.isEmpty ? nil : metrics
    }

    /// 处理一次观察唤醒。isCurrent 判断该观察是否仍有效。
    /// - 记录可用：交给推送队列，按当前配置发送；
    /// - 冷启动时仍在后台读取：等读完，再按当时的开关、待复核状态和地址决定（期间关闭推送则不发送）；
    /// - 读不出或旧配置损坏：立即结束本次回调，不读取健康数据、不发送，只在后台重试读取。
    func handleWake(isCurrent: @escaping @MainActor () -> Bool, completion: @escaping () -> Void) {
        refreshSettingsIfNeeded()
        guard isCurrent() else {
            completion()
            return
        }
        switch settings.endpointRecordStatus {
        case .available:
            push.notify(completion: completion)
        case .loading:
            Task { [weak self] in
                guard let self, await self.settings.reloadEndpointRecordIfNeeded() else {
                    completion()
                    return
                }
                self.refreshSettingsIfNeeded()
                guard isCurrent() else {
                    completion()
                    return
                }
                self.push.notify(completion: completion)
            }
        case .unavailable, .legacyCorrupt:
            retryEndpointRecordIfNeeded()
            completion()
        }
    }

    private func applySettings() {
        var scope: [HealthMetric]?
        let updated = push.trackConfiguration {
            // Reconcile again after the user completes the authorization flow.
            _ = settings.hasRequestedAuthorization
            scope = observationScope()
            return currentConfiguration()
        } onChange: { [weak self] in
            // Transport permission is already revoked. Refresh after the setting is written.
            self?.configurationNeedsRefresh = true
            Task { @MainActor [weak self] in self?.refreshSettingsIfNeeded() }
        }

        if configuration != nil, configurationNeedsRefresh || configuration != updated { push.cancel() }
        configuration = updated
        configurationNeedsRefresh = false
        let desired = Set(scope ?? [])
        for metric in Set(observers.keys).subtracting(desired) {
            if let query = observers.removeValue(forKey: metric) { health.stopObserving(query) }
        }
        for metric in desired where observers[metric] == nil {
            observers[metric] = health.observe(metric) { [weak self] query, completion in
                // A wake can already be queued ahead of the deferred settings refresh. Evaluate
                // it with the saved replacement, not the revoked snapshot.
                guard let self else {
                    completion()
                    return
                }
                self.handleWake(isCurrent: { [weak self] in self?.observers[metric] === query }, completion: completion)
            }
        }

        registrationsChanged = true
        if registrationWorker == nil {
            registrationWorker = Task { await reconcileRegistrations() }
        }
    }

    private func refreshSettingsIfNeeded() {
        if configurationNeedsRefresh { applySettings() }
    }

    private func reconcileRegistrations() async {
        defer { registrationWorker = nil }
        while registrationsChanged {
            registrationsChanged = false
            let desired = Set(observers.keys)
            for metric in registrations.subtracting(desired) {
                if registrationsChanged || configurationNeedsRefresh { break }
                enabledThisLaunch.remove(metric)
                do {
                    try await health.setBackgroundDelivery(false, for: metric)
                    registrations.remove(metric)
                    persistRegistrations()
                } catch {
                    logger.error("Could not disable HealthKit background delivery.")
                }
            }
            for metric in desired.subtracting(enabledThisLaunch) {
                if registrationsChanged || configurationNeedsRefresh { break }
                registrations.insert(metric)
                persistRegistrations()
                do {
                    try await health.setBackgroundDelivery(true, for: metric)
                    enabledThisLaunch.insert(metric)
                } catch {
                    logger.debug("HealthKit background delivery registration was unavailable for a sample type.")
                }
            }
        }
        // 设置中途变化时由下一次 applySettings 重新登记，这里不下结论。
        guard !configurationNeedsRefresh else { return }
        let failed = !Set(observers.keys).subtracting(enabledThisLaunch).isEmpty
        if settings.backgroundReadStatus.registrationFailed != failed {
            settings.backgroundReadStatus.registrationFailed = failed
        }
    }

    private func persistRegistrations() {
        defaults.set(registrations.map(\.rawValue), forKey: registrationKey)
    }
}
