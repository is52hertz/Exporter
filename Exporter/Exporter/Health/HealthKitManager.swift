//
//  HealthKitManager.swift
//  Exporter
//
//  HealthKit 授权与读取：增量（HKAnchoredObjectQuery）与日期段（HKSampleQuery）。
//  查询/归一化为 nonisolated，跑在后台线程，避免阻塞主线程。
//  覆盖全量类型目录：quantity / category 通用路径 + 各特殊样本类型按 kind 分派转换。
//

import Foundation
#if canImport(HealthKit)
import HealthKit
import UIKit


// MARK: - HealthMetric ↔ HealthKit 映射（仅在支持 HealthKit 的平台编译）

extension HealthMetric {
    /// HK 标识符后缀：rawValue 首字母大写；官方大小写/历史更名特例单列。
    private nonisolated var hkIdentifierSuffix: String {
        switch rawValue {
        case "vo2Max":     return "VO2Max"
        case "uvExposure": return "UVExposure"
        // iOS 14 由 audioExposureEvent 更名而来，原始标识符字符串保留旧名。
        case "environmentalAudioExposureEvent": return "AudioExposureEvent"
        default:           return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    /// 对应的 HealthKit 样本类型；目录与 SDK 不一致时为 nil（单测全量校验非 nil）。
    nonisolated var sampleType: HKSampleType? {
        switch kind {
        case .quantity:
            return HKObjectType.quantityType(
                forIdentifier: HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + hkIdentifierSuffix))
        case .category:
            return HKObjectType.categoryType(
                forIdentifier: HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifier" + hkIdentifierSuffix))
        case .workout:            return HKObjectType.workoutType()
        case .stateOfMind:        return HKObjectType.stateOfMindType()
        case .electrocardiogram:  return HKObjectType.electrocardiogramType()
        case .audiogram:          return HKObjectType.audiogramSampleType()
        case .scoredAssessment:
            return HKScoredAssessmentType(
                HKScoredAssessmentTypeIdentifier(rawValue: "HKScoredAssessmentTypeIdentifier" + rawValue))
        case .visionPrescription: return HKObjectType.visionPrescriptionType()
        case .medicationDose:     return HKObjectType.medicationDoseEventType()
        }
    }

    /// 数值型样本读取所用单位；分类型/特殊类型为 nil。
    nonisolated var hkUnit: HKUnit? {
        unitString.flatMap { HealthMetric.unitTable[$0] }
    }

    /// 目录中出现的全部单位字符串 → HKUnit。显式构造而非 HKUnit(from:)，零解析风险。
    nonisolated static let unitTable: [String: HKUnit] = [
        "count":            .count(),
        "kcal":             .kilocalorie(),
        "min":              .minute(),
        "m":                .meter(),
        "cm":               .meterUnit(with: .centi),
        "m/s":              HKUnit.meter().unitDivided(by: .second()),
        "count/min":        HKUnit.count().unitDivided(by: .minute()),
        "W":                .watt(),
        "ms":               .secondUnit(with: .milli),
        "kg":               .gramUnit(with: .kilo),
        "g":                .gram(),
        "%":                .percent(),
        "degC":             .degreeCelsius(),
        "S":                .siemen(),
        "L":                .liter(),
        "L/min":            HKUnit.liter().unitDivided(by: .minute()),
        "mL":               .literUnit(with: .milli),
        "mmHg":             .millimeterOfMercury(),
        "IU":               .internationalUnit(),
        "mg/dL":            HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)),
        "dBASPL":           .decibelAWeightedSoundPressureLevel(),
        "appleEffortScore": .appleEffortScore(),
        "kcal/(kg*hr)":     HKUnit.kilocalorie()
            .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .hour())),
        "ml/(kg*min)":      HKUnit.literUnit(with: .milli)
            .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute())),
    ]
}

// MARK: - Manager

