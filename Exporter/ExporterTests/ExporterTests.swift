//
//  ExporterTests.swift
//  ExporterTests
//
//  覆盖：目录完整性、HK 类型/单位映射兼容性、category 值名称表、
//  JSONExporter / ExportDocument（schema v3）序列化格式锁定。
//

import Testing
import Foundation
import HealthKit
@testable import Exporter

// MARK: - 目录与 HK 映射

struct CatalogTests {

    @Test func catalogIsCompleteAndUnique() throws {
        let metrics = HealthMetric.registered
        #expect(metrics.count == 197)
        #expect(Set(metrics.map(\.rawValue)).count == metrics.count)
        // 每项都有中文显示名
        #expect(metrics.allSatisfy { !$0.displayName.isEmpty })
        // 旧版四指标的 rawValue 不变（anchor / 设置持久化兼容）
        for legacy in ["stepCount", "activeEnergyBurned", "heartRate", "sleepAnalysis"] {
            #expect(HealthMetric(rawValue: legacy) != nil)
        }
        // 形态计数：120 quantity + 69 category + 8 特殊
        #expect(metrics.count { $0.kind == .quantity } == 120)
        #expect(metrics.count { $0.kind == .category } == 69)
    }

    @Test func everyMetricResolvesToSampleType() throws {
        // 标识符拼写（含 VO2Max / UVExposure / GAD7 等特例）全量校验
        for metric in HealthMetric.registered {
            #expect(metric.sampleType != nil, "无法解析 HK 类型：\(metric.rawValue)")
        }
    }

    @Test func everyQuantityUnitIsCompatible() throws {
        for metric in HealthMetric.registered where metric.kind == .quantity {
            let unit = try #require(metric.hkUnit, "缺单位映射：\(metric.rawValue)")
            let type = try #require(metric.sampleType as? HKQuantityType, "\(metric.rawValue)")
            #expect(type.is(compatibleWith: unit), "单位不兼容：\(metric.rawValue) ← \(unit)")
        }
    }

    @Test func categoryValueNames() throws {
        func metric(_ raw: String) -> HealthMetric { HealthMetric(rawValue: raw)! }
        // 睡眠阶段
        #expect(HealthKitManager.categoryValueName(metric: metric("sleepAnalysis"), rawValue: 3) == "asleepCore")
        // 症状 severity
        #expect(HealthKitManager.categoryValueName(metric: metric("headache"), rawValue: 2) == "mild")
        #expect(HealthKitManager.categoryValueName(metric: metric("fever"), rawValue: 4) == "severe")
        // 事件型 notApplicable → occurred
        #expect(HealthKitManager.categoryValueName(metric: metric("mindfulSession"), rawValue: 0) == "occurred")
        // 已知枚举
        #expect(HealthKitManager.categoryValueName(metric: metric("menstrualFlow"), rawValue: 2) == "light")
        #expect(HealthKitManager.categoryValueName(metric: metric("appleStandHour"), rawValue: 0) == "stood")
        #expect(HealthKitManager.categoryValueName(metric: metric("ovulationTestResult"), rawValue: 2) == "luteinizingHormoneSurge")
        // 越界回退
        #expect(HealthKitManager.categoryValueName(metric: metric("menstrualFlow"), rawValue: 99) == "value99")
    }

    @Test func perObjectAuthTypesProbeSafely() async throws {
        // 视力处方/用药记录走逐对象授权：未授权时探测必须安静返回 nil，
        // 且不得触发 HealthKit 的 NSException（曾导致启动即崩）。
        let manager = await MainActor.run { HealthKitManager() }
        for raw in ["visionPrescription", "medicationDoseEvent"] {
            let metric = try #require(HealthMetric(rawValue: raw))
            _ = await manager.probeLatest(metric)
        }
    }

    @Test func perObjectPanelNames() {
        #expect(HealthKitManager.perObjectDisplayName(HKObjectType.userAnnotatedMedicationType()) == "用药记录")
        #expect(HealthKitManager.perObjectDisplayName(HKObjectType.visionPrescriptionType()) == "验光处方")
    }

