import Foundation
import AppKit
import Observation


/// 上游代理密码的落库意图（编辑器表单 → AppViewModel）。
/// keep：不动钥匙串（已存密码、留空输入框）；clear：删除（关闭认证）；
/// set：覆盖写入。密码本体绝不进 ServerProfile/配置文件。
enum UpstreamSecretAction {
    case keep
    case clear
    case set(String)
}

/// 设置窗口的分区（概览为首页：先看状态，再进配置）。
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case overview, servers, proxy, logs, general
    var id: String { rawValue }
}

/// 应用级 ViewModel：持有全部 UI 状态，桥接服务与持久化。
/// View 层只读状态、调用方法，不包含业务逻辑。
@MainActor
@Observable
final class AppViewModel {
    // MARK: - 依赖（注入）

    /// 服务器配置生命周期（CRUD / 校验 / ssh config 导入 / 落盘），见 ProfileManager。
    let profileManager: ProfileManager
    let settingsStore: AppSettingsStore
    let tunnel: TunnelService
    let proxyDetector: ProxyDetectorService
    let logStore: LogStore
    /// SSH 密码的安全存储（生产 Keychain；测试内存实现）。
    let trafficStore = TrafficStore()
    /// 上游代理密码的安全存储（独立 service，与 SSH 密码隔离；测试注入内存实现）。
    let upstreamSecrets: any PasswordStoring
    /// 按 profile 持久化的流量累计（仅静态 Relay 真值；见 TrafficTotalsStore）。
    let trafficTotals: TrafficTotalsStore
    let secrets: any PasswordStoring
    let hostKeys: HostKeyPromptCoordinator
    let notifications: ConnectionNotificationScheduler
    /// 防「空闲休眠」电源断言：nil = 功能不可用。
    private let powerAssertion: (any PowerAssertionControlling)?
    /// 远端端口残留诊断清理：nil = 功能不可用。
    private let remoteJanitor: (any RemoteJanitorProviding)?
    /// 远端端口冲突自愈闭环（诊断/清理卡片），见 ConflictRemediationCoordinator。
    let conflicts: ConflictRemediationCoordinator

    // MARK: - 冲突清理 facade（实现在 ConflictRemediationCoordinator）

    var portConflict: (profileID: UUID, state: ConflictRemediationCoordinator.UIState)? { conflicts.card }

    var portConflictProfileName: String? {
        portConflict.flatMap { conflict in profiles.first { $0.id == conflict.profileID }?.name }
    }

    /// 用户在卡片上点「重新诊断」。
    func reinspectRemoteResidue() {
        conflicts.reinspect()
    }

    /// 用户确认后：仅清理可清理对象（僵尸 sshd / 自家孤儿 Privoxy），释放成功即自动重连。
    func cleanRemoteResidueAndReconnect() {
        conflicts.cleanAndReconnect()
    }

    /// 用户忽略本次诊断结果。
    func dismissPortConflictCard() {
        conflicts.dismiss()
    }

    // MARK: - Profile facade（存储与 CRUD 在 ProfileManager；同名转发保持视图/测试访问路径不变）

    var profiles: [ServerProfile] { profileManager.profiles }
    var currentProfileId: UUID? { profileManager.currentProfileId }
    var editorIsNewDraft: Bool { profileManager.editorIsNewDraft }
    /// 编辑器草稿（C2）：随 App 状态存活，设置窗关闭重开不丢未保存修改。
    var editorDraft: ServerProfile? {
        get { profileManager.editorDraft }
        set { profileManager.editorDraft = newValue } // 编辑器 Binding 逐键写入
    }
    var editorDraftBaseline: ServerProfile? { profileManager.editorDraftBaseline }
    /// 编辑器装载当前应显示的草稿（新建态沿用模板 / 编辑态取当前选中服务器）。
    func reloadEditorDraftFromCurrent() { profileManager.reloadEditorDraftFromCurrent() }
    /// 还原当前已有服务器的未保存修改。
    func revertDraft() { profileManager.revertDraft() }
    /// 指定服务器是否存在未保存草稿变更。
    func hasPendingDraft(for id: UUID) -> Bool { profileManager.hasPendingDraft(for: id) }

