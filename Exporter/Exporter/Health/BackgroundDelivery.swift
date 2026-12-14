import HealthKit
import OSLog
import UIKit

@MainActor
final class BackgroundDelivery {
    /// 可替换的外部依赖（测试注入）；为 nil 的项用 HealthKit / 网络的线上实现。
    struct Environment {
        typealias WakeHandler = @MainActor @Sendable (AnyObject, ContinuousClock.Instant, @escaping () -> Void) -> Void

        var fetchPage: (([HealthMetric], Int) async throws -> HealthKitManager.BackgroundPage)?
        var sender: ((BackgroundPush.Configuration, POSTStartAuthorization) -> any ExportSender)?
        var now: (@Sendable () -> ContinuousClock.Instant)?
        var waitForDeadline: ((ContinuousClock.Instant) async throws -> Void)?
        var batchingDelay: Duration = .seconds(2)
        var observe: ((HealthMetric, @escaping WakeHandler) -> AnyObject?)?
        var stopObserving: ((AnyObject) -> Void)?
        var setBackgroundDelivery: ((Bool, HealthMetric) async throws -> Void)?
        /// 记录已登记后台投递的指标；nil 用 UserDefaults.standard。
        var registrationDefaults: UserDefaults?
        /// 通知的安排 / 撤回 / 权限查询；nil 用系统通知中心。测试注入假的。
        var notificationCenter: BackgroundSendNotifications.SystemCenter?

        nonisolated init() {}
    }

    private let settings: AppSettings
    private let health: HealthKitManager
    private let environment: Environment
    private let notifications: BackgroundSendNotifications
    private let defaults: UserDefaults
    private let registrationKey = "backgroundDelivery.metrics"
    private let logger = Logger(subsystem: "cn.Teethe.HealthExporter", category: "BackgroundDelivery")
    private var observers: [HealthMetric: AnyObject] = [:]
    private var configuration: BackgroundPush.Configuration?
    private var configurationNeedsRefresh = false
    private var registrations = Set<HealthMetric>()
    private var enabledThisLaunch = Set<HealthMetric>()
    private var registrationWorker: Task<Void, Never>?
    private var registrationsChanged = false
    /// 保护数据可用 / 应用激活时重试读取钥匙串的通知观察者。
    nonisolated(unsafe) private var recoveryObservers: [NSObjectProtocol] = []
    /// 进行中的解锁 / 激活恢复；同一轮里的多次通知合并到它。
    private var recoveryTask: Task<Void, Never>?
    /// 恢复发起的补读还没结束：再来的通知不重复入队。
    private var recoveryReadInFlight = false