    @Test func perObjectAuthTypesExcludedFromStandardReadSet() throws {
        // 守门测试：视力处方 / 用药剂量事件绝对不允许进入标准授权读集合。
        // 放进 requestAuthorization 或 getRequestStatusForAuthorization 的读集合
        // 会让 HealthKit 抛 NSException（启动即崩，Project.md §13 记录在案）。
        let standardTypes = HealthKitManager.standardReadTypes(for: HealthMetric.registered)
        // 两个类型构造器在本 SDK 返回非可选，直接赋值（避免冗余 #require 警告）。
        let vision = HKObjectType.visionPrescriptionType()
        let medication = HKObjectType.medicationDoseEventType()
        #expect(!standardTypes.contains(vision), "视力处方不得进入标准授权读集合")
        #expect(!standardTypes.contains(medication), "用药剂量事件不得进入标准授权读集合")

        // 判定函数本身必须精准：两类逐对象类型命中，普通类型不错判。
        let visionMetric = try #require(HealthMetric(rawValue: "visionPrescription"))
        let medicationMetric = try #require(HealthMetric(rawValue: "medicationDoseEvent"))
        #expect(HealthKitManager.isPerObjectAuthorized(visionMetric))
        #expect(HealthKitManager.isPerObjectAuthorized(medicationMetric))
        for raw in ["stepCount", "heartRate", "sleepAnalysis"] {
            let metric = try #require(HealthMetric(rawValue: raw))
            #expect(!HealthKitManager.isPerObjectAuthorized(metric))
        }
    }

    @Test func workoutActivityNames() throws {
        #expect(HealthKitManager.workoutActivityName(.running) == "running")
        #expect(HealthKitManager.workoutActivityName(.traditionalStrengthTraining) == "traditionalStrengthTraining")
        // 已废弃 case 经 rawValue 回退表
        #expect(HealthKitManager.workoutActivityName(HKWorkoutActivityType(rawValue: 14)!) == "dance")
    }
}

// MARK: - 序列化（schema v3）

struct ExporterTests {

    /// 固定输入构造样本，便于做稳定断言。
    private func makeSamples() -> [HealthSample] {
        let start = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
        let steps = HealthSample(type: "stepCount", category: "activity",
                                 value: 1234, stringValue: nil, unit: "count",
                                 start: start, end: start.addingTimeInterval(600),
                                 source: "Apple Watch",
                                 uuid: "11111111-1111-1111-1111-111111111111")
        let heart = HealthSample(type: "heartRate", category: "heart",
                                 value: 73.5, stringValue: nil, unit: "count/min",
                                 start: start.addingTimeInterval(60),
                                 end: start.addingTimeInterval(60),
                                 source: "Apple Watch",
                                 uuid: "33333333-3333-3333-3333-333333333333")
        let sleep = HealthSample(type: "sleepAnalysis", category: "sleep",
                                 value: nil, stringValue: "asleepCore", unit: nil,
                                 start: start, end: start.addingTimeInterval(3600),
                                 source: "iPhone",
                                 uuid: "22222222-2222-2222-2222-222222222222")
        return [steps, heart, sleep]
    }

