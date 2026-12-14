//
//  StreamedExportTests.swift
//  ExporterTests
//
//  手动导出改为分块写暂存文件后，输出必须与改动前逐字节相同；写入期间取消要删掉暂存文件、保留上一份文件。
//  LegacyJSONExporter / legacySnippet 是 main（cff79d3）里一次性拼整串的原实现的逐字拷贝，只作对照基准。
//

import Foundation
import HealthKit
import Testing
@testable import Exporter

struct StreamedExportTests {
    private static let exportedAt = Date(timeIntervalSince1970: 1_700_003_600)
    private static let device = ExportDocument.DeviceInfo(model: "iPhone", os: "iOS 26.5")

    /// 多字节来源名、需要转义的字符、控制字符、特殊类型附加列、整数/小数/非有限数，且总量远超 64 KB。
    private static func richSamples(count: Int) -> [HealthSample] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let sources = ["Apple Watch", "张三的 iPhone", "Ünïcødé ⌚️🏃‍♀️", "quote\"back\\slash", "tab\tnew\nline\u{01}"]
        var samples: [HealthSample] = []
        for index in 0..<count {
            let start = base.addingTimeInterval(Double(index) * 37)
            let source = sources[index % sources.count]
            switch index % 5 {
            case 0:
                samples.append(HealthSample(type: "heartRate", category: "heart", value: 60 + Double(index % 50) / 3,
                                            stringValue: nil, unit: "count/min", start: start, end: start,
                                            source: source, uuid: "hr-\(index)"))
            case 1:
                samples.append(HealthSample(type: "stepCount", category: "activity", value: Double(index),
                                            stringValue: nil, unit: "count", start: start,
                                            end: start.addingTimeInterval(59.6), source: source, uuid: "st-\(index)"))
            case 2:
                samples.append(HealthSample(type: "sleepAnalysis", category: "sleep", value: nil,
                                            stringValue: index % 2 == 0 ? "asleepCore" : "醒着 \"awake\"", unit: nil,
                                            start: start, end: start.addingTimeInterval(1800), source: source,
                                            uuid: "sl-\(index)"))
            case 3:
                samples.append(HealthSample(type: "workout", category: "workout", value: nil, stringValue: "running",
                                            unit: nil, start: start, end: start.addingTimeInterval(1200),
                                            source: source, uuid: "wo-\(index)",
                                            extra: [.number(Double(index) * 1.5), index % 2 == 0 ? .null : .number(.infinity)]))
            default:
                samples.append(HealthSample(type: "stateOfMind", category: "mindfulness", value: -0.25,
                                            stringValue: nil, unit: nil, start: start, end: start, source: source,
                                            uuid: "sm-\(index)",
                                            extra: [.string("dailyMood"), .string("unpleasant"),
                                                    .array([.string("焦虑"), .string("tired\n")]), .array([])]))
            }
        }
        return samples.sorted { $0.start < $1.start }
    }

    private static func document(_ samples: [HealthSample], includeUUID: Bool, profile: ExportProfile?) -> ExportDocument {
        ExportDocument(samples: samples, device: device,
                       range: .init(mode: .range, start: Date(timeIntervalSince1970: 1_699_000_000),
                                    end: Date(timeIntervalSince1970: 1_701_000_000)),
                       includeUUID: includeUUID, profile: profile, exportedAt: exportedAt)
    }

    /// main 中 ExportModel.makeSnippet(from:) 的原实现。
    private static func legacySnippet(_ data: Data) -> (String, Bool) {
        let limit = 64 * 1024
        guard data.count > limit else { return (String(decoding: data, as: UTF8.self), false) }
        var head = data.prefix(limit)
        if let lastNewline = head.lastIndex(of: UInt8(ascii: "\n")) {
            head = head[..<lastNewline]
        }
        return (String(decoding: head, as: UTF8.self), true)
    }

    @Test(arguments: [1, 7, 333, 4096, 64 * 1024, Int.max])
    func chunkedWriteConcatenatesToTheSameText(chunkSize: Int) throws {
        let document = Self.document(Self.richSamples(count: 400), includeUUID: true, profile: nil)
        var chunks: [String] = []
        try JSONExporter.write(document, chunkSize: chunkSize) { chunks.append($0) }
        #expect(chunks.joined() == JSONExporter.string(document))
        #expect(Data(chunks.joined().utf8) == LegacyJSONExporter.encode(document))
        let total = JSONExporter.encode(document).count
        if chunkSize >= total { #expect(chunks.count == 1) }
        if chunkSize < total { #expect(chunks.count > 1) }
        #expect(chunks.dropLast().allSatisfy { $0.utf8.count >= min(chunkSize, total) }, "除最后一块外每块至少 chunkSize 字节")
        #expect(chunks.allSatisfy { !$0.isEmpty })
    }

    @Test(arguments: [false, true])
    func streamedArtifactMatchesLegacyOutputByteForByte(includeUUID: Bool) async throws {
        var profile = ExportProfile()
        profile.dateOfBirth = "1990-01-31"
        profile.biologicalSex = "female"
        let samples = Self.richSamples(count: 6000)
        let artifact = try await ExportModel.produceArtifact(
            samples: samples, device: Self.device,
            range: .init(mode: .range, start: Date(timeIntervalSince1970: 1_699_000_000),
                         end: Date(timeIntervalSince1970: 1_701_000_000)),
            includeUUID: includeUUID, profile: profile, replacing: nil, exportedAt: Self.exportedAt)
        defer { try? FileManager.default.removeItem(at: artifact.fileURL) }

        let expected = LegacyJSONExporter.encode(Self.document(samples, includeUUID: includeUUID, profile: profile))
        let written = try Data(contentsOf: artifact.fileURL)
        #expect(expected.count > 4 * 64 * 1024, "样本量应跨越多个写入块和预览上限")
        #expect(written == expected)
        #expect(artifact.byteCount == expected.count)
        let (snippet, truncated) = Self.legacySnippet(expected)
        #expect(artifact.snippet == snippet)
        #expect(artifact.truncated == truncated)
        #expect(truncated)
        #expect(artifact.sampleCount == samples.count)
        #expect(!FileManager.default.fileExists(atPath: artifact.fileURL.appendingPathExtension("partial").path),
                "暂存文件写完后应改名，不留下 .partial")
    }

    @Test func smallArtifactKeepsWholeSnippetAndLegacyBytes() async throws {
        let samples = Self.richSamples(count: 12)
        let artifact = try await ExportModel.produceArtifact(
            samples: samples, device: Self.device,
            range: .init(mode: .range, start: Date(timeIntervalSince1970: 1_699_000_000),
                         end: Date(timeIntervalSince1970: 1_701_000_000)),
            includeUUID: false, profile: nil, replacing: nil, exportedAt: Self.exportedAt)
        defer { try? FileManager.default.removeItem(at: artifact.fileURL) }
        let expected = LegacyJSONExporter.encode(Self.document(samples, includeUUID: false, profile: nil))
        #expect(try Data(contentsOf: artifact.fileURL) == expected)
        #expect(artifact.snippet == String(decoding: expected, as: UTF8.self))
        #expect(!artifact.truncated)
    }
}

