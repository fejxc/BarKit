import AppKit
import CryptoKit
import Foundation

/// 宿主应用更新信息。
public struct AppUpdateInfo: Equatable, Sendable {
    public var latestVersion: String
    public var releaseURL: URL
    public var dmgURL: URL?
    public var sha256URL: URL?

    public init(
        latestVersion: String,
        releaseURL: URL,
        dmgURL: URL? = nil,
        sha256URL: URL? = nil
    ) {
        self.latestVersion = latestVersion
        self.releaseURL = releaseURL
        self.dmgURL = dmgURL
        self.sha256URL = sha256URL
    }
}

/// 语义化版本号解析与比较（纯函数）。
public enum AppVersion {
    /// `1.10.0 > 1.9.0`；任一侧无法解析时返回 false，避免误报更新。
    public static func isNewer(candidate: String, current: String) -> Bool {
        let c = parse(candidate)
        let cur = parse(current)
        guard !c.isEmpty, !cur.isEmpty else { return false }
        for i in 0..<max(c.count, cur.count) {
            let a = i < c.count ? c[i] : 0
            let b = i < cur.count ? cur[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    public static func isValid(_ value: String) -> Bool {
        !parse(value).isEmpty
    }

    private static func parse(_ value: String) -> [Int] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let parts = normalized.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return [] }
        return parts.compactMap { $0 }
    }
}

/// 更新检查抽象（便于测试注入）。
@MainActor
public protocol AppUpdateChecking: AnyObject {
    func latestRelease() async -> AppUpdateInfo?
}

/// 基于 GitHub Releases `latest` API 的更新检查实现（匿名只读 GET，无遥测）。
@MainActor
public final class GitHubAppUpdateChecker: AppUpdateChecking {
    public let repoSlug: String
    private let session: URLSession

    public init(repoSlug: String = "fejxc/BarKit") {
        self.repoSlug = repoSlug
        self.session = URLSession(configuration: .ephemeral)
    }

    private func latestReleaseAPIURL() -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(repoSlug)/releases/latest"
        return components.url
    }

    public func latestRelease() async -> AppUpdateInfo? {
        guard let url = latestReleaseAPIURL() else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String,
              let page = object["html_url"] as? String,
              let pageURL = URL(string: page) else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard AppVersion.isValid(version) else { return nil }

        var dmgURL: URL?
        var sha256URL: URL?
        if let assets = object["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let name = asset["name"] as? String,
                      let link = asset["browser_download_url"] as? String,
                      let linkURL = URL(string: link) else { continue }
                if name.hasSuffix("universal.dmg") { dmgURL = linkURL }
                if name.hasSuffix(".dmg.sha256") { sha256URL = linkURL }
            }
        }
        return AppUpdateInfo(latestVersion: version, releaseURL: pageURL, dmgURL: dmgURL, sha256URL: sha256URL)
    }
}

/// 更新安装抽象（便于测试注入）。
@MainActor
public protocol AppUpdateInstalling: AnyObject {
    func download(url: URL, progress: @escaping (Double) -> Void) async -> URL?
    func fetchExpectedSHA256(url: URL) async -> String?
    func verify(file: URL, expectedHex: String) async -> Bool
    func install(dmg: URL, expectedVersion: String) async -> Bool
}