@MainActor
@Observable
final class HealthKitManager {
    enum HealthError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            switch self {
            case .unavailable: return "此设备不支持 HealthKit。"
            }
        }
    }

    // 均为 Sendable / 线程安全，标 nonisolated 以便后台线程的查询方法访问。
    private nonisolated let healthStore: HKHealthStore
    private nonisolated let anchorStore: AnchorStore
    private nonisolated let backgroundAnchorStore: AnchorStore
    /// 样本查询的启动与停止；单测注入假实现，线上直接执行 HKQuery。
    private nonisolated let queryEngine: HealthQueryEngine
    /// 后台分页查询与进度归档；单测注入，线上为 nil（用 HKAnchoredObjectQuery 与 AnchorStore.archive）。
    private nonisolated let backgroundQuery: BackgroundQuery?
    /// 授权状态查询（是否已决）；单测注入可暂停的假实现，线上为 nil（查 HealthKit）。
    private nonisolated let authorizationStatusQuery: (@Sendable ([HealthMetric]) async -> Bool)?

    init(anchorStore: AnchorStore = AnchorStore(),
         backgroundAnchorStore: AnchorStore = AnchorStore(keyPrefix: "backgroundAnchor"),
         queryEngine: HealthQueryEngine? = nil,
         backgroundQuery: BackgroundQuery? = nil,
         authorizationStatusQuery: (@Sendable ([HealthMetric]) async -> Bool)? = nil) {
        let store = HKHealthStore()
        self.healthStore = store
        self.anchorStore = anchorStore
        self.backgroundAnchorStore = backgroundAnchorStore
        self.queryEngine = queryEngine ?? .live(store)
        self.backgroundQuery = backgroundQuery
        self.authorizationStatusQuery = authorizationStatusQuery
    }

    /// 同时进行的 HealthKit 查询上限（全量近 200 类型，避免无界并发）。
    nonisolated static let maxConcurrentQueries = 12

    /// 是否已发起过授权请求（HealthKit 不暴露读权限的具体状态，仅记录是否请求过）。
    private(set) var hasRequestedAuthorization = false

    nonisolated var isHealthDataAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    nonisolated static func supportsBackgroundPush(_ metric: HealthMetric) -> Bool {
        !isPerObjectAuthorized(metric) && metric.sampleType != nil
    }

    /// update 收到回调时刻（单调时钟，在 HealthKit 回调线程上记下，不含切到主线程的耗时），
    /// 后台推送的整轮期限从这一刻算起。
    func observe(_ metric: HealthMetric,
                 update: @escaping @MainActor @Sendable (HKObserverQuery, ContinuousClock.Instant, @escaping () -> Void) -> Void)
        -> HKObserverQuery? {
        guard let type = metric.sampleType else { return nil }
        let query = HKObserverQuery(sampleType: type, predicate: nil) { query, completion, _ in
            let receivedAt = ContinuousClock.now
            // 观察出错也按一次唤醒处理：由接下来的读取结果决定是否显示「暂时无法读取」，
            // 而不是静默结束；读不出时进度保留，解锁或下次唤醒重试。
            Task { @MainActor in update(query, receivedAt, completion) }
        }
        healthStore.execute(query)
        return query
    }

    func stopObserving(_ query: HKObserverQuery) {
        healthStore.stop(query)
    }

    func setBackgroundDelivery(_ enabled: Bool, for metric: HealthMetric) async throws {
        guard let type = metric.sampleType else { return }
        if enabled {
            try await healthStore.enableBackgroundDelivery(for: type, frequency: .hourly)
        } else {
            try await healthStore.disableBackgroundDelivery(for: type)
        }
    }

    /// 个人特征类型（出生日期/性别/血型/肤型/轮椅/活动模式），随样本类型一并请求读权限。
    private nonisolated static var characteristicTypes: [HKObjectType] {
        [HKCharacteristicTypeIdentifier.dateOfBirth, .biologicalSex, .bloodType,
         .fitzpatrickSkinType, .wheelchairUse, .activityMoveMode]
            .compactMap { HKObjectType.characteristicType(forIdentifier: $0) }
    }

    // MARK: 授权

    /// 该指标是否走逐对象授权（不能进 requestAuthorization / getRequestStatus 的读集合，
    /// 否则 HealthKit 抛 NSException）。用药记录的授权挂在 userAnnotatedMedicationType 上，
    /// 其 dose event 类型对标准授权 API 完全禁用，故按 kind 显式排除。
    /// internal（非 private）：供守门单测断言逐对象类型永不进标准读集合。
    nonisolated static func isPerObjectAuthorized(_ metric: HealthMetric) -> Bool {
        metric.kind == .medicationDose
            || metric.sampleType?.requiresPerObjectAuthorization() == true
    }

    /// 标准授权读集合：排除逐对象授权类型（视力处方/用药记录）。internal（非 private）：供守门单测。
    nonisolated static func standardReadTypes(for metrics: [HealthMetric]) -> Set<HKObjectType> {
        let sampleTypes = metrics.filter { !isPerObjectAuthorized($0) }
            .compactMap { $0.sampleType as HKObjectType? }
        return Set(sampleTypes + characteristicTypes)
    }

    /// 逐对象授权请求的目标类型（各自弹独立系统面板）。
    /// 用药记录映射到 userAnnotatedMedicationType（按药物授权，dose event 随之可读）。
    private nonisolated static func perObjectAuthTargets(for metrics: [HealthMetric]) -> [HKObjectType] {
        metrics.filter(isPerObjectAuthorized).compactMap { metric in
            metric.kind == .medicationDose
                ? HKObjectType.userAnnotatedMedicationType()
                : metric.sampleType
        }
    }

    /// 依次弹出标准授权面板和各逐对象授权面板（用户取消/拒绝不算失败）。
    func requestAuthorization(for metrics: [HealthMetric]) async throws -> PerObjectAuthSequencer.Outcome {
        guard isHealthDataAvailable else { throw HealthError.unavailable }
        try await healthStore.requestAuthorization(toShare: [], read: Self.standardReadTypes(for: metrics))
        hasRequestedAuthorization = true
        return await requestPerObjectAuthorizations(for: metrics)
    }

    /// 只弹逐对象授权面板（用药记录、验光处方）。苹果文档：这类请求每次都会询问用户，
    /// 所以授权已决后也能随时补开；不会重走标准授权。
    func requestPerObjectAuthorizations(for metrics: [HealthMetric]) async -> PerObjectAuthSequencer.Outcome {
        guard isHealthDataAvailable else { return .unavailable }
        let targets = Self.perObjectAuthTargets(for: metrics).map {
            PerObjectAuthSequencer.Target(type: $0, name: Self.perObjectDisplayName($0))
        }
        return await perObjectSequencer.run(targets)
    }

    @ObservationIgnored
    private lazy var perObjectSequencer: PerObjectAuthSequencer = {
        let store = healthStore
        return PerObjectAuthSequencer(
            canPresent: { Self.canPresentSheet },
            isPresenting: { Self.hasPresentation },
            request: { type in try await store.requestPerObjectReadAuthorization(for: type, predicate: nil) }
        )
    }()

    /// 逐对象面板的展示名（用于提示）。
    nonisolated static func perObjectDisplayName(_ type: HKObjectType) -> String {
        type == HKObjectType.userAnnotatedMedicationType() ? "用药记录" : "验光处方"
    }

    private static var windows: [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
    }

    /// App 在前台、有主窗口，且没有任何弹层（系统面板、提示框、正在收起的弹层都算）。
    private static var canPresentSheet: Bool {
        UIApplication.shared.applicationState == .active
            && windows.contains(where: \.isKeyWindow)
            && !hasPresentation
    }

    /// App 的任一窗口上是否正有弹层。
    private static var hasPresentation: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { $0.rootViewController?.presentedViewController != nil }
    }

    /// 系统是否还会为这些类型弹出授权面板。`.unnecessary` 表示已决，无法再弹。
    nonisolated func authorizationRequestStatus(for metrics: [HealthMetric]) async -> HKAuthorizationRequestStatus {
        guard isHealthDataAvailable else { return .unknown }
        let readTypes = Self.standardReadTypes(for: metrics)
        return await withCheckedContinuation { continuation in
            healthStore.getRequestStatusForAuthorization(toShare: [], read: readTypes) { status, _ in
                continuation.resume(returning: status)
            }
        }
    }

    /// 授权是否已决（系统不会再弹面板）。已决后只能引导用户去系统设置 / 健康 App 修改。
    nonisolated func isAuthorizationDetermined(for metrics: [HealthMetric]) async -> Bool {
        if let authorizationStatusQuery { return await authorizationStatusQuery(metrics) }
        return await authorizationRequestStatus(for: metrics) == .unnecessary
    }

    /// 最近样本探测的结果（首页指标副标题）。
    nonisolated enum LatestProbe: Sendable, Equatable {
        /// 读到了：有数据（也说明已授权）。
        case latest(Date)
        /// 空结果，或明确的授权未决 / 被拒错误：HealthKit 不区分「未授权」与「无数据」，只能保守表述。
        case empty
        /// 其他查询错误（逐对象类型也一样，如数据库暂不可用）：这次没能读取，不猜是不是权限问题。
        case failed
    }

    /// 轻量探测：该指标最近一条样本的时间。错误分类与 probeOldest 一致。
    nonisolated func probeLatest(_ metric: HealthMetric) async -> LatestProbe {
        guard let type = metric.sampleType else { return .empty }
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]
        do {
            let samples = try await runSampleQuery(type, predicate: nil, limit: 1, sort: sort)
            return samples.first.map { .latest($0.endDate) } ?? .empty
        } catch where Self.isExplicitlyUnauthorized(error) {
            return .empty
        } catch {
            // 含取消：调用方（ExportModel）丢弃被取消或已作废的探测结果，不记成「未能读取」。
            return .failed
        }
    }

    /// 最早样本探测的结果。
    nonisolated enum OldestProbe: Sendable, Equatable {
        /// 没有数据（含未授权时 HealthKit 返回的空结果），或明确的授权未决 / 被拒错误。
        case empty
        case oldest(Date)
        /// 其他查询错误（逐对象类型也一样）：数据范围未知，调用方应按全部历史对待。
        case failed
    }

    /// 探测各指标最早一条样本的时间（每项一次 limit 1 的查询，按开始时间升序）。
    /// 与读取共用查询引擎和并发上限；取消时不再启动新探测，已启动的停止。
    nonisolated func probeOldest(_ metrics: [HealthMetric]) async throws -> [HealthMetric: OldestProbe] {
        guard isHealthDataAvailable else { throw HealthError.unavailable }
        return try await withThrowingTaskGroup(of: (HealthMetric, OldestProbe).self) { group in
            var nextIndex = 0
            func submit(_ metric: HealthMetric, to group: inout ThrowingTaskGroup<(HealthMetric, OldestProbe), Error>) {
                group.addTask { (metric, try await self.probeOldest(metric)) }
            }
            while nextIndex < min(Self.maxConcurrentQueries, metrics.count) {
                try Task.checkCancellation()
                submit(metrics[nextIndex], to: &group)
                nextIndex += 1
            }
            var results: [HealthMetric: OldestProbe] = [:]
            while let (metric, probe) = try await group.next() {
                try Task.checkCancellation()
                results[metric] = probe
                if nextIndex < metrics.count {
                    submit(metrics[nextIndex], to: &group)
                    nextIndex += 1
                }
            }
            return results
        }
    }

    /// 单项最早样本探测。走与 probeLatest 相同的样本查询路径（逐对象类型也安全，不触发 NSException）。
    private nonisolated func probeOldest(_ metric: HealthMetric) async throws -> OldestProbe {
        guard let type = metric.sampleType else { return .empty }
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
        do {
            let samples = try await runSampleQuery(type, predicate: nil, limit: 1, sort: sort)
            return samples.first.map { .oldest($0.startDate) } ?? .empty
        } catch where Self.isCancellation(error) {
            throw error
        } catch where Self.isExplicitlyUnauthorized(error) {
            // 探测只把明确的「授权被拒 / 未决」当作读不到；逐对象类型也一样。
            // 其他查询错误（如数据库暂不可用）一律是范围未知，不能借用完整读取对逐对象类型的宽松跳过。
            return .empty
        } catch {
            return .failed
        }
    }

    // MARK: 个人特征

    /// 读取个人特征（非样本）。逐项容错：未授权 / 未设置的项为 nil。
    nonisolated func readProfile() -> ExportProfile {
        var profile = ExportProfile()
        if let components = try? healthStore.dateOfBirthComponents(),
           let year = components.year, let month = components.month, let day = components.day {
            profile.dateOfBirth = String(format: "%04d-%02d-%02d", year, month, day)
        }
        if let sex = try? healthStore.biologicalSex().biologicalSex {
            profile.biologicalSex = Self.biologicalSexName(sex)
        }
        if let blood = try? healthStore.bloodType().bloodType {
            profile.bloodType = Self.bloodTypeName(blood)
        }
        if let skin = try? healthStore.fitzpatrickSkinType().skinType {
            profile.fitzpatrickSkinType = Self.skinTypeName(skin)
        }
        if let wheelchair = try? healthStore.wheelchairUse().wheelchairUse {
            profile.wheelchairUse = Self.wheelchairUseName(wheelchair)
        }
        if let moveMode = try? healthStore.activityMoveMode().activityMoveMode {
            profile.activityMoveMode = Self.activityMoveModeName(moveMode)
        }
        return profile
    }

    // MARK: 读取入口

    /// 读取结果。增量模式携带待提交的 anchor（归档为 Data，Sendable），
    /// 由调用方在用户确认后 `commit(_:)`，避免估算/取消时误推进 anchor。
    nonisolated struct FetchOutcome: Sendable {
        let samples: [HealthSample]
        let pendingAnchors: [PendingAnchor]
        let isIncremental: Bool
        /// 因授权未决/被拒而跳过的指标（授权面板可能隐藏部分类型，无法授予）。
        let skippedMetrics: [HealthMetric]

        struct PendingAnchor: Sendable {
            let metric: HealthMetric
            let anchorData: Data
            /// 发起这次查询的时间。提交时作为该指标的进度时间，比提交时刻更保守。
            var readAt: Date = Date()
        }
    }

    /// 按所选指标与模式读取并归一化样本（窗口式并发，上限 maxConcurrentQueries）。
    /// - Parameter maxLookback: 可选回溯上限（活口）；设置后只读取 now-maxLookback 之后的数据。
    nonisolated func fetch(metrics: [HealthMetric],
                           mode: SyncMode,
                           start: Date?,
                           end: Date?,
                           maxLookback: TimeInterval? = nil,
                           background: Bool = false) async throws -> FetchOutcome {
        guard isHealthDataAvailable else { throw HealthError.unavailable }
        let anchorsToRead = background ? backgroundAnchorStore : anchorStore
        typealias Part = (samples: [HealthSample], anchor: FetchOutcome.PendingAnchor?, skipped: HealthMetric?)
        return try await withThrowingTaskGroup(of: Part.self) { group in
            func submit(_ metric: HealthMetric, to group: inout ThrowingTaskGroup<Part, Error>) {
                group.addTask {
                    do {
                        switch mode {
                        case .incremental:
                            let readAt = Date()
                            let (samples, anchorData) = try await self.fetchIncremental(
                                metric, maxLookback: maxLookback, anchors: anchorsToRead)
                            let pending = anchorData.map {
                                FetchOutcome.PendingAnchor(metric: metric, anchorData: $0, readAt: readAt)
                            }
                            return (samples, pending, nil)
                        case .range:
                            let samples = try await self.fetchRange(metric, start: start, end: end, maxLookback: maxLookback)
                            return (samples, nil, nil)
                        }
                    } catch where !Self.isCancellation(error) && Self.shouldSkip(error, metric: metric) {
                        // 授权未决/被拒（授权面板可能隐藏部分类型）或逐对象授权类型未授权：
                        // 跳过该指标并上报，不让单个指标炸掉整体导出。取消优先：取消时不能被当成跳过吞掉。
                        return ([], nil, metric)
                    }
                }
            }

            // 每次补发查询前都检查取消：已取消的读取不再启动新查询，抛出后任务组会取消并等待在途查询收尾。
            var nextIndex = 0
            while nextIndex < min(Self.maxConcurrentQueries, metrics.count) {
                try Task.checkCancellation()
                submit(metrics[nextIndex], to: &group)
                nextIndex += 1
            }

            var all: [HealthSample] = []
            var anchors: [FetchOutcome.PendingAnchor] = []
            var skipped: [HealthMetric] = []
            while let part = try await group.next() {
                try Task.checkCancellation()
                all += part.samples
                if let anchor = part.anchor { anchors.append(anchor) }
                if let metric = part.skipped { skipped.append(metric) }
                if nextIndex < metrics.count {
                    submit(metrics[nextIndex], to: &group)
                    nextIndex += 1
                }
            }
            try Task.checkCancellation()
            // 固定顺序（开始时间 → 目录顺序 → UUID），与各指标查询的完成先后无关。
            return FetchOutcome(samples: all.sorted(by: HealthSample.exportOrder),
                                pendingAnchors: anchors,
                                isIncremental: mode == .incremental,
                                skippedMetrics: skipped)
        }
    }

    // MARK: 条数估算（有上限）

    /// 确认弹层里的条数估算。count 是各指标最多数到上限后的合计；isLowerBound 为真时实际条数可能更多（「至少 N 条」）。
    nonisolated struct SampleEstimate: Sendable, Equatable {
        let count: Int
        let isLowerBound: Bool
    }

    /// 估算时每个指标最多取的对象数（样本 + 删除记录）。估算只数条数，不转换、不保留样本，
    /// 同时在途的查询受 12 项窗口限制，所以估算占用的内存有固定上限，与总量无关。
    nonisolated static let estimateLimitPerMetric = 2000

    /// 用有上限的查询估算本次导出的样本条数，用于决定前给用户参考；不读取全部样本。
    /// 增量：从当前进度起的 anchored 查询（limit 有限）；日期段：同一谓词的样本查询（limit 有限、不排序）。
    /// 跳过规则与读取一致（未授权等计 0 条）；取消时不再启动新查询，已启动的停止。
    nonisolated func estimate(metrics: [HealthMetric], mode: SyncMode, start: Date?, end: Date?,
                              limitPerMetric: Int = estimateLimitPerMetric) async throws -> SampleEstimate {
        guard isHealthDataAvailable else { throw HealthError.unavailable }
        let limit = max(1, limitPerMetric)
        typealias Part = (count: Int, capped: Bool)
        return try await withThrowingTaskGroup(of: Part.self) { group in
            func submit(_ metric: HealthMetric, to group: inout ThrowingTaskGroup<Part, Error>) {
                group.addTask {
                    do {
                        return try await self.estimateOne(metric, mode: mode, start: start, end: end, limit: limit)
                    } catch where !Self.isCancellation(error) && Self.shouldSkip(error, metric: metric) {
                        return (0, false)
                    }
                }
            }
            var nextIndex = 0
            while nextIndex < min(Self.maxConcurrentQueries, metrics.count) {
                try Task.checkCancellation()
                submit(metrics[nextIndex], to: &group)
                nextIndex += 1
            }
            var total = 0
            var capped = false
            while let part = try await group.next() {
                try Task.checkCancellation()
                total += part.count
                capped = capped || part.capped
                if nextIndex < metrics.count {
                    submit(metrics[nextIndex], to: &group)
                    nextIndex += 1
                }
            }
            try Task.checkCancellation()
            return SampleEstimate(count: total, isLowerBound: capped)
        }
    }

    private nonisolated func estimateOne(_ metric: HealthMetric, mode: SyncMode, start: Date?, end: Date?,
                                         limit: Int) async throws -> (count: Int, capped: Bool) {
        guard let type = metric.sampleType else { return (0, false) }
        let engine = queryEngine
        switch mode {
        case .incremental:
            let storedAnchor = anchorStore.anchor(for: metric)
            let (samples, deletedCount, _) = try await Self.runOnce { finish in
                engine.anchoredQuery(type, nil, storedAnchor, limit, finish)
            }
            return (samples.count, samples.count + deletedCount >= limit)
        case .range:
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
            let samples = try await runSampleQuery(type, predicate: predicate, limit: limit, sort: [])
            return (samples.count, samples.count >= limit)
        }
    }

    /// 单指标查询失败是否应跳过（而非让整体导出失败）：
    /// 授权未决/被拒的指标（部分类型不出现在授权面板，用户无法授予），
    /// 以及逐对象授权类型（视力处方/用药）的任何错误。
    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }

    private nonisolated static func shouldSkip(_ error: Error, metric: HealthMetric) -> Bool {
        if isPerObjectAuthorized(metric) { return true }
        return isExplicitlyUnauthorized(error)
    }

    /// 明确的授权错误：授权未决或被拒。
    nonisolated static func isExplicitlyUnauthorized(_ error: Error) -> Bool {
        guard let hkError = error as? HKError else { return false }
        return hkError.code == .errorAuthorizationNotDetermined
            || hkError.code == .errorAuthorizationDenied
    }

    /// 提交一次增量读取的 anchor（仅在用户确认导出后调用）。
    func commit(_ outcome: FetchOutcome, background: Bool = false) {
        let store = background ? backgroundAnchorStore : anchorStore
        for pending in outcome.pendingAnchors {
            store.saveArchivedAnchor(pending.anchorData, for: pending.metric, readAt: pending.readAt)
        }
    }

    /// 手动增量里各指标的进度状态（没有可用 anchor / 旧版无时间 / 带时间）。
    nonisolated func progress(for metrics: [HealthMetric]) -> [HealthMetric: AnchorStore.Progress] {
        var result: [HealthMetric: AnchorStore.Progress] = [:]
        for metric in metrics { result[metric] = anchorStore.progress(for: metric) }
        return result
    }

    // MARK: 增量查询

    /// 返回归一化样本与新 anchor（归档为 Data），**不**落盘 anchor。
    private nonisolated func fetchIncremental(_ metric: HealthMetric,
                                              maxLookback: TimeInterval?,
                                              anchors: AnchorStore) async throws -> ([HealthSample], Data?) {
        guard let type = metric.sampleType else { return ([], nil) }
        let storedAnchor = anchors.anchor(for: metric)
        let predicate = Self.lookbackPredicate(maxLookback)
        let engine = queryEngine
        let (samples, _, newAnchor) = try await Self.runOnce { finish in
            engine.anchoredQuery(type, predicate, storedAnchor, HKObjectQueryNoLimit, finish)
        }
        try Task.checkCancellation()
        let anchorData = newAnchor.flatMap { AnchorStore.archive($0) }
        return (Self.convert(samples, metric: metric), anchorData)
    }

    // MARK: 日期段查询

    private nonisolated func fetchRange(_ metric: HealthMetric,
                                        start: Date?,
                                        end: Date?,
                                        maxLookback: TimeInterval?) async throws -> [HealthSample] {
        guard let type = metric.sampleType else { return [] }
        var effectiveStart = start
        if let maxLookback {
            let floor = Date().addingTimeInterval(-maxLookback)
            effectiveStart = max(start ?? floor, floor)
        }
        let predicate = HKQuery.predicateForSamples(withStart: effectiveStart, end: end, options: [.strictStartDate])
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
        let samples = try await runSampleQuery(type, predicate: predicate,
                                               limit: HKObjectQueryNoLimit, sort: sort)
        try Task.checkCancellation()
        return Self.convert(samples, metric: metric)
    }

    /// 通用样本查询封装。
    private nonisolated func runSampleQuery(_ type: HKSampleType,
                                            predicate: NSPredicate?,
                                            limit: Int,
                                            sort: [NSSortDescriptor]) async throws -> [HKSample] {
        let engine = queryEngine
        return try await Self.runOnce { finish in
            engine.sampleQuery(type, predicate, limit, sort, finish)
        }
    }

    /// 把回调式查询接成 async：已取消就不启动；取消时停止已启动的查询并立即以取消结束，
    /// 不等系统在停止后回调。取消、迟到回调和重复回调只有第一次生效。
    nonisolated static func runOnce<Value>(
        _ start: (_ finish: @escaping @Sendable (Result<Value, Error>) -> Void) -> HealthQueryStop
    ) async throws -> Value {
        try Task.checkCancellation()
        let gate = QueryCompletionGate<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.begin(continuation) else { return }
                gate.started(start { gate.finish($0) })
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private nonisolated static func lookbackPredicate(_ maxLookback: TimeInterval?) -> NSPredicate? {
        guard let maxLookback else { return nil }
        let start = Date().addingTimeInterval(-maxLookback)
        return HKQuery.predicateForSamples(withStart: start, end: nil, options: [.strictStartDate])
    }

    // MARK: 归一化（按 kind 分派）

    nonisolated static func convert(_ samples: [HKSample], metric: HealthMetric) -> [HealthSample] {
        samples.compactMap { convertOne($0, metric: metric) }
    }

    private nonisolated static func convertOne(_ sample: HKSample, metric: HealthMetric) -> HealthSample? {
        func make(value: Double? = nil, string: String? = nil, extra: [JSONValue]? = nil) -> HealthSample {
            HealthSample(type: metric.rawValue,
                         category: metric.category.rawValue,
                         value: value,
                         stringValue: string,
                         unit: metric.unitString,
                         start: sample.startDate,
                         end: sample.endDate,
                         source: sample.sourceRevision.source.name,
                         uuid: sample.uuid.uuidString,
                         extra: extra)
        }

        switch metric.kind {
        case .quantity:
            guard let q = sample as? HKQuantitySample, let unit = metric.hkUnit else { return nil }
            return make(value: q.quantity.doubleValue(for: unit))

        case .category:
            guard let c = sample as? HKCategorySample else { return nil }
            return make(string: categoryValueName(metric: metric, rawValue: c.value))

        case .workout:
            guard let w = sample as? HKWorkout else { return nil }
            let kcal = w.statistics(for: HKQuantityType(.activeEnergyBurned))?
                .sumQuantity()?.doubleValue(for: .kilocalorie())
            return make(string: workoutActivityName(w.workoutActivityType),
                        extra: [kcal.map(JSONValue.number) ?? .null,
                                workoutDistanceKm(w).map(JSONValue.number) ?? .null])

        case .stateOfMind:
            guard let s = sample as? HKStateOfMind else { return nil }
            return make(value: s.valence,
                        extra: [.string(stateOfMindKindName(s.kind)),
                                .string(valenceClassificationName(s.valenceClassification)),
                                .array(s.labels.map { .string(stateOfMindLabelName($0)) }),
                                .array(s.associations.map { .string(stateOfMindAssociationName($0)) })])

        case .electrocardiogram:
            guard let e = sample as? HKElectrocardiogram else { return nil }
            let bpm = e.averageHeartRate?.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
            let hz = e.samplingFrequency?.doubleValue(for: .hertz())
            return make(string: ecgClassificationName(e.classification),
                        extra: [bpm.map(JSONValue.number) ?? .null,
                                hz.map(JSONValue.number) ?? .null,
                                .number(Double(e.numberOfVoltageMeasurements))])

        case .audiogram:
            guard let a = sample as? HKAudiogramSample else { return nil }
            let dBHL = HKUnit.decibelHearingLevel()
            let points: [JSONValue] = a.sensitivityPoints.map { point in
                func sensitivity(_ side: HKAudiogramSensitivityTestSide) -> JSONValue {
                    point.tests.first { $0.side == side }
                        .map { .number($0.sensitivity.doubleValue(for: dBHL)) } ?? .null
                }
                return .array([.number(point.frequency.doubleValue(for: .hertz())),
                               sensitivity(.left), sensitivity(.right)])
            }
            return make(value: Double(a.sensitivityPoints.count), extra: [.array(points)])

        case .scoredAssessment:
            guard let s = sample as? HKScoredAssessment else { return nil }
            let risk: String?
            if let gad7 = s as? HKGAD7Assessment {
                risk = gad7RiskName(gad7.risk)
            } else if let phq9 = s as? HKPHQ9Assessment {
                risk = phq9RiskName(phq9.risk)
            } else {
                risk = nil
            }
            return make(value: Double(s.score), extra: [risk.map(JSONValue.string) ?? .null])

        case .visionPrescription:
            guard let v = sample as? HKVisionPrescription else { return nil }
            return make(string: visionPrescriptionTypeName(v.prescriptionType),
                        extra: [.string(isoDateString(v.dateIssued)),
                                v.expirationDate.map { .string(isoDateString($0)) } ?? .null])

        case .medicationDose:
            guard let m = sample as? HKMedicationDoseEvent else { return nil }
            return make(string: medicationLogStatusName(m.logStatus),
                        extra: [.string(String(describing: m.medicationConceptIdentifier)),
                                m.doseQuantity.map(JSONValue.number) ?? .null,
                                .string(m.unit.unitString)])
        }
    }

    /// 体能训练总距离（km）：读出整场与（多项运动时）各分段的距离统计，交给纯函数按运动类型选取。
    private nonisolated static func workoutDistanceKm(_ workout: HKWorkout) -> Double? {
        func totalsKm(_ statistics: (HKQuantityType) -> HKStatistics?) -> [HKQuantityTypeIdentifier: Double] {
            var totals: [HKQuantityTypeIdentifier: Double] = [:]
            for identifier in workoutDistanceCandidates {
                if let sum = statistics(HKQuantityType(identifier))?.sumQuantity() {
                    totals[identifier] = sum.doubleValue(for: .meterUnit(with: .kilo))
                }
            }
            return totals
        }
        let segments: [WorkoutDistanceSegment]
        if workout.workoutActivityType == .swimBikeRun {
            segments = workout.workoutActivities.map { activity in
                WorkoutDistanceSegment(activityType: activity.workoutConfiguration.activityType,
                                       start: activity.startDate,
                                       end: activity.endDate ?? activity.startDate,
                                       totalsKm: totalsKm(activity.statistics(for:)))
            }
        } else {
            segments = []
        }
        return workoutDistanceKm(activityType: workout.workoutActivityType,
                                 totalsKm: totalsKm(workout.statistics(for:)),
                                 segments: segments)
    }

    /// 多项运动的一个分段（HKWorkoutActivity）：运动类型、时间段和该段各距离统计（km）。
    nonisolated struct WorkoutDistanceSegment {
        let activityType: HKWorkoutActivityType
        let start: Date
        let end: Date
        let totalsKm: [HKQuantityTypeIdentifier: Double]
    }

    /// 已知的距离统计；也是没有对应距离类型时的候选顺序。
    private nonisolated static var workoutDistanceCandidates: [HKQuantityTypeIdentifier] {
        [.distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair,
         .distanceRowing, .distancePaddleSports, .distanceCrossCountrySkiing,
         .distanceDownhillSnowSports, .distanceSkatingSports]
    }

    /// 体能训练总距离（km）。
    /// - 单项运动：取该运动类型对应的距离统计（跑步取步行+跑步、骑行取骑车、游泳取游泳……）。
    /// - 多项运动（游骑跑）：每种距离类型只算一次，再把各类型相加。
    ///   - 分段（HKWorkoutActivity）按开始时间排列，与已计入分段重叠的跳过；各段按自己的运动类型给出距离，
    ///     同一类型的多段相加。与整场同类型（游骑跑）的默认分段给出游泳、骑车、步行+跑步三项。
    ///   - 游泳、骑车、步行+跑步三项总有整场统计参与；分段里出现的其他类型也参与。
    ///     同一类型既有整场统计又有分段合计时取较大者、不相加（整场统计已覆盖该类型的全部分段），
    ///     所以分段缺失、为空或只有零距离的转换段都不会挡住整场已有的主项距离。
    ///   - 转换段沿用现有约定：有实际距离时按其距离类型计入（同一类型仍只算一次）。
    /// - 没有对应距离类型（或对应统计缺失）：按候选顺序取首个大于 0 的值；都为 0 时为 0；都缺失时为 nil。
    nonisolated static func workoutDistanceKm(activityType: HKWorkoutActivityType,
                                              totalsKm: [HKQuantityTypeIdentifier: Double],
                                              segments: [WorkoutDistanceSegment]) -> Double? {
        guard activityType == .swimBikeRun else {
            return workoutDistanceKm(activityType: activityType, totalsKm: totalsKm)
        }
        var segmentKm: [HKQuantityTypeIdentifier: Double] = [:]
        var coveredUntil = Date.distantPast
        for segment in segments.sorted(by: { $0.start < $1.start }) where segment.start >= coveredUntil {
            coveredUntil = max(segment.start, segment.end)
            for (identifier, km) in segmentDistancesKm(segment) {
                segmentKm[identifier, default: 0] += km
            }
        }
        var total: Double?
        for identifier in workoutDistanceCandidates {
            let fromSegments = segmentKm[identifier]
            let whole = (multisportLegs.contains(identifier) || fromSegments != nil) ? totalsKm[identifier] : nil
            let km: Double
            switch (whole, fromSegments) {
            case let (whole?, segments?): km = max(whole, segments)
            case let (whole?, nil):       km = whole
            case let (nil, segments?):    km = segments
            case (nil, nil):              continue
            }
            total = (total ?? 0) + km
        }
        return total ?? workoutDistanceKm(activityType: .other, totalsKm: totalsKm)
    }

    /// 多项运动（游骑跑）的三种主项距离。
    private nonisolated static var multisportLegs: [HKQuantityTypeIdentifier] {
        [.distanceSwimming, .distanceCycling, .distanceWalkingRunning]
    }

    /// 一个分段按距离类型给出的距离：游骑跑默认分段给出三种主项；其他分段给出一种（按运动类型，
    /// 没有对应类型时取候选顺序里首个大于 0 的，都为 0 时记 0）；没有任何统计时为空。
    private nonisolated static func segmentDistancesKm(_ segment: WorkoutDistanceSegment) -> [HKQuantityTypeIdentifier: Double] {
        let totals = segment.totalsKm
        if segment.activityType == .swimBikeRun {
            var legs: [HKQuantityTypeIdentifier: Double] = [:]
            for identifier in multisportLegs { legs[identifier] = totals[identifier] }
            if !legs.isEmpty { return legs }
        }
        if let identifier = distanceType(for: segment.activityType), let km = totals[identifier] {
            return [identifier: km]
        }
        let present = workoutDistanceCandidates.compactMap { identifier in totals[identifier].map { (identifier, $0) } }
        guard let pick = present.first(where: { $0.1 > 0 }) ?? present.first else { return [:] }
        return [pick.0: pick.1]
    }

    /// 单一运动类型（整场或一个分段）的距离。
    private nonisolated static func workoutDistanceKm(activityType: HKWorkoutActivityType,
                                                      totalsKm: [HKQuantityTypeIdentifier: Double]) -> Double? {
        if let identifier = distanceType(for: activityType), let km = totalsKm[identifier] {
            return km
        }
        let present = workoutDistanceCandidates.compactMap { totalsKm[$0] }
        return present.first { $0 > 0 } ?? present.first
    }

    /// 运动类型对应的距离统计；没有明确对应的返回 nil（转换场地、球类等）。
    private nonisolated static func distanceType(for activityType: HKWorkoutActivityType) -> HKQuantityTypeIdentifier? {
        switch activityType {
        case .running, .walking, .hiking:                     return .distanceWalkingRunning
        case .cycling:                                        return .distanceCycling
        case .swimming:                                       return .distanceSwimming
        case .wheelchairWalkPace, .wheelchairRunPace:         return .distanceWheelchair
        case .rowing:                                         return .distanceRowing
        case .paddleSports:                                   return .distancePaddleSports
        case .crossCountrySkiing:                             return .distanceCrossCountrySkiing
        case .downhillSkiing, .snowboarding, .snowSports:     return .distanceDownhillSnowSports
        case .skatingSports:                                  return .distanceSkatingSports
        default:                                              return nil
        }
    }

    private nonisolated static func isoDateString(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    // MARK: - 值名称表

    /// category 样本取值 → 可读字符串。已知值枚举显式映射；
    /// 事件型 notApplicable(0) → "occurred"；未知回退 "value<N>"。
    nonisolated static func categoryValueName(metric: HealthMetric, rawValue: Int) -> String {
        switch metric.rawValue {
        case "sleepAnalysis":
            return sleepStageName(rawValue)
        case "appetiteChanges":
            return name(rawValue, ["unspecified", "noChange", "decreased", "increased"], base: 0)
        case "moodChanges", "sleepChanges":
            return name(rawValue, ["present", "notPresent"], base: 0)
        case "menstrualFlow", "bleedingDuringPregnancy", "bleedingAfterPregnancy":
            // 三者的值都是 HKCategoryValueVaginalBleeding（SDK HKTypeIdentifiers.h 注释；枚举 1...5）。
            return name(rawValue, ["unspecified", "light", "medium", "heavy", "none"], base: 1)
        case "cervicalMucusQuality":
            return name(rawValue, ["dry", "sticky", "creamy", "watery", "eggWhite"], base: 1)
        case "ovulationTestResult":
            return name(rawValue, ["negative", "luteinizingHormoneSurge", "indeterminate", "estrogenSurge"], base: 1)
        case "pregnancyTestResult", "progesteroneTestResult":
            return name(rawValue, ["negative", "positive", "indeterminate"], base: 1)
        case "contraceptive":
            return name(rawValue, ["unspecified", "implant", "injection", "intrauterineDevice",
                                   "intravaginalRing", "oral", "patch"], base: 1)
        case "appleStandHour":
            return name(rawValue, ["stood", "idle"], base: 0)
        case "appleWalkingSteadinessEvent":
            return name(rawValue, ["initialLow", "initialVeryLow", "repeatLow", "repeatVeryLow"], base: 1)
        case "environmentalAudioExposureEvent":
            return name(rawValue, ["momentaryLimit"], base: 1)
        case "headphoneAudioExposureEvent":
            return name(rawValue, ["sevenDayLimit"], base: 1)
        case "lowCardioFitnessEvent":
            return name(rawValue, ["lowFitness"], base: 1)
        default:
            if metric.category == .symptoms {
                return name(rawValue, ["unspecified", "notPresent", "mild", "moderate", "severe"], base: 0)
            }
            return rawValue == 0 ? "occurred" : "value\(rawValue)"
        }
    }

    /// 按枚举起始值取名；越界回退 "value<N>"。
    private nonisolated static func name(_ rawValue: Int, _ names: [String], base: Int) -> String {
        let index = rawValue - base
        guard names.indices.contains(index) else { return "value\(rawValue)" }
        return names[index]
    }

    /// 将 HKCategoryValueSleepAnalysis 原始值映射为可读字符串。
    private nonisolated static func sleepStageName(_ rawValue: Int) -> String {
        guard let stage = HKCategoryValueSleepAnalysis(rawValue: rawValue) else { return "unknown" }
        switch stage {
        case .inBed:             return "inBed"
        case .asleepUnspecified: return "asleepUnspecified"
        case .awake:             return "awake"
        case .asleepCore:        return "asleepCore"
        case .asleepDeep:        return "asleepDeep"
        case .asleepREM:         return "asleepREM"
        @unknown default:        return "unknown"
        }
    }

    nonisolated static func workoutActivityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .americanFootball:              return "americanFootball"
        case .archery:                       return "archery"
        case .australianFootball:            return "australianFootball"
        case .badminton:                     return "badminton"
        case .barre:                         return "barre"
        case .baseball:                      return "baseball"
        case .basketball:                    return "basketball"
        case .bowling:                       return "bowling"
        case .boxing:                        return "boxing"
        case .cardioDance:                   return "cardioDance"
        case .climbing:                      return "climbing"
        case .cooldown:                      return "cooldown"
        case .coreTraining:                  return "coreTraining"
        case .cricket:                       return "cricket"
        case .crossCountrySkiing:            return "crossCountrySkiing"
        case .crossTraining:                 return "crossTraining"
        case .curling:                       return "curling"
        case .cycling:                       return "cycling"
        case .discSports:                    return "discSports"
        case .downhillSkiing:                return "downhillSkiing"
        case .elliptical:                    return "elliptical"
        case .equestrianSports:              return "equestrianSports"
        case .fencing:                       return "fencing"
        case .fishing:                       return "fishing"
        case .fitnessGaming:                 return "fitnessGaming"
        case .flexibility:                   return "flexibility"
        case .functionalStrengthTraining:    return "functionalStrengthTraining"
        case .golf:                          return "golf"
        case .gymnastics:                    return "gymnastics"
        case .handball:                      return "handball"
        case .handCycling:                   return "handCycling"
        case .highIntensityIntervalTraining: return "highIntensityIntervalTraining"
        case .hiking:                        return "hiking"
        case .hockey:                        return "hockey"
        case .hunting:                       return "hunting"
        case .jumpRope:                      return "jumpRope"
        case .kickboxing:                    return "kickboxing"
        case .lacrosse:                      return "lacrosse"
        case .martialArts:                   return "martialArts"
        case .mindAndBody:                   return "mindAndBody"
        case .mixedCardio:                   return "mixedCardio"
        case .other:                         return "other"
        case .paddleSports:                  return "paddleSports"
        case .pickleball:                    return "pickleball"
        case .pilates:                       return "pilates"
        case .play:                          return "play"
        case .preparationAndRecovery:        return "preparationAndRecovery"
        case .racquetball:                   return "racquetball"
        case .rowing:                        return "rowing"
        case .rugby:                         return "rugby"
        case .running:                       return "running"
        case .sailing:                       return "sailing"
        case .skatingSports:                 return "skatingSports"
        case .snowboarding:                  return "snowboarding"
        case .snowSports:                    return "snowSports"
        case .soccer:                        return "soccer"
        case .socialDance:                   return "socialDance"
        case .softball:                      return "softball"
        case .squash:                        return "squash"
        case .stairClimbing:                 return "stairClimbing"
        case .stairs:                        return "stairs"
        case .stepTraining:                  return "stepTraining"
        case .surfingSports:                 return "surfingSports"
        case .swimBikeRun:                   return "swimBikeRun"
        case .swimming:                      return "swimming"
        case .tableTennis:                   return "tableTennis"
        case .taiChi:                        return "taiChi"
        case .tennis:                        return "tennis"
        case .trackAndField:                 return "trackAndField"
        case .traditionalStrengthTraining:   return "traditionalStrengthTraining"
        case .transition:                    return "transition"
        case .underwaterDiving:              return "underwaterDiving"
        case .volleyball:                    return "volleyball"
        case .walking:                       return "walking"
        case .waterFitness:                  return "waterFitness"
        case .waterPolo:                     return "waterPolo"
        case .waterSports:                   return "waterSports"
        case .wheelchairRunPace:             return "wheelchairRunPace"
        case .wheelchairWalkPace:            return "wheelchairWalkPace"
        case .wrestling:                     return "wrestling"
        case .yoga:                          return "yoga"
        default:
            // 已废弃 case（dance 等）与未来新增统一走 rawValue 回退，避免引用废弃符号。
            return legacyWorkoutNames[type.rawValue] ?? "activity\(type.rawValue)"
        }
    }

    private nonisolated static let legacyWorkoutNames: [UInt: String] = [
        14: "dance", 15: "danceInspiredTraining", 30: "mixedMetabolicCardioTraining",
    ]

    private nonisolated static func stateOfMindKindName(_ kind: HKStateOfMind.Kind) -> String {
        switch kind {
        case .momentaryEmotion: return "momentaryEmotion"
        case .dailyMood:        return "dailyMood"
        @unknown default:       return "unknown"
        }
    }

    private nonisolated static func valenceClassificationName(_ value: HKStateOfMind.ValenceClassification) -> String {
        switch value {
        case .veryUnpleasant:     return "veryUnpleasant"
        case .unpleasant:         return "unpleasant"
        case .slightlyUnpleasant: return "slightlyUnpleasant"
        case .neutral:            return "neutral"
        case .slightlyPleasant:   return "slightlyPleasant"
        case .pleasant:           return "pleasant"
        case .veryPleasant:       return "veryPleasant"
        @unknown default:         return "unknown"
        }
    }

    private nonisolated static func stateOfMindLabelName(_ label: HKStateOfMind.Label) -> String {
        switch label {
        case .amazed:       return "amazed"
        case .amused:       return "amused"
        case .angry:        return "angry"
        case .annoyed:      return "annoyed"
        case .anxious:      return "anxious"
        case .ashamed:      return "ashamed"
        case .brave:        return "brave"
        case .calm:         return "calm"
        case .confident:    return "confident"
        case .content:      return "content"
        case .disappointed: return "disappointed"
        case .discouraged:  return "discouraged"
        case .disgusted:    return "disgusted"
        case .drained:      return "drained"
        case .embarrassed:  return "embarrassed"
        case .excited:      return "excited"
        case .frustrated:   return "frustrated"
        case .grateful:     return "grateful"
        case .guilty:       return "guilty"
        case .happy:        return "happy"
        case .hopeful:      return "hopeful"
        case .hopeless:     return "hopeless"
        case .indifferent:  return "indifferent"
        case .irritated:    return "irritated"
        case .jealous:      return "jealous"
        case .joyful:       return "joyful"
        case .lonely:       return "lonely"
        case .overwhelmed:  return "overwhelmed"
        case .passionate:   return "passionate"
        case .peaceful:     return "peaceful"
        case .proud:        return "proud"
        case .relieved:     return "relieved"
        case .sad:          return "sad"
        case .satisfied:    return "satisfied"
        case .scared:       return "scared"
        case .stressed:     return "stressed"
        case .surprised:    return "surprised"
        case .worried:      return "worried"
        @unknown default:   return "unknown"
        }
    }

    private nonisolated static func stateOfMindAssociationName(_ value: HKStateOfMind.Association) -> String {
        switch value {
        case .community:     return "community"
        case .currentEvents: return "currentEvents"
        case .dating:        return "dating"
        case .education:     return "education"
        case .family:        return "family"
        case .fitness:       return "fitness"
        case .friends:       return "friends"
        case .health:        return "health"
        case .hobbies:       return "hobbies"
        case .identity:      return "identity"
        case .money:         return "money"
        case .partner:       return "partner"
        case .selfCare:      return "selfCare"
        case .spirituality:  return "spirituality"
        case .tasks:         return "tasks"
        case .travel:        return "travel"
        case .weather:       return "weather"
        case .work:          return "work"
        @unknown default:    return "unknown"
        }
    }

    private nonisolated static func ecgClassificationName(_ value: HKElectrocardiogram.Classification) -> String {
        switch value {
        case .notSet:                    return "notSet"
        case .sinusRhythm:               return "sinusRhythm"
        case .atrialFibrillation:        return "atrialFibrillation"
        case .inconclusiveLowHeartRate:  return "inconclusiveLowHeartRate"
        case .inconclusiveHighHeartRate: return "inconclusiveHighHeartRate"
        case .inconclusivePoorReading:   return "inconclusivePoorReading"
        case .inconclusiveOther:         return "inconclusiveOther"
        case .unrecognized:              return "unrecognized"
        @unknown default:                return "unknown"
        }
    }

    private nonisolated static func gad7RiskName(_ risk: HKGAD7Assessment.Risk) -> String {
        switch risk {
        case .noneToMinimal: return "noneToMinimal"
        case .mild:          return "mild"
        case .moderate:      return "moderate"
        case .severe:        return "severe"
        @unknown default:    return "unknown"
        }
    }

    private nonisolated static func phq9RiskName(_ risk: HKPHQ9Assessment.Risk) -> String {
        switch risk {
        case .noneToMinimal:    return "noneToMinimal"
        case .mild:             return "mild"
        case .moderate:         return "moderate"
        case .moderatelySevere: return "moderatelySevere"
        case .severe:           return "severe"
        @unknown default:       return "unknown"
        }
    }

    private nonisolated static func visionPrescriptionTypeName(_ value: HKVisionPrescriptionType) -> String {
        switch value {
        case .glasses:    return "glasses"
        case .contacts:   return "contacts"
        @unknown default: return "unknown"
        }
    }

    private nonisolated static func medicationLogStatusName(_ value: HKMedicationDoseEvent.LogStatus) -> String {
        switch value {
        case .taken:               return "taken"
        case .skipped:             return "skipped"
        case .snoozed:             return "snoozed"
        case .notLogged:           return "notLogged"
        case .notInteracted:       return "notInteracted"
        case .notificationNotSent: return "notificationNotSent"
        @unknown default:          return "unknown"
        }
    }

    private nonisolated static func biologicalSexName(_ value: HKBiologicalSex) -> String? {
        switch value {
        case .notSet:     return nil
        case .female:     return "female"
        case .male:       return "male"
        case .other:      return "other"
        @unknown default: return nil
        }
    }

    private nonisolated static func bloodTypeName(_ value: HKBloodType) -> String? {
        switch value {
        case .notSet:     return nil
        case .aPositive:  return "aPositive"
        case .aNegative:  return "aNegative"
        case .bPositive:  return "bPositive"
        case .bNegative:  return "bNegative"
        case .abPositive: return "abPositive"
        case .abNegative: return "abNegative"
        case .oPositive:  return "oPositive"
        case .oNegative:  return "oNegative"
        @unknown default: return nil
        }
    }

    private nonisolated static func skinTypeName(_ value: HKFitzpatrickSkinType) -> String? {
        switch value {
        case .notSet:     return nil
        case .I:          return "typeI"
        case .II:         return "typeII"
        case .III:        return "typeIII"
        case .IV:         return "typeIV"
        case .V:          return "typeV"
        case .VI:         return "typeVI"
        @unknown default: return nil
        }
    }

    private nonisolated static func wheelchairUseName(_ value: HKWheelchairUse) -> String? {
        switch value {
        case .notSet:     return nil
        case .no:         return "no"
        case .yes:        return "yes"
        @unknown default: return nil
        }
    }

    private nonisolated static func activityMoveModeName(_ value: HKActivityMoveMode) -> String? {
        switch value {
        case .activeEnergy:  return "activeEnergy"
        case .appleMoveTime: return "appleMoveTime"
        @unknown default:    return nil
        }
    }
}

