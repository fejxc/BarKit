import Foundation

/// 健康检查刷新（本地 + 远端）、本地端点动态跟随与 HTTP 入口异常处理。
extension SSHTunnelCoordinator {

    /// 健康检查：复核本地 + 远端（带冷却与并发锁），只影响 connected/degraded。
    /// 每个挂起点之后都必须重新验证会话状态——用户断开 / 进程死亡的终态绝不被翻转。
    func runHealthRefresh(session: Session, includeRemote: Bool = true) async {
        defer {
            session.task = nil
            drainPendingHealthCheck(session: session)
        }
        guard let profile = session.profile else { return }
        let id = profile.id
        guard let handle = session.handle, handle.isRunning else { return }
        guard session.phase == .connected || session.phase == .degraded else { return }

        // 复核本次隧道实际使用的端点（自动与手动配置均适用）。
        let requiresLocalProxy = session.effectiveMode == .staticForward
        var localOK: Bool? = requiresLocalProxy ? session.localVerified : nil
        if requiresLocalProxy, let endpoint = session.localEndpoint {
            let outcome = await probeLocalEndpoint(endpoint, credentials: session.upstreamCredential)
            // await 后收口：断开/取消/进程死亡/终态一概静默（U13；error 不被翻转）
            guard !session.userStopped, !Task.isCancelled,
                  session.handle?.isRunning == true,
                  session.phase == .connected || session.phase == .degraded else { return }
            localOK = outcome.isVerified
            session.localVerified = outcome.isVerified
        }

        // 远端复核（冷却 + 并发锁 + 断开守卫）
        var remoteOutcome: RemoteProbeOutcome?
        let cooled = session.lastRemoteProbeAt.map { Date().timeIntervalSince($0) >= remoteProbeCooldown } ?? true
        if includeRemote && cooled && !session.probingRemote {
            guard !session.userStopped, !Task.isCancelled,
                  session.handle?.isRunning == true else { return }
            remoteOutcome = await remoteVerify(session: session, profile: profile)
            guard !session.userStopped, !Task.isCancelled,
                  session.handle?.isRunning == true,
                  session.phase == .connected || session.phase == .degraded else { return }
            session.lastRemoteProbeAt = Date()
        }

        var snap = baseSnapshot(profileID: id, phase: session.phase)
        snap.localProxyVerified = localOK
        snap.networkReachability = session.networkReachability
        snap.sshProcessRunning = true
        if let outcome = remoteOutcome {
            switch outcome {
            case .verified(let code):
                session.remoteVerified = true
                session.networkReachability = true
                session.consecutiveRemoteFailures = 0
                snap.humanReadableDetail = "手动检查完成：远端验证通过（HTTP \(code)）"
                if session.httpEntry != nil {
                    let entryOK = await verifyHTTPEntry(session: session, profile: profile)
                    guard !session.userStopped, !Task.isCancelled,
                          session.handle?.isRunning == true else { return }
                    if entryOK == false {
                        snap.humanReadableDetail += "；HTTP 入口未通过，主路径仍可用"
                    }
                }
            case .remoteCurlMissing, .unknown:
                session.remoteVerified = nil
                session.networkReachability = nil
                snap.remoteCurlMissing = outcome == .remoteCurlMissing
                snap.humanReadableDetail = "健康检查完成：远端本次无法验证，连接已降级"
            case .authRequired(let detail):
                session.remoteVerified = nil
                session.phase = .authRequired
                session.password = nil
                teardownSessionResources(session, terminateProcess: true)
                snap.sshProcessRunning = false
                snap.humanReadableDetail = detail
                if profile.authMode == .password, detail.contains("认证被拒绝"), secrets.exists(for: id) {
                    secrets.delete(for: id)
                    snap.humanReadableDetail += "；已清除记住的密码，请手动重新连接"
                }
            case .notProxy, .connectionFailure:
                session.remoteVerified = false
                session.networkReachability = false
                if outcome.isHardBusinessFailure {
                    session.consecutiveRemoteFailures += 1
                }
                snap.humanReadableDetail = "手动检查完成：远端验证未通过（\(Self.describe(remote: outcome))）"
            }
        } else {
            snap.humanReadableDetail = includeRemote
                ? "健康检查完成（远端探测冷却中，结论沿用上次）"
                : (requiresLocalProxy
                    ? "本地健康检查完成：\(localOK == true ? "代理可用" : "代理未通过验证")"
                    : "网络栈模式无需本地代理端口；远端验活结论保持不变")
        }

        let requiresHTTPAdapter = profile.httpAdapterEnabled && session.httpEntry != nil
        let adapterOK = !requiresHTTPAdapter || session.httpAdapterVerified == true
        // 静态模式要求本地代理和远端请求都通过；动态 B+ 还要求 HTTP CONNECT 验证。
        if (!requiresLocalProxy || localOK == true) && session.remoteVerified == true && adapterOK {
            snap.phase = .connected
            session.phase = .connected
        } else if session.phase == .connected {
            snap.phase = .degraded
            session.phase = .degraded
        } else {
            snap.phase = session.phase
        }
        snap.remoteProbeVerified = session.remoteVerified
        snap.consecutiveRemoteFailures = session.consecutiveRemoteFailures
        snap.httpAdapterVerified = session.httpAdapterVerified
        snap.httpAdapterStatus = session.httpAdapterStatus
        snap.httpAdapterDetail = session.httpAdapterDetail
        onEvent?(.snapshot(snap))
    }

