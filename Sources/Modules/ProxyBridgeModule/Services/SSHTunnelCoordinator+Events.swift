import Foundation

/// 进程退出/Relay 失败处理、远端探测与验证、快照构造及诊断文案。
extension SSHTunnelCoordinator {

    // MARK: - 事件与辅助

    func handleProcessExit(profileID: UUID, exitCode: Int32) {
        guard let session = sessions[profileID] else { return }
        resumeGraceWait(session, survived: false)
        guard !session.userStopped else { return } // 用户断开后的退出：静默（U13）
        // 只处理「已建立/建立中」的进程退出
        guard session.phase == .connecting || session.phase == .connected || session.phase == .degraded else { return }

        let stderr = session.handle?.stderrTail ?? ""
        let classification = SSHErrorClassifier.classify(exitCode: exitCode, stderr: stderr)
        var (phase, detail) = SSHErrorClassifier.phaseAndDetail(for: classification)
        if stderr.lowercased().contains("remote port forwarding failed"), let profile = session.profile {
            // sshd 原话形如 "remote port forwarding failed for listen port 7890"：
            // 失败的可能是主转发，也可能是 HTTP 入口的附加转发，按行内端口精确归因
            var failedPort = session.effectiveMode == .reverseDynamic ? profile.remoteSocksPort : profile.remotePort
            if let range = stderr.range(of: "listen port ") {
                let digits = stderr[range.upperBound...].prefix(while: { $0.isNumber })
                if let reported = Int(digits),
                   [profile.remotePort, profile.remoteSocksPort, profile.remoteHTTPPort].contains(reported) {
                    failedPort = reported
                }
            }
            detail = "远端 127.0.0.1:\(failedPort) 监听失败：端口可能被占用或服务器禁止转发。最常见原因是上一次连接的 sshd 尚未释放端口（通常 1–3 分钟内自行恢复）；开启自动重连后应用会在几分钟内自动重试。持续失败请在服务器配置中更换端口，或联系管理员检查 sshd 的 AllowTcpForwarding/PermitListen。"
        }

        // 密码模式认证失败：给出密码语向的具体原因（而非泛化的密钥/agent 提示）
        if case .authRequired = classification,
           session.profile?.authMode == .password,
           stderr.lowercased().contains("permission denied") {
            detail = "密码认证被拒绝：密码不正确，或服务器已关闭密码登录（PasswordAuthentication no）"
            // 以钥匙串实际内容为准清除（不能用连接时捕获的旧 profile 副本判断——
            // 「记住」往往是在连接发起后才勾选的，旧副本还是 false）
            if let pid = session.profile?.id, secrets.exists(for: pid) {
                secrets.delete(for: pid)
                detail += "；已清除记住的密码，下次连接将重新询问"
            }
        }
        teardownSessionResources(session, terminateProcess: false) // 进程已自行退出，无需终止
        session.phase = phase
        session.task?.cancel()
        session.task = nil
        session.localVerified = nil
        session.remoteVerified = nil
        session.networkReachability = nil
        session.password = nil // 进程已死，密码随之丢弃
        // 认证类失败：会话内记忆一并作废（凭据有问题，重连须重新询问，防错密码循环）
        if case .authRequired = classification {
            sessionPasswords[profileID] = nil
        }

        var snap = baseSnapshot(profileID: profileID, phase: phase)
        snap.humanReadableDetail = detail
        snap.failureKind = SSHErrorClassifier.failureKind(for: classification)
        // 原始错误透传：我们的解读是注释，不是替换——sshd 的原话一并呈现，避免
        // 翻译层丢失关键信息（v1.5.1 前的「端口占用」误导即源于此）
        if let rawLine = SSHErrorClassifier.mostInformativeLine(stderr: stderr),
           !detail.contains(rawLine) {
            snap.humanReadableDetail += "；sshd 原话：\u{201C}\(LogRedaction.sanitize(rawLine))\u{201D}"
        }
        // 首次连接（known_hosts 无记录）：标记 UI 可用的 TOFU 引导
        if case .hostKeyUnknown = classification {
            snap.hostKeyNeedsTrust = true
        }
        onEvent?(.snapshot(snap))
    }