    var snapshots: [UUID: TunnelSnapshot] = [:]
    private(set) var detection = ProxyDetectionState()
    /// 密码模式：等待用户输入 SSH 密码的 profile（nil = 无待输入）。
    var pendingPasswordProfileId: UUID?
    var pendingPasswordProfileName: String? {
        pendingPasswordProfileId.flatMap { id in profiles.first { $0.id == id }?.name }
    }
    var settings: AppSettings = .defaults()
    var settingsTab: SettingsTab = .overview
    /// ~/.ssh/config 导入面板的呈现状态（nil = 关闭）。上移到模型层让概览页
    /// 空状态与服务器编辑页共用同一入口（概览页不在编辑器视图层级内）。
    var sshConfigImportEntries: [SSHConfigEntry]?
    var showSettingsWindow: (() -> Void)?
    /// 剪贴板写入钩子（生产写 NSPasteboard.general；测试可替身以免污染宿主剪贴板）。
    var writeToPasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    typealias HostKeyScanState = HostKeyPromptCoordinator.ScanState
    var pendingHostKeyProfileId: UUID? { hostKeys.pendingID }
    var hostKeyScan: HostKeyScanState { hostKeys.state }

    // MARK: - 每 profile 运行期私有状态

    /// 每个 profile 的运行期私有状态：把此前十余个按 profileId 索引的平行字典
    /// 收敛为一个对象。收敛的结构性收益是删除 profile 时整对象移除即可——
    /// 不会再出现「tearDown 漏清某个键」一类遗漏（平行字典时代实际漏过八个键）。
    struct ProfileRuntimeState {
        var connectionEndpoint: LocalProxyEndpoint?      // 最近一次连接使用的本地端点（复制命令等展示跟随）
        var upgradeAttemptAt: Date?                      // 动态→静态回升冷却
        var lastSeenVerifiedEndpointID: String?          // 连续两次扫描验证同一端点才升级
        var retargetAttempt: (endpointID: String, at: Date)?  // 端点切换尝试冷却
        var lastHealthyCheckLogAt: Date?                 // 成功健康检查日志节流
        var reconnectHintShown = false                   // 「未开自动重连」失败提示一次
        var upgradeHintShown = false                     // 未记住密码不自动回升提示一次
    }
    var profileStates: [UUID: ProfileRuntimeState] = [:]

    /// 指定服务器最近一次连接使用的本地代理端点（供 BarKit 总览卡片复制代理命令）。
    func connectionEndpoint(for profileID: UUID) -> LocalProxyEndpoint? {
        profileStates[profileID]?.connectionEndpoint
    }

    /// 只在会话开始和结束时更新，避免视图观测重试、探测和日志节流等私有状态。
    var connectedSince: [UUID: Date] = [:]

    // MARK: - 防休眠（P1/P2）
    private var keepAwakeFailureLogged = false

    // MARK: - 系统服务（登录项 / 通知 / 睡眠唤醒）
    let systemServices: (any AppSystemIntegrating)?
    private(set) var notificationStatusDescription = "尚未授权通知"
    var passwordPromptQueue: [UUID] = []
    var degradedNotificationDelaySeconds: Double = 60
    var pendingStartupProfiles: Set<UUID> = []
    /// 上次因本地验证失败触发主动重扫的时间（代理波动场景闭环）。
    var lastFailureRescanAt: Date?
    /// 上一次观测到的代理出口 IP（节点切换指纹比对）。
    var lastEgressIP: String?
    /// 上一次观测到的当前网络出口（无本地端口模式指纹比对）。
    var lastDirectEgressIP: String?
    /// 在线路径特征变化后的最小复测间隔，防止系统路径抖动造成风暴。
    var lastPathRevalidationAt: Date?
    /// App 退出清理观察者（PRD F05：退出时清理自身 SSH 子进程）。
    private var terminateObserver: (any NSObjectProtocol)?
    /// 剪贴板复制成功后的瞬时反馈文本（约 1.8 秒后自动收起）。
    var copyFeedbackMessage: String?
    var copyFeedbackTask: Task<Void, Never>?

    // MARK: - 初始化

