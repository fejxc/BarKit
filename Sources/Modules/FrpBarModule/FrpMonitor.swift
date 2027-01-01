import AppKit
import CoreKit
import Foundation
import Combine

enum OverallState: Equatable {
    case unknown
    case configError
    case stopped
    case starting
    case runningOK
    case runningWithError
    case runningNoAdmin
    case serverUnreachable
    case adminAuthFailed

    var label: String {
        switch self {
        case .unknown: return "正在检测…"
        case .configError: return "配置文件不可用"
        case .stopped: return "frpc 未运行"
        case .starting: return "frpc 启动中…"
        case .runningOK: return "运行中 · 代理全部正常"
        case .runningWithError: return "运行中 · 有代理异常"
        case .runningNoAdmin: return "运行中 · 未开启管理接口"
        case .serverUnreachable: return "运行中 · 尚未连接到服务器"
        case .adminAuthFailed: return "运行中 · 管理接口认证失败"
        }
    }

    var isRunning: Bool {
        switch self {
        case .starting, .runningOK, .runningWithError, .runningNoAdmin, .serverUnreachable, .adminAuthFailed:
            return true
        case .unknown, .configError, .stopped:
            return false
        }
    }
}

struct ProxyDisplay: Identifiable, Equatable {
    enum Chip: Equatable {
        case running, error, pending, unknown, offline, info
    }

    let id: String
    let name: String
    let type: String
    let localAddr: String
    let remoteAddr: String
    let status: String
    let errorText: String?
    let isVisitor: Bool
    let chip: Chip
}

extension String {
    private static let ansiEscapeRegex = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]")

    var strippingANSI: String {
        guard let regex = Self.ansiEscapeRegex else { return self }
        let range = NSRange(startIndex..., in: self)
        return regex.stringByReplacingMatches(in: self, options: [], range: range, withTemplate: "")
    }
}

extension FrpMonitor {
    /// frpc logs every admin-API request; our own 2-second polling would
    /// otherwise flood the log view and bury the interesting lines.
    nonisolated static func isPollingNoise(_ line: String) -> Bool {
        line.contains("[client/admin_api.go") && (line.contains("/api/status") || line.contains("/healthz"))
    }
}

/// Observes one frpc instance: loads its config, polls the admin API, tracks
/// the process and exposes everything the menu-bar panel needs.
@MainActor
final class FrpMonitor: ObservableObject {
    @Published private(set) var config: FrpConfig?
    @Published private(set) var configError: String?
    @Published private(set) var configFiles: [String] = []
    @Published private(set) var state: OverallState = .unknown
    @Published private(set) var proxies: [ProxyDisplay] = []
    @Published private(set) var adminError: String?
    @Published private(set) var running: RunningFrpc?
    @Published private(set) var isManaged = false
    @Published private(set) var lastUpdate: Date?
    @Published private(set) var lastLogLine: String?
    @Published var isBusy = false
    @Published var notice: String?
    @Published var stopFrpcOnQuit: Bool {
        didSet { storedConfig.stopFrpcOnQuit = stopFrpcOnQuit; persistConfig() }
    }
    @Published var autoStartFrpc: Bool {
        didSet { storedConfig.autoStartFrpc = autoStartFrpc; persistConfig() }
    }
    @Published private(set) var configPath: String

    let processes = FrpProcessManager()

    private var storedConfig: FrpBarStoredConfig
    private var configStore: ModuleConfigStore

    private var timer: Timer?
    private var timerInterval: TimeInterval?
    private var isPanelVisible = false
    private var isSystemSleeping = false
    private var inFlight = false
    private var stablePollCount = 0
    private var lastDetection: Date?
    private var cachedRunning: RunningFrpc?
    private var client: FrpAdminClient?
    private var clientKey = ""
    private var startedAt: Date?
    private var lastLogStamp: LogFileStamp?
    private var lastRefreshDate: Date?
    private var powerStateObserver: NSObjectProtocol?

    private struct LogFileStamp: Equatable {
        let path: String
        let size: UInt64
        let modified: Date?
    }

    private nonisolated static let visibleFastInterval: TimeInterval = 2.0
    /// 面板可见但连续无变化时的稳态间隔：降低常驻唤醒与管理接口请求频率。
    private nonisolated static let visibleSteadyInterval: TimeInterval = 4.0
    private nonisolated static let visibleSteadyThreshold = 2
    /// 后台（面板关闭）时的轮询间隔：健康/停止态尽量稀疏，只在降级时保持较短间隔以尽快发现问题。
    private nonisolated static let backgroundHealthyInterval: TimeInterval = 60.0
    private nonisolated static let backgroundStoppedInterval: TimeInterval = 120.0
    private nonisolated static let backgroundDegradedInterval: TimeInterval = 15.0

