import Foundation
import Testing
@testable import Exporter

/// 「样本包含 UUID」默认开：没有存储值时为开；旧版本存下的关在升级后一次性改为开，之后存的开 / 关原样保留。
@MainActor
struct UUIDDefaultTests {
    private static let key = "settings.includeUUID"
    private static let migrationKey = "settings.includeUUIDMigration.v1"

    @Test func defaultsToOnWhenNothingIsStored() throws {
        try withDefaults { defaults in
            #expect(defaults.object(forKey: Self.key) == nil)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.includeUUID)
            #expect(settings.makeSettingsDraft().includeUUID, "设置页草稿也显示为开")
            #expect(defaults.object(forKey: Self.key) == nil, "启动读取默认值时不写入存储值")
            #expect(defaults.bool(forKey: Self.migrationKey), "没有存储值也记下已迁移")
            #expect(AppSettings(defaults: defaults).includeUUID)
            #expect(defaults.object(forKey: Self.key) == nil)
        }
    }

    /// 迁移之后存下的值（开或关）原样保留。
    @Test(arguments: [false, true])
    func explicitlyStoredValueIsKept(_ stored: Bool) throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: Self.migrationKey)
            defaults.set(stored, forKey: Self.key)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.includeUUID == stored)
            #expect(defaults.object(forKey: Self.key) as? Bool == stored, "不覆盖已存的值")
            #expect(AppSettings(defaults: defaults).includeUUID == stored)
        }
    }

    /// 旧版本存下的关（没有迁移标记）：升级后首次启动改为开并记标记；第二次启动不再迁移。
    @Test func upgradeFromStoredOffTurnsOnOnce() throws {
        try withDefaults { defaults in
            defaults.set(false, forKey: Self.key)
            #expect(defaults.object(forKey: Self.migrationKey) == nil)

            let upgraded = AppSettings(defaults: defaults)
            #expect(upgraded.includeUUID)
            #expect(defaults.object(forKey: Self.key) as? Bool == true)
            #expect(defaults.bool(forKey: Self.migrationKey))

            // 迁移后用户关掉：重启（同一存储的新实例）不再迁移，保持关。
            upgraded.includeUUID = false
            let relaunched = AppSettings(defaults: defaults)
            #expect(!relaunched.includeUUID)
            #expect(!AppSettings(defaults: defaults).includeUUID, "之后每次启动都保持关")
            #expect(defaults.object(forKey: Self.key) as? Bool == false)
        }
    }

    /// 已是开、没有标记：不改值，只记标记。
    @Test func upgradeFromStoredOnOnlyMarksMigrated() throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: Self.key)
            #expect(AppSettings(defaults: defaults).includeUUID)
            #expect(defaults.object(forKey: Self.key) as? Bool == true)
            #expect(defaults.bool(forKey: Self.migrationKey))
        }
    }

    /// 后台启动：与前台一样先构造设置，再由 BackgroundDelivery 读取推送配置——读到的是迁移后的值。
    @Test func backgroundLaunchReadsTheMigratedValue() throws {
        try withDefaults { defaults in
            defaults.set(false, forKey: Self.key)
            defaults.set(true, forKey: "settings.backgroundPushEnabled")
            defaults.set(["stepCount"], forKey: "settings.selectedMetrics")
            let settings = AppSettings(defaults: defaults)
            #expect(settings.applyEndpointDraftSynchronously(.init(endpoint: "https://receiver.example.test/hook",
                                                                    backupEndpoint: "", authorizationHeader: "")))
            let configuration = BackgroundDelivery(settings: settings, health: HealthKitManager()).currentConfiguration()
            #expect(configuration?.includeUUID == true)
            #expect(defaults.bool(forKey: Self.migrationKey))
        }
    }

    @Test func toggleCanStillBeTurnedOffAndStaysOff() throws {
        try withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.includeUUID = false
            #expect(defaults.object(forKey: Self.key) as? Bool == false)
            #expect(!AppSettings(defaults: defaults).includeUUID)
        }
    }

    /// 默认设置下手动导出的文件和后台推送的负载都带末尾的 uuid 列（v3 既有的可选列，其余格式不变）。
    @Test func exportsWithDefaultSettingsCarryTheUUIDColumn() async throws {
        let suite = "UUIDDefaultTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = HealthSample(type: "stepCount", category: "activity", value: 42, stringValue: nil, unit: "count",
                                  start: start, end: start.addingTimeInterval(60), source: "iPhone",
                                  uuid: "AAAAAAAA-0000-0000-0000-000000000001")
        let device = ExportDocument.DeviceInfo(model: "iPhone", os: "iOS 26.5")
        let column = "\"columns\": [\"start\", \"durationSec\", \"value\", \"source\", \"uuid\"]"

        // 手动导出：与 ExportModel 的快照一样取 settings.includeUUID。
        let artifact = try await ExportModel.produceArtifact(samples: [sample], device: device,
                                                             range: .init(mode: .incremental, start: nil, end: nil),
                                                             includeUUID: settings.includeUUID, profile: nil,
                                                             replacing: nil)
        defer { try? FileManager.default.removeItem(at: artifact.fileURL) }
        let manual = try String(contentsOf: artifact.fileURL, encoding: .utf8)
        #expect(manual.contains("\"schemaVersion\": 3"))
        #expect(manual.contains(column))
        #expect(manual.contains("\"AAAAAAAA-0000-0000-0000-000000000001\"]"))

        // 后台推送：配置取自同一设置。
        settings.selectedMetrics = [try #require(HealthMetric(rawValue: "stepCount"))]
        #expect(settings.applyEndpointDraftSynchronously(.init(endpoint: "https://receiver.example.test/hook",
                                                                backupEndpoint: "", authorizationHeader: "")))
        settings.backgroundPushEnabled = true
        let configuration = try #require(BackgroundDelivery(settings: settings, health: HealthKitManager())
            .currentConfiguration())
        #expect(configuration.includeUUID)
        let background = String(decoding: JSONExporter.encode(ExportDocument(
            samples: [sample], device: device, range: .init(mode: .incremental, start: nil, end: nil),
            includeUUID: configuration.includeUUID)), as: UTF8.self)
        #expect(background.contains(column))
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "UUIDDefaultTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
