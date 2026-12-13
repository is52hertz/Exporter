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

    init(directory: URL, legacyDirectory: URL? = nil) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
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
    @discardableResult
    func prepareDirectory() throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: Self.fileAttributes)
        // 已存在的目录也显式设一次保护等级。
        try? fileManager.setAttributes(Self.fileAttributes, ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
        return directory
    }

    /// 文件是否在导出目录里（只按所在目录判断）。
    func contains(_ url: URL) -> Bool {
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            == directory.resolvingSymlinksInPath().standardizedFileURL.path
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