// MARK: - 写入期间取消

/// 第一次写完一块时记下暂存文件并停住，等测试取消后再放行。
/// 停住会占住写文件的线程：测试用 defer 保证放行，open() 可重复调用；停住也有 60 秒上限。
private final class ChunkGate: @unchecked Sendable {
    private struct TimedOut: Error {}

    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var opened = false
    private var _partialURL: URL?
    private var _partialExisted = false
    private var _calls = 0

    var partialURL: URL? { lock.withLock { _partialURL } }
    var partialExisted: Bool { lock.withLock { _partialExisted } }
    var calls: Int { lock.withLock { _calls } }

    func afterChunk(_ url: URL) {
        let first = lock.withLock { () -> Bool in
            _calls += 1
            guard _calls == 1 else { return false }
            _partialURL = url
            _partialExisted = FileManager.default.fileExists(atPath: url.path)
            return true
        }
        if first { _ = release.wait(timeout: .now() + 60) }
    }

    /// 放行；可重复调用（显式放行 + defer 兜底），只放行一次。
    func open() {
        let first = lock.withLock { () -> Bool in
            defer { opened = true }
            return !opened
        }
        if first { release.signal() }
    }

    func untilFirstChunk(timeout: Duration = .seconds(60),
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while calls == 0 {
            guard ContinuousClock.now < deadline else {
                Issue.record("\(timeout) 内没有写完第一块", sourceLocation: sourceLocation)
                throw TimedOut()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Suite(.timeLimit(.minutes(2)))
struct StreamedExportCancellationTests {
    @Test func cancellingProduceArtifactMidWriteRemovesThePartialFile() async throws {
        let gate = ChunkGate()
        defer { gate.open() }
        let samples = (0..<6000).map { index in
            HealthSample(type: "heartRate", category: "heart", value: 60 + Double(index % 40), stringValue: nil,
                         unit: "count/min", start: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                         end: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                         source: "Apple Watch", uuid: "hr-\(index)")
        }
        let task = Task {
            try await ExportModel.produceArtifact(
                samples: samples, device: .init(model: "iPhone", os: "iOS 26.5"),
                range: .init(mode: .incremental, start: nil, end: nil),
                includeUUID: true, profile: nil, replacing: nil,
                afterChunk: { gate.afterChunk($0) })
        }
        try await gate.untilFirstChunk()
        task.cancel()
        gate.open()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        let partial = try #require(gate.partialURL)
        #expect(gate.partialExisted, "第一块写完时暂存文件应存在")
        #expect(gate.calls == 1, "取消后不再写下一块")
        #expect(!FileManager.default.fileExists(atPath: partial.path), "取消后删除 .partial")
        #expect(!FileManager.default.fileExists(atPath: partial.deletingPathExtension().path), "不生成正式文件")
    }

    /// 接 PR3 的取消读取：生成文件期间点「取消」→ 删除暂存文件、保留上一份文件、不提交进度、不改上次同步。
    @MainActor
    @Test func cancelReadingDuringFileWriteKeepsPreviousFileAndProgress() async throws {
        let suite = "test.exporter.streamedCancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        let anchors = AnchorStore(defaults: defaults)
        let settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = [heart]
        settings.mode = .incremental
        settings.largeExportThresholdDays = 3
        anchors.save(HKQueryAnchor(fromValue: 7), for: heart, readAt: Date().addingTimeInterval(-3600))

        let type = HKQuantityType(.heartRate)
        let unit = HKUnit.count().unitDivided(by: .minute())
        let now = Date()
        let raw: [HKSample] = (0..<3000).map { index in
            let date = now.addingTimeInterval(-Double(index))
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: 60), start: date, end: date)
        }
        let fake = FakeQueryEngine { _ in .samples(raw) }
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor"),
                                      queryEngine: fake.engine)
        let model = ExportModel(settings: settings, health: health)
        model.readProfileOverride = { ExportProfile() }
        defer { if let url = model.exportFileURL { try? FileManager.default.removeItem(at: url) } }

        func waitIdle() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while model.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!model.isWorking)
        }

