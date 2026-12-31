import Foundation

/// 连接序列编排与阶段 1–3：端点解析、前置检查、本地 Relay 启动。
extension SSHTunnelCoordinator {

    // MARK: - 连接序列

    /// 连接序列的阶段性结果：resolveEndpoint 的产出。
    /// nil endpoint + 已发终态快照 = 序列提前结束（degraded/error），runSetup 直接返回。
    private struct SetupResolution {
        var effectiveMode: ConnectionMode
        var selectedEndpoint: LocalProxyEndpoint?
        var selectionReason: String?
    }

    /// 连接序列编排（原 400 行单体拆为阶段方法；行为与拆分前逐段一致）：
    /// 端点解析 → 前置检查 → Relay → 密码 → HTTP 入口 → 启动进程 → 宽限 → 远端验证。
    func runSetup(session: Session, configuration: TunnelConfiguration) async {
        let id = configuration.profile.id
        let profile = configuration.profile

        // 1) checking：动态 SOCKS5 不依赖本地代理端口；静态/自动模式沿用真实协议探测。
        session.effectiveMode = profile.connectionMode
        var snap = baseSnapshot(profileID: id, phase: .checking)
        snap.humanReadableDetail = profile.connectionMode == .reverseDynamic
            ? "动态 SOCKS5 模式：不需要本地代理端口，正在检查 SSH…"
            : (profile.connectionMode == .automatic
                ? "自动模式：先验证配置的本地代理，未通过时切换动态 SOCKS5…"
                : "正在验证本地代理…")
        session.phase = .checking
        onEvent?(.snapshot(snap))

        guard let resolution = await resolveEndpointPhase(session: session, configuration: configuration) else { return }
        let effectiveMode = resolution.effectiveMode
        let selectedEndpoint = resolution.selectedEndpoint
        let selectionReason = resolution.selectionReason
        session.effectiveMode = effectiveMode
        session.selectionReason = selectionReason

        // 2) 前置检查（ssh 二进制 / 密钥文件）
        guard preflightPhase(session: session) else { return }

        // 3) 静态模式：本地 Relay 启动（流量统计与故障上报在此挂接）
        let sshEndpoint: LocalProxyEndpoint?
        switch await relayPhase(session: session, effectiveMode: effectiveMode, selectedEndpoint: selectedEndpoint) {
        case .proceed(let endpoint): sshEndpoint = endpoint
        case .stop: return
        }

        // 4) connecting：密码模式先取得密码（钥匙串 → 会话内记忆 → 请求 UI 输入），
        //    再启动 ssh——密码经 SSH_ASKPASS helper 交付（force 模式，无 PTY、
        //    无提示词刮取；等待输入发生在进程启动前，不再有 ssh 挂在提示上空转）。
        //    密码模式：nil = 已发终态快照或会话已停/取消，必须返回；
        //    非密码模式：恒为成功（无凭据装置），继续后续阶段。
        var askpass: SSHAskpassCredential?
        if profile.authMode == .password {
            guard let credential = await credentialPhase(session: session) else { return }
            askpass = credential
        }

        // 5) HTTP 兼容入口（Mac 侧监听，远端零依赖）：必须在 ssh 启动前确定
        // 本地监听端口，才能把附加 -R 转发写进命令。静态模式按实测上游协议
        // 选 pipe/socks5 翻译；动态模式用直连（与动态 SOCKS5 的 Mac 出站语义一致）。
        let httpEntryPort = await httpEntryPhase(session: session, effectiveMode: effectiveMode, selectedEndpoint: selectedEndpoint)

        // 6) 启动 ssh 进程并等待宽限期（认证/转发在窗口内完成）
        guard await launchProcessPhase(session: session, effectiveMode: effectiveMode, sshEndpoint: sshEndpoint, httpEntryPort: httpEntryPort, askpass: askpass) else { return }

        // 7) 转发已建立（ExitOnForwardFailure 保证），进行远端端到端验证
        var verifying = baseSnapshot(profileID: id, phase: .connecting)
        verifying.localProxyVerified = session.localVerified
        verifying.sshProcessRunning = true
        verifying.humanReadableDetail = "隧道已建立，正在验证远端代理…"
        onEvent?(.snapshot(verifying))

        let remoteOutcome = await remoteVerifyWithReadinessRetry(session: session, profile: profile)
        guard !session.userStopped, !Task.isCancelled else { return }
        session.askpass?.destroy()
        session.askpass = nil

        session.lastRemoteProbeAt = Date()
        var finalSnap: TunnelSnapshot
        switch remoteOutcome {
        case .verified(let code):
            session.remoteVerified = true
            session.networkReachability = true
            session.consecutiveRemoteFailures = 0
            // HTTP 兼容入口已随连接启动（Mac 侧监听）：立即做一次端到端 CONNECT 验证。
            // 失败不影响已验证的主路径（静态转发 / 动态 SOCKS5），如实降级展示。
            if profile.httpAdapterEnabled, session.httpEntry != nil {
                let httpOK = await verifyHTTPEntry(session: session, profile: profile)
                guard !session.userStopped, !Task.isCancelled else { return }
                session.phase = httpOK ? .connected : .degraded
                finalSnap = baseSnapshot(profileID: id, phase: session.phase)
                finalSnap.humanReadableDetail = httpOK
                    ? (session.effectiveMode == .reverseDynamic
                        ? "动态 SOCKS5 与 HTTP CONNECT 入口均已验证；Clash 出站节点尚未确认\(session.selectionReason.map { "。\($0)" } ?? "")"
                        : "远端代理与 HTTP CONNECT 入口均已验证（HTTP \(code)）")
                    : session.httpAdapterDetail ?? "HTTP 入口验证失败；主路径仍可用"
            } else {
                finalSnap = baseSnapshot(profileID: id, phase: .connected)
                finalSnap.humanReadableDetail = session.effectiveMode == .reverseDynamic
                    ? "反向动态 SOCKS5 端到端请求通过（HTTP \(code)）；Clash 出站节点尚未确认\(session.selectionReason.map { "。\($0)" } ?? "")"
                    : "远端代理已验证（HTTP \(code)）"
                if profile.httpAdapterEnabled, session.httpEntry == nil,
                   session.httpAdapterStatus == .notRequested {
                    session.httpAdapterDetail = "HTTP 兼容入口未启动（当前构建未装配）"
                }
                session.phase = .connected
            }
        case .remoteCurlMissing:
            session.remoteVerified = nil
            session.networkReachability = nil
            finalSnap = baseSnapshot(profileID: id, phase: .degraded)
            finalSnap.humanReadableDetail = "隧道已建立，远端缺少 curl，无法验证（未验证 ≠ 可用）"
            finalSnap.remoteCurlMissing = true
            session.phase = .degraded
        case .authRequired(let detail):
            session.password = nil
            teardownSessionResources(session, terminateProcess: true)
            session.remoteVerified = nil
            finalSnap = baseSnapshot(profileID: id, phase: .authRequired)
            finalSnap.humanReadableDetail = detail
            session.phase = .authRequired
        case .notProxy, .connectionFailure, .unknown:
            session.remoteVerified = false
            session.networkReachability = false
            if remoteOutcome.isHardBusinessFailure {
                session.consecutiveRemoteFailures += 1
            }
            finalSnap = baseSnapshot(profileID: id, phase: .degraded)
            finalSnap.humanReadableDetail = "隧道已建立，远端代理未通过验证（\(Self.describe(remote: remoteOutcome))）"
            session.phase = .degraded
        }
        finishSetup(session: session, profileID: id, emitting: { finalSnap })
    }
    // MARK: - runSetup 阶段方法

