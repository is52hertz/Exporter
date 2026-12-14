//
//  ValuesAndOrderTests.swift
//  ExporterTests
//
//  数值与顺序：多项运动总距离（13）、孕期/产后出血分级（14）、同刻样本的固定顺序（17）、摘要数据范围（18）。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

// MARK: - 13 · 体能训练总距离

struct WorkoutDistanceTests {
    private typealias Segment = HealthKitManager.WorkoutDistanceSegment
    private static let base = Date(timeIntervalSince1970: 1_700_000_000)

    private static func segment(_ type: HKWorkoutActivityType, from start: TimeInterval, to end: TimeInterval,
                                _ totals: [HKQuantityTypeIdentifier: Double]) -> Segment {
        Segment(activityType: type, start: base.addingTimeInterval(start),
                end: base.addingTimeInterval(end), totalsKm: totals)
    }

    private static func distance(_ type: HKWorkoutActivityType,
                                 _ totals: [HKQuantityTypeIdentifier: Double],
                                 segments: [Segment] = []) -> Double? {
        HealthKitManager.workoutDistanceKm(activityType: type, totalsKm: totals, segments: segments)
    }

    /// 铁人三项：游 1.5 + 骑 40 + 跑 10 = 51.5 km。整场统计里三种距离都有，旧实现只取第一项（步行+跑步 10）。
    @Test func triathlonSumsEachLegOnce() throws {
        let totals: [HKQuantityTypeIdentifier: Double] = [.distanceWalkingRunning: 10, .distanceCycling: 40,
                                                          .distanceSwimming: 1.5]
        let legs = [
            Self.segment(.swimming, from: 0, to: 1800, [.distanceSwimming: 1.5]),
            Self.segment(.transition, from: 1800, to: 2000, [:]),
            Self.segment(.cycling, from: 2000, to: 6000, [.distanceCycling: 40]),
            Self.segment(.transition, from: 6000, to: 6100, [:]),
            Self.segment(.running, from: 6100, to: 9000, [.distanceWalkingRunning: 10]),
        ]
        let km = try #require(Self.distance(.swimBikeRun, totals, segments: legs))
        #expect(abs(km - 51.5) < 1e-9)
        // 分段顺序打乱结果不变；与已计入分段重叠的分段不重复累加。
        let shuffled = [legs[4], legs[2], legs[0], legs[3], legs[1]]
            + [Self.segment(.running, from: 8000, to: 8500, [.distanceWalkingRunning: 3])]
        let again = try #require(Self.distance(.swimBikeRun, totals, segments: shuffled))
        #expect(abs(again - 51.5) < 1e-9)
    }

    /// 没有分段记录的多项运动：整场的游泳、骑车、步行+跑步三种距离相加。
    @Test func triathlonWithoutSegmentsSumsLegTotals() throws {
        let totals: [HKQuantityTypeIdentifier: Double] = [.distanceWalkingRunning: 10, .distanceCycling: 40,
                                                          .distanceSwimming: 1.5]
        let km = try #require(Self.distance(.swimBikeRun, totals))
        #expect(abs(km - 51.5) < 1e-9)
        // 有分段但分段都没有距离统计：同样回到整场三项相加。
        let empty = [Self.segment(.swimming, from: 0, to: 10, [:]), Self.segment(.running, from: 10, to: 20, [:])]
        let fallback = try #require(Self.distance(.swimBikeRun, totals, segments: empty))
        #expect(abs(fallback - 51.5) < 1e-9)
    }

