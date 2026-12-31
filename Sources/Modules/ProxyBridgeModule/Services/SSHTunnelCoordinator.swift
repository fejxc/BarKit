import Foundation

/// 真实隧道协调器（TunnelService 的生产实现）。
///
/// 每 profile 严格一个 Session：一个 setup Task + 至多一个 ssh 进程。
/// 状态承诺：
/// - `connected` 严格表示「本地代理已验证 + ssh 存活 + 远端端到端 curl 验证成功」；
/// - 远端缺 curl / 探测超时 → degraded（remoteProbe = nil 未验证），绝不冒充成功；
/// - 用户断开为终态（userStopped）：之后零事件、不自动重连（U13）；
/// - 重复 connect 请求被忽略（U14）；
/// - 只终止本 App 拥有的进程句柄，绝不全局 pkill。
@MainActor
final class SSHTunnelCoordinator: TunnelService {
    var onEvent: (@MainActor (TunnelEvent) -> Void)?

    let processFactory: any SSHProcessFactory
    let localProber: any ProxyProbeExecuting
    let remoteProber: any RemoteProbeExecuting
    let secrets: any PasswordStoring
    let relayFactory: (any TCPRelayMaking)?
    /// HTTP 兼容入口工厂：nil = 功能不可用（测试环境）。
    let httpEntryFactory: HTTPEntryRelayFactory?

    /// 转发建立宽限（秒）：ExitOnForwardFailure=yes 下绑定失败会在认证后立即退出，
    /// 进程存活超过该窗口即认为转发已建立（再由远端探测给出端到端结论）。
    var graceSeconds: Double = 3.0
    /// 远端探测最小冷却（秒），防止高频重探。
    var remoteProbeCooldown: TimeInterval = 5.0

    final class Session {
        var task: Task<Void, Never>?
        var handle: (any SSHProcessHandle)?
        var userStopped = false
        var phase: TunnelPhase = .idle
        var localVerified: Bool?
        var remoteVerified: Bool?
        var lastRemoteProbeAt: Date?
        var probingRemote = false
        var profile: ServerProfile?
        var localEndpoint: LocalProxyEndpoint?
        var effectiveMode: ConnectionMode?
        var selectionReason: String?
        var networkReachability: Bool?
        var httpAdapterVerified: Bool?
        var httpAdapterStatus: HTTPAdapterStatus = .notRequested
        var httpAdapterDetail: String?
        var relay: (any TCPRelaying)?
        var trafficID: UUID?
        /// HTTP 兼容入口（Mac 侧 HTTPEntryRelay 实现，远端零依赖）；nil = 未启用或启动失败。
        var httpEntry: (any HTTPEntryRelaying)?
        /// HTTP 入口的本地监听端口（构造 `-R` 附加转发用）。
        var httpEntryPort: UInt16?
        /// 密码模式：本次连接的密码（仅内存；断开/退出即丢弃，不落盘不进日志）。
        /// UI 经 submitPassword 写入。
        var password: String?
        /// 密码模式：本次连接的 askpass 凭据装置（认证后销毁，见 SSHAskpassCredential）。
        var askpass: SSHAskpassCredential?
        /// 用户提交密码时勾选的「记住」意图：钥匙串写入推迟到认证成功之后，
        /// 错密码不会污染持久化存储。
        var rememberPasswordRequested = false
        /// 上游本地代理认证凭据（连接时由 UI 注入；仅内存，不落盘不进日志）。
        var upstreamCredential: ProxyCredentials?
        /// 健康检查因上一次刷新/切换任务在途而被拒时置位；任务收尾后排空，
        /// 周期不再整段丢失到下一个间隔。
        var pendingHealthCheck = false
        /// 连续业务探测硬失败数；连接重建、验证成功后复位，unknown 不计数。
        var consecutiveRemoteFailures = 0
        /// 事件驱动等待密码输入的挂起点（取代 200ms 轮询）。
        var passwordContinuation: CheckedContinuation<String?, Never>?
        /// 事件驱动等待 SSH 启动宽限期的挂起点（取代 100ms 轮询）。
        var graceContinuation: CheckedContinuation<Bool, Never>?
    }

    var sessions: [UUID: Session] = [:]
    var trafficGenerations: [UUID: UUID] = [:]
    var trafficSequences: [UUID: UInt64] = [:]
    /// 密码模式「会话内记忆」：认证成功后在内存保留（App 进程生命周期），
    /// 供本会话内的自动重连复用——否则每次重连都卡密码提示 90 秒，
    /// 自愈链路对密码用户实际失效。用户断开或认证被拒即清除；
    /// 与「记住密码（钥匙串）」的跨会话持久化语义不同，如实区分。
    var sessionPasswords: [UUID: String] = [:]

    init(
        processFactory: any SSHProcessFactory = FoundationSSHProcessFactory(),
        localProber: any ProxyProbeExecuting = CurlProxyProbe(),
        remoteProber: any RemoteProbeExecuting,
        secrets: any PasswordStoring,
        relayFactory: (any TCPRelayMaking)? = nil,
        httpEntryFactory: HTTPEntryRelayFactory? = nil
    ) {
        self.processFactory = processFactory
        self.localProber = localProber
        self.remoteProber = remoteProber
        self.secrets = secrets
        self.relayFactory = relayFactory
        self.httpEntryFactory = httpEntryFactory
    }

    // MARK: - TunnelService

    func connect(configuration: TunnelConfiguration) {
        let id = configuration.profile.id
        // U14：已有 setup 任务或存活进程时忽略重复请求
        if let existing = sessions[id], existing.task != nil || existing.handle?.isRunning == true {
            return
        }
        let session = Session()
        session.profile = configuration.profile
        session.password = sessionPasswords[id] // 会话内记忆：自动重连免再次询问
        session.upstreamCredential = configuration.upstreamCredential
        sessions[id] = session

        session.task = Task { @MainActor [weak self] in
            await self?.runSetup(session: session, configuration: configuration)
        }
    }

