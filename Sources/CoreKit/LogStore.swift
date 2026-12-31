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
/// 写入按批合并：一次 syscall 落多行，避免日志突发时每条日志一次 write 唤醒。
private final class DiskLogWriter: @unchecked Sendable {
    let directoryURL: URL
    private var fileSizeLimit: Int = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "dev.sunyun.barkit.logdisk", qos: .utility)
    private var handles: [String: FileHandle] = [:]
    private var fileSizes: [String: Int] = [:]
    private var timeBuffer = tm()
    private var dateBuffer = [CChar](repeating: 0, count: 32)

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

    func writeBatch(_ entries: [LogEntry]) {
        guard !entries.isEmpty else { return }
        queue.async { self.performWrite(entries) }
    }

    /// 同步写出并排空队列（退出前保证不丢最后一批日志）。
    func flushSync() {
        queue.sync {}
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

    /// 仅在本队列调用：按模块聚合后每模块一次 write；同一秒内的日志复用时间戳字符串。
    private func performWrite(_ entries: [LogEntry]) {
        var grouped: [String: Data] = [:]
        var cachedSecond: Int64 = .min
        var cachedTimestamp = ""
        for entry in entries {
            let second = Int64(entry.timestamp.timeIntervalSince1970)
            if second != cachedSecond {
                cachedSecond = second
                cachedTimestamp = formatTimestamp(entry.timestamp)
            }
            let key = entry.moduleID ?? "app"
            var data = grouped[key] ?? Data()
            if data.isEmpty { data.reserveCapacity(entries.count * 64) }
            let line = "\(cachedTimestamp) [\(entry.level.displayName)] \(entry.message)\n"
            data.append(contentsOf: line.utf8)
            grouped[key] = data
        }
        for (key, data) in grouped {
            write(data, key: key)
        }
    }

    /// 免 DateFormatter 分配的时间戳（localtime_r + strftime 复用缓冲区）。
    private func formatTimestamp(_ date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970)
        localtime_r(&seconds, &timeBuffer)
        dateBuffer.withUnsafeMutableBufferPointer { buffer in
            _ = strftime(buffer.baseAddress!, buffer.count, "%Y-%m-%d %H:%M:%S", &timeBuffer)
        }
        return String(cString: dateBuffer)
    }

    private func write(_ data: Data, key: String) {
        guard !data.isEmpty else { return }
        let target = url(for: key)
        if (fileSizes[key] ?? 0) > fileSizeLimit {
            rotate(key: key, url: target)
        }
        guard let handle = openHandle(for: key) else { return }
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
    /// 磁盘写入批处理：40ms 或 128 条触发一次批量写，日志突发时 syscall/唤醒降两个数量级。
    nonisolated private static let flushDelayNanos: UInt64 = 40_000_000
    nonisolated private static let maxBatchSize = 128
    private var pendingEntries: [LogEntry] = []
    private var pendingFlushTask: Task<Void, Never>?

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
        if writer != nil {
            pendingEntries.append(entry)
            if pendingEntries.count >= Self.maxBatchSize {
                flushPendingBatch()
            } else if pendingFlushTask == nil {
                pendingFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: Self.flushDelayNanos)
                    guard !Task.isCancelled else { return }
                    self?.flushPendingBatch()
                }
            }
        }
        return entry
    }

    private func flushPendingBatch() {
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        guard let writer, !pendingEntries.isEmpty else {
            pendingEntries.removeAll(keepingCapacity: true)
            return
        }
        let batch = pendingEntries
        pendingEntries.removeAll(keepingCapacity: true)
        writer.writeBatch(batch)
    }

    /// 同步落盘：退出前调用，保证最后一批日志不丢失。
    public func flush() {
        if !pendingEntries.isEmpty, let writer {
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            let batch = pendingEntries
            pendingEntries.removeAll(keepingCapacity: true)
            writer.writeBatch(batch)
        }
        writer?.flushSync()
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