    init(
        profileStore: ProfileRepository,
        settingsStore: AppSettingsStore,
        tunnel: TunnelService,
        proxyDetector: ProxyDetectorService,
        logStore: LogStore,
        secrets: any PasswordStoring,
        upstreamSecrets: any PasswordStoring = KeychainPasswordStore(service: "dev.sunyun.ProxyBridge.upstream-password"),
        trafficTotals: TrafficTotalsStore? = nil,
        systemServices: (any AppSystemIntegrating)? = nil,
        hostKeyTrust: (any HostKeyTrustProviding)? = nil,
        powerAssertion: (any PowerAssertionControlling)? = nil,
        remoteJanitor: (any RemoteJanitorProviding)? = nil
    ) {
        self.settingsStore = settingsStore
        self.tunnel = tunnel
        self.proxyDetector = proxyDetector
        self.logStore = logStore
        self.secrets = secrets
        self.upstreamSecrets = upstreamSecrets
        self.trafficTotals = trafficTotals ?? TrafficTotalsStore()
        self.systemServices = systemServices
        self.hostKeys = HostKeyPromptCoordinator(service: hostKeyTrust, logStore: logStore)
        self.notifications = ConnectionNotificationScheduler(services: systemServices, logStore: logStore)
        self.profileManager = ProfileManager(profileStore: profileStore, logStore: logStore)
        self.conflicts = ConflictRemediationCoordinator(remoteJanitor: remoteJanitor, logStore: logStore)
        self.powerAssertion = powerAssertion
        self.remoteJanitor = remoteJanitor

        // 装配需要引用 self 的闭包（全部存储属性已初始化之后才可捕获 self）。
        profileManager.attach(
            snapshot: { [weak self] id in self?.snapshots[id] },
            applySnapshot: { [weak self] snap in self?.snapshots[snap.profileId] = snap },
            updateReconnectPreference: { [weak self] id, reconnectEnabled, rememberPassword in
                self?.tunnel.updateReconnectPreference(profileID: id, enabled: reconnectEnabled, rememberPassword: rememberPassword)
            },
            updateAutoRepairPreference: { [weak self] id, autoRepairEnabled in
                self?.tunnel.updateAutoRepairPreference(profileID: id, enabled: autoRepairEnabled)
            },
            onProfileAdded: { [weak self] id in self?.snapshots[id] = TunnelSnapshot.idle(id) },
            onProfileRemoving: { [weak self] id in self?.tearDownProfileState(id) }
        )
        conflicts.attach(
            profile: { [weak self] id in self?.profileManager.profile(id: id) },
            storedPassword: { [weak self] id in
                guard let self, let p = self.profileManager.profile(id: id), p.rememberPassword else { return nil }
                return self.secrets.load(for: id)
            },
            reconnect: { [weak self] profile in self?.connect(profile: profile) }
        )
        bootstrap()
    }

    /// 生产装配：本地代理检测与 SSH 隧道均为真实实现
    /// （SCDynamicStore + curl 实测；/usr/bin/ssh 参数数组直启）。
    static func live(
        logStore: LogStore? = nil,
        eventBus: SystemEventBus? = nil,
        subscribeToSystemEvents: Bool = true
    ) -> AppViewModel {
        let sshFactory = FoundationSSHProcessFactory()
        return AppViewModel(
            profileStore: ProfileRepository(),
            settingsStore: AppSettingsStore(),
            tunnel: ManagedTunnelService(underlying: SSHTunnelCoordinator(
                processFactory: sshFactory,
                localProber: CurlProxyProbe(),
                remoteProber: SSHRemoteProbe(factory: sshFactory),
                secrets: KeychainPasswordStore(),
                relayFactory: TCPRelayFactory(),
                httpEntryFactory: HTTPEntryRelayFactory()
            )),
            proxyDetector: LocalProxyDetector(
                provider: SCDynamicStoreProxyProvider(),
                prober: CurlProxyProbe(),
                monitor: SCDynamicStoreChangeMonitor(),
                egressProber: CurlEgressIPProbe(),
                directEgressProber: CurlEgressIPProbe()
            ),
            logStore: logStore ?? LogStore.live(),
            secrets: KeychainPasswordStore(),
            upstreamSecrets: KeychainPasswordStore(service: "dev.sunyun.ProxyBridge.upstream-password"),
            trafficTotals: .live(),
            systemServices: CoreKitSystemServices(bus: eventBus, subscribeToBus: subscribeToSystemEvents),
            hostKeyTrust: HostKeyTrustService(),
            powerAssertion: PowerAssertionService(),
            remoteJanitor: SSHRemoteJanitor(factory: sshFactory)
        )
    }