    /// 特殊类型样本：体能训练（extra 含 null）与心境（嵌套字符串数组）。
    private func makeSpecialSamples() -> [HealthSample] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let workout = HealthSample(type: "workout", category: "workout",
                                   value: nil, stringValue: "running", unit: nil,
                                   start: start, end: start.addingTimeInterval(1800),
                                   source: "Apple Watch",
                                   uuid: "44444444-4444-4444-4444-444444444444",
                                   extra: [.number(320), .null])
        let mood = HealthSample(type: "stateOfMind", category: "mindfulness",
                                value: 0.5, stringValue: nil, unit: nil,
                                start: start, end: start,
                                source: "iPhone",
                                uuid: "55555555-5555-5555-5555-555555555555",
                                extra: [.string("momentaryEmotion"), .string("pleasant"),
                                        .array([.string("happy"), .string("calm")]),
                                        .array([.string("fitness")])])
        return [workout, mood]
    }

    private func makeDocument(samples: [HealthSample]? = nil,
                              includeUUID: Bool = false,
                              profile: ExportProfile? = nil) -> ExportDocument {
        ExportDocument(samples: samples ?? makeSamples(),
                       device: .init(model: "iPhone", os: "iOS 26.5"),
                       range: .init(mode: .incremental, start: nil, end: nil),
                       includeUUID: includeUUID,
                       profile: profile,
                       exportedAt: Date(timeIntervalSince1970: 1_700_003_600))
    }

    @Test func encodesV3Structure() throws {
        let json = JSONExporter.string(makeDocument())

        #expect(json.contains("\"schemaVersion\": 3"))
        #expect(json.contains("\"sources\": [\"Apple Watch\", \"iPhone\"]"))
        #expect(json.contains("\"stepCount\": {"))
        #expect(json.contains("\"unit\": \"count/min\""))
        #expect(json.contains("\"columns\": [\"start\", \"durationSec\", \"value\", \"source\"]"))
        #expect(json.contains("2023-11-14T22:13:20Z"))
        // 普通样本不含 profile、不含 null
        #expect(!json.contains("\"profile\""))
        #expect(!json.contains("null"))
    }

    @Test func rowsAreCompactSingleLines() throws {
        let json = JSONExporter.string(makeDocument())
        #expect(json.contains("[\"2023-11-14T22:13:20Z\", 600, 1234, 0]"))      // 整数值不带 .0
        #expect(json.contains("[\"2023-11-14T22:14:20Z\", 0, 73.5, 0]"))        // 瞬时样本时长 0
        #expect(json.contains("[\"2023-11-14T22:13:20Z\", 3600, \"asleepCore\", 1]"))
        #expect(!json.contains("1234.0"))
    }

    @Test func specialGroupsCarryExtraColumns() throws {
        let json = JSONExporter.string(makeDocument(samples: makeSpecialSamples()))

        // 体能训练：附加列 + 缺测 null 占位
        #expect(json.contains("\"columns\": [\"start\", \"durationSec\", \"value\", \"source\", \"kcal\", \"distanceKm\"]"))
        #expect(json.contains("[\"2023-11-14T22:13:20Z\", 1800, \"running\", 0, 320, null]"))
        // 心境：嵌套数组保持单行紧凑
        #expect(json.contains("\"columns\": [\"start\", \"durationSec\", \"value\", \"source\", \"kind\", \"classification\", \"labels\", \"associations\"]"))
        #expect(json.contains("0.5, 1, \"momentaryEmotion\", \"pleasant\", [\"happy\", \"calm\"], [\"fitness\"]]"))

        let data = JSONExporter.encode(makeDocument(samples: makeSpecialSamples()))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let metrics = try #require(root["metrics"] as? [String: Any])
        let workout = try #require(metrics["workout"] as? [String: Any])
        let rows = try #require(workout["rows"] as? [[Any]])
        #expect(rows.first?.count == 6)
    }

    @Test func profileObjectIsEmittedWhenPresent() throws {
        var profile = ExportProfile()
        profile.dateOfBirth = "1990-01-31"
        profile.biologicalSex = "male"
        let json = JSONExporter.string(makeDocument(profile: profile))
        #expect(json.contains("\"profile\": { \"dateOfBirth\": \"1990-01-31\", \"biologicalSex\": \"male\" }"))

        // 空 profile 省略
        let empty = JSONExporter.string(makeDocument(profile: ExportProfile()))
        #expect(!empty.contains("\"profile\""))
    }

    @Test func parsesAsValidJSON() throws {
        let data = JSONExporter.encode(makeDocument())
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(root["schemaVersion"] as? Int == 3)
        let metrics = try #require(root["metrics"] as? [String: Any])
        #expect(metrics.count == 3)
        let sleep = try #require(metrics["sleepAnalysis"] as? [String: Any])
        #expect(sleep["count"] as? Int == 1)
        #expect(sleep["unit"] == nil)   // category 指标省略 unit
        let rows = try #require(sleep["rows"] as? [[Any]])
        #expect(rows.first?.count == 4)
    }

    @Test func uuidToggleAppendsColumn() throws {
        let withUUID = JSONExporter.string(makeDocument(includeUUID: true))
        #expect(withUUID.contains("\"columns\": [\"start\", \"durationSec\", \"value\", \"source\", \"uuid\"]"))
        #expect(withUUID.contains("\"11111111-1111-1111-1111-111111111111\"]"))

        let withoutUUID = JSONExporter.string(makeDocument(includeUUID: false))
        #expect(!withoutUUID.contains("uuid"))
        #expect(!withoutUUID.contains("11111111"))
    }

    @Test func rangeModeCarriesStartEnd() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let document = ExportDocument(samples: [],
                                      device: .init(model: "iPhone", os: "iOS 26.5"),
                                      range: .init(mode: .range, start: start,
                                                   end: start.addingTimeInterval(86_400)),
                                      includeUUID: false)
        let json = JSONExporter.string(document)
        #expect(json.contains("\"mode\": \"range\""))
        #expect(json.contains("\"start\": \"2023-11-14T22:13:20Z\""))
        #expect(json.contains("\"metrics\": {}"))

        let data = JSONExporter.encode(document)
        #expect(throws: Never.self) { try JSONSerialization.jsonObject(with: data) }
    }

    @Test func deduplicatesSourcesAndOrdersGroups() throws {
        let document = makeDocument()
        #expect(document.sources == ["Apple Watch", "iPhone"])
        // 组按 HealthMetric.registered 顺序输出（activity → heart → sleep）
        #expect(document.groups.map(\.type) == ["stepCount", "heartRate", "sleepAnalysis"])
    }
}