/// BarKit 通用 DMG 下载、SHA-256 校验与同卷原子替换安装器。
@MainActor
public final class BarKitDMGInstaller: AppUpdateInstalling {
    private let session: URLSession
    public var stepLog: ((String) -> Void)?

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: config)
    }

    // MARK: - 下载

    private final class ProgressDelegate: NSObject, URLSessionTaskDelegate {
        let reporter: DownloadProgress
        init(reporter: DownloadProgress) { self.reporter = reporter }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            Task { @MainActor [reporter] in reporter.observe(task.progress) }
        }
    }

    @MainActor
    final class DownloadProgress {
        private var progress: ((Double) -> Void)?
        private var lastValue: Double = 0
        private var observation: NSKeyValueObservation?

        init(_ progress: @escaping (Double) -> Void) { self.progress = progress }

        func observe(_ taskProgress: Progress) {
            guard progress != nil else { return }
            observation = taskProgress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] _, change in
                guard let value = change.newValue else { return }
                Task { @MainActor in self?.report(value) }
            }
        }

        func report(_ value: Double) {
            guard let progress, value > lastValue, value < 1 else { return }
            lastValue = value
            progress(value)
        }

        func finish(success: Bool) {
            observation = nil
            let callback = progress
            progress = nil
            if success { callback?(1) }
        }
    }

    public func download(url: URL, progress: @escaping (Double) -> Void) async -> URL? {
        let reporter = DownloadProgress(progress)
        let delegate = ProgressDelegate(reporter: reporter)
        var destination: URL?
        defer { reporter.finish(success: destination != nil) }
        do {
            let (tempURL, response) = try await session.download(for: URLRequest(url: url), delegate: delegate)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let target = FileManager.default.temporaryDirectory
                .appendingPathComponent("BarKit-update-\(UUID().uuidString).dmg")
            try FileManager.default.moveItem(at: tempURL, to: target)
            destination = target
            return target
        } catch {
            return nil
        }
    }

    // MARK: - SHA-256 校验

    public func fetchExpectedSHA256(url: URL) async -> String? {
        guard let (data, response) = try? await session.data(for: URLRequest(url: url)),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return Self.parseSHA256Hex(String(decoding: data, as: UTF8.self))
    }

    public nonisolated static func parseSHA256Hex(_ text: String) -> String? {
        let hex = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex.lowercased()
    }

    public func verify(file: URL, expectedHex: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            Self.verifyFileContents(file: file, expectedHex: expectedHex)
        }.value
    }

    private nonisolated static func verifyFileContents(file: URL, expectedHex: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 4 * 1024 * 1024
        while true {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == expectedHex.lowercased()
    }

    // MARK: - 挂载、验签与同卷原子替换

    public func install(dmg: URL, expectedVersion: String) async -> Bool {
        let stepLog = self.stepLog
        return await Task.detached(priority: .userInitiated) { [stepLog] in
            Self.performInstall(dmg: dmg, expectedVersion: expectedVersion) { msg in
                Task { @MainActor [stepLog] in stepLog?(msg) }
            }
        }.value
    }

    private nonisolated static func validateAppBundle(_ appURL: URL, expectedVersion: String) -> Bool {
        guard let info = Bundle(url: appURL),
              let identifier = info.bundleIdentifier,
              identifier == BarKitPaths.bundleID else { return false }
        guard let version = info.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              version == expectedVersion else { return false }
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--verify", "--deep", "--strict", appURL.path]
        codesign.standardOutput = Pipe()
        codesign.standardError = Pipe()
        do { try codesign.run() } catch { return false }
        guard ProcessRunLimit.wait(codesign, timeout: 10) else { return false }
        return codesign.terminationStatus == 0
    }

    private nonisolated static func performInstall(
        dmg: URL,
        expectedVersion: String,
        onStep: @escaping @Sendable (String) -> Void
    ) -> Bool {
        guard let volumePath = mount(dmg) else {
            onStep("更新安装：hdiutil attach 失败（DMG 无法挂载）")
            return false
        }
        onStep("更新安装：DMG 已挂载至 \(volumePath)")
        let mountedApp = URL(fileURLWithPath: volumePath).appendingPathComponent("\(BarKitPaths.appName).app")
        guard FileManager.default.fileExists(atPath: mountedApp.path),
              validateAppBundle(mountedApp, expectedVersion: expectedVersion) else {
            onStep("更新安装：挂载卷内 BarKit.app 校验未通过（Bundle ID / 版本 / codesign）")
            detach(volumePath)
            return false
        }

        let installedURL = URL(fileURLWithPath: "/Applications/\(BarKitPaths.appName).app")
        guard Bundle.main.bundleURL.path.hasPrefix("/Applications/") else {
            onStep("更新安装：当前非 /Applications 运行，已打开挂载卷（请手动拖入应用程序目录）")
            Task { @MainActor in NSWorkspace.shared.open(URL(fileURLWithPath: volumePath)) }
            return true
        }
        defer { detach(volumePath) }

        let stagingURL = URL(fileURLWithPath: "/Applications/.\(BarKitPaths.appName).app.new")
        try? FileManager.default.removeItem(at: stagingURL)
        do { try FileManager.default.copyItem(at: mountedApp, to: stagingURL) }
        catch {
            onStep("更新安装：复制到暂存目录失败：\(LogRedaction.sanitize(error.localizedDescription))")
            return false
        }
        guard validateAppBundle(stagingURL, expectedVersion: expectedVersion) else {
            onStep("更新安装：暂存副本校验未通过（复制损坏拦截）")
            try? FileManager.default.removeItem(at: stagingURL)
            return false
        }

        let backupURL = URL(fileURLWithPath: "/Applications/.\(BarKitPaths.appName).app.old")
        try? FileManager.default.removeItem(at: backupURL)
        let hadOld = FileManager.default.fileExists(atPath: installedURL.path)
        if hadOld {
            do { try FileManager.default.moveItem(at: installedURL, to: backupURL) }
            catch {
                onStep("更新安装：旧版让位失败：\(LogRedaction.sanitize(error.localizedDescription))")
                try? FileManager.default.removeItem(at: stagingURL)
                return false
            }
        }
        do { try FileManager.default.moveItem(at: stagingURL, to: installedURL) }
        catch {
            if hadOld { try? FileManager.default.moveItem(at: backupURL, to: installedURL) }
            onStep("更新安装：新版上位失败（已回滚）：\(LogRedaction.sanitize(error.localizedDescription))")
            try? FileManager.default.removeItem(at: stagingURL)
            return false
        }
        try? FileManager.default.removeItem(at: backupURL)
        return true
    }

    /// 启动时清理或恢复上次更新可能中断的原子切换。
    public nonisolated static func recoverInterruptedSwap() -> (message: String, restored: Bool)? {
        let fm = FileManager.default
        let installed = URL(fileURLWithPath: "/Applications/\(BarKitPaths.appName).app")
        let backup = URL(fileURLWithPath: "/Applications/.\(BarKitPaths.appName).app.old")
        let staging = URL(fileURLWithPath: "/Applications/.\(BarKitPaths.appName).app.new")
        try? fm.removeItem(at: staging)
        guard !fm.fileExists(atPath: installed.path) else {
            try? fm.removeItem(at: backup)
            return nil
        }
        guard fm.fileExists(atPath: backup.path) else { return nil }
        do {
            try fm.moveItem(at: backup, to: installed)
            return (message: "检测到上次更新在切换阶段被中断，已从备份恢复 /Applications/BarKit.app", restored: true)
        } catch {
            return (message: "上次更新中断后恢复备份失败：\(LogRedaction.sanitize(error.localizedDescription))", restored: false)
        }
    }

    private nonisolated static func mount(_ dmg: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-nobrowse", "-readonly", dmg.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.split(separator: "\n").compactMap { line -> String? in
            guard let range = line.range(of: "/Volumes/") else { return nil }
            return line[range.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }.last
    }

    private nonisolated static func detach(_ volumePath: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", volumePath, "-force"]
        try? process.run()
    }
}