        // 第一次正常导出：得到上一份文件和进度。
        model.startExport()
        try await waitIdle()
        let firstFile = try #require(model.exportFileURL)
        #expect(model.showPreview)
        let progress = anchors.progressDate(for: heart)
        let lastSync = settings.lastSyncDate
        #expect(progress != nil && lastSync != nil)
        model.showPreview = false

        // 第二次在写第一块后取消。
        let gate = ChunkGate()
        defer { gate.open() }
        model.afterArtifactChunk = { gate.afterChunk($0) }
        model.startExport()
        try await gate.untilFirstChunk()
        #expect(model.isReading)
        model.cancelReading()
        gate.open()
        try await waitIdle()

        let partial = try #require(gate.partialURL)
        #expect(gate.partialExisted)
        #expect(!FileManager.default.fileExists(atPath: partial.path), "取消后删除 .partial")
        #expect(!FileManager.default.fileExists(atPath: partial.deletingPathExtension().path), "不生成新文件")
        #expect(model.exportFileURL == firstFile)
        #expect(FileManager.default.fileExists(atPath: firstFile.path), "上一份文件仍可分享")
        #expect(model.statusMessage == "已取消读取，没有生成文件。")
        #expect(model.errorMessage == nil)
        #expect(!model.showPreview)
        #expect(anchors.progressDate(for: heart) == progress, "不提交进度")
        #expect(settings.lastSyncDate == lastSync)
    }
}

// MARK: - 写盘 / 改名失败

/// 记下暂存文件，并在第一块写完后按需注入失败。
final class ChunkFault: @unchecked Sendable {
    enum Kind: CaseIterable { case writeFails, renameFails }
    struct Injected: Error {}