// MARK: - 后台推送分页读取

extension HealthKitManager {
    /// 后台推送每页最多读取的条目数（样本 + 删除记录）。v3 紧凑行约 50–100 字节/条，
    /// 一页约 0.25–0.5 MB：低于常见接收端 1 MB 的请求体上限，在后台 20 秒请求时限内也能传完，
    /// 同时把一页内存限制在几千条样本。
    nonisolated static let backgroundPageSize = 5000

    /// 后台推送的一页。outcome 只带本页读到的指标进度，发送收到完整成功响应后才提交。
    nonisolated struct BackgroundPage: Sendable {
        let outcome: FetchOutcome
        /// 本页读取成功的指标（含读到上限的那一项）。
        let readMetrics: [HealthMetric]
        /// 非授权类错误读不出的指标：不带进度，原进度保留，之后重试。
        let failedMetrics: [HealthMetric]
        /// 读满上限、之后可能还有数据的指标；有它时还有下一页。
        let partialMetric: HealthMetric?
        /// 本页额度用完、还没轮到读取的指标；有它时也还有下一页。
        var unreadMetrics: [HealthMetric] = []

        var hasMore: Bool { partialMetric != nil || !unreadMetrics.isEmpty }
        /// 已读到末尾的指标：本页发送成功后，本轮后续页不必再查。
        var completedMetrics: [HealthMetric] { readMetrics.filter { $0 != partialMetric } }
    }