    /// 排空被在途任务推迟的健康检查（见 runHealthCheck 的 pending 登记）。
    private func drainPendingHealthCheck(session: Session) {
        guard session.pendingHealthCheck else { return }
        session.pendingHealthCheck = false
        guard session.task == nil, !session.userStopped,
              session.phase == .connected || session.phase == .degraded,
              session.handle?.isRunning == true else { return }
        session.task = Task { @MainActor [weak self] in
            await self?.runHealthRefresh(session: session)
        }
    }

    // MARK: - 本地端点动态跟随（U15：代理变化无缝切换）

    /// 本地代理端点变化后的无缝切换：实测新端点 → 切 Relay 目标 → 按新协议重验远端。
    /// SSH 进程与 Relay 监听端口保持不变——这正是引入 Relay 间接层的意义。
    /// 端点相同（host/port/协议一致）时不动作，避免重复扫描触发无谓重验。
    func retargetLocalEndpoint(profileID: UUID, endpoint: LocalProxyEndpoint) {
        guard let session = sessions[profileID], session.task == nil, !session.userStopped,
              session.phase == .connected || session.phase == .degraded,
              session.effectiveMode == .staticForward,
              session.relay != nil,
              session.localEndpoint?.id != endpoint.id else { return }
        session.task = Task { @MainActor [weak self] in
            await self?.runLocalRetarget(session: session, profileID: profileID, endpoint: endpoint)
        }
    }

