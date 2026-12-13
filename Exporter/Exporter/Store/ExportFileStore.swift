//
//  ExportFileStore.swift
//  Exporter
//
//  手动导出文件的专用目录：明确的文件保护、不进备份、启动时清理过期文件。
//

import Foundation

/// 手动导出文件（含写入中的 .partial）放在专用目录里。
///
/// 文件保护选 `completeUntilFirstUserAuthentication`：开机后首次解锁前不可读，之后锁屏也能读。
/// 选它而不是 `complete`，是因为锁屏后正在进行的上传仍要从文件读取（`complete` 会在锁屏约 10 秒后让文件不可读，上传中断）。
nonisolated struct ExportFileStore: Sendable {
    /// 导出文件目录。
    let directory: URL
    /// 旧版本写导出文件的目录（系统临时目录）；启动清理时一并删掉旧的 `HealthExport-*.json` 残留。
    let legacyDirectory: URL?
    /// 给目录设保护等级、排除备份。失败时抛出，导出在写第一块之前停下（测试可替换以注入失败）。
    let protectDirectory: @Sendable (URL) throws -> Void

    init(directory: URL, legacyDirectory: URL? = nil,
         protectDirectory: @escaping @Sendable (URL) throws -> Void = ExportFileStore.applyProtection) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
        self.protectDirectory = protectDirectory
    }

    /// Application Support/Exports。
    static var live: ExportFileStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ExportFileStore(directory: base.appendingPathComponent("Exports", isDirectory: true),
                               legacyDirectory: FileManager.default.temporaryDirectory)
    }

    /// 修改时间在这之内的文件视为可能正在写入 / 使用，清理时不动（防止与刚开始的导出竞争）。
    static let inUseGracePeriod: TimeInterval = 60

    /// 新建文件用的属性（明确的文件保护等级）。
    static var fileAttributes: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    }

    /// 确保目录存在，带明确的文件保护，并排除在备份之外。返回目录 URL。
    /// 任何一步失败都抛出：不能在没有保护或会进备份的目录里写健康数据。
    @discardableResult
    func prepareDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: Self.fileAttributes)
        try protectDirectory(directory)
        return directory
    }

    /// 已存在的目录也显式设一次保护等级，并排除备份。
    static let applyProtection: @Sendable (URL) throws -> Void = { directory in
        try FileManager.default.setAttributes(fileAttributes, ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try url.setResourceValues(values)
    }

    /// 文件是否在导出目录里（只按所在目录判断）。
    func contains(_ url: URL) -> Bool {
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            == directory.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: 合法导出文件（恢复、替换删除、上传共用）

    /// 本应用生成的导出文件名：`HealthExport-….json`，不含路径分隔符或 `..`。
    /// 恢复标记里读回的文件名先过这一关，损坏的标记不能指向目录外或任意文件。
    static func isExportFileName(_ name: String) -> Bool {
        name.hasPrefix("HealthExport-") && name.hasSuffix(".json") && name.utf8.count <= 255
            && !name.contains("/") && !name.contains("\\") && !name.contains("..") && !name.contains("\0")
    }

    /// 导出目录里叫这个名字的文件；名字不合法时为 nil。
    func exportFileURL(named name: String) -> URL? {
        guard Self.isExportFileName(name) else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    /// 是导出目录里、名字合法的导出文件（不检查是否存在）。
    func isExportFile(_ url: URL) -> Bool {
        url.isFileURL && Self.isExportFileName(url.lastPathComponent) && contains(url)
    }

    enum FileState: Equatable, Sendable {
        /// 普通文件（不跟随符号链接），可以打开读取。
        case regular(byteCount: Int)
        /// 确实不存在。
        case missing
        /// 存在但不是普通文件（目录、符号链接等）。
        case notRegularFile
        /// 暂时读不出（权限、保护等级、I/O 错误）：不当作已不存在。
        case unreadable
    }

    /// 查看文件状态并试着打开读取（不读内容）。在后台线程调用。
    static func inspect(_ url: URL) -> FileState {
        let attributes: [FileAttributeKey: Any]
        do {
            // attributesOfItem 不跟随最后一级的符号链接。
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            return isMissing(error) ? .missing : .unreadable
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return .notRegularFile }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            try? handle.close()
        } catch {
            return isMissing(error) ? .missing : .unreadable
        }
        return .regular(byteCount: (attributes[.size] as? NSNumber)?.intValue ?? 0)
    }

    static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
           error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error { return isMissing(underlying) }
        return false
    }

    /// 删除导出目录里不在 keeping（文件名）中、且修改时间早于宽限期的文件；
    /// 旧临时目录里只删本应用命名的 `HealthExport-*.json(.partial)`。返回删掉的文件。在后台线程调用。
    @discardableResult
    func removeStaleFiles(keeping names: Set<String>, now: Date) -> [URL] {
        let fileManager = FileManager.default
        var removed: [URL] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        if let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                            options: [.skipsHiddenFiles]) {
            for item in items where !names.contains(item.lastPathComponent) && Self.isStale(item, now: now) {
                if (try? fileManager.removeItem(at: item)) != nil { removed.append(item) }
            }
        }
        if let legacyDirectory,
           let items = try? fileManager.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: keys,
                                                            options: [.skipsHiddenFiles]) {
            for item in items where Self.isLegacyExportName(item.lastPathComponent) && Self.isStale(item, now: now) {
                if (try? fileManager.removeItem(at: item)) != nil { removed.append(item) }
            }
        }
        return removed
    }

    private static func isLegacyExportName(_ name: String) -> Bool {
        name.hasPrefix("HealthExport-") && (name.hasSuffix(".json") || name.hasSuffix(".json.partial"))
    }

    private static func isStale(_ url: URL, now: Date) -> Bool {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
        guard values?.isRegularFile != false else { return false }
        let modified = values?.contentModificationDate ?? .distantPast
        return now.timeIntervalSince(modified) > inUseGracePeriod
    }
}