    /// 单个指标在本页读到的部分。
    nonisolated struct AnchoredPart: Sendable {
        let samples: [HealthSample]
        /// 覆盖本次已消费全部记录的新进度（已归档）；nil 表示没有消费任何记录、进度不变。
        let anchorData: Data?
        /// 计入本页额度的记录数：样本、删除记录和无法转换的样本都算。
        let consumed: Int
        /// 最后一次查询读满了额度，之后可能还有数据。
        let hasMore: Bool
    }

    /// 一次后台锚点查询的原始结果。
    nonisolated struct BackgroundBatch: Sendable {
        let samples: [HKSample]
        let deletedCount: Int
        let newAnchor: HKQueryAnchor?
    }

    /// 后台分页的查询与进度归档。测试可替换，用来构造归档失败、进度不前进、大量删除记录等情况。
    nonisolated struct BackgroundQuery: Sendable {
        var run: @Sendable (_ type: HKSampleType, _ anchor: HKQueryAnchor?, _ limit: Int) async throws -> BackgroundBatch
        var archive: @Sendable (HKQueryAnchor) -> Data?

        static func live(_ store: HKHealthStore) -> BackgroundQuery {
            BackgroundQuery(
                run: { type, anchor, limit in
                    // 与手动读取一样经 runOnce 收尾：轮次到期或被取消时停止查询并立即结束，迟到回调不再生效。
                    try await HealthKitManager.runOnce { finish in
                        let query = HKAnchoredObjectQuery(type: type, predicate: nil, anchor: anchor, limit: limit) {
                            _, samples, deleted, newAnchor, error in
                            if let error {
                                finish(.failure(error))
                            } else {
                                finish(.success(BackgroundBatch(samples: samples ?? [], deletedCount: deleted?.count ?? 0,
                                                                newAnchor: newAnchor)))
                            }
                        }
                        store.execute(query)
                        return { store.stop(query) }
                    }
                },
                archive: { AnchorStore.archive($0) })
        }
    }