    /// 第一项为零：零值不再挡住后面的真实距离。
    @Test func zeroFirstStatisticDoesNotHideRealDistance() throws {
        // 骑行：步行+跑步统计为 0，旧实现返回 0。
        #expect(Self.distance(.cycling, [.distanceWalkingRunning: 0, .distanceCycling: 25]) == 25)
        // 没有对应距离类型的运动：取候选顺序里首个大于 0 的值。
        #expect(Self.distance(.other, [.distanceWalkingRunning: 0, .distanceCycling: 12]) == 12)
        // 铁人三项第一段距离为 0：照常累加后面各段。
        let legs = [
            Self.segment(.swimming, from: 0, to: 100, [.distanceSwimming: 0]),
            Self.segment(.cycling, from: 100, to: 200, [.distanceCycling: 30]),
            Self.segment(.running, from: 200, to: 300, [.distanceWalkingRunning: 5]),
        ]
        #expect(Self.distance(.swimBikeRun, [:], segments: legs) == 35)
        // 都是 0 时仍是 0（有记录），不是缺失。
        #expect(Self.distance(.other, [.distanceWalkingRunning: 0]) == 0)
    }

    /// 全部缺失：输出 null（nil），不是 0。
    @Test func allMissingIsNil() {
        #expect(Self.distance(.running, [:]) == nil)
        #expect(Self.distance(.other, [:]) == nil)
        #expect(Self.distance(.swimBikeRun, [:]) == nil)
        #expect(Self.distance(.swimBikeRun, [:], segments: [Self.segment(.swimming, from: 0, to: 10, [:])]) == nil)
    }

    /// 单项运动取对应类型的统计，不再取候选顺序里的第一项。
    @Test func singleSportUsesItsOwnStatistic() {
        #expect(Self.distance(.swimming, [.distanceWalkingRunning: 0.4, .distanceSwimming: 2]) == 2)
        #expect(Self.distance(.running, [.distanceWalkingRunning: 8, .distanceCycling: 1]) == 8)
        #expect(Self.distance(.wheelchairRunPace, [.distanceWalkingRunning: 0.1, .distanceWheelchair: 3]) == 3)
        #expect(Self.distance(.snowboarding, [.distanceWalkingRunning: 1, .distanceDownhillSnowSports: 9]) == 9)
        // 对应统计缺失时退回候选顺序，不会因此变成 null。
        #expect(Self.distance(.cycling, [.distanceWalkingRunning: 4]) == 4)
    }

    // Sol r1：Apple 规定每场训练至少一段活动；没有显式切分时，HealthKit 会补一段与整场同类型的默认活动。
    private static let legTotals: [HKQuantityTypeIdentifier: Double] = [
        .distanceSwimming: 1.5, .distanceCycling: 40, .distanceWalkingRunning: 10,
    ]

    /// 与整场同类型（游骑跑）的默认分段，带同样三项统计：三项相加，不是只取首个正数（10）。
    @Test func defaultSameTypeActivitySumsThreeLegs() throws {
        let only = [Self.segment(.swimBikeRun, from: 0, to: 9000, Self.legTotals)]
        let km = try #require(Self.distance(.swimBikeRun, Self.legTotals, segments: only))
        #expect(abs(km - 51.5) < 1e-9)
        // 整场统计缺失、只有默认分段带统计：同样 51.5。
        let fromSegment = try #require(Self.distance(.swimBikeRun, [:], segments: only))
        #expect(abs(fromSegment - 51.5) < 1e-9)
    }

    /// 显式分段不全：骑车段为空或没有划出，骑车距离由整场统计补上。
    @Test func partialSegmentsFillMissingLegsFromWorkoutTotals() throws {
        let withEmptyBike = [
            Self.segment(.swimming, from: 0, to: 1800, [.distanceSwimming: 1.5]),
            Self.segment(.cycling, from: 2000, to: 6000, [:]),
            Self.segment(.running, from: 6100, to: 9000, [.distanceWalkingRunning: 10]),
        ]
        let a = try #require(Self.distance(.swimBikeRun, Self.legTotals, segments: withEmptyBike))
        #expect(abs(a - 51.5) < 1e-9)
        let noBike = [withEmptyBike[0], withEmptyBike[2]]
        let b = try #require(Self.distance(.swimBikeRun, Self.legTotals, segments: noBike))
        #expect(abs(b - 51.5) < 1e-9)
    }