    private lazy var push = BackgroundPush(
        configuration: { [weak self] in
            guard let self, !self.configurationNeedsRefresh else { return nil }
            return self.configuration
        },
        fetchPage: environment.fetchPage ?? { [health] metrics, limit in
            try await health.fetchBackgroundPage(metrics: metrics, limit: limit)
        },
        sender: environment.sender ?? { config, startAuthorization in
            BackgroundDelivery.makeSender(config, startAuthorization: startAuthorization)
        },
        commit: { [health, settings] outcome, receipt in
            health.commit(outcome, background: true)
            settings.lastSendReceipt = receipt
        },
        recordAttempt: { [settings] attempt in settings.lastSendAttempt = attempt },
        recordRead: { [settings] unreadable, date in settings.backgroundReadStatus.recordRead(unreadable, at: date) },
        report: { [notifications] result, isLive, permit in
            await notifications.report(result, isLive: isLive, startPermit: permit)
        },
        device: .init(model: UIDevice.current.model,
                      os: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"),
        batchingDelay: environment.batchingDelay,
        waitForDeadline: environment.waitForDeadline,
        now: environment.now)

    /// 后台推送与手动发送共用 HTTPSender 的地址校验、备用地址逻辑及重定向限制。
    /// 后台使用全进程共用的 HTTPSender.backgroundSession。
    nonisolated static func makeSender(_ config: BackgroundPush.Configuration,
                                       startAuthorization: POSTStartAuthorization? = nil) -> HTTPSender {
        HTTPSender(endpoint: config.endpoint, backupEndpoint: config.backupEndpoint,
                   authorizationHeader: config.authorizationHeader, session: HTTPSender.backgroundSession,
                   startAuthorization: startAuthorization)
    }

    /// environment 必须显式给出（线上传 `.init()`）。测试目标里另有不带它的便捷构造，接的是假通知中心。
    init(settings: AppSettings, health: HealthKitManager, environment: Environment) {
        self.settings = settings
        self.health = health
        self.environment = environment
        self.defaults = environment.registrationDefaults ?? .standard
        self.notifications = BackgroundSendNotifications(settings: settings, center: environment.notificationCenter ?? .system)
        registrations = Set((defaults.stringArray(forKey: registrationKey) ?? []).compactMap(HealthMetric.init(rawValue:)))
        // 钥匙串记录读不出、后台读不出健康数据或订阅失败时，不依赖观察回调或用户操作，
        // 在保护数据可用或应用激活时独立重试；两种通知常在同一次解锁里先后到达，合并处理。
        recoveryObservers = [UIApplication.protectedDataDidBecomeAvailableNotification,
                             UIApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleRecoveryEvent() }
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

    /// 一次解锁 / 激活：
    /// - 订阅重试按当前观察范围与本次启动已登记成功的差集触发（复用进行中的登记任务），
    ///   不依赖上一轮登记最后才写的失败标记；
    /// - 钥匙串读不出就重试读取，读取中就复用那次读取；读完后按最新的读取状态、开关、待复核、
    ///   地址和观察范围复核，仍需要补读才入队（走同一推送队列和发送许可，不额外产生发送记录）。
    /// 进行中的恢复会在读取结束后按最新状态复核，所以期间再来的通知直接合并。
    func handleRecoveryEvent() {
        retryRegistrationsIfNeeded()
        guard recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            await self?.recover()
            self?.recoveryTask = nil
        }
    }

    private func recover() async {
        switch settings.endpointRecordStatus {
        case .available:
            break
        case .loading, .unavailable:
            guard await settings.reloadEndpointRecordIfNeeded() else { return }
        case .legacyCorrupt:
            return
        }
        refreshSettingsIfNeeded()
        guard !recoveryReadInFlight, settings.backgroundReadStatus.unreadable != nil,
              let config = currentConfiguration(), !observers.isEmpty,
              Set(config.metrics).isSubset(of: Set(observers.keys)) else { return }
        recoveryReadInFlight = true
        push.notify { [weak self] in self?.recoveryReadInFlight = false }
    }

    private func retryRegistrationsIfNeeded() {
        guard !observers.isEmpty, !Set(observers.keys).subtracting(enabledThisLaunch).isEmpty else { return }
        registrationsChanged = true
        if registrationWorker == nil {
            registrationWorker = Task { await reconcileRegistrations() }
        }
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

    /// 处理一次观察唤醒。isCurrent 判断该观察是否仍有效。receivedAt 是收到观察回调的单调时钟时刻，
    /// 整轮期限从这里算起，冷启动等待、排队和工作都计入。
    /// - 记录可用：交给推送队列，按当前配置发送；
    /// - 冷启动时仍在后台读取：等读完，再按当时的开关、待复核状态和地址决定（期间关闭推送则不发送）；
    ///   期限先到就结束回调，不等读取；读取晚于期限完成时不再入队；
    /// - 读不出或旧配置损坏：立即结束本次回调，不读取健康数据、不发送，只在后台重试读取。
    func handleWake(receivedAt: ContinuousClock.Instant? = nil,
                    isCurrent: @escaping @MainActor () -> Bool, completion: @escaping () -> Void) {
        let deadline = push.wakeDeadline(receivedAt: receivedAt)
        refreshSettingsIfNeeded()
        guard isCurrent() else {
            completion()
            return
        }
        switch settings.endpointRecordStatus {
        case .available:
            push.notify(deadline: deadline, completion: completion)
        case .loading:
            push.notify(deadline: deadline, after: { [weak self] in
                guard let self, await self.settings.reloadEndpointRecordIfNeeded() else { return false }
                self.refreshSettingsIfNeeded()
                return isCurrent()
            }, completion: completion)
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
            if let query = observers.removeValue(forKey: metric) { stopObserving(query) }
        }
        for metric in desired where observers[metric] == nil {
            observers[metric] = observe(metric) { [weak self] query, receivedAt, completion in
                // A wake can already be queued ahead of the deferred settings refresh. Evaluate
                // it with the saved replacement, not the revoked snapshot.
                guard let self else {
                    completion()
                    return
                }
                self.handleWake(receivedAt: receivedAt,
                                isCurrent: { [weak self] in self?.observers[metric] === query }, completion: completion)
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

    private func observe(_ metric: HealthMetric, _ handler: @escaping Environment.WakeHandler) -> AnyObject? {
        if let observe = environment.observe { return observe(metric, handler) }
        return health.observe(metric) { query, receivedAt, completion in handler(query, receivedAt, completion) }
    }

    private func stopObserving(_ query: AnyObject) {
        if let stop = environment.stopObserving { return stop(query) }
        if let query = query as? HKObserverQuery { health.stopObserving(query) }
    }

    private func setBackgroundDelivery(_ enabled: Bool, for metric: HealthMetric) async throws {
        if let set = environment.setBackgroundDelivery { return try await set(enabled, metric) }
        try await health.setBackgroundDelivery(enabled, for: metric)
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
                    try await setBackgroundDelivery(false, for: metric)
                    registrations.remove(metric)
                    persistRegistrations()
                } catch {
                    logger.error("Could not disable HealthKit background delivery.")
                }
            }
            // 按指标登记顺序逐个登记（顺序固定，便于推断与测试）。
            for metric in HealthMetric.registered where desired.contains(metric) && !enabledThisLaunch.contains(metric) {
                if registrationsChanged || configurationNeedsRefresh { break }
                registrations.insert(metric)
                persistRegistrations()
                do {
                    try await setBackgroundDelivery(true, for: metric)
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