    nonisolated enum BackgroundReadError: Error, Equatable {
        /// 读到了记录，却没有拿到确实前进、可归档的新进度。不能发送这些样本，否则同一页会反复发送。
        case anchorNotAdvanced
    }

    /// 从后台进度（与手动进度独立）读一页。不落盘 anchor。@concurrent：转换与排序不占主线程。
    @concurrent nonisolated func fetchBackgroundPage(metrics: [HealthMetric],
                                         limit: Int = backgroundPageSize) async throws -> BackgroundPage {
        guard isHealthDataAvailable else { throw HealthError.unavailable }
        let query = backgroundQuery ?? .live(healthStore)
        return try await Self.assembleBackgroundPage(metrics: metrics, limit: limit) { metric, limit, pageHasSamples in
            guard let type = metric.sampleType else {
                return AnchoredPart(samples: [], anchorData: nil, consumed: 0, hasMore: false)
            }
            return try await Self.readBackgroundPart(metric: metric, type: type,
                                                     from: self.backgroundAnchorStore.anchor(for: metric),
                                                     limit: limit, pageHasSamples: pageHasSamples, query: query)
        }
    }

    /// 按顺序逐个指标读取，共用一页额度：某一项读满就停在这里，下一页从它的新进度继续；
    /// 额度用完时后面的指标留到下一页。授权未决/被拒跳过；其他错误只让这一项读不出（不带进度、不发它的样本）。
    nonisolated static func assembleBackgroundPage(
        metrics: [HealthMetric], limit: Int,
        read: (HealthMetric, Int, Bool) async throws -> AnchoredPart
    ) async throws -> BackgroundPage {
        var remaining = max(1, limit)
        var samples: [HealthSample] = []
        var anchors: [FetchOutcome.PendingAnchor] = []
        var readMetrics: [HealthMetric] = []
        var skipped: [HealthMetric] = []
        var failed: [HealthMetric] = []
        var partial: HealthMetric?
        var unread: [HealthMetric] = []
        for (index, metric) in metrics.enumerated() {
            try Task.checkCancellation()
            do {
                let part = try await read(metric, remaining, !samples.isEmpty)
                readMetrics.append(metric)
                samples += part.samples
                if let data = part.anchorData { anchors.append(.init(metric: metric, anchorData: data)) }
                remaining -= part.consumed
                if part.hasMore { partial = metric }
                if part.hasMore || remaining <= 0 {
                    unread = Array(metrics[(index + 1)...])
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where shouldSkip(error, metric: metric) {
                skipped.append(metric)
            } catch {
                failed.append(metric)
            }
        }
        samples.sort(by: HealthSample.exportOrder)
        return BackgroundPage(outcome: FetchOutcome(samples: samples, pendingAnchors: anchors,
                                                    isIncremental: true, skippedMetrics: skipped),
                              readMetrics: readMetrics, failedMetrics: failed, partialMetric: partial,
                              unreadMetrics: unread)
    }

    /// 读一个指标在本页的部分（真实分页逻辑，查询与归档可注入）。
    /// - 每次读到记录都必须拿到确实前进、可归档的新进度，否则抛 `anchorNotAdvanced`：只隔离这一项，不发它的样本。
    /// - 删除记录和无法转换的样本也计入额度。
    /// - 整页到目前为止没有可发送的样本时，只有删除 / 无法转换记录的批次只在内存里向前走（不计额度，
    ///   每批仍按剩余额度查询），既不发空包，也不提前保存进度；进度随之后有样本的页在发送成功后才保存。
    /// - 本页已有可发送的样本且额度用完就停下，先交付这一页。
    nonisolated static func readBackgroundPart(metric: HealthMetric, type: HKSampleType, from start: HKQueryAnchor?,
                                               limit: Int, pageHasSamples: Bool,
                                               query: BackgroundQuery) async throws -> AnchoredPart {
        var anchor = start
        var anchorData: Data?
        var samples: [HealthSample] = []
        var consumed = 0
        while true {
            try Task.checkCancellation()
            let budget = limit - consumed
            guard budget > 0 else {
                return AnchoredPart(samples: samples, anchorData: anchorData, consumed: consumed, hasMore: true)
            }
            let batch = try await query.run(type, anchor, budget)
            try Task.checkCancellation()
            let records = batch.samples.count + batch.deletedCount
            guard records > 0 else {
                return AnchoredPart(samples: samples, anchorData: anchorData, consumed: consumed, hasMore: false)
            }
            guard let next = batch.newAnchor, next != anchor, let data = query.archive(next) else {
                throw BackgroundReadError.anchorNotAdvanced
            }
            anchor = next
            anchorData = data
            let converted = convert(batch.samples, metric: metric)
            let filled = records >= budget
            if converted.isEmpty, samples.isEmpty, !pageHasSamples {
                if filled { continue }
                return AnchoredPart(samples: [], anchorData: anchorData, consumed: 0, hasMore: false)
            }
            samples += converted
            consumed += records
            if !filled {
                return AnchoredPart(samples: samples, anchorData: anchorData, consumed: consumed, hasMore: false)
            }
        }
    }
}
#endif
