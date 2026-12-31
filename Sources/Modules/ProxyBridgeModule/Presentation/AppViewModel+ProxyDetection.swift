import Foundation

/// 本地代理检测与端点跟随、通用设置、出口 IP 指纹与系统事件响应。
extension AppViewModel {
    /// 升回静态的冷却时长（防抖：代理不稳时避免模式反复横跳）。
    private static let upgradeRetryCooldown: TimeInterval = 60
    private static let retargetRetryCooldown: TimeInterval = 20
    private static let failureRescanCooldown: TimeInterval = 30
    private static let pathRevalidationCooldown: TimeInterval = 10

    /// U15 动态感知：本地代理端点变化时，活跃静态转发隧道无缝切换到新端点。
    /// 只对「使用中的端点 ≠ 最新解析端点」的 profile 下发；相同端点的重复扫描不触发，
    /// 冷却窗口内的重复尝试被忽略（实测失败的场景由下次检测重试）。
    /// 物理端点 = host + port：混合端口上 HTTP/SOCKS5 探测结论的翻转不构成
    /// 真实端点变化（Relay 是透明字节管道，转发目标没变），不触发切换——
    /// 消除真实日志中观察到的 7897 HTTP↔SOCKS5 反复横跳噪声。
    func retargetActiveTunnelsIfEndpointChanged() {
        for profile in profiles {
            guard tunnel.isActive(profileID: profile.id),
                  resolvedConnectionMode(profile: profile, snapshot: snapshots[profile.id]) == .staticForward else { continue }
            guard let endpoint = endpointValue(of: EndpointResolver.resolve(profile: profile, detection: detection)) else { continue }
            if let current = profileStates[profile.id]?.connectionEndpoint,
               current.host == endpoint.host, current.port == endpoint.port {
                continue // 物理端点未变：仅协议结论翻转，无需切换
            }
            let now = Date()
            if let last = profileStates[profile.id]?.retargetAttempt, last.endpointID == endpoint.id,
               now.timeIntervalSince(last.at) < Self.retargetRetryCooldown { continue }
            profileStates[profile.id, default: .init()].retargetAttempt = (endpoint.id, now)
            let oldDescription = profileStates[profile.id]?.connectionEndpoint
                .map { "\($0.displayEndpoint)（\($0.protocol.displayName)）" } ?? "未知"
            logStore.append(
                raw: "本地代理端点变化：\(oldDescription) → \(endpoint.displayEndpoint)（\(endpoint.protocol.displayName)）；正在无缝切换活跃隧道",
                level: .info, profileId: profile.id
            )
            tunnel.retargetLocalEndpoint(profileID: profile.id, endpoint: endpoint)
        }
    }

    /// 本地代理验证失败（端口漂移/重启，系统配置通知不一定触发）→ 主动重扫发现新端点，
    /// 与 onStateChange → retargetActiveTunnelsIfEndpointChanged 构成自愈闭环。带冷却防风暴。
    func scheduleProxyRescanAfterLocalFailure() {
        guard !detection.isScanning else { return }
        let now = Date()
        if let last = lastFailureRescanAt, now.timeIntervalSince(last) < Self.failureRescanCooldown { return }
        lastFailureRescanAt = now
        logStore.append(raw: "本地代理未通过验证：主动重新检测，以发现端口变化", level: .info)
        proxyDetector.detect()
    }

    /// 网络路径恢复（Wi-Fi 重连/VPN 起来）：立即重扫本地代理 + 重建允许自动重连的隧道。
    /// 代理常在联网后才可用，网络变化由宿主 AppUpdateManager 统一响应。
    func handleNetworkRestored() {
        logStore.append(raw: "网络路径已恢复：重扫本地代理并重建允许自动重连的隧道", level: .info)
        proxyDetector.detect()
        tunnel.handleNetworkRestoration()
    }

    /// 宿主模块收到系统休眠事件时转发：清理密码弹窗并通知隧道准备休眠。
    func handleSystemSleep() {
        pendingPasswordProfileId = nil
        passwordPromptQueue.removeAll()
        tunnel.prepareForSleep()
    }

