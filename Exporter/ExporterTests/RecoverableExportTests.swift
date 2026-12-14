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

/// 按当次设置构造的发送替身：记下每次用的地址，依次报告尝试的角色（主 / 备用），再按脚本失败或成功。
private nonisolated final class RoleSender: @unchecked Sendable {
    struct Step: Sendable {
        let roles: [SendReceipt.Destination]
        let error: (any Error)?
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var _endpoints: [String] = []
    private var _backups: [String] = []

    init(_ steps: [Step]) { self.steps = steps }

    var endpoints: [String] { lock.withLock { _endpoints } }
    var backups: [String] { lock.withLock { _backups } }

    func make(_ target: ExportModel.ManualSendTarget) -> any ExportFileSender { Bound(owner: self, target: target) }

    fileprivate func next(_ target: ExportModel.ManualSendTarget) -> Step {
        lock.withLock {
            _endpoints.append(target.endpoint)
            _backups.append(target.backupEndpoint)
            return steps.isEmpty ? Step(roles: [.primary], error: nil) : steps.removeFirst()
        }
    }

    private struct Bound: ExportFileSender {
        let owner: RoleSender
        let target: ExportModel.ManualSendTarget

        func send(fileAt url: URL) async throws -> SendReceipt {
            let step = owner.next(target)
            for role in step.roles { target.reportAttempt(role) }
            if let error = step.error { throw error }
            return SendReceipt(destination: step.roles.last ?? .primary, host: "receiver.example.test")
        }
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

    init(_ steps: [ScriptedSender.Step], health: HealthKitManager? = nil, roles: RoleSender? = nil,
         backup: String = "", makeSettings: ((UserDefaults) -> AppSettings)? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)", isDirectory: true)
        store = ExportFileStore(directory: root.appendingPathComponent("Exports", isDirectory: true),
                                legacyDirectory: root.appendingPathComponent("tmp", isDirectory: true))
        try FileManager.default.createDirectory(at: store.legacyDirectory!, withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: suite))
        if let makeSettings {
            settings = makeSettings(defaults)
        } else {
            settings = AppSettings(defaults: defaults)
            settings.endpoint = "https://receiver.example.test/health?key=secret"
            settings.backupEndpoint = backup
        }
        sender = ScriptedSender(steps)
        if let roles {
            model = ExportModel(settings: settings, health: health ?? HealthKitManager(), files: store,
                                manualSenderFactory: { roles.make($0) })
        } else {
            model = ExportModel(settings: settings, health: health ?? HealthKitManager(), manualSender: sender, files: store)
        }
    }

    /// 写一份导出、发送一次（按脚本没成功）、关闭预览。
    func exportSendFailAndClose() async throws -> URL {
        let file = try await exportAndPreview()
        await model.send()
        model.showPreview = false
        return file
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
            replacing: nil, files: store)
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

/// 等到条件成立；超时记为失败。
@MainActor
private func waitUntil(timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    if !condition() { Issue.record("等待超时", sourceLocation: sourceLocation) }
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
                                     destinationHost: "receiver.example.test", sampleCount: 1, byteCount: 2)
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

// MARK: - 重发地址确认（Ato 652）

@MainActor
struct RecoveryResendAddressTests {
    private static let primaryHost = "receiver.example.test"

    private func hosts(_ primary: String, _ backup: String? = nil) -> SendHosts {
        SendHosts(primary: primary, backup: backup)
    }

    private func addressLines(_ f: RecoveryFixture) -> [String] {
        RecoveryCopy.addressLines(original: f.settings.recoverableExport?.originalSendHosts,
                                  current: f.model.currentSendAddress)
    }

    /// 地址没变：预览显示本次地址，直接发送，不弹确认。
    @Test func unchangedHostsSendWithoutConfirmation() async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        await f.model.reopenRecoverableExport()
        #expect(f.model.showPreview)
        #expect(addressLines(f) == ["本次将发送到：receiver.example.test"])

        await f.model.send()
        #expect(f.model.pendingAddressChange == nil)
        #expect(roles.endpoints.count == 2)
        #expect(f.settings.recoverableExport == nil, "发送成功后清除保留标记")
    }

    /// 主地址变了：显示原地址与本次地址；发送先确认；取消不发，确认后发到当前设置。
    @Test func changedPrimaryAsksFirstAndSendsToTheCurrentSettings() async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        f.settings.endpoint = "https://New.example.test/hook?token=x"
        await f.model.reopenRecoverableExport()
        #expect(addressLines(f) == ["原发送地址：receiver.example.test", "本次将发送到：new.example.test"])

        await f.model.send()
        let change = try #require(f.model.pendingAddressChange)
        #expect(change.original == hosts(Self.primaryHost))
        #expect(change.current == hosts("new.example.test"))
        #expect(RecoveryCopy.confirmTitle(originalKnown: change.original != nil) == "发送地址已更改")
        #expect(RecoveryCopy.confirmMessage(original: change.original, current: change.current,
                                            kept: f.settings.recoverableExport)
                == "原发送地址：receiver.example.test\n本次将发送到：new.example.test\n确认发送到当前地址吗？")
        #expect(roles.endpoints.count == 1, "确认前不发送")

        // 取消：不发送，保留标记。
        f.model.pendingAddressChange = nil
        #expect(roles.endpoints.count == 1)
        #expect(f.settings.recoverableExport != nil)

        // 确认：发到当前设置。
        await f.model.send()
        let again = try #require(f.model.pendingAddressChange)
        await f.model.send(confirmingAddressChange: again)
        #expect(roles.endpoints.last == "https://New.example.test/hook?token=x")
        #expect(roles.endpoints.count == 2)
        #expect(f.model.pendingAddressChange == nil)
        #expect(f.settings.recoverableExport == nil)
    }

    /// 只有备用地址变化（新增、删除、改成另一处）也要确认。
    @Test(arguments: [("", "https://b.example.test/hook"),
                      ("https://b.example.test/hook", ""),
                      ("https://b.example.test/hook", "https://c.example.test/hook")])
    func backupOnlyChangesAlsoAsk(before: String, after: String) async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles, backup: before)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        let original = try #require(f.settings.recoverableExport?.originalSendHosts)
        #expect(original == hosts(Self.primaryHost, before.isEmpty ? nil : "b.example.test"))
        f.settings.backupEndpoint = after
        await f.model.reopenRecoverableExport()

        await f.model.send()
        let change = try #require(f.model.pendingAddressChange)
        #expect(change.current == hosts(Self.primaryHost, after.isEmpty ? nil : URL(string: after)?.host))
        #expect(roles.endpoints.count == 1)
        await f.model.send(confirmingAddressChange: change)
        #expect(roles.backups.last == after)
    }

    /// 确认期间地址又改了：确认的是旧变化，不发送，改为确认新的变化。
    @Test func confirmationForAnOutdatedChangeAsksAgain() async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        f.settings.endpoint = "https://new.example.test/hook"
        await f.model.reopenRecoverableExport()
        await f.model.send()
        let stale = try #require(f.model.pendingAddressChange)
        f.settings.backupEndpoint = "https://b.example.test/hook"

        await f.model.send(confirmingAddressChange: stale)
        #expect(roles.endpoints.count == 1, "旧的确认不能放行新地址")
        #expect(f.model.pendingAddressChange?.current == hosts("new.example.test", "b.example.test"))
    }

    /// 旧版标记（只有一个主机名）照常解码；按「只配了主地址」比较；不存逐项指标或日期。
    @Test func legacyMarkersStillDecodeAndCompare() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        f.model.showPreview = false
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        let legacy: [String: Any] = [
            "fileName": file.lastPathComponent, "keptAt": Date().timeIntervalSinceReferenceDate,
            "outcome": "deliveryUnconfirmed", "destinationHost": "receiver.example.test",
            "sampleCount": 3, "byteCount": size,
            "metricCounts": [["type": "heartRate", "count": 3]], "dataStart": 0, "dataEnd": 1
        ]
        f.defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "settings.recoverableExport.v1")
        let relaunched = AppSettings(defaults: f.defaults)
        let kept = try #require(relaunched.recoverableExport)
        #expect(kept.originalSendHosts == hosts(Self.primaryHost))
        #expect(kept.hasDeliveryRisk)
        #expect(RecoveryCopy.reopenedStatus(kept) == "上次未确认送达的文件 · 可能已发往 receiver.example.test · 再发可能重复")
        #expect(RecoveryCopy.homeSubtitle(kept) == "3 条样本 · 原发送地址 receiver.example.test")

        // 主机相同：直接发；写回的新标记只有主机名和总数。
        let sender = ScriptedSender([.fail(SenderError.httpStatus(500))])
        let model = ExportModel(settings: relaunched, health: HealthKitManager(), manualSender: sender, files: f.store)
        await model.reopenRecoverableExport()
        #expect(model.showPreview)
        await model.send()
        #expect(model.pendingAddressChange == nil)
        #expect(sender.calls.count == 1)
        let stored = try #require(f.defaults.data(forKey: "settings.recoverableExport.v1"))
        let text = String(decoding: stored, as: UTF8.self)
        #expect(!text.contains("metricCounts") && !text.contains("dataStart") && !text.contains("heartRate"))
        #expect(relaunched.recoverableExport?.hasDeliveryRisk == true, "之前的未确认风险不被这次明确失败抹掉")
    }

    /// 原发送地址未知：仍要确认，标题和第一行换成「确认发送地址」「无法确认原发送地址。」。
    @Test func unknownOriginalStillAsks() async throws {
        let f = try RecoveryFixture([])
        defer { f.cleanUp() }
        let file = try await f.exportAndPreview()
        f.model.showPreview = false
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        f.settings.recoverableExport = RecoverableExport(fileName: file.lastPathComponent, keptAt: Date(), outcome: .failure,
                                                         destinationHost: nil, sampleCount: 3, byteCount: size)
        await f.model.reopenRecoverableExport()
        #expect(addressLines(f) == ["原发送地址未知", "本次将发送到：receiver.example.test"])

        await f.model.send()
        let change = try #require(f.model.pendingAddressChange)
        #expect(change.original == nil)
        #expect(RecoveryCopy.confirmTitle(originalKnown: false) == "确认发送地址")
        #expect(RecoveryCopy.confirmMessage(original: nil, current: change.current, kept: f.settings.recoverableExport)
                == "无法确认原发送地址。\n本次将发送到：receiver.example.test\n确认发送到当前地址吗？")
        #expect(f.sender.calls.isEmpty)
    }

    /// 当前没有配置地址：预览说明并禁用发送；发送报原有的未配置错误，不发送。
    @Test func unconfiguredCurrentAddressBlocksSending() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        f.settings.endpoint = ""
        await f.model.reopenRecoverableExport()
        #expect(f.model.currentSendAddress == .unconfigured)
        #expect(f.model.isRecoverableSendBlocked)
        #expect(addressLines(f) == ["原发送地址：receiver.example.test", "当前未配置发送地址"])
        await f.model.send()
        #expect(f.sender.calls.count == 1)
        #expect(f.model.pendingAddressChange == nil)
        #expect(f.model.errorMessage != nil)
    }

    /// 钥匙串仍在读：预览说「暂时无法读取当前发送地址」并禁用发送；读完后地址变了照样先确认，不会绕过。
    @Test func keychainLoadingDoesNotBypassConfirmation() async throws {
        let store = InMemoryEndpointRecordStore()
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))],
                                    makeSettings: { AppSettings(defaults: $0, endpointStore: store) })
        defer { f.cleanUp() }
        #expect(await f.settings.applyEndpointDraft(.init(endpoint: "https://receiver.example.test/hook",
                                                          backupEndpoint: "", authorizationHeader: "")))
        _ = try await f.exportSendFailAndClose()
        #expect(f.settings.recoverableExport?.originalSendHosts == hosts(Self.primaryHost))
        #expect(await f.settings.applyEndpointDraft(.init(endpoint: "https://b.example.test/hook",
                                                          backupEndpoint: "", authorizationHeader: "")))

        // 重启后钥匙串还在读。
        let gate = DispatchSemaphore(value: 0)
        store.synchronousAccess = false
        store.readGate = gate
        let relaunched = AppSettings(defaults: f.defaults, endpointStore: store)
        let sender = ScriptedSender([])
        let model = ExportModel(settings: relaunched, health: HealthKitManager(), manualSender: sender, files: f.store)
        await model.reopenRecoverableExport()
        #expect(model.showPreview)
        #expect(model.currentSendAddress == .unreadable)
        #expect(model.isRecoverableSendBlocked)
        #expect(RecoveryCopy.addressLines(original: relaunched.recoverableExport?.originalSendHosts,
                                          current: model.currentSendAddress)
                == ["原发送地址：receiver.example.test", "暂时无法读取当前发送地址"])

        let sending = Task { await model.send() }
        await waitUntil { model.isSending }
        store.readGate = nil
        gate.signal()
        await sending.value
        #expect(sender.calls.isEmpty, "读完后地址已变：先确认，不直接发")
        #expect(model.pendingAddressChange?.current == hosts("b.example.test"))
    }
}

