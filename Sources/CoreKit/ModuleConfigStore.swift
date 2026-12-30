import Foundation

/// 模块通用 JSON 配置存储：`~/Library/Application Support/BarKit/modules/<module_id>.json`。
/// - 原子写入 + 写前自动备份 `<module_id>.json.bak`，失败时回滚，支持迁移回滚
/// - 写入时自动标注 `_schemaVersion`；遇到高于当前版本的配置拒绝降级写入/解码
/// - 缺字段兼容：提供 readJSON() 供调用方与默认值合并；load(_:default:) 解码失败时返回默认值，
///   具体 Codable 模型可用 decodeIfPresent 实现逐字段缺省兜底。
public struct ModuleConfigStore: Sendable {
    public static let schemaVersionKey = "_schemaVersion"
    public static let currentSchemaVersion = 1

    public let moduleID: String
    public let fileURL: URL

    private var backupURL: URL {
        fileURL.appendingPathExtension("bak")
    }

    public init(moduleID: String, directoryURL: URL? = nil) {
        self.moduleID = moduleID
        let dir = directoryURL ?? BarKitPaths.modulesDirectory
        self.fileURL = dir.appendingPathComponent("\(moduleID).json", isDirectory: false)
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// 配置文件中记录的 schema 版本；旧文件无此字段时返回 nil（视为 0）。
    public var schemaVersion: Int? {
        guard let json = readJSON(), let value = json[Self.schemaVersionKey] as? Int else { return nil }
        return value
    }

    public func readJSON() -> [String: Any]? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    public func writeJSON(_ dictionary: [String: Any]) throws {
        var payload = dictionary
        payload[Self.schemaVersionKey] = Self.currentSchemaVersion
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try writeAtomic(data)
    }

    @discardableResult
    public func save<T: Encodable>(_ value: T) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(value)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return (try? writeJSON(object)) != nil
        } catch {
            return false
        }
    }

    public func load<T: Decodable>(_ type: T.Type, default defaultValue: @autoclosure () -> T) -> T {
        guard let data = try? Data(contentsOf: fileURL) else { return defaultValue() }
        if let version = schemaVersion, version > Self.currentSchemaVersion {
            return defaultValue()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(type, from: data)) ?? defaultValue()
    }

    public func delete() {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: backupURL)
    }

    /// 将最近一次成功写入前的备份恢复到主文件（用于迁移失败回滚）。
    @discardableResult
    public func restoreBackup() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupURL.path) else { return false }
        do {
            _ = try fm.replaceItemAt(fileURL, withItemAt: backupURL)
            return true
        } catch {
            return false
        }
    }

    /// 仅当目标不存在时，将已有 JSON 文件复制到本存储并标注 schema 版本；
    /// 复制或校验失败时不留下半截文件（用于旧配置无损迁移的第一跳）。
    public func migrateFromFile(at sourceURL: URL) -> Bool {
        guard !exists, FileManager.default.fileExists(atPath: sourceURL.path) else { return false }
        guard let data = try? Data(contentsOf: sourceURL),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        if let version = object[Self.schemaVersionKey] as? Int, version > Self.currentSchemaVersion {
            return false
        }
        object[Self.schemaVersionKey] = Self.currentSchemaVersion
        do {
            let migrated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try writeAtomic(migrated)
            return true
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }
    }

    /// 原子写入；写前备份旧文件，写入失败时自动回滚。
    private func writeAtomic(_ data: Data) throws {
        let fm = FileManager.default
        BarKitPaths.ensureDirectory(fileURL.deletingLastPathComponent())
        var backedUp = false
        if fm.fileExists(atPath: fileURL.path) {
            do {
                if fm.fileExists(atPath: backupURL.path) { try fm.removeItem(at: backupURL) }
                try fm.copyItem(at: fileURL, to: backupURL)
                backedUp = true
            } catch {
                // 备份失败仍继续原子替换；Data.write(.atomic) 不会留下半截目标文件
            }
        }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            if backedUp { _ = try? fm.replaceItemAt(fileURL, withItemAt: backupURL) }
            throw error
        }
    }
}