/// BarKit 宿主统一更新管理器：检查更新、下载校验、替换并重启。
@MainActor
public final class AppUpdateManager: ObservableObject {
    public enum CheckState: Equatable {
        case idle
        case checking
        case upToDate
        case failed(String)
    }

    public enum InstallState: Equatable {
        case idle
        case downloading(Double)
        case verifying
        case installing
        case failed(String)
    }

    private static let autoCheckKey = "dev.sunyun.barkit.autoCheckUpdates"

    @Published public private(set) var availableUpdate: AppUpdateInfo?
    @Published public private(set) var checkState: CheckState = .idle
    @Published public private(set) var installState: InstallState = .idle
    @Published public var autoCheckEnabled: Bool {
        didSet { defaults.set(autoCheckEnabled, forKey: Self.autoCheckKey) }
    }

    public var relaunchAfterUpdate: (() -> Void)?

    private let checker: (any AppUpdateChecking)?
    private let installer: (any AppUpdateInstalling)?
    private let logStore: LogStore
    private let defaults: UserDefaults
    private let currentVersionProvider: () -> String
    private let releaseFallbackURL: URL?
    private var eventToken: UUID?
    /// 最近一次检查是否成功访问到发布服务（与「是否有新版本」区分）。
    private var lastCheckReachedService = false

    public var currentVersion: String {
        currentVersionProvider()
    }

    public init(
        checker: (any AppUpdateChecking)? = nil,
        installer: (any AppUpdateInstalling)? = nil,
        useDefaultServices: Bool = true,
        logStore: LogStore? = nil,
        defaults: UserDefaults = .standard,
        repoSlug: String = "fejxc/BarKit",
        currentVersionProvider: (() -> String)? = nil
    ) {
        self.checker = checker ?? (useDefaultServices ? GitHubAppUpdateChecker(repoSlug: repoSlug) : nil)
        let resolvedInstaller = installer ?? (useDefaultServices ? BarKitDMGInstaller() : nil)
        self.installer = resolvedInstaller
        self.logStore = logStore ?? LogStore.shared
        self.defaults = defaults
        self.currentVersionProvider = currentVersionProvider ?? {
            (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
        }
        var fallbackComponents = URLComponents()
        fallbackComponents.scheme = "https"
        fallbackComponents.host = "github.com"
        fallbackComponents.path = "/\(repoSlug)/releases"
        self.releaseFallbackURL = fallbackComponents.url
        if defaults.object(forKey: Self.autoCheckKey) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = defaults.bool(forKey: Self.autoCheckKey)
        }
        if let dmgInstaller = resolvedInstaller as? BarKitDMGInstaller {
            dmgInstaller.stepLog = { [weak self] message in
                self?.logStore.append(message, level: .info, moduleID: nil)
            }
        }
    }

    deinit {
        if let token = eventToken {
            Task { @MainActor in SystemEventBus.shared.unsubscribe(token) }
        }
    }