    private let lock = NSLock()
    private let kind: Kind
    private var _partialURL: URL?
    private var _partialHadBytes = false

    init(_ kind: Kind) { self.kind = kind }

    var partialURL: URL? { lock.withLock { _partialURL } }
    var partialHadBytes: Bool { lock.withLock { _partialHadBytes } }

    func afterChunk(_ url: URL) throws {
        let first = lock.withLock { () -> Bool in
            guard _partialURL == nil else { return false }
            _partialURL = url
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            _partialHadBytes = size > 0
            return true
        }
        guard first else { return }
        switch kind {
        case .writeFails:
            // 第一块已写进暂存文件后写盘出错（同一 catch 路径）。
            throw Injected()
        case .renameFails:
            // 正式文件名被占用：写完后改名失败。
            try FileManager.default.createDirectory(at: url.deletingPathExtension(), withIntermediateDirectories: false)
        }
    }
}

struct StreamedExportFailureTests {
    /// 中途写盘失败或改名失败：显示错误、删除暂存文件、不生成新文件、保留上一份文件和全部摘要、不提交进度。
    @MainActor
    @Test(arguments: ChunkFault.Kind.allCases)
    func writeOrRenameFailureKeepsPreviousFileAndProgress(kind: ChunkFault.Kind) async throws {
        let suite = "test.exporter.streamedFault.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        let anchors = AnchorStore(defaults: defaults)
        let settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = [heart]
        settings.mode = .incremental
        settings.largeExportThresholdDays = 3
        anchors.save(HKQueryAnchor(fromValue: 7), for: heart, readAt: Date().addingTimeInterval(-3600))

        let type = HKQuantityType(.heartRate)
        let unit = HKUnit.count().unitDivided(by: .minute())
        let now = Date()
        let raw: [HKSample] = (0..<3000).map { index in
            let date = now.addingTimeInterval(-Double(index))
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: 60), start: date, end: date)
        }
        let fake = FakeQueryEngine { _ in .samples(raw) }
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: defaults, keyPrefix: "backgroundAnchor"),
                                      queryEngine: fake.engine)
        let model = ExportModel(settings: settings, health: health)
        model.readProfileOverride = { ExportProfile() }
        defer { if let url = model.exportFileURL { try? FileManager.default.removeItem(at: url) } }

        func waitIdle() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while model.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!model.isWorking)
        }

        model.startExport()
        try await waitIdle()
        let firstFile = try #require(model.exportFileURL)
        let firstBytes = try Data(contentsOf: firstFile)
        let byteCount = model.exportByteCount
        let sampleCount = model.sampleCount
        let snippet = model.previewSnippet
        let progress = anchors.progressDate(for: heart)
        let lastSync = settings.lastSyncDate
        #expect(progress != nil && lastSync != nil)
        model.showPreview = false

        let fault = ChunkFault(kind)
        model.afterArtifactChunk = { try fault.afterChunk($0) }
        model.startExport()
        try await waitIdle()

        let partial = try #require(fault.partialURL)
        let target = partial.deletingPathExtension()
        defer { try? FileManager.default.removeItem(at: target) }
        #expect(fault.partialHadBytes, "失败前暂存文件已有内容")
        #expect(!FileManager.default.fileExists(atPath: partial.path), "失败后删除 .partial")
        var isDirectory: ObjCBool = false
        let targetExists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
        #expect(kind == .renameFails ? (targetExists && isDirectory.boolValue) : !targetExists, "没有生成新的导出文件")
        #expect(model.errorMessage != nil)
        #expect(!model.showPreview)
        #expect(model.exportFileURL == firstFile)
        #expect(try Data(contentsOf: firstFile) == firstBytes, "上一份文件原样保留")
        #expect(model.exportByteCount == byteCount)
        #expect(model.sampleCount == sampleCount)
        #expect(model.previewSnippet == snippet)
        #expect(anchors.progressDate(for: heart) == progress, "不提交进度")
        #expect(settings.lastSyncDate == lastSync)
    }
}

// MARK: - main（cff79d3）JSONExporter 原实现拷贝，仅作对照