    func relayFailed(profileID: UUID, trafficID: UUID, detail: String, kind: TunnelFailureKind) {
        guard let session = sessions[profileID], session.trafficID == trafficID, !session.userStopped else { return }
        session.task?.cancel(); session.task = nil
        session.phase = .error
        session.password = nil
        teardownSessionResources(session, terminateProcess: true)
        session.localVerified = nil; session.remoteVerified = nil
        var snapshot = baseSnapshot(profileID: profileID, phase: .error)
        snapshot.humanReadableDetail = detail
        snapshot.failureKind = kind
        onEvent?(.snapshot(snapshot))
    }

    func remoteVerify(session: Session, profile: ServerProfile) async -> RemoteProbeOutcome {
        session.probingRemote = true
        defer { session.probingRemote = false }
        let port: Int
        let proxyProtocol: ProxyProtocol
        if session.effectiveMode == .reverseDynamic {
            port = profile.remoteSocksPort
            proxyProtocol = .socks5
        } else {
            port = profile.remotePort
            proxyProtocol = session.localEndpoint?.protocol ?? profile.preferredProtocol
        }
        return await remoteProber.probe(
            profile: profile,
            remotePort: port,
            protocol: proxyProtocol,
            password: session.password,
            urlString: profile.probeTargetURL // 用户配置的业务目标；nil 回落固定目标
        )
    }

    /// 动态 SOCKS5 的「监听就绪」竞态消化：ssh 认证完成 ≠ 远端转发端口已开始
    /// 监听（真实日志：首次验证恒 curl exit 7，约 30 秒后即通过）。对连接类失败
    /// （exit 7 拒绝）做短退避重试，最多 2 次，避免把建立期竞态误报为「部分可用」。
    /// 只消化 connectionFailure；超时/TLS 等其他失败如实立即呈现。
    func remoteVerifyWithReadinessRetry(session: Session, profile: ServerProfile) async -> RemoteProbeOutcome {
        var delay: UInt64 = 1_500_000_000
        for attempt in 0...2 {
            let outcome = await remoteVerify(session: session, profile: profile)
            guard !session.userStopped, !Task.isCancelled,
                  session.handle?.isRunning == true else { return outcome }
            if case .connectionFailure = outcome, attempt < 2 {
                try? await Task.sleep(nanoseconds: delay)
                delay *= 2
                continue
            }
            return outcome
        }
        return .unknown(reason: "unreachable")
    }

    /// Mixed means both protocols are promised to Linux clients, so verify
    /// HTTP CONNECT and SOCKS5 separately before creating a static forward.
    func probeLocalEndpoint(_ endpoint: LocalProxyEndpoint, credentials: ProxyCredentials?) async -> ProbeOutcome {
        if endpoint.protocol == .mixed {
            let http = await localProber.probe(host: endpoint.host, port: endpoint.port, protocol: .http, credentials: credentials)
            guard http.isVerified else { return http }
            return await localProber.probe(host: endpoint.host, port: endpoint.port, protocol: .socks5, credentials: credentials)
        }
        return await localProber.probe(
            host: endpoint.host,
            port: endpoint.port,
            protocol: endpoint.protocol,
            credentials: credentials
        )
    }

    /// HTTP 兼容入口（Mac 侧监听）的端到端 CONNECT 验证：从 Linux 经
    /// `127.0.0.1:<remoteHTTPPort>` 发真实请求。入口是本地监听器，验证失败
    /// 不需要任何远端清理，也不影响已验证的主路径（静态转发 / 动态 SOCKS5）。
    func verifyHTTPEntry(session: Session, profile: ServerProfile) async -> Bool {
        session.httpAdapterStatus = .checking
        let outcome = await remoteProber.probe(
            profile: profile,
            remotePort: profile.remoteHTTPPort,
            protocol: .http,
            password: session.password,
            urlString: profile.probeTargetURL
        )
        guard !session.userStopped, !Task.isCancelled else { return false }
        if case .verified(let code) = outcome {
            session.httpAdapterVerified = true
            session.httpAdapterStatus = .verified
            session.httpAdapterDetail = "HTTP CONNECT 已验证（HTTP \(code)）"
            return true
        }
        session.httpAdapterVerified = false
        session.httpAdapterStatus = .unavailable
        session.httpAdapterDetail = "HTTP CONNECT 验证失败（\(Self.describe(remote: outcome))）；主路径仍可用"
        return false
    }