    /// 启动后台自动检查：延迟 3 秒执行，失败后 60 秒重试一次，并监听网络恢复事件补查。
    public func startAutomaticChecks(eventBus: SystemEventBus? = nil) {
        let bus = eventBus ?? SystemEventBus.shared
        if eventToken == nil {
            eventToken = bus.subscribe(owner: self) { [weak self] event in
                guard case .networkRestored = event else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.autoCheckEnabled, self.availableUpdate == nil else { return }
                    await self.checkForUpdates(manual: false)
                }
            }
        }
        guard autoCheckEnabled else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.autoCheckEnabled else { return }
            await self.checkForUpdates(manual: false)
            guard self.availableUpdate == nil, !self.lastCheckReachedService else { return }
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard self.autoCheckEnabled, self.availableUpdate == nil else { return }
            await self.checkForUpdates(manual: false)
        }
    }

    public func checkForUpdates(manual: Bool) async {
        guard let checker else {
            if manual {
                checkState = .failed("当前构建未启用更新检查服务")
            }
            return
        }
        if manual { checkState = .checking }
        guard let info = await checker.latestRelease() else {
            lastCheckReachedService = false
            if manual {
                let reason = "网络不可用或无法访问 GitHub Releases"
                checkState = .failed(reason)
                logStore.append("BarKit 检查更新失败：\(reason)", level: .warning, moduleID: nil)
            }
            return
        }
        lastCheckReachedService = true
        if AppVersion.isNewer(candidate: info.latestVersion, current: currentVersion) {
            let isNew = availableUpdate?.latestVersion != info.latestVersion
            availableUpdate = info
            checkState = .idle
            if isNew {
                logStore.append("发现 BarKit 新版本 v\(info.latestVersion)（当前 v\(currentVersion)）", level: .info, moduleID: nil)
            }
        } else if manual {
            availableUpdate = nil
            checkState = .upToDate
            logStore.append("BarKit 已是最新版本（v\(currentVersion)）", level: .success, moduleID: nil)
        }
    }

    public func openReleasePage() {
        guard let url = availableUpdate?.releaseURL ?? releaseFallbackURL else { return }
        NSWorkspace.shared.open(url)
    }

    public func downloadAndInstallUpdate() {
        guard let info = availableUpdate else { return }
        switch installState {
        case .downloading, .verifying, .installing:
            return
        case .idle, .failed:
            break
        }
        guard let installer else {
            openReleasePage()
            return
        }
        guard let dmgURL = info.dmgURL, let shaURL = info.sha256URL else {
            logStore.append("v\(info.latestVersion) 缺少通用 DMG 或 SHA-256 资产，已打开发布页", level: .warning, moduleID: nil)
            openReleasePage()
            return
        }
        installState = .downloading(0)
        logStore.append("开始下载 BarKit v\(info.latestVersion) 通用安装包", level: .info, moduleID: nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let local = await installer.download(url: dmgURL) { [weak self] value in
                guard let self, case .downloading = self.installState else { return }
                self.installState = .downloading(value)
            }
            guard let local else {
                self.finishInstall(.failed("下载失败：网络不可用或 GitHub 无法访问"))
                return
            }
            guard let expected = await installer.fetchExpectedSHA256(url: shaURL) else {
                try? FileManager.default.removeItem(at: local)
                self.finishInstall(.failed("无法获取官方 SHA-256 校验值，已取消安装"))
                return
            }
            self.installState = .verifying
            guard await installer.verify(file: local, expectedHex: expected) else {
                try? FileManager.default.removeItem(at: local)
                self.finishInstall(.failed("SHA-256 校验不通过，已取消安装；请前往发布页手动下载"))
                return
            }
            self.installState = .installing
            if await installer.install(dmg: local, expectedVersion: info.latestVersion) {
                try? FileManager.default.removeItem(at: local)
                if Bundle.main.bundleURL.path.hasPrefix("/Applications/") {
                    self.logStore.append("BarKit v\(info.latestVersion) 安装完成，正在重启", level: .success, moduleID: nil)
                    self.relaunchAfterUpdate?()
                } else {
                    self.logStore.append("BarKit v\(info.latestVersion) 安装卷已挂载，请手动拖入应用程序目录", level: .info, moduleID: nil)
                    self.installState = .idle
                }
            } else {
                try? FileManager.default.removeItem(at: local)
                self.finishInstall(.failed("安装失败：无法挂载 DMG 或替换 /Applications/BarKit.app"))
            }
        }
    }

    private func finishInstall(_ state: InstallState) {
        installState = state
        if case .failed(let reason) = state {
            logStore.append("BarKit 更新未完成：\(reason)", level: .warning, moduleID: nil)
        }
    }
}