    /// 后台队列只产出一次结果。仅当首个写操作早于加载完成时，才需要等待读盘。
    private final class StartupLoad: @unchecked Sendable {
        private let queue = DispatchQueue(label: "dev.sunyun.ProxyBridge.bootstrap", qos: .userInitiated)
        struct Result {
            let settings: AppSettings
            let settingsStatus: AppSettingsStore.LoadStatus
            let profiles: ProfileManager.LoadResult
        }
        private var loaded: Result?

        func start(settingsStore: AppSettingsStore, profiles: ProfileManager, completion: @escaping @MainActor @Sendable () -> Void) {
            queue.async { [self] in
                loaded = Result(settings: settingsStore.load(), settingsStatus: settingsStore.lastLoadStatus,
                                profiles: profiles.loadDocumentFromDisk())
                DispatchQueue.main.async { completion() }
            }
        }

        func result() -> Result? { queue.sync { loaded } }
    }

    @ObservationIgnored private var startupLoad: StartupLoad?

    private func bootstrap() {
        let load = StartupLoad()
        startupLoad = load
        load.start(settingsStore: settingsStore, profiles: profileManager) { [weak self] in
            self?.completeStartupIfNeeded()
        }
    }

    func completeStartupIfNeeded() {
        guard !shutdownCompleted, let load = startupLoad else { return }
        startupLoad = nil
        guard let result = load.result() else { return }
        settings = result.settings
        L10n.apply(settings.language)
        switch result.settingsStatus {
        case .normal: break
        case .quarantined:
            logStore.append(raw: "settings.json 无法解析，已隔离为 settings.corrupt-*.json 并使用默认设置", level: .error)
        case .quarantineFailed:
            logStore.append(raw: "settings.json 无法隔离，已使用默认设置并暂停写入。请备份并移走原文件后重试。", level: .error)
        }
        // 装载诊断与逐条隔离计数由 ProfileManager 在主线程如实写日志
        profileManager.applyLoadedDocument(result.profiles)
        for p in profileManager.profiles {
            snapshots[p.id] = TunnelSnapshot.idle(p.id)
        }

        pendingStartupProfiles = Set(profiles.filter(\.connectAtLaunch).map(\.id))
        wireServices()
        tunnel.updateRuntimeSettings(settings)
        systemServices?.onSleep = { [weak self] in
            self?.pendingPasswordProfileId = nil
            self?.passwordPromptQueue.removeAll()
            self?.tunnel.prepareForSleep()
        }
        systemServices?.onWake = { [weak self] in
            self?.proxyDetector.detect()
            self?.tunnel.resumeAfterWake()
        }
        systemServices?.onNetworkRestored = { [weak self] in
            self?.handleNetworkRestored()
        }
        systemServices?.onNetworkPathChanged = { [weak self] path in
            self?.handleNetworkPathChanged(path)
        }
        if let runtime = tunnel as? ManagedTunnelService {
            runtime.resolveEndpoint = { [weak self] profile in
                guard let self else { return nil }
                let endpoint = self.endpointValue(of: EndpointResolver.resolve(profile: profile, detection: self.detection))
                self.profileStates[profile.id, default: .init()].connectionEndpoint = endpoint
                return endpoint
            }
        }
        refreshSystemStatus()

        // App 退出：终止全部本 App 拥有的 ssh 子进程（幂等、只杀自己的 PID）
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // queue: .main 保证主线程；同步清理（Task 跳跃可能晚于进程退出）
            MainActor.assumeIsolated {
                self?.shutdown()
            }
        }