// MARK: - 稳健性（加载夹紧 / 导出入口重入）

/// 隔离 UserDefaults suite 的辅助：每个用例独立 suite，结束即清理，不污染真实设置。
@MainActor
private func makeIsolatedSettings(storedThreshold: Int?) -> AppSettings {
    let name = "test.exporter.robustness.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: name)!   // 测试专用 suite，名字合法必非 nil
    suite.removePersistentDomain(forName: name)  // 先清一次，保证从空白开始
    defer { suite.removePersistentDomain(forName: name) }
    if let storedThreshold {
        suite.set(storedThreshold, forKey: "settings.thresholdDays")
    }
    return AppSettings(defaults: suite)
}

/// 没有任何进度的 anchor 存储（独立前缀），让测试不受宿主 App 已保存进度的影响。
private func emptyAnchorStore() -> AnchorStore {
    AnchorStore(keyPrefix: "test.noProgress.\(UUID().uuidString)")
}

@MainActor
struct RobustnessTests {

    /// R2：加载端夹紧到与设置界面一致的 1...30。
    @Test func thresholdClampedToUIRangeOnLoad() {
        // 缺值 → 默认 3
        #expect(makeIsolatedSettings(storedThreshold: nil).largeExportThresholdDays == 3)
        // 越界下限：0 / 负数 / Int.min → 夹到 1
        #expect(makeIsolatedSettings(storedThreshold: 0).largeExportThresholdDays == 1)
        #expect(makeIsolatedSettings(storedThreshold: -5).largeExportThresholdDays == 1)
        #expect(makeIsolatedSettings(storedThreshold: Int.min).largeExportThresholdDays == 1)
        // 越界上限：31 / 365 / Int.max → 夹到 30（界面 Stepper 上限）
        #expect(makeIsolatedSettings(storedThreshold: 31).largeExportThresholdDays == 30)
        #expect(makeIsolatedSettings(storedThreshold: 365).largeExportThresholdDays == 30)
        #expect(makeIsolatedSettings(storedThreshold: Int.max).largeExportThresholdDays == 30)
        // 合法值原样保留
        #expect(makeIsolatedSettings(storedThreshold: 1).largeExportThresholdDays == 1)
        #expect(makeIsolatedSettings(storedThreshold: 3).largeExportThresholdDays == 3)
        #expect(makeIsolatedSettings(storedThreshold: 30).largeExportThresholdDays == 30)
    }

