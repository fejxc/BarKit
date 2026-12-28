import Foundation

/// 旧 ProxyBridge 数据目录 → BarKit 模块目录的可回滚、幂等无损迁移。
/// - 以 `.barkit-migration-complete` 标记避免重复迁移
/// - 支持断点续传（目标已有文件跳过，缺失文件补齐）与子目录递归
/// - 单次迁移中任一步失败则清理本次新复制的文件，不破坏已有数据；不删除旧目录
enum ProxyBridgeDataMigrator {
    static let markerFileName = ".barkit-migration-complete"
    static let markerContent = "BarKit ProxyBridge legacy migration v1\n"

    static func legacyDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ProxyBridge", isDirectory: true)
    }

    static func targetDirectory() -> URL {
        ProfileRepository.defaultDirectory()
    }

    @discardableResult
    static func migrateIfNeeded(from legacy: URL = legacyDirectory(), to target: URL = targetDirectory()) -> [URL] {
        let fm = FileManager.default
        guard legacy != target, fm.fileExists(atPath: legacy.path) else { return [] }
        let marker = target.appendingPathComponent(markerFileName)
        guard !fm.fileExists(atPath: marker.path) else { return [] }

        guard let enumerator = fm.enumerator(at: legacy, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        let sources = enumerator.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .filter { $0.lastPathComponent != markerFileName }
        guard !sources.isEmpty else {
            writeMarker(at: target, marker: marker)
            return []
        }

        let legacyRoot = legacy.standardizedFileURL.resolvingSymlinksInPath().path
        var copied: [URL] = []
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for source in sources {
                let relative = Self.relativePath(of: source, under: legacy, resolvedRoot: legacyRoot)
                let dest = target.appendingPathComponent(relative, isDirectory: false)
                guard !fm.fileExists(atPath: dest.path) else { continue }
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: dest)
                copied.append(dest)
            }
            writeMarker(at: target, marker: marker)
            return copied
        } catch {
            // 回滚本次新建的文件，保留目标中此前已存在的配置
            for dest in copied.reversed() {
                try? fm.removeItem(at: dest)
            }
            return []
        }
    }

    /// 枚举器可能返回 /private/var 而调用方传入 /var，需同时兼容两种前缀。
    private static func relativePath(of source: URL, under legacy: URL, resolvedRoot: String) -> String {
        let resolvedSource = source.standardizedFileURL.resolvingSymlinksInPath().path
        if resolvedSource.hasPrefix(resolvedRoot + "/") {
            return String(resolvedSource.dropFirst(resolvedRoot.count + 1))
        }
        if source.path.hasPrefix(legacy.path + "/") {
            return String(source.path.dropFirst(legacy.path.count + 1))
        }
        return source.lastPathComponent
    }

    private static func writeMarker(at target: URL, marker: URL) {
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try? Data(markerContent.utf8).write(to: marker, options: .atomic)
    }
}