// MARK: - 风险提示、文件校验与写盘（Sol 654）

@MainActor
struct RecoverySafetyTests {
    /// 之前未确认送达，之后一次明确失败：风险提示一直保留，直到送达成功。
    @Test func unconfirmedRiskSurvivesALaterDefiniteFailure() async throws {
        let roles = RoleSender([
            .init(roles: [.primary, .backup], error: SenderError.unconfirmedDelivery),
            .init(roles: [.primary], error: SenderError.httpStatus(401)),
        ])
        let f = try RecoveryFixture([], roles: roles, backup: "https://backup.example.test/hook")
        defer { f.cleanUp() }
        _ = try await f.exportAndPreview()
        await f.model.send()
        let first = try #require(f.settings.recoverableExport)
        #expect(first.outcome == .deliveryUnconfirmed)
        #expect(first.attemptedRole == .backup)
        #expect(RecoveryCopy.homeTitle(first) == "上次未确认送达的文件")
        #expect(RecoveryCopy.homeSubtitle(first) == "3 条样本 · 可能已发往 backup.example.test")

        await f.model.send()
        let second = try #require(f.settings.recoverableExport)
        #expect(second.outcome == .failure)
        #expect(second.attemptedRole == .primary)
        #expect(second.hasDeliveryRisk)
        #expect(f.model.manualSendOutcome?.fileKept == true)
        #expect(RecoveryCopy.priorRiskLine(second) == "这份文件之前在 backup.example.test 未确认送达，再发可能重复。")
        #expect(RecoveryCopy.homeTitle(second) == "上次未确认送达的文件")

        f.model.showPreview = false
        await f.model.reopenRecoverableExport()
        #expect(RecoveryCopy.reopenedStatus(second)
                == "上次未确认送达的文件 · 可能已发往 backup.example.test · 再发可能重复")
        #expect(RecoveryCopy.addressLines(original: second.originalSendHosts, current: f.model.currentSendAddress)
                == ["本次将发送到：receiver.example.test（备用地址 backup.example.test）"])
        await f.model.send()
        #expect(f.model.pendingAddressChange == nil)
        #expect(roles.endpoints.count == 3)
        #expect(f.settings.recoverableExport == nil)
    }

    /// 配了备用地址、又拿不到实际尝试的是哪一处：只说当时的配置，不点名主地址。
    @Test func unknownAttemptedRoleWithBackupNamesTheConfiguration() async throws {
        let f = try RecoveryFixture([.fail(SenderError.unconfirmedDelivery)], backup: "https://backup.example.test/hook")
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        let kept = try #require(f.settings.recoverableExport)
        #expect(kept.attemptedRole == nil)
        #expect(RecoveryCopy.homeSubtitle(kept) == "3 条样本 · 原配置 receiver.example.test（备用地址 backup.example.test）")
        #expect(RecoveryCopy.reopenedStatus(kept) == "上次未确认送达的文件 · 再发可能重复")
    }

    /// 保留的文件被截断或清空：打开和发送都拦下，提示已损坏，不上传，也不清除标记。
    @Test(arguments: [true, false])
    func truncatedOrEmptyRecoverableFileIsRefused(empty: Bool) async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let file = try await f.exportSendFailAndClose()
        let data = try Data(contentsOf: file)

        // 已打开的预览里文件被改：发送拦下。
        await f.model.reopenRecoverableExport()
        #expect(f.model.showPreview)
        try (empty ? Data() : data.prefix(data.count / 2)).write(to: file)
        await f.model.send()
        #expect(f.model.errorMessage == RecoveryCopy.recoverableDamaged)
        #expect(f.sender.calls.count == 1, "不上传损坏的文件")
        #expect(f.model.manualSendOutcome == nil)

        // 从首页打开：不进预览。
        f.model.showPreview = false
        f.model.errorMessage = nil
        await f.model.reopenRecoverableExport()
        #expect(!f.model.showPreview)
        #expect(f.model.errorMessage == RecoveryCopy.recoverableDamaged)
        #expect(f.settings.recoverableExport != nil)
    }

    /// 标记里的文件名不合法（路径穿越）：不显示、不打开，清理和替换都不碰导出目录以外的文件。
    @Test func invalidMarkerNameNeverTouchesFilesOutsideTheExportDirectory() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let outside = try f.file("outside.json", in: f.root, age: 3600)
        f.settings.recoverableExport = RecoverableExport(fileName: "../outside.json", keptAt: Date(), outcome: .failure,
                                                         destinationHost: "receiver.example.test",
                                                         sampleCount: 1, byteCount: 2)
        #expect(f.model.visibleRecoverableExport() == nil)
        await f.model.reopenRecoverableExport()
        #expect(!f.model.showPreview)
        #expect(f.settings.recoverableExport == nil)
        #expect(f.exists(outside))

        f.settings.recoverableExport = RecoverableExport(fileName: "../outside.json", keptAt: Date(), outcome: .failure,
                                                         destinationHost: "receiver.example.test",
                                                         sampleCount: 1, byteCount: 2)
        await f.model.cleanUpExportFiles().value
        _ = try await f.exportSendFailAndClose()
        #expect(f.exists(outside), "清理和新的保留都不删除导出目录以外的文件")
    }

    /// 暂时读不了（权限、保护等级）：不当成文件不在，不清除标记、不删文件；恢复后可以打开。
    @Test func transientReadFailureKeepsTheMarkerAndFile() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500))])
        defer { f.cleanUp() }
        let file = try await f.exportSendFailAndClose()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        await f.model.reopenRecoverableExport()
        #expect(!f.model.showPreview)
        #expect(f.model.errorMessage == RecoveryCopy.recoverableUnreadable)
        #expect(f.settings.recoverableExport?.fileName == file.lastPathComponent)
        try f.age(file, by: 3600)
        await f.model.cleanUpExportFiles().value
        #expect(f.exists(file))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        f.model.errorMessage = nil
        await f.model.reopenRecoverableExport()
        #expect(f.model.showPreview)
    }

    /// 已经保留了 A，新文件 B 发送前就失败（文件不在、地址不合规）：说明原因，不说「文件已保留」，A 的标记不变。
    @Test func newFileFailingBeforeSendKeepsTheEarlierMarker() async throws {
        let f = try RecoveryFixture([.fail(SenderError.httpStatus(500)), .fail(SenderError.insecureScheme(host: "x"))])
        defer { f.cleanUp() }
        let a = try await f.exportSendFailAndClose()
        let marker = try #require(f.settings.recoverableExport)

        let b = try await f.exportAndPreview()
        try FileManager.default.removeItem(at: b)
        await f.model.send()
        #expect(f.model.errorMessage == RecoveryCopy.unreadableFile)
        #expect(f.model.manualSendOutcome == nil)
        #expect(f.settings.recoverableExport == marker)
        #expect(f.exists(a))
        f.model.showPreview = false

        // 发送方在发起前就报地址错误：不保留 B，也不改 A 的标记。
        _ = try await f.exportAndPreview()
        await f.model.send()
        #expect(f.model.manualSendOutcome?.fileKept == false)
        #expect(f.settings.recoverableExport == marker)
        #expect(f.exists(a))
    }

    /// 导出目录设置失败（不进备份 / 保护等级）：在写第一块之前就停下，不留文件、不提交进度、不改上次同步。
    @Test func directoryProtectionFailureStopsBeforeTheFirstChunk() async throws {
        let raw: [HKSample] = [HKQuantitySample(type: HKQuantityType(.heartRate),
                                                quantity: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: 60),
                                                start: Date(), end: Date())]
        let fake = FakeQueryEngine { _ in .samples(raw) }
        let suite = "RecoverableExportTests.protect.\(UUID().uuidString)"
        let anchorDefaults = try #require(UserDefaults(suiteName: suite))
        defer { anchorDefaults.removePersistentDomain(forName: suite) }
        let anchors = AnchorStore(defaults: anchorDefaults)
        let heart = try #require(HealthMetric(rawValue: "heartRate"))
        anchors.save(HKQueryAnchor(fromValue: 7), for: heart, readAt: Date().addingTimeInterval(-3600))
        let health = HealthKitManager(anchorStore: anchors,
                                      backgroundAnchorStore: AnchorStore(defaults: anchorDefaults, keyPrefix: "bg"),
                                      queryEngine: fake.engine)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-protect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let failing = OSAllocatedUnfairLock(initialState: false)
        let store = ExportFileStore(directory: root.appendingPathComponent("Exports", isDirectory: true),
                                    protectDirectory: { url in
                                        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
                                        try ExportFileStore.applyProtection(url)
                                    })
        let settingsSuite = "RecoverableExportTests.protectSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: settingsSuite))
        defer { defaults.removePersistentDomain(forName: settingsSuite) }
        let settings = AppSettings(defaults: defaults)
        settings.selectedMetrics = [heart]
        settings.mode = .incremental
        let model = ExportModel(settings: settings, health: health, files: store)
        model.readProfileOverride = { ExportProfile() }

        model.startExport()
        await waitUntil { !model.isWorking && (model.showPreview || model.errorMessage != nil) }
        let first = try #require(model.exportFileURL)
        let progress = anchors.progressDate(for: heart)
        let lastSync = settings.lastSyncDate
        model.showPreview = false

        failing.withLock { $0 = true }
        let chunks = OSAllocatedUnfairLock(initialState: 0)
        model.afterArtifactChunk = { _ in chunks.withLock { $0 += 1 } }
        model.startExport()
        await waitUntil { !model.isWorking && (model.showPreview || model.errorMessage != nil) }
        #expect(model.errorMessage != nil)
        #expect(!model.showPreview)
        #expect(chunks.withLock { $0 } == 0, "第一块之前就停下")
        let contents = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        #expect(contents.map(\.lastPathComponent) == [first.lastPathComponent], "不留下新文件")
        #expect(model.exportFileURL == first)
        #expect(anchors.progressDate(for: heart) == progress, "不提交进度")
        #expect(settings.lastSyncDate == lastSync)
    }
}