    /// 在线路径特征变化（接口/约束/TUN 等）：只复测，不盲目重建 SSH。
    func handleNetworkPathChanged(_ path: NetworkPathFingerprint) {
        let now = Date()
        guard now.timeIntervalSince(lastPathRevalidationAt ?? .distantPast) >= Self.pathRevalidationCooldown else { return }
        lastPathRevalidationAt = now
        logStore.append(raw: "网络路径特征变化：重新检测代理并复测活跃连接", level: .info)
        proxyDetector.detect()
        for profile in profiles where tunnel.isActive(profileID: profile.id) {
            tunnel.runHealthCheck(profileID: profile.id)
        }
    }

    /// P1 自动回升：automatic 模式回退到动态 SOCKS5 后，本地代理恢复并连续两次扫描
    /// 验证同一端点时，断开重建以切回静态转发（静态模式有流量统计、走 Clash 规则）。
    /// 密码未记住的密码模式不自动升级（避免反复弹密码框）；每 profile 60s 冷却。
    func upgradeDynamicTunnelsWhenProxyRecovered() {
        for profile in profiles {
            guard profile.connectionMode == .automatic,
                  tunnel.isActive(profileID: profile.id),
                  resolvedConnectionMode(profile: profile, snapshot: snapshots[profile.id]) == .reverseDynamic,
                  let verified = detection.bestVerifiedEndpoint(preferred: profile.preferredProtocol) else {
                if !detection.candidates.isEmpty {
                    profileStates[profile.id]?.lastSeenVerifiedEndpointID = nil
                }
                continue
            }
            // 连续两次扫描看到同一已验证端点才升级（防瞬时恢复引起模式横跳）
            let seenBefore = profileStates[profile.id]?.lastSeenVerifiedEndpointID == verified.id
            profileStates[profile.id, default: .init()].lastSeenVerifiedEndpointID = verified.id
            guard seenBefore else { continue }
            if profile.authMode == .password && !profile.rememberPassword {
                logOncePerCooldown(profileID: profile.id,
                                   message: "本地代理已恢复，但「\(profile.name)」使用未记住的密码，为避免反复询问不自动切回静态；可手动重连升级")
                continue
            }
            let now = Date()
            if let last = profileStates[profile.id]?.upgradeAttemptAt, now.timeIntervalSince(last) < Self.upgradeRetryCooldown { continue }
            profileStates[profile.id, default: .init()].upgradeAttemptAt = now
            logStore.append(
                raw: "本地代理已恢复验证（\(verified.displayEndpoint)）：把「\(profile.name)」从动态 SOCKS5 切回静态转发，正在重建连接",
                level: .info, profileId: profile.id
            )
            tunnel.disconnectForSystemReason(profileID: profile.id, reason: "本地代理已恢复，切回静态转发")
            connect(profile: profile)
        }
    }

    /// 每 profile 冷却一次的提示（防日志刷屏）。复位经 `?.` 写入：profile 已删除
    /// 时不重新创建状态条目。
    private func logOncePerCooldown(profileID: UUID, message: String) {
        guard profileStates[profileID]?.upgradeHintShown != true else { return }
        profileStates[profileID, default: .init()].upgradeHintShown = true
        logStore.append(raw: message, level: .info, profileId: profileID)
        Task { @MainActor [weak self, profileID] in
            try? await Task.sleep(nanoseconds: UInt64(Self.upgradeRetryCooldown * 1_000_000_000))
            self?.profileStates[profileID]?.upgradeHintShown = false
        }
    }
    // MARK: - 代理检测

    func redetectProxy() {
        logStore.append(raw: "开始检测本地代理（系统设置 + HTTP_PROXY/HTTPS_PROXY/ALL_PROXY + curl 实测 api.openai.com/v1/models）", level: .info)
        proxyDetector.detect()
    }