    init(storedConfig: FrpBarStoredConfig? = nil, configStore: ModuleConfigStore? = nil) {
        let resolvedStore = configStore ?? ModuleConfigStore(moduleID: FrpBarStoredConfig.moduleID)
        let resolved = storedConfig ?? FrpBarStoredConfig.load(store: resolvedStore)
        self.configStore = resolvedStore
        self.storedConfig = resolved
        self.stopFrpcOnQuit = resolved.stopFrpcOnQuit
        self.autoStartFrpc = resolved.autoStartFrpc
        self.configPath = resolved.configPath.isEmpty
            ? (FrpConfig.defaultConfigPath() ?? "")
            : resolved.configPath
        self.processes.frpcBinaryOverride = resolved.frpcBinaryPath.isEmpty ? nil : resolved.frpcBinaryPath
        self.processes.onManagedExit = { [weak self] in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        self.powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reschedulePolling() }
        }
    }

    private func persistConfig() {
        storedConfig.configPath = configPath
        storedConfig.save(to: configStore)
    }

    /// 启动时立即反映配置缺失，避免异步首次刷新前短暂显示 .unknown。
    func applyInitialState() {
        if config == nil { state = .configError }
    }

    /// 由 FrpBarModule.onSystemEvent(.sleep) 调用，休眠期暂停轮询定时器。
    func handleSystemSleep() {
        guard !isSystemSleeping else { return }
        isSystemSleeping = true
        reschedulePolling()
    }

    /// 由 FrpBarModule.onSystemEvent(.wake / .networkRestored) 调用。
    func refreshFromSystemEvent() {
        isSystemSleeping = false
        lastDetection = nil
        stablePollCount = 0
        reschedulePolling()
        Task { await refresh() }
    }

    func start() {
        loadConfig(path: configPath)
        reschedulePolling()
        Task { await refresh() }
        if autoStartFrpc {
            Task { await autoStartFrpcIfNeeded() }
        }
    }

    func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        if visible {
            stablePollCount = 0
            if let lastRefreshDate, lastUpdate != lastRefreshDate {
                lastUpdate = lastRefreshDate
            }
            reschedulePolling()
            Task { await refresh() }
        } else {
            reschedulePolling()
        }
    }

    /// 面板可见时的轮询间隔：健康且连续无变化时退避到稳态间隔，其余情况保持快速刷新。
    nonisolated static func visiblePollInterval(state: OverallState, stablePolls: Int) -> TimeInterval {
        if state == .runningOK, stablePolls >= visibleSteadyThreshold {
            return visibleSteadyInterval
        }
        return visibleFastInterval
    }

    /// 后台（面板关闭）时的轮询间隔：健康态 60s、停止态 120s、降级态 15s；低电量模式翻倍。
    nonisolated static func backgroundPollInterval(state: OverallState, lowPowerMode: Bool) -> TimeInterval {
        let multiplier: Double = lowPowerMode ? 2.0 : 1.0
        switch state {
        case .runningOK, .runningNoAdmin:
            return backgroundHealthyInterval * multiplier
        case .stopped, .configError:
            return backgroundStoppedInterval * multiplier
        case .runningWithError, .serverUnreachable, .adminAuthFailed, .unknown, .starting:
            return backgroundDegradedInterval * multiplier
        }
    }

    private func desiredPollInterval() -> TimeInterval? {
        guard !isSystemSleeping, let config else { return nil }
        if isPanelVisible {
            return Self.visiblePollInterval(state: state, stablePolls: stablePollCount)
        }
        if state == .starting {
            return Self.visibleFastInterval
        }
        // 后台托管运行且无管理接口时，进程退出由 onManagedExit 事件驱动，彻底停表（0 后台唤醒）。
        if state == .runningNoAdmin, config.adminAPI == nil, processes.isManagedRunning {
            return nil
        }
        return Self.backgroundPollInterval(state: state, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private func reschedulePolling() {
        let target = desiredPollInterval()
        if target == timerInterval, (target == nil) == (timer == nil) {
            return
        }
        timer?.invalidate()
        timer = nil
        timerInterval = target
        guard let target else { return }

        let newTimer = Timer(timeInterval: target, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        // Allow macOS to coalesce wakeups and keep CPU packages in deeper idle states.
        newTimer.tolerance = target * (isPanelVisible ? 0.25 : 0.35)
        RunLoop.main.add(newTimer, forMode: isPanelVisible ? .common : .default)
        timer = newTimer
    }

    /// Together with the login item this brings the tunnel back after a reboot:
    /// macOS starts frpBar, frpBar starts frpc.
    private func autoStartFrpcIfNeeded() async {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await refresh()
        guard autoStartFrpc, config != nil, running == nil else { return }
        await startFrpc()
    }

    /// 彻底停止托管的 frpc 子进程与定时任务（供模块 stop() 与退出时调用）。
    func handleAppQuit(forceStop: Bool = true) {
        if let observer = powerStateObserver {
            NotificationCenter.default.removeObserver(observer)
            powerStateObserver = nil
        }
        timer?.invalidate()
        timer = nil
        timerInterval = nil
        client?.invalidate()
        client = nil
        if (forceStop || stopFrpcOnQuit), processes.isManagedRunning {
            processes.terminateManagedForQuit()
        }
    }

    // MARK: - Configuration

    func loadConfig(path: String?) {
        client?.invalidate()
        client = nil
        clientKey = ""
        cachedRunning = nil
        lastDetection = nil
        lastLogStamp = nil
        if adminError != nil { adminError = nil }

        if let path, !path.isEmpty {
            configPath = path
            do {
                config = try FrpConfig.load(path: path)
                configError = nil
            } catch {
                config = nil
                configError = error.localizedDescription
            }
        } else {
            config = nil
            configError = "尚未选择 frpc 配置文件"
        }

        let directory = config?.directory
            ?? (configPath.isEmpty ? nil : (configPath as NSString).deletingLastPathComponent)
        var files = directory.map(FrpConfig.configFiles(in:)) ?? []
        if !configPath.isEmpty, !files.contains(configPath) {
            files.insert(configPath, at: 0)
        }
        if configFiles != files {
            configFiles = files
        }
        reschedulePolling()
    }

    func selectConfig(path: String) {
        guard path != configPath else { return }
        configPath = path
        storedConfig.configPath = path
        storedConfig.save(to: configStore)
        loadConfig(path: path)
        Task { await refresh() }
    }

    // MARK: - Polling

    func refresh() async {
        guard !inFlight else { return }
        inFlight = true
        defer { inFlight = false }

        guard let config else {
            if state != .configError { state = .configError }
            if !proxies.isEmpty { proxies = [] }
            if running != nil { running = nil }
            reschedulePolling()
            return
        }

        let managedNow = processes.isManagedRunning
        if isManaged != managedNow { isManaged = managedNow }
        var runningNow = processes.managedPID.map { RunningFrpc(pid: $0, command: "frpc -c \(config.path)") }

        // 后台稳态快速路径：托管进程存活、未配置管理接口且面板不可见时，无需重复构造展示数组。
        if !isPanelVisible, managedNow, config.adminAPI == nil, state == .runningNoAdmin, running == runningNow {
            lastRefreshDate = Date()
            reschedulePolling()
            return
        }

        var statuses: [ProxyStatus]?
        var adminFailure: AdminAPIError?

        if let admin = config.adminAPI {
            let client = adminClient(for: admin)
            do {
                statuses = try await client.status()
            } catch let error as AdminAPIError {
                adminFailure = error
            } catch {
                adminFailure = .notReachable(error.localizedDescription)
            }
        }

        if runningNow == nil {
            let maxAge: TimeInterval = isPanelVisible
                ? (statuses == nil ? 4 : 12)
                : (statuses == nil ? 15 : 30)
            runningNow = await detect(config: config, force: false, maxAge: maxAge)
        }
        var changed = false
        if running != runningNow {
            running = runningNow
            changed = true
        }

        let now = Date()
        lastRefreshDate = now
        if isPanelVisible {
            lastUpdate = now
            if managedNow {
                if await refreshLastLogLineIfChanged(for: config) { changed = true }
            } else if lastLogLine != nil {
                lastLogLine = nil
                lastLogStamp = nil
                changed = true
            }
        }

        var newAdminError: String?
        let newProxies: [ProxyDisplay]
        var newState: OverallState

        if let statuses {
            newProxies = Self.displays(statuses: statuses, config: config, offline: false)
            if statuses.isEmpty, !config.proxies.isEmpty {
                newState = .serverUnreachable
            } else if statuses.contains(where: { !$0.isRunning }) {
                newState = .runningWithError
            } else {
                newState = .runningOK
            }
        } else if case .unauthorized? = adminFailure {
            newState = .adminAuthFailed
            newAdminError = "管理接口返回 401：配置文件里的 webServer.user / password 与运行中的 frpc 不一致，重启 frpc 后生效。"
            newProxies = Self.displays(statuses: nil, config: config, offline: false)
        } else if runningNow != nil {
            newState = .runningNoAdmin
            newProxies = Self.displays(statuses: nil, config: config, offline: false)
        } else {
            newState = .stopped
            newProxies = Self.displays(statuses: nil, config: config, offline: true)
        }

        if newState == .serverUnreachable, let startedAt, Date().timeIntervalSince(startedAt) < 6 {
            newState = .starting
        }

        if adminError != newAdminError { adminError = newAdminError; changed = true }
        if proxies != newProxies { proxies = newProxies; changed = true }
        if state != newState { state = newState; changed = true }

        // 连续无变化时逐步放宽可见面板的轮询间隔；任何变化立即回到快速刷新。
        if changed {
            stablePollCount = 0
        } else if stablePollCount < Self.visibleSteadyThreshold {
            stablePollCount += 1
        }
        reschedulePolling()
    }

    /// 返回日志行是否发生变化（仅 stat 有变化时才异步读取文件尾部）。
    @discardableResult
    private func refreshLastLogLineIfChanged(for config: FrpConfig) async -> Bool {
        let url = FrpProcessManager.logFileURL(for: config)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = attrs?[.size] as? UInt64 ?? 0
        let modified = attrs?[.modificationDate] as? Date
        let stamp = LogFileStamp(path: url.path, size: size, modified: modified)
        guard stamp != lastLogStamp else { return false }
        let line = size > 0
            ? await Task.detached(priority: .utility) { Self.readLastLogLine(from: url, fileSize: size) }.value
            : nil
        lastLogStamp = stamp
        guard lastLogLine != line else { return false }
        lastLogLine = line
        return true
    }

    private func detect(config: FrpConfig, force: Bool, maxAge: TimeInterval) async -> RunningFrpc? {
        if let pid = processes.managedPID, processes.isManagedRunning {
            return RunningFrpc(pid: pid, command: "frpc -c \(config.path)")
        }
        let age = Date().timeIntervalSince(lastDetection ?? .distantPast)
        if !force, age < maxAge {
            return cachedRunning
        }
        if !force, let cached = cachedRunning {
            let alive = await Task.detached(priority: .utility) {
                FrpProcessManager.isStillRunning(cached, config: config)
            }.value
            lastDetection = Date()
            if alive {
                return cached
            }
        }
        cachedRunning = await Task.detached(priority: .utility) {
            FrpProcessManager.detectSync(config: config)
        }.value
        lastDetection = Date()
        return cachedRunning
    }

    private func adminClient(for admin: AdminAPIConfig) -> FrpAdminClient {
        let key = "\(admin.baseURL)|\(admin.user ?? "")|\(admin.password ?? "")"
        if let client, clientKey == key { return client }
        client?.invalidate()
        let client = FrpAdminClient(config: admin)
        self.client = client
        clientKey = key
        return client
    }

    // MARK: - Actions

    func startFrpc(force: Bool = false) async {
        guard let config else {
            notice = "请先在设置中选择 frpc 配置文件"
            return
        }
        if !force, let existing = await detect(config: config, force: true, maxAge: 0) {
            notice = "frpc 已在运行（PID \(existing.pid)），如需重新加载配置请点击“重启”。"
            return
        }

        do {
            _ = try processes.start(config: config)
            isManaged = true
            startedAt = Date()
            state = .starting
            notice = nil
            try? await Task.sleep(nanoseconds: 900_000_000)
            await refresh()
        } catch {
            notice = error.localizedDescription
        }
    }

    func stopFrpc() async {
        guard let config else { return }
        if processes.isManagedRunning {
            await processes.stopManaged()
        } else if let external = await detect(config: config, force: true, maxAge: 0) {
            await processes.stopExternal(pid: external.pid)
        }
        cachedRunning = nil
        lastDetection = nil
        startedAt = nil
        await refresh()
    }

    func restartFrpc() async {
        guard let config else { return }
        isBusy = true
        defer { isBusy = false }

        await stopFrpc()
        var attempts = 0
        while await detect(config: config, force: true, maxAge: 0) != nil, attempts < 15 {
            attempts += 1
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        await startFrpc(force: true)
    }

    /// Writes `webServer.*` into the config file. Returns a user-facing message.
    @discardableResult
    func enableAdminAPI() async -> String? {
        guard let config else { return nil }
        if let admin = config.adminAPI { return "管理接口已经开启：\(admin.baseURL.absoluteString)" }
        if config.hasLegacyAdminFields { return FrpConfigError.legacyAdminFields.localizedDescription }

        let port = FrpConfig.firstFreePort(startingAt: 7400)
        do {
            let backup = try FrpConfig.writeAdminAPI(
                configPath: config.path,
                addr: "127.0.0.1",
                port: port,
                user: "admin",
                password: FrpConfig.randomPassword()
            )
            loadConfig(path: config.path)
            return "已写入管理接口配置（127.0.0.1:\(port)），原配置备份为 \((backup as NSString).lastPathComponent)。重启 frpc 后生效。"
        } catch {
            return "写入失败：\(error.localizedDescription)"
        }
    }

    func enableAdminAPIAndRestart() async {
        let wasRunning = running != nil || processes.isManagedRunning
        notice = await enableAdminAPI()
        if wasRunning { await restartFrpc() }
    }

    // MARK: - Display helpers

    nonisolated private static func displays(statuses: [ProxyStatus]?, config: FrpConfig, offline: Bool) -> [ProxyDisplay] {
        var byName: [String: ProxyStatus] = [:]
        for status in statuses ?? [] { byName[status.name] = status }

        var result: [ProxyDisplay] = []
        for proxy in config.proxies {
            if let status = byName.removeValue(forKey: proxy.name) {
                result.append(display(for: status, config: config))
            } else {
                result.append(
                    ProxyDisplay(
                        id: "config/\(proxy.name)",
                        name: proxy.name,
                        type: proxy.type,
                        localAddr: proxy.localAddr,
                        remoteAddr: remoteText(for: proxy, status: nil, config: config),
                        status: offline ? "未运行" : "状态未知",
                        errorText: nil,
                        isVisitor: false,
                        chip: offline ? .offline : .unknown
                    )
                )
            }
        }
        for status in byName.values.sorted(by: { $0.name < $1.name }) {
            result.append(display(for: status, config: config))
        }
        for visitor in config.visitors {
            let target = visitor.serverName.map { "服务端 \(visitor.type) 代理 \($0)" } ?? "未设置 serverName"
            result.append(
                ProxyDisplay(
                    id: "visitor/\(visitor.name)",
                    name: visitor.name,
                    type: "\(visitor.type) visitor",
                    localAddr: visitor.localAddr,
                    remoteAddr: target,
                    status: "visitor",
                    errorText: nil,
                    isVisitor: true,
                    chip: .info
                )
            )
        }
        return result
    }

    nonisolated private static func display(for status: ProxyStatus, config: FrpConfig) -> ProxyDisplay {
        let proxy = config.proxies.first { $0.name == status.name }
        let chip: ProxyDisplay.Chip = status.isRunning ? .running : (status.isError ? .error : .pending)
        let statusText = status.isRunning ? "运行中" : (status.isError ? "错误" : status.status)
        return ProxyDisplay(
            id: status.id,
            name: status.name,
            type: status.type,
            localAddr: status.local_addr,
            remoteAddr: remoteText(for: proxy, status: status, config: config),
            status: statusText,
            errorText: status.err.isEmpty ? nil : status.err,
            isVisitor: false,
            chip: chip
        )
    }

    /// frpc reports `remote_addr` from the server's point of view (`0.0.0.0:5901`);
    /// users want the address they connect to (`hz.example.com:5901`).
    nonisolated static func remoteText(for proxy: ProxyConfig?, status: ProxyStatus?, config: FrpConfig) -> String {
        let type = (status?.type ?? proxy?.type ?? "").lowercased()
        let remoteAddr = status?.remote_addr ?? ""

        if ["stcp", "xtcp", "sudp"].contains(type) { return "仅 visitor 可访问" }

        if type == "tcp" || type == "udp" {
            let portFromAddress = remoteAddr.split(separator: ":").last.flatMap { Int($0) } ?? 0
            let port = (proxy?.remotePort ?? 0) > 0 ? proxy?.remotePort ?? 0 : portFromAddress
            guard port > 0 else { return remoteAddr }
            if let addr = config.serverAddr, !addr.isEmpty { return "\(addr):\(port)" }
            return remoteAddr.isEmpty ? "端口 \(port)" : remoteAddr
        }

        if !remoteAddr.isEmpty { return remoteAddr }
        if let domain = proxy?.customDomains.first { return domain }
        if let subdomain = proxy?.subdomain { return subdomain }
        return remoteAddr
    }

    nonisolated private static func readLastLogLine(from url: URL, fileSize size: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        try? handle.seek(toOffset: size > 4096 ? size - 4096 : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let lines = String(decoding: data, as: UTF8.self)
            .strippingANSI
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("=====") && !isPollingNoise($0) }
        return lines.last.map { String($0.prefix(160)) }
    }
}
