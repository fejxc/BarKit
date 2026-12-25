import Foundation

/// BarKit 全局路径与应用标识。
public enum BarKitPaths {
    public static let appName = "BarKit"
    public static let bundleID = "dev.sunyun.barkit"
    public static let signingIdentity = "BarKit Local Signing"
    public static let cacheLockFileName = "dev.sunyun.barkit.single.lock"

    public static var homeDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// `~/Library/Application Support/BarKit`
    public static var applicationSupportDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Application Support/BarKit", isDirectory: true)
    }

    /// `~/Library/Application Support/BarKit/modules`
    public static var modulesDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("modules", isDirectory: true)
    }

    /// `~/Library/Logs/BarKit`
    public static var logsDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Logs/BarKit", isDirectory: true)
    }

    /// `~/Library/Caches/dev.sunyun.barkit.single.lock`
    public static var defaultLockFilePath: String {
        homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
            .appendingPathComponent(cacheLockFileName).path
    }

    static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
