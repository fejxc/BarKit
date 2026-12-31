import Foundation

/// 连接/断开、上游与 SSH 凭据、健康检查，以及隧道快照到界面状态的收敛。
extension AppViewModel {
    /// 成功健康检查日志的节流窗口（稳定期 5 分钟一条，异常快照不受限）。
    private static let healthyCheckLogInterval: TimeInterval = 300

    // MARK: - 连接动作

    func connect() {
        guard let profile = currentProfile else { return }
        connect(profile: profile)
    }

    func connect(profile: ServerProfile) {
        guard ServerProfileRule.validate(profile).isValid else {
            logStore.append(raw: "服务器「\(profile.name)」配置未通过校验，已阻止连接", level: .error, profileId: profile.id)
            var snap = snapshots[profile.id] ?? TunnelSnapshot.idle(profile.id)
            snap.phase = .error
            snap.humanReadableDetail = "配置校验未通过，请打开设置修正"
            snapshots[profile.id] = snap
            return
        }
        let resolved: EndpointResolver.Resolved
        if profile.connectionMode == .reverseDynamic {
            resolved = .none(reason: "动态 SOCKS5 使用 Mac 网络栈，不需要本地代理端口")
        } else {
            resolved = EndpointResolver.resolve(profile: profile, detection: detection)
        }
        if case .none(let reason) = resolved {
            let level: LogLevel = profile.connectionMode == .automatic ? .info : .warning
            let message = profile.connectionMode == .automatic
                ? "自动模式：\(reason)，将尝试反向动态 SOCKS5。"
                : reason
            logStore.append(raw: message, level: level, profileId: profile.id)
        }
        if let username = profile.upstreamAuthUsername, upstreamCredential(for: profile) == nil {
            logStore.append(
                raw: "已配置上游代理认证用户名「\(username)」，但钥匙串中无对应密码：连接会因认证失败被拒，请在服务器编辑中重新填写密码",
                level: .warning,
                profileId: profile.id
            )
        }
        let config = TunnelConfiguration(
            profile: profile,
            localEndpoint: endpointValue(of: resolved),
            upstreamCredential: upstreamCredential(for: profile)
        )
        profileStates[profile.id, default: .init()].connectionEndpoint = config.localEndpoint
        logStore.append(
            raw: "请求连接「\(profile.name)」",
            level: .info,
            profileId: profile.id
        )
        tunnel.connect(configuration: config)
    }

    func disconnect() {
        guard let profile = currentProfile else { return }
        pendingStartupProfiles.remove(profile.id)
        logStore.append(raw: "用户手动断开「\(profile.name)」", level: .info, profileId: profile.id)
        tunnel.disconnect(profileID: profile.id)
    }

    /// 从钥匙串装配上游代理凭据（用户名在 profile，密码在独立 service）。
    private func upstreamCredential(for profile: ServerProfile) -> ProxyCredentials? {
        guard let username = profile.upstreamAuthUsername,
              let password = upstreamSecrets.load(for: profile.id) else { return nil }
        return ProxyCredentials(username: username, password: password)
    }

    /// 编辑器查询：该 profile 是否已存上游代理密码（密码框占位文案用）。
    func hasUpstreamPassword(for id: UUID) -> Bool {
        upstreamSecrets.exists(for: id)
    }

    /// 编辑器保存时应用上游代理密码的落库意图（keep 不动 / clear 删除 / set 覆盖）。
    func applyUpstreamSecret(for id: UUID, action: UpstreamSecretAction) {
        switch action {
        case .keep:
            break
        case .clear:
            upstreamSecrets.delete(for: id)
        case .set(let password):
            let saved = upstreamSecrets.save(password, for: id)
            logStore.append(
                raw: saved ? "上游代理密码已存入钥匙串（不进配置文件与日志）" : "上游代理密码写入钥匙串失败：认证将无法自动完成，请重试保存",
                level: saved ? .info : .warning,
                profileId: id
            )
        }
    }

    /// 用户提交 SSH 密码（转发给隧道服务）。勾选「记住」只登记意图：
    /// 钥匙串写入由协调器在认证成功后执行，错密码不会污染持久化存储。
    func submitPassword(_ password: String, remember: Bool) {
        guard let id = pendingPasswordProfileId else { return }
        finishPasswordPrompt(profileID: id)
        if remember,
           var p = profiles.first(where: { $0.id == id }), !p.rememberPassword {
            p.rememberPassword = true
            upsertProfile(p)
        }
        tunnel.submitPassword(profileID: id, password: password, remember: remember)
    }

    /// 是否有已记住的密码（编辑器展示用）。
    func hasStoredPassword(for profileID: UUID) -> Bool {
        secrets.exists(for: profileID)
    }

    /// 忘记密码：清除指定服务器的钥匙串记录并关闭记住开关。
    /// 必须显式传入目标：编辑器操作的是草稿，「当前选中」与「正在编辑」可能是
    /// 两台服务器（未保存横幅状态），按 currentProfile 删会删错凭据。
    func forgetStoredPassword(for profileID: UUID) {
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
        secrets.delete(for: profile.id)
        var p = profile
        if p.rememberPassword {
            p.rememberPassword = false
            upsertProfile(p)
        }
        logStore.append(raw: "已清除记住的 SSH 密码（钥匙串）", level: .info, profileId: profile.id)
    }

    func cancelPasswordPrompt() {
        guard let id = pendingPasswordProfileId else { return }
        finishPasswordPrompt(profileID: id)
        tunnel.cancelPasswordPrompt(profileID: id)
    }

