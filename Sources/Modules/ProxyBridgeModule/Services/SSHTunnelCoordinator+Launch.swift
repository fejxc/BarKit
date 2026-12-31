import Foundation

/// 连接序列阶段 4–6：密码凭据（askpass）、HTTP 兼容入口、启动 ssh 并等待宽限期。
extension SSHTunnelCoordinator {

    /// 阶段 4：密码模式凭据获取（钥匙串 → 会话内记忆 → UI 输入）。
    /// 返回 askpass 装置；nil = 已发终态或会话已停，应返回。
    func credentialPhase(session: Session) async -> SSHAskpassCredential? {
        let id = session.profile!.id
        let profile = session.profile!
        guard profile.authMode == .password else { return nil }
        var password = session.password // 会话内记忆（自动重连预填）
        if password == nil || password!.isEmpty, profile.rememberPassword {
            password = secrets.load(for: id) // 已记住的密码（钥匙串）：不打扰用户
        }
        if password == nil || password!.isEmpty {
            var prompting = baseSnapshot(profileID: id, phase: .connecting)
            prompting.localProxyVerified = session.localVerified
            prompting.humanReadableDetail = profile.rememberPassword
                ? "等待输入 SSH 密码…（已记住的密码不可用，将重新询问）"
                : "等待输入 SSH 密码…（勾选「记住」可存入本机钥匙串）"
            session.phase = .connecting
            onEvent?(.snapshot(prompting))
            onEvent?(.passwordPromptRequested(profileID: id))

            // 事件驱动等待 UI 输入（90 秒超时，零轮询唤醒）
            let entered: String?
            if let existing = session.password, !existing.isEmpty {
                entered = existing
            } else {
                let timeoutTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(90), clock: .continuous) }
                    catch { return }
                    self?.resumePasswordWait(session, with: nil)
                }
                entered = await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                        if let existing = session.password, !existing.isEmpty {
                            continuation.resume(returning: existing)
                        } else if session.userStopped || Task.isCancelled {
                            continuation.resume(returning: nil)
                        } else {
                            session.passwordContinuation = continuation
                        }
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        self?.resumePasswordWait(session, with: nil)
                    }
                }
                timeoutTask.cancel()
            }
            // 断开/取消优先于超时判定：断开路径已发 idle 终态并清理监听器，
            // 这里若再发「超时」错误快照，会把已断开（或重连中）的状态翻回失败
            guard !session.userStopped, !Task.isCancelled else { return nil }
            guard let entered, !entered.isEmpty else {
                session.password = nil
                // Relay 已在前一阶段启动：超时放弃必须一并释放（其余资源此刻
                // 尚未创建，统一走清理路径保证未来新增资源不在此处泄漏）
                teardownSessionResources(session, terminateProcess: false)
                finishSetup(session: session, profileID: id) {
                    session.phase = .error
                    var errorState = self.baseSnapshot(profileID: id, phase: .error)
                    errorState.humanReadableDetail = "等待密码输入超时（90 秒）：已取消本次连接，请重新点「连接」"
                    errorState.failureKind = .permanent // 用户未响应：不自动重试
                    return errorState
                }
                return nil
            }
            password = entered
        }
        session.password = password
        sessionPasswords[id] = password // 会话内记忆：后续自动重连复用
        guard let entered = password, let credential = SSHAskpassCredential(password: entered) else {
            teardownSessionResources(session, terminateProcess: false) // 凭据装置创建失败：释放已启动的资源
            finishSetup(session: session, profileID: id) {
                session.phase = .error
                var errorState = self.baseSnapshot(profileID: id, phase: .error)
                errorState.humanReadableDetail = "无法准备 SSH 密码凭据（临时目录不可写）"
                errorState.failureKind = .permanent // 本地环境问题：不自动重试
                return errorState
            }
            return nil
        }
        session.askpass = credential
        return credential
    }

    /// 阶段 5：HTTP 兼容入口启动（必须在 ssh 启动前确定本地监听端口）。
    /// 返回附加 -R 转发用的本地端口；nil = 未启用/启动失败（主路径不受影响）。
    func httpEntryPhase(session: Session, effectiveMode: ConnectionMode, selectedEndpoint: LocalProxyEndpoint?) async -> UInt16? {
        let id = session.profile!.id
        let profile = session.profile!
        guard profile.httpAdapterEnabled, let httpEntryFactory else { return nil }
        let entry = httpEntryFactory.make()
        // 监听器启动成功后死亡（端口被抢/系统回收）此前无上报通道，最长静默
        // 一个健康检查周期——对齐主 Relay 的 onFailure 语义，死后立即如实降级
        entry.onFailure = { [weak self] detail in
            Task { @MainActor [weak self] in
                self?.httpEntryListenerFailed(profileID: id, detail: detail)
            }
        }
        let entryMode: HTTPEntryMode?
        switch effectiveMode {
        case .staticForward:
            guard let localEndpoint = selectedEndpoint else {
                entry.stop()
                return nil
            }
            switch localEndpoint.protocol {
            case .http, .mixed:
                // 带认证的 HTTP/Mixed 上游走 CONNECT 代答；无认证维持零解析管道
                if let credential = session.upstreamCredential {
                    entryMode = .httpConnect(localEndpoint, credential)
                } else {
                    entryMode = .pipe(localEndpoint)
                }
            case .socks5: entryMode = .socks5(localEndpoint, credentials: session.upstreamCredential)
            }
        case .reverseDynamic:
            entryMode = .direct
        case .automatic:
            entry.stop()
            return nil
        }
        guard let mode = entryMode else { entry.stop(); return nil }
        do {
            let port = try await entry.start(port: 0, mode: mode)
            session.httpEntry = entry
            session.httpEntryPort = port
            session.httpAdapterStatus = .running
            session.httpAdapterDetail = "HTTP 兼容入口已启动（应用内实现，远端零依赖）"
            return port
        } catch {
            entry.stop()
            session.httpAdapterStatus = .unavailable
            session.httpAdapterVerified = false
            session.httpAdapterDetail = effectiveMode == .reverseDynamic
                ? "HTTP 兼容入口无法启动（\(error.localizedDescription)）；动态 SOCKS5 不受影响"
                : "HTTP 兼容入口无法启动（\(error.localizedDescription)）；主转发不受影响"
            return nil
        }
    }

    /// 阶段 6：启动 ssh 进程并等待宽限期。返回 false = 已发终态/进程退出/会话已停，应返回。
    func launchProcessPhase(session: Session, effectiveMode: ConnectionMode, sshEndpoint: LocalProxyEndpoint?, httpEntryPort: UInt16?, askpass: SSHAskpassCredential?) async -> Bool {
        let id = session.profile!.id
        let profile = session.profile!
        var connecting = baseSnapshot(profileID: id, phase: .connecting)
        connecting.localProxyVerified = session.localVerified
        connecting.selectionReason = session.selectionReason
        connecting.humanReadableDetail = effectiveMode == .reverseDynamic
            ? "正在建立 SSH 反向动态 SOCKS5（Linux 127.0.0.1:\(profile.remoteSocksPort)）…\(session.selectionReason.map { "\n\($0)" } ?? "")"
            : "正在建立 SSH 静态反向转发…"
        session.phase = .connecting
        onEvent?(.snapshot(connecting))

        // 隧道 ssh 作为 ControlMaster 监听控制套接字；远端一次性探测复用该连接，
        // 不再每分钟重新做 TCP/SSH 握手与认证（复用参数须位于 destination 之前）。
        // 环境不支持（路径不可 bind 等）时退回普通 ssh，绝不影响建连。
        let multiplexReady = SSHMultiplexControl.prepare(for: profile)
        var args = SSHCommandBuilder.arguments(
            profile: profile,
            mode: effectiveMode,
            localEndpoint: sshEndpoint,
            httpEntryLocalPort: httpEntryPort
        )
        if multiplexReady {
            args.insert(contentsOf: SSHMultiplexControl.masterOptions(for: profile), at: max(0, args.count - 1))
        }
        let handle = processFactory.make(
            arguments: args,
            environment: SSHProcessLauncher.sshEnvironment(credential: askpass)
        )
        session.handle = handle
        let sessionID = id
        handle.onExit = { [weak self, weak handle] code in
            Task { @MainActor [weak self, weak handle] in
                guard let self, let handle, self.sessions[sessionID]?.handle === handle else { return }
                self.handleProcessExit(profileID: sessionID, exitCode: code)
            }
        }
        do {
            try handle.start()
        } catch {
            teardownSessionResources(session, terminateProcess: false)
            finishSetup(session: session, profileID: id) {
                var errorState = self.baseSnapshot(profileID: id, phase: .error)
                errorState.humanReadableDetail = "无法启动 SSH 进程：\(error.localizedDescription)"
                errorState.failureKind = .permanent // 进程无法拉起：不自动重试
                session.phase = .error
                return errorState
            }
            return false
        }

        // 宽限期：认证与转发在此窗口内完成；事件驱动单次睡眠，进程提前退出由 handleProcessExit 立即唤醒。
        let survived: Bool
        if graceSeconds <= 0 {
            survived = !session.userStopped && !Task.isCancelled && handle.exitCode == nil
        } else {
            let graceTimer = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(self?.graceSeconds ?? 0), clock: .continuous) }
                catch { return }
                self?.resumeGraceWait(session, survived: true)
            }
            survived = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if session.userStopped || Task.isCancelled || handle.exitCode != nil {
                        continuation.resume(returning: false)
                    } else {
                        session.graceContinuation = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeGraceWait(session, survived: false)
                }
            }
            graceTimer.cancel()
        }
        guard survived, !session.userStopped, !Task.isCancelled, handle.isRunning else { return false }
        // 认证已通过（ExitOnForwardFailure 下进程存活即转发已建立 ⇒ 认证完成）：
        // 「记住」此刻才写钥匙串——错密码路径（进程退出）永远走不到这里
        if session.rememberPasswordRequested, let password = session.password {
            session.rememberPasswordRequested = false
            if !secrets.save(password, for: id) {
                // 保存失败：KeychainStore 已留 OSLog；界面在下次连接时会因
                // 钥匙串无记录重新询问（rememberPassword 标志与实际状态偏差可自愈）
            }
        }
        // 凭据文件销毁时机：不能按宽限期猜——高延迟链路（TCP 连接本身可合法
        // 耗时 ConnectTimeout=10 秒）在宽限期结束时认证可能尚未开始，此刻销毁
        // 会让 askpass 读到空串、认证失败，还会误清钥匙串记住的密码。改为在
        // 首次远端验证结束后销毁（转发已建立 ⇒ 认证必然完成）；进程退出、断开、
        // 认证被拒等路径仍即刻销毁，崩溃残留由 >1 小时清扫兜底。
        return true
    }
}