    /// 阶段 1：端点解析（本地代理探测/自动回退判定）。
    /// 返回 nil = 已发终态快照（degraded）或会话已停/取消，runSetup 应直接返回。
    private func resolveEndpointPhase(session: Session, configuration: TunnelConfiguration) async -> SetupResolution? {
        let id = configuration.profile.id
        let requestedMode = configuration.profile.connectionMode
        var effectiveMode: ConnectionMode = requestedMode == .reverseDynamic ? .reverseDynamic : .staticForward
        var selectedEndpoint: LocalProxyEndpoint?
        var selectionReason: String?
        if requestedMode != .reverseDynamic {
            if let localEndpoint = configuration.localEndpoint {
                let localOutcome = await probeLocalEndpoint(localEndpoint, credentials: session.upstreamCredential)
                guard !Task.isCancelled, !session.userStopped else { return nil }
                if localOutcome.isVerified {
                    session.localVerified = true
                    session.localEndpoint = localEndpoint
                    selectedEndpoint = localEndpoint
                } else if requestedMode == .automatic {
                    effectiveMode = .reverseDynamic
                    session.localVerified = nil
                    session.localEndpoint = nil
                    selectionReason = "本地代理入口未通过实测（\(Self.describe(outcome: localOutcome))），自动切换到动态 SOCKS5"
                } else {
                    finishSetup(session: session, profileID: id) {
                        var degraded = self.baseSnapshot(profileID: id, phase: .degraded)
                        degraded.localProxyVerified = false
                        degraded.humanReadableDetail = "本地代理验证失败（\(Self.describe(outcome: localOutcome))）：请检查端口或改用动态 SOCKS5"
                        session.phase = .degraded
                        return degraded
                    }
                    return nil
                }
            } else if requestedMode == .automatic {
                effectiveMode = .reverseDynamic
                session.localVerified = nil
                session.localEndpoint = nil
                selectionReason = "未发现可用的本地 HTTP/SOCKS5 入口，自动切换到动态 SOCKS5"
            } else {
                finishSetup(session: session, profileID: id) {
                    var degraded = self.baseSnapshot(profileID: id, phase: .degraded)
                    degraded.localProxyVerified = nil // 未发现 ≠ 验证失败
                    degraded.humanReadableDetail = "静态转发需要可用的本地 HTTP/SOCKS5 代理端口；请设置本地端点或改用动态 SOCKS5"
                    session.phase = .degraded
                    return degraded
                }
                return nil
            }
        } else {
            session.localVerified = nil
            session.localEndpoint = nil
        }
        return SetupResolution(effectiveMode: effectiveMode, selectedEndpoint: selectedEndpoint, selectionReason: selectionReason)
    }