    /// 首次授权流程进行中（含面板间隙）连点：不再发起普通授权或补开，也不弹说明。
    @Test func authorizationTapsIgnoredWhileAuthorizing() async {
        let model = ExportModel(settings: makeIsolatedSettings(storedThreshold: nil), health: HealthKitManager())
        final class Gate { var release: CheckedContinuation<Void, Never>? }
        let gate = Gate()
        let first = Task {
            await model.runAuthorization {
                await withCheckedContinuation { gate.release = $0 }
            }
        }
        for _ in 0..<200 where gate.release == nil { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.isAuthorizing)

        model.handleAuthorizationTap()
        #expect(!model.showAuthFlowNotice && !model.showAuthSettingsAlert)
        #expect(await model.runAuthorization { Issue.record("不应执行第二轮授权") } == false)
        // 两个真实入口都被同一个忙状态拦下（若未拦截，会去请求 HealthKit 并清空 errorMessage）。
        model.errorMessage = "marker"
        await model.proceedAuthorization()
        await model.requestPerObjectAuthorizationAgain()
        #expect(model.errorMessage == "marker")

        gate.release?.resume()
        #expect(await first.value)
        #expect(!model.isAuthorizing)
    }

    /// R1（条件一）：导出执行中（isWorking）再次 startExport 必须被拒绝。
    /// 可观测断言：估算弹层从未出现（若未被拦截，全历史路径会同步进入 presentConfirm）。
    @Test func startExportRejectedWhileExportRunning() {
        let settings = makeIsolatedSettings(storedThreshold: nil)
        let model = ExportModel(settings: settings, health: HealthKitManager(anchorStore: emptyAnchorStore()))
        #expect(model.canRead)   // 默认全选，保证走全历史 → presentConfirm 路径
        model.isWorking = true
        model.startExport()
        #expect(model.confirm == nil, "isWorking 时 startExport 不应进入估算流程")
    }

    /// R1（条件二）：估算进行中（确认弹层在显示）再次 startExport 必须被拒绝，
    /// 不得取消并重启估算。用带标记的快照检测是否被 presentConfirm 覆盖。
    @Test func startExportRejectedWhileEstimating() {
        let settings = makeIsolatedSettings(storedThreshold: nil)
        let model = ExportModel(settings: settings, health: HealthKitManager())
        #expect(model.canRead)
        // 伪造估算中的弹层快照：字段值与 presentConfirm 会产生的真实值不同，
        // 若重入发生会被覆盖为真实 spanText / recentDays=3。
        model.confirm = ExportModel.LargeExportConfirm(
            spanText: "估算快照标记", estimatedCount: nil, recentDays: 30)
        model.startExport()
        #expect(model.confirm?.spanText == "估算快照标记", "估算中再次 startExport 不应重启估算")
        #expect(model.confirm?.recentDays == 30)
    }

    /// R1（恢复路径）：取消估算后可重新开始（confirm 归 nil 后守护不再拦截）。
    @Test func startExportAllowedAgainAfterCancel() {
        let settings = makeIsolatedSettings(storedThreshold: nil)
        let model = ExportModel(settings: settings, health: HealthKitManager())
        #expect(model.canRead)
        model.confirm = ExportModel.LargeExportConfirm(
            spanText: "估算快照标记", estimatedCount: nil, recentDays: 30)
        model.confirmCancel()
        #expect(model.confirm == nil)
        model.isWorking = false
        // 缩小指标集到两项：真正走一次 presentConfirm 的估算路径时，
        // 避免在测试环境里对全量 197 项发起真 HealthKit 查询。
        model.settings.selectedMetrics = Set(["stepCount", "heartRate"].compactMap(HealthMetric.init(rawValue:)))
        // 取消后再点：应能重新进入估算流程（同步置入新弹层）。
        model.startExport()
        #expect(model.confirm != nil, "取消估算后应允许重新开始")
        #expect(model.confirm?.spanText != "估算快照标记")
        model.confirmCancel()   // 清理，避免测试遗留进行中的估算任务
    }
}

// MARK: - 小修一批：https / 设置快照 / 唯一临时文件

@MainActor
struct SmallFixTests {
    @Test func senderAcceptsOnlyHTTPSWithHost() {
        #expect(HTTPSender.validatedURL("https://example.com/api") != nil)
        #expect(HTTPSender.validatedURL("HTTPS://example.com") != nil)
        #expect(HTTPSender.validatedURL("http://example.com") == nil)
        #expect(HTTPSender.validatedURL("ftp://example.com") == nil)
        #expect(HTTPSender.validatedURL("https://") == nil)
        #expect(HTTPSender.validatedURL("example.com") == nil)
        #expect(HTTPSender.validatedURL("javascript:alert(1)") == nil)
    }

