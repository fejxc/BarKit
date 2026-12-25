import Foundation
import OSLog
import Observation

public enum LogLevel: String, Codable, Sendable, CaseIterable {
    case info, success, warning, error

    public var displayName: String {
        switch self {
        case .info: return "信息"
        case .success: return "成功"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }
}

public struct LogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let moduleID: String?
    /// 可选通用业务标签（如某模块内的对象标识），供模块内筛选使用。
    public let tag: String?
    public let level: LogLevel
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), moduleID: String?, tag: String? = nil, level: LogLevel, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.moduleID = moduleID
        self.tag = tag
        self.level = level
        self.message = message
    }
}

/// 独立于 MainActor 的磁盘写入器：句柄与串行队列封装在此，避免跨线程访问隔离状态。
private final class DiskLogWriter: @unchecked Sendable {
    let directoryURL: URL
    var fileSizeLimit: Int = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "dev.sunyun.barkit.logdisk", qos: .utility)
    private var handles: [String: FileHandle] = [:]

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        BarKitPaths.ensureDirectory(directoryURL)
        queue.sync { _ = openHandle(for: "app") }
    }

    func writeAsync(_ entry: LogEntry) {
        queue.async { self.write(entry) }
    }

    private func url(for key: String) -> URL {
        directoryURL.appendingPathComponent("\(key).log", isDirectory: false)
    }

    private func openHandle(for key: String) -> FileHandle? {
        if let existing = handles[key] { return existing }
        let url = url(for: key)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        handles[key] = handle
        return handle
    }

    private func write(_ entry: LogEntry) {
        let key = entry.moduleID ?? "app"
        let target = url(for: key)
        if let size = try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int,
           size > fileSizeLimit {
            rotate(key: key, url: target)
        }
        guard let handle = openHandle(for: key) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(formatter.string(from: entry.timestamp)) [\(entry.level.displayName)] \(entry.message)\n"
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            Logger(subsystem: BarKitPaths.bundleID, category: "logs")
                .error("磁盘日志写入失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func rotate(key: String, url: URL) {
        handles[key]?.closeFile()
        handles.removeValue(forKey: key)
        let archived = url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".log.1")
        try? FileManager.default.removeItem(at: archived)
        try? FileManager.default.moveItem(at: url, to: archived)
        _ = openHandle(for: key)
    }
}

/// 分模块日志（内存环形缓冲 + 按模块落盘 + OSLog 镜像）。
/// 落盘位置：`~/Library/Logs/BarKit/<module_id>.log`（宿主为 `app.log`）。
/// 所有写入先经 LogRedaction.sanitizeForStorage，身份类信息不明文落盘。
@MainActor
@Observable
public final class LogStore {
    nonisolated public static let capacity = 500
    public static let shared = LogStore()

    public var fileSizeLimit: Int = 2 * 1024 * 1024 {
        didSet { writer?.fileSizeLimit = fileSizeLimit }
    }
    public private(set) var directoryURL: URL?
    private var writer: DiskLogWriter?
    private var entries: [LogEntry] = []
    private let osLog = Logger(subsystem: BarKitPaths.bundleID, category: "logs")

    /// - `persistToDisk: false` 仅内存，供测试使用。
    public init(directoryURL: URL? = nil, persistToDisk: Bool = true) {
        guard persistToDisk else { return }
        let dir = directoryURL ?? BarKitPaths.logsDirectory
        self.directoryURL = dir
        let disk = DiskLogWriter(directoryURL: dir)
        disk.fileSizeLimit = fileSizeLimit
        self.writer = disk
        append("BarKit 启动（日志目录：\(dir.path)）", level: .info, moduleID: nil)
    }

    @discardableResult
    public func append(_ message: String, level: LogLevel = .info, moduleID: String? = nil, tag: String? = nil) -> LogEntry {
        let text = LogRedaction.sanitizeForStorage(message)
        let entry = LogEntry(moduleID: moduleID, tag: tag, level: level, message: text)
        entries.append(entry)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        switch level {
        case .info: osLog.info("\(text, privacy: .private)")
        case .success: osLog.notice("\(text, privacy: .private)")
        case .warning: osLog.warning("\(text, privacy: .private)")
        case .error: osLog.error("\(text, privacy: .private)")
        }
        writer?.writeAsync(entry)
        return entry
    }

    public func allEntries() -> [LogEntry] { entries }

    public func entries(for moduleID: String?) -> [LogEntry] {
        entries.filter { $0.moduleID == moduleID }
    }

    public func removeAll() { entries.removeAll() }

    public func exportText(moduleID: String? = nil, redacted: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return entries.filter { moduleID == nil || $0.moduleID == moduleID }
            .map { entry in
                let body = redacted ? LogRedaction.redact(entry.message, options: .all) : entry.message
                return "\(formatter.string(from: entry.timestamp)) [\(entry.level.displayName)] \(body)"
            }
            .joined(separator: "\n")
    }
}