    /// 阶段 2：前置检查（ssh 二进制 / 密钥文件）。返回 false = 已发终态，应返回。
    private func preflightPhase(session: Session) -> Bool {
        let id = session.profile!.id
        if let failure = Self.preflightFailure(profile: session.profile!) {
            finishSetup(session: session, profileID: id) {
                var error = self.baseSnapshot(profileID: id, phase: .error)
                error.humanReadableDetail = failure
                error.failureKind = .permanent // 本地二进制/密钥配置问题：重试无意义
                session.phase = .error
                return error
            }
            return false
        }
        return true
    }

    /// 阶段 3 的结果：继续（携带 ssh 实际使用的端点）或终止（已发终态/会话已停）。
    private enum RelayPhaseResult {
        case proceed(LocalProxyEndpoint?)
        case stop
    }

    /// 阶段 3：静态模式的本地 Relay 启动。非静态模式/无 Relay 工厂时直接
    /// proceed（端点沿用解析结果）；启动失败 = stop（已发终态快照）。
    private func relayPhase(session: Session, effectiveMode: ConnectionMode, selectedEndpoint: LocalProxyEndpoint?) async -> RelayPhaseResult {
        let id = session.profile!.id
        let profile = session.profile!
        guard effectiveMode == .staticForward, let localEndpoint = selectedEndpoint, let relayFactory else {
            return .proceed(selectedEndpoint)
        }
        let relay = relayFactory.make(profileID: id)
        session.relay = relay
        session.trafficID = relay.sessionID
        trafficGenerations[id] = relay.sessionID
        trafficSequences[id] = 0
        onEvent?(.traffic(TrafficSnapshot(profileID: id, sessionID: relay.sessionID)))
        relay.onStatistics = { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, self.trafficGenerations[id] == value.sessionID else { return }
                guard value.sequence >= (self.trafficSequences[id] ?? 0) else { return }
                self.trafficSequences[id] = value.sequence
                self.onEvent?(.traffic(value))
                if !value.isRunning, self.trafficGenerations[id] == value.sessionID {
                    self.trafficGenerations[id] = nil; self.trafficSequences[id] = nil
                }
            }
        }
        let trafficID = relay.sessionID
        relay.onFailure = { [weak self] detail, kind in
            Task { @MainActor [weak self] in self?.relayFailed(profileID: id, trafficID: trafficID, detail: detail, kind: kind) }
        }
        do {
            let port = try await relay.start(port: UInt16(profile.relayPort ?? 0), target: localEndpoint)
            guard !Task.isCancelled, !session.userStopped else { relay.stop(); return .stop }
            return .proceed(LocalProxyEndpoint(host: "127.0.0.1", port: Int(port), protocol: localEndpoint.protocol, origin: .manual))
        } catch {
            relay.stop()
            guard !Task.isCancelled, !session.userStopped else { return .stop }
            finishSetup(session: session, profileID: id) {
                session.phase = .error
                var failure = self.baseSnapshot(profileID: id, phase: .error)
                failure.humanReadableDetail = "本地 Relay 无法启动（端口可能被占用）：\(error.localizedDescription)"
                failure.failureKind = .localRelayConflict // 启动失败多为端口被占：限时重试窗口
                return failure
            }
            return .stop
        }
    }
}
