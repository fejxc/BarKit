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
    private var fileSizeLimit: Int = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "dev.sunyun.barkit.logdisk", qos: .utility)
    private var handles: [String: FileHandle] = [:]
    private var fileSizes: [String: Int] = [:]
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    init(directoryURL: URL, fileSizeLimit: Int = 2 * 1024 * 1024) {
        self.directoryURL = directoryURL
        self.fileSizeLimit = fileSizeLimit
        BarKitPaths.ensureDirectory(directoryURL)
        queue.sync { _ = openHandle(for: "app") }
    }

    deinit {
        for handle in handles.values {
            try? handle.close()
        }
    }

    func setFileSizeLimit(_ limit: Int) {
        queue.async { self.fileSizeLimit = limit }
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
        let endOffset = (try? handle.seekToEnd()) ?? 0
        handles[key] = handle
        fileSizes[key] = Int(endOffset)
        return handle
    }

    private func write(_ entry: LogEntry) {
        let key = entry.moduleID ?? "app"
        let target = url(for: key)
        if (fileSizes[key] ?? 0) > fileSizeLimit {
            rotate(key: key, url: target)
        }
        guard let handle = openHandle(for: key) else { return }
        let line = "\(dateFormatter.string(from: entry.timestamp)) [\(entry.level.displayName)] \(entry.message)\n"
        let data = Data(line.utf8)
        do {
            try handle.write(contentsOf: data)
            fileSizes[key, default: 0] += data.count
        } catch {
            Logger(subsystem: BarKitPaths.bundleID, category: "logs")
                .error("磁盘日志写入失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func rotate(key: String, url: URL) {
        try? handles[key]?.close()
        handles.removeValue(forKey: key)
        fileSizes[key] = 0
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

    private static let exportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    public var fileSizeLimit: Int = 2 * 1024 * 1024 {
        didSet { writer?.setFileSizeLimit(fileSizeLimit) }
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
        self.writer = DiskLogWriter(directoryURL: dir, fileSizeLimit: fileSizeLimit)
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

    public func exportText(moduleID: String? = nil, redacted: Bool = true, limit: Int? = nil) -> String {
        let filtered = entries.filter { moduleID == nil || $0.moduleID == moduleID }
        let slice: ArraySlice<LogEntry>
        if let limit, limit > 0, filtered.count > limit {
            slice = filtered.suffix(limit)
        } else {
            slice = filtered[...]
        }
        return slice.map { entry in
            let body = redacted ? LogRedaction.redact(entry.message, options: .all) : entry.message
            return "\(Self.exportDateFormatter.string(from: entry.timestamp)) [\(entry.level.displayName)] \(body)"
        }
        .joined(separator: "\n")
    }
}