    /// 应用手动代理。返回错误列表（空 = 成功）。
    @discardableResult
    func applyManualEndpoint(host: String, port: Int, protocol: ProxyProtocol) -> [String] {
        let errors = LocalProxyEndpointRule.validate(host: host, port: port)
        guard errors.isEmpty, let profileId = currentProfileId, var profile = currentProfile else {
            return errors.isEmpty ? ["没有可用的当前服务器"] : errors
        }
        let endpoint = LocalProxyEndpoint(
            host: host.trimmingCharacters(in: .whitespaces).lowercased(),
            port: port,
            protocol: `protocol`,
            origin: .manual
        )
        profile.proxySelectionMode = .manual
        profile.manualEndpoint = endpoint
        upsertProfile(profile)
        // 手动端点必须重新验证：清空既有验证结论，活跃隧道降级待查
        if var snap = snapshots[profileId], snap.phase == .connected || snap.phase == .degraded {
            snap.localProxyVerified = nil
            snap.remoteProbeVerified = nil
            if snap.phase == .connected { snap.phase = .degraded }
            snap.humanReadableDetail = "本地代理端点已变更，待重新验证"
            snapshots[profileId] = snap
        }
        logStore.append(
            raw: "应用手动代理 \(endpoint.displayEndpoint)（\(endpoint.protocol.displayName)）；连接前将实测验证",
            level: .info, profileId: profileId
        )
        return []
    }

    func setProxySelectionMode(_ mode: ProxySelectionMode) {
        guard var profile = currentProfile else { return }
        guard profile.proxySelectionMode != mode else { return }
        profile.proxySelectionMode = mode
        upsertProfile(profile)
        logStore.append(raw: "本地代理模式切换为「\(mode.displayName)」", level: .info, profileId: profile.id)
    }

    // MARK: - 通用设置

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        completeStartupIfNeeded()
        var next = settings
        mutate(&next)
        settings = next.sanitized
        L10n.apply(settings.language)
        tunnel.updateRuntimeSettings(settings)
        updateKeepAwakeAssertion()
        if !settings.showNotifications {
            notifications.cancelAll()
            systemServices?.clearNotifications()
        }
        do {
            try settingsStore.save(settings)
        } catch {
            logStore.append(raw: "保存设置失败：\(error.localizedDescription)", level: .error)
        }
    }

    /// 出口 IP 指纹变化 = 用户切换了节点（或节点自身出口变化）。
    /// 端口与系统设置不变、现有检测无感——此处主动发现并立即重验活跃隧道，
    /// 用户无需任何手动操作即可拿到新节点下的真实结论。
    func handleEgressIPChange(_ egress: String?) {
        // 探测失败（nil）时保持上一次基线不动——注释语义是「如实不动，不猜测」，
        // 若把基线覆盖为 nil，跨越一次探测失败的真实节点切换会被误判为首次观测，
        // 不触发活跃隧道的远端重验
        guard let egress else { return }
        defer { lastEgressIP = egress }
        guard let previous = lastEgressIP else {
            logStore.append(raw: "已观测本地代理出口 IP：\(egress)", level: .info)
            return
        }
        guard previous != egress else { return }
        logStore.append(
            raw: "本地代理出口已变化（\(previous) → \(egress)，可能切换了节点）：立即重新验证远端代理；在途连接可能被代理内核中断，新请求将走新出口",
            level: .info
        )
        for profile in profiles where tunnel.isActive(profileID: profile.id) {
            tunnel.runHealthCheck(profileID: profile.id) // 立即远端重验（协调器 5s 冷却兜底）
        }
    }

    /// 无本地端口模式的出口变化线索：触发复测；nil 保持不确定，不触发修复。
    func handleDirectEgressIPChange(_ egress: String?) {
        // 与 handleEgressIPChange 同语义：探测失败保持基线，不清空
        guard let egress else { return }
        defer { lastDirectEgressIP = egress }
        guard let previous = lastDirectEgressIP else {
            logStore.append(raw: "已观测当前网络出口 IP：\(egress)", level: .info)
            return
        }
        guard previous != egress else { return }
        logStore.append(
            raw: "当前网络出口已变化（\(previous) → \(egress)）：立即重新验证远端代理；该指纹不能证明 Clash 命中的节点或规则",
            level: .info
        )
        for profile in profiles where tunnel.isActive(profileID: profile.id) {
            tunnel.runHealthCheck(profileID: profile.id)
        }
    }
}
