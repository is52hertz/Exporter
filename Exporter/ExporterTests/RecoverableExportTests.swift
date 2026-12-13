//
//  RecoverableExportTests.swift
//  ExporterTests
//
//  11：发送没有成功时保留文件（已导出 ≠ 已送达），限时可从首页重新打开、手动再发，不自动重发；
//  导出文件放专用目录（明确的文件保护），启动清理过期文件，但不动正在使用 / 待恢复的文件。
//  每个用例用独立的目录和 UserDefaults suite，发送全部注入，不联网。
//

import Foundation
import HealthKit
import Testing
import os
@testable import Exporter

/// 可挂起的发送替身：记录每次调用，按需失败 / 成功，或停在上传中等测试放行。
private nonisolated final class ScriptedSender: ExportFileSender, @unchecked Sendable {
    enum Step: Sendable {
        case fail(Error)
        case succeed
        case holdThenSucceed
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var _calls: [URL] = []
    private var _fileExistedDuringCall: [Bool] = []
    private var held: CheckedContinuation<Void, Never>?
    private var _isHolding = false

    init(_ steps: [Step]) { self.steps = steps }

    var calls: [URL] { lock.withLock { _calls } }
    var fileExistedDuringCall: [Bool] { lock.withLock { _fileExistedDuringCall } }
    var isHolding: Bool { lock.withLock { _isHolding } }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = held
            held = nil
            return c
        }
        continuation?.resume()
    }

    func send(fileAt url: URL) async throws -> SendReceipt {
        let step = lock.withLock { () -> Step in
            _calls.append(url)
            return steps.isEmpty ? .succeed : steps.removeFirst()
        }
        switch step {
        case .fail(let error):
            record(url)
            throw error
        case .succeed:
            record(url)
        case .holdThenSucceed:
            await withCheckedContinuation { continuation in
                lock.withLock {
                    held = continuation
                    _isHolding = true
                }
            }
            record(url)
        }
        return SendReceipt(destination: .primary, host: "receiver.example.test")
    }

    private func record(_ url: URL) {
        let exists = FileManager.default.fileExists(atPath: url.path)
        lock.withLock { _fileExistedDuringCall.append(exists) }
    }
}

@MainActor
private final class RecoveryFixture {
    let suite = "RecoverableExportTests-\(UUID().uuidString)"
    let root: URL
    let store: ExportFileStore
    let defaults: UserDefaults
    let settings: AppSettings
    let sender: ScriptedSender
    let model: ExportModel

