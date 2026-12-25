import Foundation

/// 旧 ProxyBridge 数据目录 → BarKit 模块目录的一次性无损迁移。
/// 规则：新目录为空且旧目录存在时复制全部文件；不删除旧目录。
enum ProxyBridgeDataMigrator {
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
        let existing = (try? fm.contentsOfDirectory(atPath: target.path)) ?? []
        guard existing.isEmpty else { return [] }
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        var copied: [URL] = []
        guard let entries = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return copied
        }
        for source in entries where (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let dest = target.appendingPathComponent(source.lastPathComponent)
            if (try? fm.copyItem(at: source, to: dest)) != nil {
                copied.append(dest)
            }
        }
        return copied
    }
}