private nonisolated enum LegacyJSONExporter {
    /// ISO8601DateFormatter 线程安全，可跨后台任务共享。
    private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func string(_ document: ExportDocument) -> String {
        let rowCount = document.groups.reduce(0) { $0 + $1.rows.count }
        var out = String()
        out.reserveCapacity(rowCount * 56 + 2048)

        out += "{\n"
        out += "  \"schemaVersion\": \(document.schemaVersion),\n"
        out += "  \"exportedAt\": \(quoted(date: document.exportedAt)),\n"
        out += "  \"device\": { \"model\": \(quoted(document.device.model)), \"os\": \(quoted(document.device.os)) },\n"
        out += "  \"range\": \(rangeObject(document.range)),\n"
        if let profile = document.profile {
            let fields = profile.fields.map { "\(quoted($0.key)): \(quoted($0.value))" }
            out += "  \"profile\": { \(fields.joined(separator: ", ")) },\n"
        }
        out += "  \"sources\": [\(document.sources.map(quoted).joined(separator: ", "))],\n"
        out += "  \"metrics\": {"

        for (groupIndex, group) in document.groups.enumerated() {
            out += groupIndex == 0 ? "\n" : ",\n"
            append(group, to: &out)
        }
        out += document.groups.isEmpty ? "}\n" : "\n  }\n"
        out += "}\n"
        return out
    }

    static func encode(_ document: ExportDocument) -> Data {
        Data(string(document).utf8)
    }

    // MARK: 组与行

    private static func append(_ group: ExportDocument.MetricGroup, to out: inout String) {
        let includesUUID = group.rows.contains { $0.uuid != nil }
        var columns = ["start", "durationSec", "value", "source"] + group.extraColumns
        if includesUUID { columns.append("uuid") }

        out += "    \(quoted(group.type)): {\n"
        out += "      \"category\": \(quoted(group.category)),\n"
        if let unit = group.unit {
            out += "      \"unit\": \(quoted(unit)),\n"
        }
        out += "      \"count\": \(group.rows.count),\n"
        out += "      \"columns\": [\(columns.map(quoted).joined(separator: ", "))],\n"
        out += "      \"rows\": ["
        for (rowIndex, row) in group.rows.enumerated() {
            out += rowIndex == 0 ? "\n" : ",\n"
            out += "        ["
            out += quoted(date: row.start)
            out += ", \(row.durationSec), "
            switch row.value {
            case .number(let number): out += numberString(number)
            case .string(let string): out += quoted(string)
            }
            out += ", \(row.sourceIndex)"
            for value in row.extra {
                out += ", "
                append(value, to: &out)
            }
            if includesUUID {
                out += ", \(quoted(row.uuid ?? ""))"
            }
            out += "]"
        }
        out += group.rows.isEmpty ? "]\n" : "\n      ]\n"
        out += "    }"
    }

    /// 递归序列化附加列值（嵌套数组保持单行紧凑）。
    private static func append(_ value: JSONValue, to out: inout String) {
        switch value {
        case .number(let number):
            out += numberString(number)
        case .string(let string):
            out += quoted(string)
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += ", " }
                append(item, to: &out)
            }
            out += "]"
        case .null:
            out += "null"
        }
    }

    private static func rangeObject(_ range: ExportDocument.ExportRange) -> String {
        var fields = ["\"mode\": \(quoted(range.mode.rawValue))"]
        if let start = range.start { fields.append("\"start\": \(quoted(date: start))") }
        if let end = range.end { fields.append("\"end\": \(quoted(date: end))") }
        return "{ \(fields.joined(separator: ", ")) }"
    }

    // MARK: 标量

    /// 整数值输出为整数（72 而非 72.0），其余用 Swift 最短往返表示。
    private static func numberString(_ value: Double) -> String {
        guard value.isFinite else { return "null" }   // JSON 无 NaN/Inf；正常数据不会走到
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    private static func quoted(date: Date) -> String {
        "\"\(dateFormatter.string(from: date))\""
    }

    /// JSON 字符串转义（不转义斜杠，等价 .withoutEscapingSlashes）。
    private static func quoted(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"":     out += "\\\""
            case "\\":     out += "\\\\"
            case "\n":     out += "\\n"
            case "\r":     out += "\\r"
            case "\t":     out += "\\t"
            case "\u{00}"..."\u{1F}":
                out += String(format: "\\u%04x", scalar.value)
            default:       out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