    init(_ steps: [ScriptedSender.Step], health: HealthKitManager? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)", isDirectory: true)
        store = ExportFileStore(directory: root.appendingPathComponent("Exports", isDirectory: true),
                                legacyDirectory: root.appendingPathComponent("tmp", isDirectory: true))
        try FileManager.default.createDirectory(at: store.legacyDirectory!, withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: suite))
        settings = AppSettings(defaults: defaults)
        settings.endpoint = "https://receiver.example.test/health?key=secret"
        sender = ScriptedSender(steps)
        model = ExportModel(settings: settings, health: health ?? HealthKitManager(), manualSender: sender, files: store)
    }

    /// 一次真实的写文件（进专用目录），并把结果放进预览。
    func exportAndPreview(samples: Int = 3) async throws -> URL {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = (0..<samples).map { index in
            HealthSample(type: "heartRate", category: "heart", value: 60, stringValue: nil, unit: "count/min",
                         start: now.addingTimeInterval(Double(index)), end: now.addingTimeInterval(Double(index)),
                         source: "Watch", uuid: "u\(index)")
        }
        let artifact = try await ExportModel.produceArtifact(
            samples: rows, device: .init(model: "iPhone", os: "iOS"),
            range: .init(mode: .incremental, start: nil, end: nil), includeUUID: false, profile: nil,
            replacing: nil, directory: store.directory)
        model.exportFileURL = artifact.fileURL
        model.exportByteCount = artifact.byteCount
        model.previewSnippet = artifact.snippet
        model.sampleCount = artifact.sampleCount
        model.metricCounts = artifact.metricCounts
        model.dataStart = artifact.dataStart
        model.dataEnd = artifact.dataEnd
        model.showPreview = true
        return artifact.fileURL
    }

    func file(_ name: String, in directory: URL? = nil, age: TimeInterval) throws -> URL {
        let folder = directory ?? store.directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    func age(_ url: URL, by seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
struct RecoverableExportTests {
    /// 发送失败 → 关闭预览：文件还在、标记为待恢复（含原发送目标主机名，不含路径和参数），首页不重复弹错；
    /// 不自动重发；从首页重新打开只打开预览，发送次数不变。
    @Test(arguments: [false, true])
    func failureThenClosePreviewKeepsFileAndReopensWithoutResending(unconfirmed: Bool) async throws {
        let error: Error = unconfirmed ? SenderError.unconfirmedDelivery : SenderError.httpStatus(500)
        let f = try RecoveryFixture([.fail(error)])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()

        await f.model.send()
        #expect(f.model.manualSendOutcome?.result == (unconfirmed ? .deliveryUnconfirmed : .failure))
        let kept = try #require(f.settings.recoverableExport)
        #expect(kept.fileName == file.lastPathComponent)
        #expect(kept.outcome == (unconfirmed ? .deliveryUnconfirmed : .failure))
        #expect(kept.destinationHost == "receiver.example.test")
        #expect(kept.sampleCount == 3)
        let stored = String(decoding: try #require(f.defaults.data(forKey: "settings.recoverableExport.v1")), as: UTF8.self)
        #expect(!stored.contains("secret") && !stored.contains("/health"))

        f.model.showPreview = false
        #expect(f.model.errorMessage == nil, "关闭预览后首页不重复弹出发送错误")
        #expect(f.exists(file))
        #expect(f.sender.calls.count == 1)

        // 重启后标记仍在。
        let relaunched = AppSettings(defaults: f.defaults)
        #expect(relaunched.recoverableExport == kept)

        await f.model.reopenRecoverableExport()
        #expect(f.model.showPreview)
        #expect(f.model.exportFileURL == file)
        #expect(f.model.isPreviewingRecoverableExport)
        #expect(f.model.sampleCount == 3)
        #expect(!f.model.previewSnippet.isEmpty)
        #expect(f.model.manualSendOutcome == nil)
        #expect(f.sender.calls.count == 1, "重新打开不发送")
    }

    /// 重新打开后由用户手动发送成功：清除待恢复标记，文件留到下次导出 / 启动清理。
    @Test func manualResendAfterReopenClearsTheMarker() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(503)), .succeed])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        await f.model.send()
        f.model.showPreview = false

        // 模拟重启：新的模型、同一份设置存储与目录。
        let model = ExportModel(settings: AppSettings(defaults: f.defaults), health: HealthKitManager(),
                                manualSender: f.sender, files: f.store)
        #expect(model.visibleRecoverableExport() != nil)
        await model.reopenRecoverableExport()
        #expect(model.exportFileURL == file)
        await model.send()
        #expect(model.manualSendOutcome?.result == .success(sampleCount: 3, destination: .primary))
        #expect(model.settings.recoverableExport == nil)
        #expect(f.sender.calls == [file, file])
        #expect(f.exists(file))
    }

    /// 重启清理：保留待恢复文件和刚写的文件，删除过期的导出、残留的 .partial 和旧临时目录里的 HealthExport-*.json；
    /// 旧临时目录里别的文件不动。
    @Test func relaunchCleanupKeepsRecoverableFileAndRemovesStaleOnes() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let recoverable = try await f.exportAndPreview()
        await f.model.send()
        f.model.showPreview = false
        try f.age(recoverable, by: 3600)
        let stale = try f.file("HealthExport-old.json", age: 3600)
        let partial = try f.file("HealthExport-cut.json.partial", age: 3600)
        let fresh = try f.file("HealthExport-new.json", age: 1)
        let legacy = try f.file("HealthExport-legacy.json", in: f.store.legacyDirectory, age: 3600)
        let legacyPartial = try f.file("HealthExport-legacy.json.partial", in: f.store.legacyDirectory, age: 3600)
        let unrelated = try f.file("ManualSendFeedbackTests-x.json", in: f.store.legacyDirectory, age: 3600)

        let model = ExportModel(settings: AppSettings(defaults: f.defaults), health: HealthKitManager(),
                                manualSender: f.sender, files: f.store)
        await model.cleanUpExportFiles().value

        #expect(f.exists(recoverable))
        #expect(model.settings.recoverableExport?.fileName == recoverable.lastPathComponent)
        #expect(!f.exists(stale))
        #expect(!f.exists(partial))
        #expect(f.exists(fresh), "刚改过的文件可能正在写入，不动")
        #expect(!f.exists(legacy))
        #expect(!f.exists(legacyPartial))
        #expect(f.exists(unrelated))
    }

    /// 待恢复文件过了保留期：启动清理删掉文件并清除标记，首页不再显示。
    @Test func expiredRecoverableFileIsRemovedAtLaunch() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        await f.model.send()
        f.model.showPreview = false
        try f.age(file, by: 3600)
        let later = Date().addingTimeInterval(RecoverableExport.retention + 60)
        #expect(f.model.visibleRecoverableExport(now: later) == nil)

        // 重启后的新模型（没有当前文件）。
        let settings = AppSettings(defaults: f.defaults)
        let model = ExportModel(settings: settings, health: HealthKitManager(), manualSender: f.sender, files: f.store)
        await model.cleanUpExportFiles(now: later).value
        #expect(settings.recoverableExport == nil)
        #expect(AppSettings(defaults: f.defaults).recoverableExport == nil)
        #expect(!f.exists(file))
    }

    /// 上传进行中触发清理：正在上传的文件（即使很旧、没有待恢复标记）和正在预览 / 分享的文件都不删；
    /// 上传期间文件一直在。
    @Test func cleanupDoesNotRemoveFilesInUse() async throws {
        let f = try RecoveryFixture([.holdThenSucceed])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        try f.age(file, by: 3600)
        #expect(f.settings.recoverableExport == nil)

        let sending = Task { await f.model.send() }
        await waitUntil { f.sender.isHolding }
        #expect(f.model.sendingFileURL == file)
        // 只靠「正在上传」保护：把预览里的当前文件拿掉后再清理。
        f.model.exportFileURL = nil
        await f.model.cleanUpExportFiles().value
        #expect(f.exists(file), "上传中的文件不能被清理")
        f.sender.release()
        await sending.value
        #expect(f.sender.fileExistedDuringCall == [true])
        #expect(f.settings.lastSendAttempt?.outcome == .success(sampleCount: 3, destination: .primary))
        #expect(f.model.sendingFileURL == nil)

        // 正在预览 / 分享的当前文件也不删。
        f.model.exportFileURL = file
        await f.model.cleanUpExportFiles().value
        #expect(f.exists(file))

        // 两者都不是时，过期文件才会被清理。
        f.model.showPreview = false
        f.model.exportFileURL = nil
        await f.model.cleanUpExportFiles().value
        #expect(!f.exists(file))
    }

    /// 新导出替换当前文件时，不删除待恢复的文件；普通的上一份文件照旧删除。
    @Test func newExportKeepsTheRecoverableFile() async throws {
        let raw: [HKSample] = [HKQuantitySample(type: HKQuantityType(.heartRate),
                                                quantity: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: 60),
                                                start: Date(), end: Date())]
        let fake = FakeQueryEngine { _ in .samples(raw) }
        let suite = "RecoverableExportTests.health.\(UUID().uuidString)"
        let anchorDefaults = try #require(UserDefaults(suiteName: suite))
        defer { anchorDefaults.removePersistentDomain(forName: suite) }
        let anchors = AnchorStore(defaults: anchorDefaults)
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        anchors.save(HKQueryAnchor(fromValue: 7), for: heart, readAt: Date().addingTimeInterval(-3600))
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: anchorDefaults, keyPrefix: "bg"),
                                      queryEngine: fake.engine)
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))], health: health)
        defer { f.cleanUp() }
        f.settings.selectedMetrics = [heart]
        f.settings.mode = .incremental
        // 用假查询引擎时不读真实的个人资料（模拟器上 healthd 慢时会长时间占住线程）。
        f.model.readProfileOverride = { ExportProfile() }

        let kept = try await f.exportAndPreview()
        await f.model.send()
        f.model.showPreview = false

        f.model.startExport()
        await waitUntil { f.model.showPreview || f.model.errorMessage != nil }
        let second = try #require(f.model.exportFileURL)
        #expect(second != kept)
        #expect(f.exists(kept), "待恢复的文件不随新导出删除")
        #expect(f.settings.recoverableExport?.fileName == kept.lastPathComponent)
        await waitUntil { !f.model.isWorking }
        f.model.showPreview = false

        f.model.startExport()
        await waitUntil { f.model.showPreview || f.model.errorMessage != nil }
        await waitUntil { !f.model.isWorking }
        #expect(f.model.exportFileURL != second)
        #expect(!f.exists(second), "普通的上一份文件照旧删除")
        #expect(f.exists(kept))
    }

    /// 写盘失败（导出目录不可用）：报错、不生成文件、不提交进度、不改上次同步；待恢复的文件不受影响。
    @Test func writeFailureCommitsNothingAndKeepsRecoverableFile() async throws {
        let fake = FakeQueryEngine { _ in .samples([]) }
        let suite = "RecoverableExportTests.write.\(UUID().uuidString)"
        let anchorDefaults = try #require(UserDefaults(suiteName: suite))
        defer { anchorDefaults.removePersistentDomain(forName: suite) }
        let anchors = AnchorStore(defaults: anchorDefaults)
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        let progress = Date().addingTimeInterval(-3600)
        anchors.save(HKQueryAnchor(fromValue: 7), for: heart, readAt: progress)
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: anchorDefaults, keyPrefix: "bg"),
                                      queryEngine: fake.engine)
        // 导出目录的位置被一个普通文件占住：建目录失败。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-blocked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocked = root.appendingPathComponent("Exports")
        try Data("x".utf8).write(to: blocked)
        let settingsSuite = "RecoverableExportTests.writeSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: settingsSuite))
        defer { defaults.removePersistentDomain(forName: settingsSuite) }
        let settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = [heart]
        settings.mode = .incremental
        let kept = RecoverableExport(fileName: "HealthExport-kept.json", keptAt: Date(), outcome: .failure,
                                     destinationHost: "receiver.example.test", sampleCount: 1, byteCount: 2,
                                     metricCounts: [], dataStart: nil, dataEnd: nil)
        settings.recoverableExport = kept
        let model = ExportModel(settings: settings, health: health, files: ExportFileStore(directory: blocked))
        model.readProfileOverride = { ExportProfile() }

        model.startExport()
        await waitUntil { !model.isWorking && model.confirm == nil }
        await waitUntil { model.errorMessage != nil || model.showPreview }
        #expect(model.errorMessage != nil)
        #expect(!model.showPreview)
        #expect(model.exportFileURL == nil)
        #expect(anchors.progressDate(for: heart) == progress, "写盘失败不提交进度")
        #expect(settings.lastSyncDate == nil)
        #expect(settings.recoverableExport == kept)
    }

    /// 已过期或文件不见了：从首页打开时清除标记并提示按日期段重新导出，不打开预览。
    @Test func missingRecoverableFileIsReportedAndCleared() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        await f.model.send()
        f.model.showPreview = false
        try FileManager.default.removeItem(at: file)

        await f.model.reopenRecoverableExport()
        #expect(!f.model.showPreview)
        #expect(f.model.errorMessage == ExportModel.recoverableMissingMessage)
        #expect(f.settings.recoverableExport == nil)
    }

    /// 导出文件写进专用目录：目录不进备份；平台报告保护等级时应为 completeUntilFirstUserAuthentication。
    @Test func exportFilesUseTheDedicatedProtectedDirectory() async throws {
        let f = try RecoveryFixture([])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        #expect(f.store.contains(file))
        let values = try f.store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            #expect(protection == .completeUntilFirstUserAuthentication)
        }
        #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("partial").path))
    }
}