    func baseSnapshot(profileID: UUID, phase: TunnelPhase) -> TunnelSnapshot {
        let session = sessions[profileID]
        return TunnelSnapshot(
            profileId: profileID,
            phase: phase,
            localProxyVerified: session?.localVerified,
            sshProcessRunning: session?.handle?.isRunning ?? false,
            remoteProbeVerified: session?.remoteVerified,
            lastRemoteProbeAt: session?.lastRemoteProbeAt,
            humanReadableDetail: "",
            effectiveMode: session?.effectiveMode,
            selectionReason: session?.selectionReason,
            activeLocalEndpoint: session?.localEndpoint,
            networkReachability: session?.networkReachability,
            clashNodeConfirmed: nil,
            httpAdapterVerified: session?.httpAdapterVerified,
            httpAdapterStatus: session?.httpAdapterStatus ?? .notRequested,
            httpAdapterDetail: session?.httpAdapterDetail,
            consecutiveRemoteFailures: session?.consecutiveRemoteFailures ?? 0
        )
    }

    /// 建立/检查任务收尾：清 task，发最终快照（profileId 由构造处保证一致）。
    func finishSetup(session: Session, profileID: UUID, emitting snapshot: (() -> TunnelSnapshot)? = nil) {
        session.task = nil
        var snap = snapshot.map { $0() } ?? baseSnapshot(profileID: profileID, phase: session.phase)
        snap.sshProcessRunning = session.handle?.isRunning ?? false
        snap.lastRemoteProbeAt = session.lastRemoteProbeAt
        onEvent?(.snapshot(snap))
    }

    func scheduleForceKill(_ handle: any SSHProcessHandle) {
        Task.detached { [weak handle] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let handle, handle.isRunning else { return }
            handle.forceTerminate()
        }
    }

    /// 前置检查：失败原因（nil = 通过）。
    static func preflightFailure(profile: ServerProfile) -> String? {
        if let port = profile.relayPort, !(1...65_535).contains(port) { return "Relay 端口必须在 1–65535 之间" }
        guard FileManager.default.isExecutableFile(atPath: SSHCommandBuilder.executableURL.path) else {
            return "系统缺少 /usr/bin/ssh"
        }
        if profile.authMode == .identityFile {
            let raw = profile.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let expanded = ServerProfileRule.expandTilde(raw) ?? raw
            if expanded.isEmpty {
                return "指定私钥模式下未填写密钥路径"
            }
            if !FileManager.default.fileExists(atPath: expanded) {
                return "密钥文件不存在：\(raw)（可在终端 ssh-keygen 生成）"
            }
        }
        return nil
    }

    static func describe(outcome: ProbeOutcome) -> String {
        switch outcome {
        case .verified: return "已验证"
        case .reachableNotProxy: return "端口可达但非代理"
        case .authRequired: return "代理要求认证"
        case .connectionRefused: return "连接被拒绝"
        case .timeout: return "超时"
        case .tlsError: return "TLS 失败"
        case .failed(let reason): return reason
        }
    }

    static func describe(remote outcome: RemoteProbeOutcome) -> String {
        switch outcome {
        case .verified: return "已验证"
        case .notProxy(let code): return "HTTP \(code)"
        case .remoteCurlMissing: return "远端缺少 curl"
        case .authRequired(let detail): return detail
        case .connectionFailure(let reason): return reason
        case .unknown(let reason): return reason
        }
    }
}