    func finishPasswordPrompt(profileID: UUID) {
        passwordPromptQueue.removeAll { $0 == profileID }
        if pendingPasswordProfileId == profileID {
            pendingPasswordProfileId = nil
            while !passwordPromptQueue.isEmpty {
                let next = passwordPromptQueue.removeFirst()
                if profiles.contains(where: { $0.id == next }) { pendingPasswordProfileId = next; break }
            }
        }
    }

    func runHealthCheck() {
        guard let profile = currentProfile else { return }
        if !tunnel.isActive(profileID: profile.id) && snapshots[profile.id]?.phase == .idle {
            logStore.append(
                raw: "尚未连接，请先连接再检查",
                level: .warning,
                profileId: profile.id
            )
            return
        }
        logStore.append(raw: "开始检查连接：本地代理 / SSH 隧道 / 远端代理", level: .info, profileId: profile.id)
        tunnel.runHealthCheck(profileID: profile.id)
    }
    func applySnapshot(_ snap: TunnelSnapshot) {
        let previous = snapshots[snap.profileId]
        snapshots[snap.profileId] = snap
        notifications.consider(snap, enabled: settings.showNotifications, delay: degradedNotificationDelaySeconds) { [weak self] in
            self?.snapshots[snap.profileId]?.phase
        }
        updateSessionState(snap)
        updateRecovery(snap)
        hostKeys.observe(snap)
        updateReconnectHint(snap)
        updateKeepAwakeAssertion()
        logTransition(snap, previous: previous)
    }

    private func updateSessionState(_ snap: TunnelSnapshot) {
        if [.idle, .error, .authRequired].contains(snap.phase) {
            finishPasswordPrompt(profileID: snap.profileId)
        }
        if !snap.sshProcessRunning && [.idle, .error, .authRequired].contains(snap.phase) {
            profileStates[snap.profileId]?.connectionEndpoint = nil
        }
        // 活跃会话上报的端点是权威值（含无缝切换后的新端点）：复制命令等展示跟随
        if snap.sshProcessRunning, let active = snap.activeLocalEndpoint {
            profileStates[snap.profileId, default: .init()].connectionEndpoint = active
        }
        // 会话时长（动态模式流量不可用时的诚实展示）
        if snap.sshProcessRunning, [.connected, .degraded].contains(snap.phase) {
            if connectedSince[snap.profileId] == nil {
                connectedSince[snap.profileId] = Date()
            }
        } else if connectedSince[snap.profileId] != nil {
            connectedSince.removeValue(forKey: snap.profileId)
        }
    }

    private func updateRecovery(_ snap: TunnelSnapshot) {
        if snap.phase == .degraded, snap.localProxyVerified == false, snap.sshProcessRunning {
            scheduleProxyRescanAfterLocalFailure()
        }
        // 远端端口绑定冲突 → 自动发起只读诊断（用户确认后才清理）
        if snap.phase == .error, ManagedTunnelService.isRemoteBindConflict(snap) {
            conflicts.scheduleInspection(profileID: snap.profileId)
        }
        // 冲突后恢复连接成功 → 诊断卡撤下（清理中的除外，清理流程自己收尾）
        if snap.phase == .connected {
            conflicts.withdrawIfResolved(profileID: snap.profileId)
        }
    }

    private func updateReconnectHint(_ snap: TunnelSnapshot) {
        // 失败终态且未开启自动重连：明确指出可开启（每次失败提示一次，成功后复位）
        if snap.phase == .connected {
            profileStates[snap.profileId]?.reconnectHintShown = false
        } else if [.error, .authRequired].contains(snap.phase),
                  !tunnel.isActive(profileID: snap.profileId),
                  let profile = profiles.first(where: { $0.id == snap.profileId }),
                  !profile.reconnectEnabled,
                  profileStates[snap.profileId]?.reconnectHintShown != true {
            profileStates[snap.profileId, default: .init()].reconnectHintShown = true
            logStore.append(
                raw: "「\(profile.name)」连接已失败且未开启自动重连；需要自动恢复请在服务器配置中打开「网络波动时自动恢复 SSH 连接」",
                level: .info, profileId: snap.profileId
            )
        }
    }

    private func logTransition(_ snap: TunnelSnapshot, previous: TunnelSnapshot?) {
        guard previous?.phase != snap.phase || previous?.humanReadableDetail != snap.humanReadableDetail else { return }
        // 节流：connected 稳定期间的周期性「检查成功」快照（本地/远端检查交替使 detail
        // 反复变化，曾占日志九成体量）——5 分钟内不重复记录；异常快照不受限。
        let isHealthyCheck = snap.phase == .connected
            && snap.humanReadableDetail.contains("完成")
            && !snap.humanReadableDetail.contains("未通过")
        if isHealthyCheck {
            if let last = profileStates[snap.profileId]?.lastHealthyCheckLogAt,
               Date().timeIntervalSince(last) < Self.healthyCheckLogInterval {
                profileStates[snap.profileId, default: .init()].lastHealthyCheckLogAt = Date() // 顺延窗口，稳定期保持静默
                return
            }
            profileStates[snap.profileId, default: .init()].lastHealthyCheckLogAt = Date()
        } else {
            profileStates[snap.profileId]?.lastHealthyCheckLogAt = nil
        }
        let name = profiles.first { $0.id == snap.profileId }?.name ?? "?"
        let level: LogLevel
        switch snap.phase {
        case .connected: level = .success
        case .degraded, .authRequired, .error: level = .warning
        default: level = .info
        }
        let phrase = TunnelStatusPresentation.overall(for: snap)
        let detail = snap.humanReadableDetail.isEmpty ? phrase.detail : snap.humanReadableDetail
        logStore.append(
            raw: "「\(name)」状态：\(phrase.title)（\(detail)）",
            level: level,
            profileId: snap.profileId
        )
    }
}