    /// 只有一个零距离的转换段：整场已知三项照常保留。
    @Test func zeroDistanceTransitionKeepsWorkoutTotals() throws {
        for transition in [[HKQuantityTypeIdentifier.distanceWalkingRunning: 0.0], [:]] {
            let only = [Self.segment(.transition, from: 1800, to: 2000, transition)]
            let km = try #require(Self.distance(.swimBikeRun, Self.legTotals, segments: only))
            #expect(abs(km - 51.5) < 1e-9)
        }
    }

    /// 同一类型分两段、整场也有该类型统计：只算一次（取整场与分段合计中较大者，不相加）。
    @Test func typeInTwoSegmentsPlusWorkoutTotalIsNotDoubleCounted() throws {
        let legs = [
            Self.segment(.swimming, from: 0, to: 1800, [.distanceSwimming: 1.5]),
            Self.segment(.cycling, from: 2000, to: 6000, [.distanceCycling: 40]),
            Self.segment(.running, from: 6100, to: 7500, [.distanceWalkingRunning: 5]),
            Self.segment(.running, from: 7500, to: 9000, [.distanceWalkingRunning: 5]),
        ]
        let withTotals = try #require(Self.distance(.swimBikeRun, Self.legTotals, segments: legs))
        #expect(abs(withTotals - 51.5) < 1e-9)
        let segmentsOnly = try #require(Self.distance(.swimBikeRun, [:], segments: legs))
        #expect(abs(segmentsOnly - 51.5) < 1e-9)
        let runTotalOnly = try #require(Self.distance(.swimBikeRun, [.distanceWalkingRunning: 10], segments: legs))
        #expect(abs(runTotalOnly - 51.5) < 1e-9)
    }

    /// 现有约定：转换段有实际距离时计入（按其距离类型；同一类型仍只算一次）。
    @Test func transitionWithRealDistanceCountsOnce() throws {
        let legs = [
            Self.segment(.swimming, from: 0, to: 1800, [.distanceSwimming: 1.5]),
            Self.segment(.transition, from: 1800, to: 2000, [.distanceWalkingRunning: 0.3]),
            Self.segment(.cycling, from: 2000, to: 6000, [.distanceCycling: 40]),
            Self.segment(.running, from: 6100, to: 9000, [.distanceWalkingRunning: 10]),
        ]
        let segmentsOnly = try #require(Self.distance(.swimBikeRun, [:], segments: legs))
        #expect(abs(segmentsOnly - 51.8) < 1e-9)
        // 整场步行+跑步统计已含转换段的 0.3：不再叠加。
        let totals: [HKQuantityTypeIdentifier: Double] = [.distanceSwimming: 1.5, .distanceCycling: 40,
                                                          .distanceWalkingRunning: 10.3]
        let withTotals = try #require(Self.distance(.swimBikeRun, totals, segments: legs))
        #expect(abs(withTotals - 51.8) < 1e-9)
    }
}

// MARK: - 14 · 孕期/产后出血分级

struct BleedingValueTests {
    /// SDK：bleedingDuringPregnancy / bleedingAfterPregnancy / menstrualFlow 的值都是 HKCategoryValueVaginalBleeding。
    @Test(arguments: ["bleedingDuringPregnancy", "bleedingAfterPregnancy", "menstrualFlow"])
    func vaginalBleedingLevelsMapToMeanings(raw: String) throws {
        let metric = try #require(HealthMetric(rawValue: raw))
        let levels: [(HKCategoryValueVaginalBleeding, String)] = [
            (.unspecified, "unspecified"), (.light, "light"), (.medium, "medium"),
            (.heavy, "heavy"), (.none, "none"),
        ]
        for (level, name) in levels {
            #expect(HealthKitManager.categoryValueName(metric: metric, rawValue: level.rawValue) == name, "\(raw) \(level.rawValue)")
        }
        // 未知值保留编号回退。
        #expect(HealthKitManager.categoryValueName(metric: metric, rawValue: 0) == "value0")
        #expect(HealthKitManager.categoryValueName(metric: metric, rawValue: 99) == "value99")
    }