        logStore.append(
            raw: "ProxyBridge 启动",
            level: .info
        )
        if profiles.isEmpty {
            logStore.append(raw: "尚未配置服务器，请打开设置添加", level: .info)
        }
        proxyDetector.startObservingSystemChanges()
        proxyDetector.detect()

    }

    private func wireServices() {
        tunnel.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .traffic(let snapshot):
                if self.profiles.contains(where: { $0.id == snapshot.profileID }) {
                    self.trafficStore.update(snapshot)
                    self.trafficTotals.record(snapshot)
                }
            case .snapshot(let snap):
                self.applySnapshot(snap)
            case .passwordPromptRequested(let profileId):
                if self.pendingPasswordProfileId == nil { self.pendingPasswordProfileId = profileId }
                else if self.pendingPasswordProfileId != profileId && !self.passwordPromptQueue.contains(profileId) {
                    self.passwordPromptQueue.append(profileId)
                }
                self.logStore.append(
                    raw: "服务器需要 SSH 密码：请在面板中输入（密码在内存中使用，勾选记住才写入本机钥匙串）",
                    level: .info,
                    profileId: profileId
                )
            }
        }
        proxyDetector.onStateChange = { [weak self] state in
            guard let self else { return }
            self.detection = state
            if !state.isScanning {
                let ids = self.pendingStartupProfiles
                self.pendingStartupProfiles.removeAll()
                for profile in self.profiles where ids.contains(profile.id) { self.connect(profile: profile) }
                self.retargetActiveTunnelsIfEndpointChanged()
                self.upgradeDynamicTunnelsWhenProxyRecovered()
                self.handleEgressIPChange(state.egressIP)
                self.handleDirectEgressIPChange(state.directEgressIP)
            }
        }
    }

    // MARK: - 防空闲休眠（P1）

    /// 依据「设置开关 + 是否有活跃隧道」持有/释放电源断言。
    /// 断言只防「空闲休眠」：合盖、强制睡眠不受影响（如实告知，不虚标）。
    func updateKeepAwakeAssertion() {
        let activePhases: Set<TunnelPhase> = [.checking, .connecting, .reconnecting, .connected, .degraded]
        let hasActiveTunnel = profiles.contains {
            snapshots[$0.id]?.sshProcessRunning == true && activePhases.contains(snapshots[$0.id]?.phase ?? .idle)
        }
        if settings.keepAwakeWhileConnected, hasActiveTunnel {
            if powerAssertion?.acquire(reason: "ProxyBridge 活跃 SSH 隧道转发") != true, !keepAwakeFailureLogged {
                keepAwakeFailureLogged = true
                logStore.append(raw: "防止空闲休眠断言创建失败：系统可能仍会休眠", level: .warning)
            }
        } else {
            powerAssertion?.release()
            keepAwakeFailureLogged = false
        }
    }

    // MARK: - 内部

    func endpointValue(of resolved: EndpointResolver.Resolved) -> LocalProxyEndpoint? {
        switch resolved {
        case .manual(let ep), .auto(let ep): return ep
        case .none: return nil
        }
    }

    func resolvedConnectionMode(profile: ServerProfile, snapshot: TunnelSnapshot?) -> ConnectionMode {
        if let active = snapshot?.effectiveMode, active == .staticForward || active == .reverseDynamic {
            return active
        }
        if profile.connectionMode != .automatic { return profile.connectionMode }
        if case .none = EndpointResolver.resolve(profile: profile, detection: detection) {
            return .reverseDynamic
        }
        return .staticForward
    }

    func refreshSystemStatus() {
        guard let services = systemServices else { return }
        Task { @MainActor [weak self] in
            do { self?.notificationStatusDescription = try await services.notificationPermission(request: false).description }
            catch { self?.notificationStatusDescription = "无法读取通知授权：\(error.localizedDescription)" }
        }
    }

    func requestNotificationPermission() {
        guard let services = systemServices else { return }
        Task { @MainActor [weak self] in
            do { self?.notificationStatusDescription = try await services.notificationPermission(request: true).description }
            catch { self?.notificationStatusDescription = "通知授权失败：\(error.localizedDescription)" }
        }
    }

    /// 退出清理只执行一次：willTerminate 通知与 AppDelegate 回调可能先后到达，
    /// 双份清理不应依赖各子系统「碰巧幂等」的未声明约束。
    private var shutdownCompleted = false
    func shutdown() {
        guard !shutdownCompleted else { return }
        shutdownCompleted = true
        startupLoad = nil
        notifications.cancelAll()
        profileStates.removeAll()
        connectedSince.removeAll()
        pendingStartupProfiles.removeAll()
        pendingPasswordProfileId = nil
        passwordPromptQueue.removeAll()
        if let pending = pendingHostKeyProfileId {
            hostKeys.clear(pending)
        }
        conflicts.reset()
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        powerAssertion?.release()
        systemServices?.stopObserving()
        tunnel.terminateAllSessions()
        // 防抖窗口内的配置变更兜底落盘：退出不丢尾部写入
        profileManager.flushPersist()
    }
}