    private func runLocalRetarget(session: Session, profileID: UUID, endpoint: LocalProxyEndpoint) async {
        defer {
            session.task = nil
            drainPendingHealthCheck(session: session)
        }
        guard let profile = session.profile,
              let handle = session.handle, handle.isRunning,
              session.phase == .connected || session.phase == .degraded else { return }
        let old = session.localEndpoint

        var probing = baseSnapshot(profileID: profileID, phase: session.phase)
        probing.humanReadableDetail = "检测到本地代理端点变化（\(old?.displayEndpoint ?? "?") → \(endpoint.displayEndpoint)），正在实测新端点…"
        onEvent?(.snapshot(probing))

        // 新端点必须实测通过才切换（与连接时同一验证标准，不凭扫描结论）
        let outcome = await probeLocalEndpoint(endpoint, credentials: session.upstreamCredential)
        guard !session.userStopped, !Task.isCancelled,
              session.handle?.isRunning == true,
              session.phase == .connected || session.phase == .degraded else { return }

        guard outcome.isVerified else {
            var kept = baseSnapshot(profileID: profileID, phase: session.phase)
            kept.humanReadableDetail = "本地代理端点变化（\(old?.displayEndpoint ?? "?") → \(endpoint.displayEndpoint)）实测未通过（\(Self.describe(outcome: outcome))）：保持原端点，下次检测自动重试"
            onEvent?(.snapshot(kept))
            return
        }

        session.relay?.retarget(to: endpoint)
        // HTTP 入口的上游与主 Relay 同源：端点协议可能翻转（HTTP ↔ SOCKS5），
        // 入口模式须随之重定向，否则无缝切换后入口仍指向旧上游
        if session.httpEntry != nil {
            let entryMode: HTTPEntryMode
            switch endpoint.protocol {
            case .http, .mixed:
                if let credential = session.upstreamCredential {
                    entryMode = .httpConnect(endpoint, credential)
                } else {
                    entryMode = .pipe(endpoint)
                }
            case .socks5: entryMode = .socks5(endpoint, credentials: session.upstreamCredential)
            }
            session.httpEntry?.retarget(to: entryMode)
            // 新上游下入口验证结论不再成立，与健康检查一并重验
            session.httpAdapterVerified = nil
        }
        session.localEndpoint = endpoint
        session.localVerified = true
        // 端点协议可能变化（HTTP ↔ SOCKS5）：远端既有验证结论对新协议不再成立，立即重验
        session.remoteVerified = nil
        let remoteOutcome = await remoteVerify(session: session, profile: profile)
        guard !session.userStopped, !Task.isCancelled,
              session.handle?.isRunning == true,
              session.phase == .connected || session.phase == .degraded else { return }
        session.lastRemoteProbeAt = Date()

        var snap = baseSnapshot(profileID: profileID, phase: session.phase)
        snap.localProxyVerified = true
        switch remoteOutcome {
        case .verified(let code):
            session.remoteVerified = true
            session.networkReachability = true
            session.phase = .connected
            snap.phase = .connected
            snap.humanReadableDetail = "本地代理端点变化，已无缝切换 \(old?.displayEndpoint ?? "?") → \(endpoint.displayEndpoint)（\(endpoint.protocol.displayName)）并重验远端（HTTP \(code)）；SSH 隧道未中断"
        case .remoteCurlMissing:
            session.networkReachability = nil
            session.phase = .degraded
            snap.phase = .degraded
            snap.remoteCurlMissing = true
            snap.humanReadableDetail = "本地代理已切换到 \(endpoint.displayEndpoint)；远端缺少 curl，无法重验（未验证 ≠ 可用）"
        default:
            session.remoteVerified = false
            session.networkReachability = false
            session.phase = .degraded
            snap.phase = .degraded
            snap.humanReadableDetail = "本地代理已切换到 \(endpoint.displayEndpoint)，但远端重验未通过（\(Self.describe(remote: remoteOutcome))）"
        }
        snap.remoteProbeVerified = session.remoteVerified
        onEvent?(.snapshot(snap))
    }

    /// HTTP 入口监听器在启动成功后死亡：如实降级呈现并释放引用，
    /// 主转发路径（静态转发 / 动态 SOCKS5）不受影响。
    func httpEntryListenerFailed(profileID: UUID, detail: String) {
        guard let session = sessions[profileID], session.httpEntry != nil, !session.userStopped else { return }
        session.httpEntry = nil
        session.httpEntryPort = nil
        session.httpAdapterVerified = false
        session.httpAdapterStatus = .unavailable
        session.httpAdapterDetail = "HTTP 入口监听器异常退出（\(detail)）；主转发路径不受影响"
        var snap = baseSnapshot(profileID: profileID, phase: session.phase)
        snap.humanReadableDetail = session.httpAdapterDetail ?? "HTTP 入口监听器异常退出；主转发路径不受影响"
        onEvent?(.snapshot(snap))
    }
}