    /// 锁定 SDK 原始值（HKCategoryValues.h：1...5），防止映射表与枚举错位。
    @Test func sdkRawValues() {
        #expect(HKCategoryValueVaginalBleeding.unspecified.rawValue == 1)
        #expect(HKCategoryValueVaginalBleeding.light.rawValue == 2)
        #expect(HKCategoryValueVaginalBleeding.medium.rawValue == 3)
        #expect(HKCategoryValueVaginalBleeding.heavy.rawValue == 4)
        #expect(HKCategoryValueVaginalBleeding.none.rawValue == 5)
    }
}

// MARK: - 17 · 同刻样本的固定顺序

struct ExportOrderTests {
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func sameInstantOrderedByCatalogThenUUID() {
        func sample(_ type: String, at offset: TimeInterval, uuid: String) -> HealthSample {
            HealthSample(type: type, category: "x", value: 1, stringValue: nil, unit: nil,
                         start: Self.t0.addingTimeInterval(offset), end: Self.t0.addingTimeInterval(offset + 60),
                         source: "s", uuid: uuid)
        }
        let input = [sample("futureMetric", at: 0, uuid: "0000"), sample("heartRate", at: 120, uuid: "CCCC"),
                     sample("sleepAnalysis", at: 0, uuid: "1111"), sample("heartRate", at: 0, uuid: "BBBB"),
                     sample("stepCount", at: 120, uuid: "YYYY"), sample("heartRate", at: 0, uuid: "AAAA"),
                     sample("stepCount", at: 0, uuid: "ZZZZ")]
        // t0：stepCount（活动）→ heartRate（心脏，按 UUID）→ sleepAnalysis（睡眠）→ 目录外类型殿后；然后 t0+120。
        #expect(input.sorted(by: HealthSample.exportOrder).map(\.uuid)
                == ["ZZZZ", "AAAA", "BBBB", "1111", "0000", "YYYY", "CCCC"])
    }

    // MARK: 手动读取（真实 fetch 路径，假查询逆序完成）

    private static let fetchMetrics = ["stepCount", "flightsClimbed", "heartRate", "respiratoryRate"]

    /// 每个指标：两条同在 t0、一条在 t0+60。查询结果在组内倒序返回。
    private static func fetchReplies() -> [String: [HKSample]] {
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        var replies: [String: [HKSample]] = [:]
        for raw in fetchMetrics {
            let metric = HealthMetric(rawValue: raw)!
            let type = metric.sampleType as! HKQuantityType
            let unit = raw.hasSuffix("Rate") ? perMinute : HKUnit.count()
            let samples = [0.0, 0, 60].map { offset in
                HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: 1),
                                 start: t0.addingTimeInterval(offset), end: t0.addingTimeInterval(offset))
            }
            replies[type.identifier] = samples.reversed()
        }
        return replies
    }

    @Test func fetchOrdersRecordsRegardlessOfCompletionOrder() async throws {
        let replies = Self.fetchReplies()
        let metrics = Self.fetchMetrics.map { HealthMetric(rawValue: $0)! }
        var results: [[HealthSample]] = []
        for reverse in [false, true] {
            let fake = OrderedCompletionEngine(replies: replies, expectedQueries: metrics.count, reverse: reverse)
            let manager = await MainActor.run { HealthKitManager(queryEngine: fake.engine) }
            let outcome = try await manager.fetch(metrics: metrics, mode: .range, start: nil, end: nil)
            #expect(fake.completionOrder == (reverse ? Array(fake.startOrder.reversed()) : fake.startOrder),
                    "假查询按指定顺序完成")
            results.append(outcome.samples)
        }
        // 期望：开始时间 → 目录顺序 → UUID（独立按目录下标计算，不借用生产比较函数）。
        let all = replies.values.flatMap { $0 }.map { sample -> (Date, Int, String) in
            let raw = Self.fetchMetrics.first { HealthMetric(rawValue: $0)!.sampleType == sample.sampleType }!
            return (sample.startDate, HealthMetric.catalogRank[raw]!, sample.uuid.uuidString)
        }
        let expected = all.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }.map(\.2)
        #expect(results[0].map(\.uuid) == expected)
        #expect(results[1].map(\.uuid) == expected, "查询逆序完成时，同刻记录的顺序不变")
        // 写出的文件逐字节相同（UUID 开 / 关）。
        for includeUUID in [false, true] {
            let documents = results.map {
                ExportDocument(samples: $0, device: .init(model: "iPhone", os: "iOS 26.5"),
                               range: .init(mode: .range, start: nil, end: nil), includeUUID: includeUUID,
                               exportedAt: Date(timeIntervalSince1970: 1_700_003_600))
            }
            #expect(JSONExporter.encode(documents[0]) == JSONExporter.encode(documents[1]))
        }
    }

    // MARK: 后台分页（真实 assembleBackgroundPage，指标逆序读取）

    private static func pageSample(_ type: String, at offset: TimeInterval, source: String, uuid: String) -> HealthSample {
        HealthSample(type: type, category: "x", value: 1, stringValue: nil, unit: "count",
                     start: t0.addingTimeInterval(offset), end: t0.addingTimeInterval(offset + 60),
                     source: source, uuid: uuid)
    }

    /// 按目录顺序排列的各指标结果（组内按开始时间）。
    private static let pageGroups: [(metric: String, samples: [HealthSample])] = [
        ("stepCount", [pageSample("stepCount", at: 0, source: "iPhone", uuid: "ZZZZ"),
                       pageSample("stepCount", at: 120, source: "iPhone", uuid: "YYYY")]),
        ("heartRate", [pageSample("heartRate", at: 0, source: "Watch B", uuid: "BBBB"),
                       pageSample("heartRate", at: 0, source: "Watch A", uuid: "AAAA"),
                       pageSample("heartRate", at: 120, source: "Watch A", uuid: "CCCC")]),
        ("sleepAnalysis", [pageSample("sleepAnalysis", at: 0, source: "Sleep App", uuid: "1111")]),
    ]

    private static func page(reversed: Bool) async throws -> [HealthSample] {
        let groups = reversed ? Array(pageGroups.reversed()) : pageGroups
        let bySample = Dictionary(uniqueKeysWithValues: groups.map { ($0.metric, $0.samples) })
        let metrics = groups.map { HealthMetric(rawValue: $0.metric)! }
        let page = try await HealthKitManager.assembleBackgroundPage(metrics: metrics, limit: 100) { metric, _, _ in
            let samples = bySample[metric.rawValue] ?? []
            return HealthKitManager.AnchoredPart(samples: reversed ? samples.reversed() : samples,
                                                 anchorData: nil, consumed: samples.count, hasMore: false)
        }
        return page.outcome.samples
    }

    @Test func backgroundPageOrdersRecordsAndSourcesRegardlessOfReadOrder() async throws {
        let forward = try await Self.page(reversed: false)
        let reversed = try await Self.page(reversed: true)
        let expected = ["ZZZZ", "AAAA", "BBBB", "1111", "YYYY", "CCCC"]
        #expect(forward.map(\.uuid) == expected)
        #expect(reversed.map(\.uuid) == expected, "指标逆序读取、组内倒序时，同刻记录顺序不变")
        for includeUUID in [false, true] {
            let documents = [forward, reversed].map {
                ExportDocument(samples: $0, device: .init(model: "iPhone", os: "iOS 26.5"),
                               range: .init(mode: .incremental, start: nil, end: nil), includeUUID: includeUUID,
                               exportedAt: Date(timeIntervalSince1970: 1_700_003_600))
            }
            #expect(documents[1].sources == ["iPhone", "Watch A", "Watch B", "Sleep App"], "来源表顺序固定")
            #expect(JSONExporter.encode(documents[0]) == JSONExporter.encode(documents[1]))
        }
    }
}