// MARK: - 确认作废、失败后的目标行、未确认记录溢出（Sol 663）

@MainActor
struct RecoveryStaleConfirmationTests {
    /// 原 A，确认「发往 B」后设置改回 A：旧确认不发（不当成点了「发往 A」），回到预览；之后用户自己点发送照常发 A。
    @Test func confirmationForBDoesNotSendAfterRevertingToA() async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        let original = f.settings.endpoint
        f.settings.endpoint = "https://b.example.test/hook"
        await f.model.reopenRecoverableExport()
        await f.model.send()
        let toB = try #require(f.model.pendingAddressChange)

        f.settings.endpoint = original
        await f.model.send(confirmingAddressChange: toB)
        #expect(roles.endpoints.count == 1, "旧确认触发的发送为 0")
        #expect(f.model.pendingAddressChange == nil)
        #expect(f.model.showPreview)
        #expect(f.model.previewAddressLines == ["本次将发送到：receiver.example.test"])

        await f.model.send()
        #expect(roles.endpoints.count == 2)
        #expect(roles.endpoints.last == original)
    }

    /// 只改备用地址再恢复（先加后删、先删后恢复）：旧确认不发；之后点发送按原配置照常发。
    @Test(arguments: [("", "https://b.example.test/hook"), ("https://b.example.test/hook", "")])
    func backupOnlyChangeThenRestoredDoesNotSendOnTheStaleConfirmation(original: String, changed: String) async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles, backup: original)
        defer { f.cleanUp() }
        _ = try await f.exportSendFailAndClose()
        f.settings.backupEndpoint = changed
        await f.model.reopenRecoverableExport()
        await f.model.send()
        let stale = try #require(f.model.pendingAddressChange)

        f.settings.backupEndpoint = original
        await f.model.send(confirmingAddressChange: stale)
        #expect(roles.endpoints.count == 1, "旧确认触发的发送为 0")
        #expect(f.model.pendingAddressChange == nil)

        await f.model.send()
        #expect(roles.endpoints.count == 2)
        #expect(roles.backups.last == original)
    }

    /// 确认期间预览换成了另一份（不是保留的）文件：旧确认不发；新文件由用户自己点发送。
    @Test func confirmationForAnotherFileDoesNotSend() async throws {
        let roles = RoleSender([.init(roles: [.primary], error: SenderError.httpStatus(500))])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        let kept = try await f.exportSendFailAndClose()
        f.settings.endpoint = "https://b.example.test/hook"
        await f.model.reopenRecoverableExport()
        await f.model.send()
        let stale = try #require(f.model.pendingAddressChange)

        f.model.showPreview = false
        let other = try await f.exportAndPreview()
        #expect(other != kept)
        await f.model.send(confirmingAddressChange: stale)
        #expect(roles.endpoints.count == 1, "旧确认触发的发送为 0")
        #expect(f.model.pendingAddressChange == nil)
        #expect(f.settings.recoverableExport?.fileName == kept.lastPathComponent)

        await f.model.send()
        #expect(roles.endpoints.count == 2)
        #expect(roles.endpoints.last == "https://b.example.test/hook")
    }

    /// A 未确认，改 B 并确认，B 明确失败：同页仍显示「本次将发送到：B」，A 的重复风险不消失。
    @Test func targetLineStaysVisibleAfterAFailureInThePreview() async throws {
        let roles = RoleSender([
            .init(roles: [.primary], error: SenderError.unconfirmedDelivery),
            .init(roles: [.primary], error: SenderError.httpStatus(401)),
        ])
        let f = try RecoveryFixture([], roles: roles)
        defer { f.cleanUp() }
        _ = try await f.exportAndPreview()
        await f.model.send()
        #expect(f.model.manualSendOutcome?.result == .deliveryUnconfirmed)
        #expect(f.model.previewAddressLines == ["本次将发送到：receiver.example.test"], "未确认后也显示目标")

        f.settings.endpoint = "https://b.example.test/hook"
        #expect(f.model.previewAddressLines == ["原发送地址：receiver.example.test", "本次将发送到：b.example.test"])
        await f.model.send()
        let change = try #require(f.model.pendingAddressChange)
        await f.model.send(confirmingAddressChange: change)
        #expect(roles.endpoints.count == 2)
        #expect(f.model.manualSendOutcome?.result == .failure)

        let kept = try #require(f.settings.recoverableExport)
        #expect(f.model.previewAddressLines == ["本次将发送到：b.example.test"], "失败后目标行仍在")
        #expect(kept.hasDeliveryRisk)
        #expect(RecoveryCopy.priorRiskLine(kept) == "这份文件之前在 receiver.example.test 未确认送达，再发可能重复。")
    }

    /// 第 5 组不同配置的未确认：只留最近 4 组，并记下「不完整」，可能收到的主机不再算全部已知；存取后保持。
    @Test func overflowingUnconfirmedHistoryIsMarkedIncomplete() throws {
        let suite = "RecoverableExportTests.overflow.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func attempt(_ index: Int) -> AttemptHosts {
            AttemptHosts(configured: SendHosts(primary: "h\(index).example.test", backup: nil), attempted: .primary)
        }
        var kept = RecoverableExport.first(fileName: "HealthExport-overflow.json", attempt: attempt(1),
                                           outcome: .deliveryUnconfirmed, at: Date(), sampleCount: 3, byteCount: 10)
        for index in 2...4 {
            kept = kept.recording(attempt(index), outcome: .deliveryUnconfirmed, at: Date(), sampleCount: 3, byteCount: 10)
        }
        #expect(kept.unconfirmedAttemptsTruncated == nil)
        #expect(kept.possibleRecipients.allKnown, "4 组以内仍是全部")

        kept = kept.recording(attempt(5), outcome: .deliveryUnconfirmed, at: Date(), sampleCount: 3, byteCount: 10)
        let settings = AppSettings(defaults: defaults)
        settings.recoverableExport = kept
        let readBack = try #require(AppSettings(defaults: defaults).recoverableExport)
        #expect(readBack == kept)
        #expect(readBack.deliveryRisks.count == RecoverableExport.maxUnconfirmedAttempts)
        #expect(readBack.unconfirmedAttemptsTruncated == true)
        #expect(!readBack.possibleRecipients.allKnown)
        #expect(RecoveryCopy.reopenedStatus(readBack) == "上次未确认送达的文件 · 再发可能重复")
        #expect(RecoveryCopy.homeSubtitle(readBack) == "3 条样本")
        #expect(RecoveryCopy.priorRiskLine(readBack) == "这份文件之前曾未确认送达，再发可能重复。")

        // 之后的明确失败不清掉「不完整」。
        let failed = readBack.recording(attempt(6), outcome: .failure, at: Date(), sampleCount: 3, byteCount: 10)
        #expect(failed.unconfirmedAttemptsTruncated == true)
    }
}