    func disconnect(profileID: UUID) {
        performDisconnect(profileID: profileID, idleDetail: "已断开（用户手动操作）；不会自动重连")
    }

    /// 系统原因断开（网络恢复重建 / 模式升级）：行为与用户断开一致，
    /// 文案如实说明原因；调用方随后会立即重新连接。
    func disconnectForSystemReason(profileID: UUID, reason: String) {
        performDisconnect(profileID: profileID, idleDetail: "\(reason)；即将重建连接")
    }

    private func performDisconnect(profileID: UUID, idleDetail: String) {
        guard let session = sessions[profileID] else { return }
        sessionPasswords[profileID] = nil // 用户断开：会话内密码随之丢弃
        // 断开是终态：先置位再取消，保证后续所有路径静默（U13/I03）
        session.userStopped = true
        session.task?.cancel()
        session.task = nil
        teardownSessionResources(session, terminateProcess: true)
        session.password = nil // 断开即丢弃
        session.phase = .idle
        session.localVerified = nil
        session.remoteVerified = nil
        session.networkReachability = nil
        session.consecutiveRemoteFailures = 0

        var stopping = baseSnapshot(profileID: profileID, phase: .disconnecting)
        stopping.humanReadableDetail = "正在断开（终止本 App 启动的 SSH 进程）"
        onEvent?(.snapshot(stopping))

        var idle = baseSnapshot(profileID: profileID, phase: .idle)
        idle.humanReadableDetail = idleDetail
        onEvent?(.snapshot(idle))
    }

    func runHealthCheck(profileID: UUID) {
        guard let session = sessions[profileID] else { return }
        guard session.userStopped == false else { return }
        guard session.phase == .connected || session.phase == .degraded,
              let handle = session.handle, handle.isRunning else {
            // 错误/认证终态不由健康检查翻转
            return
        }
        // 上一次刷新/端点切换任务在途：登记待办，任务收尾后排空，
        // 该周期不再整段丢失到下一个间隔
        guard session.task == nil else {
            session.pendingHealthCheck = true
            return
        }
        session.task = Task { @MainActor [weak self] in
            await self?.runHealthRefresh(session: session)
        }
    }

    func runLocalHealthCheck(profileID: UUID) {
        guard let session = sessions[profileID], !session.userStopped,
              session.phase == .connected || session.phase == .degraded,
              session.handle?.isRunning == true else { return }
        // 与 runHealthCheck 同语义：在途时登记待办而非丢弃
        guard session.task == nil else {
            session.pendingHealthCheck = true
            return
        }
        session.task = Task { @MainActor [weak self] in
            await self?.runHealthRefresh(session: session, includeRemote: false)
        }
    }

    func isActive(profileID: UUID) -> Bool {
        guard let session = sessions[profileID] else { return false }
        return session.task != nil || session.handle?.isRunning == true
    }

    func submitPassword(profileID: UUID, password: String, remember: Bool) {
        guard let session = sessions[profileID], !session.userStopped else { return }
        session.password = password
        // 「记住」不在此刻写钥匙串：认证成功（转发建立）后才落盘，
        // 输错密码 + 勾记住不会把错误密码持久化
        session.rememberPasswordRequested = remember
        if !password.isEmpty {
            resumePasswordWait(session, with: password)
        }
    }

    func cancelPasswordPrompt(profileID: UUID) {
        guard let session = sessions[profileID] else { return }
        session.password = nil
        // 用户放弃：等价于一次手动断开（终态，不自动重连）
        disconnect(profileID: profileID)
    }

    /// App 退出：终止全部本 App 拥有的 ssh 进程（不冒 idle 事件——UI 即将消失）。
    func terminateAllSessions() {
        for (id, session) in sessions {
            session.userStopped = true
            session.task?.cancel()
            session.task = nil
            session.password = nil
            teardownSessionResources(session, terminateProcess: true)
            session.phase = .idle
            sessions[id] = nil
        }
        sessionPasswords.removeAll() // App 退出：全部会话内密码丢弃
    }

    /// 释放会话持有的本地资源：Relay 监听器、HTTP 入口监听器、askpass 凭据文件，
    /// 并按需终止本 App 拥有的 ssh 进程。全部终态路径（用户断开、App 退出、进程退出、
    /// Relay 失败、认证被拒、启动失败、密码放弃）都必须经过这里——释放序列此前在
    /// 多处手工复制且覆盖面不一，HTTP 入口监听器曾因此在数条终态路径上泄漏。
    func resumePasswordWait(_ session: Session, with value: String?) {
        let cont = session.passwordContinuation
        session.passwordContinuation = nil
        cont?.resume(returning: value)
    }

    func resumeGraceWait(_ session: Session, survived: Bool) {
        let cont = session.graceContinuation
        session.graceContinuation = nil
        cont?.resume(returning: survived)
    }

    func teardownSessionResources(_ session: Session, terminateProcess: Bool) {
        resumePasswordWait(session, with: nil)
        resumeGraceWait(session, survived: false)
        session.relay?.stop()
        session.httpEntry?.stop()
        session.httpEntry = nil
        session.httpEntryPort = nil
        session.askpass?.destroy()
        session.askpass = nil
        if terminateProcess, let handle = session.handle {
            handle.terminate()
            scheduleForceKill(handle)
        }
        session.handle = nil
        if let profile = session.profile { SSHMultiplexControl.removeSocket(for: profile) }
    }
}