/// 假查询：等全部查询都已发起，再按发起顺序或逆序逐个完成（间隔 50 ms，保证任务组按这个顺序收到结果）。
private final class OrderedCompletionEngine: @unchecked Sendable {
    private let lock = NSLock()
    private let replies: [String: [HKSample]]
    private let expectedQueries: Int
    private let reverse: Bool
    private var pending: [(identifier: String, completion: HealthQueryEngine.SampleCompletion)] = []
    private var _completionOrder: [String] = []

    init(replies: [String: [HKSample]], expectedQueries: Int, reverse: Bool) {
        self.replies = replies
        self.expectedQueries = expectedQueries
        self.reverse = reverse
    }

    var startOrder: [String] { lock.withLock { pending.map { $0.identifier } } }
    var completionOrder: [String] { lock.withLock { _completionOrder } }

    var engine: HealthQueryEngine {
        HealthQueryEngine(
            sampleQuery: { type, _, _, _, completion in
                self.start(type.identifier, completion)
                return {}
            },
            anchoredQuery: { _, _, _, _, completion in
                completion(.failure(CancellationError()))
                return {}
            })
    }

    private func start(_ identifier: String, _ completion: @escaping HealthQueryEngine.SampleCompletion) {
        let ready = lock.withLock { () -> [(identifier: String, completion: HealthQueryEngine.SampleCompletion)]? in
            pending.append((identifier, completion))
            return pending.count == expectedQueries ? pending : nil
        }
        guard let ready else { return }
        let order = reverse ? Array(ready.reversed()) : ready
        DispatchQueue.global().async {
            for call in order {
                self.lock.withLock { self._completionOrder.append(call.identifier) }
                call.completion(.success(self.replies[call.identifier] ?? []))
                usleep(50_000)
            }
        }
    }
}