    @Test func senderRejectsHTTPBeforeNetwork() async {
        let sender = HTTPSender(endpoint: "http://example.com/x", authorizationHeader: "Bearer t")
        do {
            try await sender.send(Data())
            Issue.record("http endpoint 应被拒绝")
        } catch let e as SenderError {
            guard case .insecureScheme = e else { Issue.record("错误类型不对：\(e)"); return }
        } catch { Issue.record("意外错误：\(error)") }
    }

    @Test func recentOnlySnapshotLabelsRangeMatchingQuery() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let orig = ExportModel.ExportSnapshot(mode: .incremental, rangeStart: .distantPast,
                                              rangeEnd: .distantPast, includeUUID: true, thresholdDays: 7)
        let r = ExportModel.recentSnapshot(from: orig, now: now)
        #expect(r.mode == .range)
        #expect(r.rangeEnd == now)
        #expect(r.rangeStart == now.addingTimeInterval(-7 * 86_400))
        #expect(r.includeUUID)
    }

    @Test func redirectsNeverFollowed() {
        #expect(!NoRedirectDelegate.shouldFollow(to: URL(string: "https://other.example/x")))
        #expect(!NoRedirectDelegate.shouldFollow(to: URL(string: "http://a.example/x")))
        #expect(!NoRedirectDelegate.shouldFollow(to: nil))
    }

    /// 跨主机（https→另一个 https）与降级（https→http）重定向：回调必须收到 nil，即不发出后续请求。
    @Test func crossHostRedirectCallbackGetsNil() {
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://a.example/hook")!)
        for target in ["https://b.example/steal", "http://a.example/hook"] {
            let resp = HTTPURLResponse(url: URL(string: "https://a.example/hook")!, statusCode: 307,
                                       httpVersion: nil, headerFields: ["Location": target])!
            var followed: URLRequest? = URLRequest(url: URL(string: "https://sentinel.example")!)
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: resp,
                                newRequest: URLRequest(url: URL(string: target)!)) { followed = $0 }
            #expect(followed == nil, "重定向到 \(target) 不应被跟随")
        }
        session.invalidateAndCancel()
    }

    @Test func confirmSnapshotIsolatedFromLaterSettingChanges() {
        let settings = makeIsolatedSettings(storedThreshold: nil)
        let model = ExportModel(settings: settings, health: HealthKitManager(anchorStore: emptyAnchorStore()))
        #expect(model.canRead)
        settings.mode = .incremental
        settings.lastSyncDate = nil          // 无任何指标进度 → 全部历史 → 弹层
        model.startExport()
        let snap = model.confirmSnapshot
        #expect(snap != nil)
        #expect(snap?.mode == .incremental)
        settings.mode = .range
        settings.includeUUID.toggle()
        #expect(model.confirmSnapshot == snap, "估算期间改设置不应改变快照")
        model.confirmCancel()
        #expect(model.confirmSnapshot == nil)
    }

    @Test func artifactFileNamesUniqueAndOldFileRemovedAfterWrite() async throws {
        let device = ExportDocument.DeviceInfo(model: "t", os: "t")
        let range = ExportDocument.ExportRange(mode: .incremental, start: nil, end: nil)
        let a = try await ExportModel.produceArtifact(samples: [], device: device, range: range,
                                                      includeUUID: false, profile: nil, replacing: nil)
        let b = try await ExportModel.produceArtifact(samples: [], device: device, range: range,
                                                      includeUUID: false, profile: nil, replacing: a.fileURL)
        #expect(a.fileURL != b.fileURL, "同一秒连续导出不应撞名")
        #expect(!FileManager.default.fileExists(atPath: a.fileURL.path), "新文件写成功后应删旧文件")
        #expect(FileManager.default.fileExists(atPath: b.fileURL.path))
        try? FileManager.default.removeItem(at: b.fileURL)
    }
}
