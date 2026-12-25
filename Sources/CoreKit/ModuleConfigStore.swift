import Foundation

/// 模块通用 JSON 配置存储：`~/Library/Application Support/BarKit/modules/<module_id>.json`。
/// - 写入采用 Data.write(options: .atomic)（同目录临时文件 + 原子替换）
/// - 缺字段兼容：提供 readJSON() 供调用方与默认值合并；load(_:default:) 解码失败时返回默认值，
///   具体 Codable 模型可用 decodeIfPresent 实现逐字段缺省兜底。
public struct ModuleConfigStore: Sendable {
    public let moduleID: String
    public let fileURL: URL

    public init(moduleID: String, directoryURL: URL? = nil) {
        self.moduleID = moduleID
        let dir = directoryURL ?? BarKitPaths.modulesDirectory
        self.fileURL = dir.appendingPathComponent("\(moduleID).json", isDirectory: false)
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    public func readJSON() -> [String: Any]? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    public func writeJSON(_ dictionary: [String: Any]) throws {
        BarKitPaths.ensureDirectory(fileURL.deletingLastPathComponent())
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: fileURL, options: .atomic)
    }

    @discardableResult
    public func save<T: Encodable>(_ value: T) -> Bool {
        do {
            BarKitPaths.ensureDirectory(fileURL.deletingLastPathComponent())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(value)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public func load<T: Decodable>(_ type: T.Type, default defaultValue: @autoclosure () -> T) -> T {
        guard let data = try? Data(contentsOf: fileURL) else { return defaultValue() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(type, from: data)) ?? defaultValue()
    }

    public func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// 仅当目标不存在时，将已有 JSON 文件复制到本存储（用于旧配置无损迁移的第一跳）。
    public func migrateFromFile(at sourceURL: URL) -> Bool {
        guard !exists, FileManager.default.fileExists(atPath: sourceURL.path) else { return false }
        BarKitPaths.ensureDirectory(fileURL.deletingLastPathComponent())
        do {
            try FileManager.default.copyItem(at: sourceURL, to: fileURL)
            return true
        } catch {
            return false
        }
    }
}