// MARK: - 18 · 摘要数据范围

struct DataSpanTests {
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private static func sample(_ type: String, from start: TimeInterval, to end: TimeInterval) -> HealthSample {
        HealthSample(type: type, category: "x", value: 1, stringValue: nil, unit: nil,
                     start: t0.addingTimeInterval(start), end: t0.addingTimeInterval(end),
                     source: "s", uuid: UUID().uuidString)
    }

    @Test func emptyHasNoSpan() {
        #expect(ExportModel.dataSpan(of: []) == nil)
    }

    /// 嵌套：后开始的样本先结束，结束时间取外层的。
    @Test func nestedSampleKeepsOuterEnd() throws {
        let samples = [Self.sample("sleepAnalysis", from: 0, to: 36_000),
                       Self.sample("heartRate", from: 7_200, to: 7_260)].sorted(by: HealthSample.exportOrder)
        let span = try #require(ExportModel.dataSpan(of: samples))
        #expect(span.start == Self.t0)
        #expect(span.end == Self.t0.addingTimeInterval(36_000))
    }

    /// 跨日：22:00 起的睡眠到次日 07:00，同晚 23:30 又有心率。摘要结束日期是次日，不是心率那天。
    @Test func overnightSleepThenHeartRateEndsNextDay() async throws {
        let utc = TimeZone(identifier: "UTC")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let night = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 22)))
        let sleep = HealthSample(type: "sleepAnalysis", category: "sleep", value: nil, stringValue: "asleepCore",
                                 unit: nil, start: night, end: night.addingTimeInterval(9 * 3600),
                                 source: "Watch", uuid: "S")
        let heart = HealthSample(type: "heartRate", category: "heart", value: 58, stringValue: nil,
                                 unit: "count/min", start: night.addingTimeInterval(5400),
                                 end: night.addingTimeInterval(5400), source: "Watch", uuid: "H")
        let samples = [heart, sleep].sorted(by: HealthSample.exportOrder)
        #expect(samples.last?.uuid == "H", "最后开始的是心率")
        let span = try #require(ExportModel.dataSpan(of: samples))
        #expect(span.start == night)
        #expect(span.end == sleep.end)
        #expect(calendar.component(.day, from: span.end) == 2)

        let artifact = try await ExportModel.produceArtifact(
            samples: samples, device: .init(model: "iPhone", os: "iOS 26.5"),
            range: .init(mode: .incremental, start: nil, end: nil), includeUUID: false, profile: nil,
            replacing: nil, exportedAt: Date(timeIntervalSince1970: 1_800_000_000))
        defer { try? FileManager.default.removeItem(at: artifact.fileURL) }
        #expect(artifact.dataStart == night)
        #expect(artifact.dataEnd == sleep.end)
    }
}
