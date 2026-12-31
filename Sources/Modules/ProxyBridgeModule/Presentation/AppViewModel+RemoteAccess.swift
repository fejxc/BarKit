import AppKit
import Foundation

/// 远端使用命令/验收命令文本、剪贴板复制反馈与诊断包导出。
extension AppViewModel {

    // MARK: 接入助手（1.11.0）

    /// 工具接入命令（git/npm/pip/docker）可用的 HTTP 形式入口与其验证状态。
    /// 静态模式：实测/选定协议为 http/mixed 时用主转发端口（纯 SOCKS5 无 HTTP 入口）；
    /// 动态模式：HTTP 兼容入口端口（未启用则无）。nil = 无 HTTP 形式入口，接入菜单不渲染。
    var remoteToolHTTPEntry: (port: Int, verified: Bool?)? {
        guard let profile = currentProfile else { return nil }
        let snapshot = snapshots[profile.id]
        if resolvedConnectionMode(profile: profile, snapshot: snapshot) == .reverseDynamic {
            guard profile.httpAdapterEnabled,
                  (1...65_535).contains(profile.remoteHTTPPort) else { return nil }
            return (profile.remoteHTTPPort, snapshot?.httpAdapterVerified)
        }
        guard (1...65_535).contains(profile.remotePort) else { return nil }
        let activeEndpoint = snapshot?.sshProcessRunning == true
            ? profileStates[profile.id]?.connectionEndpoint : nil
        let endpoint = activeEndpoint ?? endpointValue(of: EndpointResolver.resolve(profile: profile, detection: detection))
        let proto = endpoint?.protocol ?? profile.preferredProtocol
        guard proto != .socks5 else { return nil }
        return (profile.remotePort, snapshot?.remoteProbeVerified)
    }
    /// 在 Finder 中定位磁盘日志文件（~/Library/Logs/ProxyBridge/app.log）。
    func revealLogFile() {
        guard let url = logStore.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        logStore.append(raw: "已在 Finder 中定位日志文件", level: .info)
    }

    // MARK: - 远端依赖指引（P2：从「如实报障」到「给出下一步」）

    /// 当前 profile 的远端缺失依赖（curl / Privoxy）；nil = 无。
    var remoteToolHint: RemoteCommandTemplate.RemoteTool? {
        guard let profile = currentProfile, tunnel.isActive(profileID: profile.id) else { return nil }
        let snap = snapshots[profile.id]
        if snap?.remoteCurlMissing == true { return .curl }
        return nil
    }

    /// 复制安装指引；安装完成后点「检查连接」重新验证。
    func copyRemoteToolInstallHint() {
        guard let tool = remoteToolHint else { return }
        let text = RemoteCommandTemplate.installHintCommands(component: tool)
        writeToPasteboard(text)
        flashCopyFeedback("已复制指引")
        logStore.append(raw: "已复制远端 \(tool.displayName) 安装指引；安装后点「检查连接」重新验证", level: .info, profileId: currentProfileId)
    }

    // MARK: - 复制

    /// 远端使用命令（按当前实测/选定协议）。无 profile 或端口非法时返回 nil（防御持久化脏数据触发崩溃）。
    func remoteCommandText() -> String? {
        guard let profile = currentProfile else { return nil }
        let snapshot = snapshots[profile.id]
        if resolvedConnectionMode(profile: profile, snapshot: snapshot) == .reverseDynamic {
            return RemoteCommandTemplate.dynamicClipboardText(
                socksPort: profile.remoteSocksPort,
                httpPort: profile.remoteHTTPPort,
                includeHTTPAdapter: profile.httpAdapterEnabled,
                socksVerified: snapshot?.remoteProbeVerified,
                httpVerified: snapshot?.httpAdapterVerified
            )
        }
        guard (1...65_535).contains(profile.remotePort) else {
            logStore.append(raw: "服务器「\(profile.name)」的远程端口 \(profile.remotePort) 非法，已拒绝生成命令；请修正配置", level: .error, profileId: profile.id)
            return nil
        }
        let activeEndpoint = snapshot?.sshProcessRunning == true
            ? profileStates[profile.id]?.connectionEndpoint : nil
        let endpoint = activeEndpoint ?? endpointValue(of: EndpointResolver.resolve(profile: profile, detection: detection))
        let proto = endpoint?.protocol ?? profile.preferredProtocol
        return RemoteCommandTemplate.clipboardText(
            remotePort: profile.remotePort,
            protocol: proto,
            remoteVerified: snapshot?.remoteProbeVerified
        )
    }

    func remoteSOCKSProbeText() -> String? {
        guard let profile = currentProfile,
              resolvedConnectionMode(profile: profile, snapshot: snapshots[profile.id]) == .reverseDynamic else { return nil }
        var command = RemoteCommandTemplate.socksProbeCommand(remotePort: profile.remoteSocksPort)
        if snapshots[profile.id]?.remoteProbeVerified != true {
            command = command.map { "# SOCKS5 尚未通过真实远端请求验证\n\($0)" }
        }
        return command
    }

    func remoteHTTPCompatibilityText() -> String? {
        guard let profile = currentProfile,
              profile.httpAdapterEnabled,
              resolvedConnectionMode(profile: profile, snapshot: snapshots[profile.id]) == .reverseDynamic else { return nil }
        var commands = RemoteCommandTemplate.httpCompatibilityCommands(remotePort: profile.remoteHTTPPort)
        if snapshots[profile.id]?.httpAdapterVerified != true {
            commands = commands.map { "# HTTP 入口尚未通过 HTTP CONNECT 验证\n\($0)" }
        }
        return commands
    }

    func copyRemoteCommandToPasteboard() {
        guard let text = remoteCommandText() else { return }
        copyToPasteboard(text, logMessage: "已复制远端代理使用命令到剪贴板")
    }

    func copyRemoteSOCKSProbeToPasteboard() {
        guard let text = remoteSOCKSProbeText() else { return }
        copyToPasteboard(text, logMessage: "已复制 SOCKS5 验收命令")
    }

    func copyRemoteHTTPCompatibilityToPasteboard() {
        guard let text = remoteHTTPCompatibilityText() else { return }
        copyToPasteboard(text, logMessage: "已复制 HTTP_PROXY 与 CONNECT 验收命令")
    }

    /// 接入助手：按工具（git/npm/pip/docker）复制「使用 + 验证 + 撤销」模板。
    func copyToolPresetToPasteboard(_ preset: RemoteCommandTemplate.ToolPreset) {
        guard let entry = remoteToolHTTPEntry,
              let text = RemoteCommandTemplate.toolPresetCommands(
                  preset: preset,
                  httpProxyPort: entry.port,
                  remoteVerified: entry.verified
              ) else { return }
        copyToPasteboard(text, logMessage: "已复制 \(preset.menuTitle) 接入命令到剪贴板")
    }

    private func copyToPasteboard(_ text: String, logMessage: String) {
        writeToPasteboard(text)
        flashCopyFeedback("已复制")
        logStore.append(raw: logMessage, level: .info, profileId: currentProfileId)
    }

    func copyLogsToPasteboard() {
        let text = logStore.exportText(redacted: settings.redactLogsOnCopy)
        writeToPasteboard(text)
        flashCopyFeedback("已复制")
        logStore.append(raw: "已复制日志（入库文本已脱敏；复制开关仅影响导出时的二次遮挡）", level: .info)
    }

    private func flashCopyFeedback(_ message: String) {
        copyFeedbackTask?.cancel()
        copyFeedbackMessage = message
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.copyFeedbackMessage = nil
        }
    }

    /// 诊断包导出：环境 + 各服务器状态 + 会话日志 + 磁盘日志末段，一律导出级脱敏；
    /// 保存位置由用户经 NSSavePanel 决定，导出后可在附到 issue 前自行打开检查。
    func exportDiagnosticsBundle() {
        let tail = logStore.fileURL.flatMap { DiagnosticsReport.diskLogTail(url: $0) }
        let content = DiagnosticsReport.Content(
            appVersion: DiagnosticsReport.appVersionString,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            servers: profiles.map { profile in
                let snapshot = snapshots[profile.id] ?? .idle(profile.id)
                return DiagnosticsReport.ServerInfo(
                    name: profile.name,
                    mode: resolvedConnectionMode(profile: profile, snapshot: snapshot).displayName,
                    status: TunnelStatusPresentation.overall(for: snapshot).title
                )
            },
            activeSummary: {
                let summary = healthSummary
                return [summary.title, summary.detail].compactMap { $0 }.joined(separator: "；")
            }(),
            sessionLogs: logStore.exportText(redacted: true),
            diskLogPathLabel: logStore.fileURL.map { ($0.path as NSString).abbreviatingWithTildeInPath },
            diskLogTail: tail?.text,
            diskLogTruncated: tail?.truncated ?? false
        )
        let text = DiagnosticsReport.markdown(content)

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "ProxyBridge-诊断-\(Self.diagnosticsFileNameFormatter.string(from: Date())).md"
        panel.message = L10n.t("内容与日志同规则脱敏；可在附加到 issue 前打开检查。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            logStore.append(raw: "诊断包已导出：\((url.path as NSString).abbreviatingWithTildeInPath)", level: .info)
        } catch {
            logStore.append(raw: "诊断包导出失败：\(error.localizedDescription)", level: .error)
        }
    }

    private static let diagnosticsFileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// 菜单栏「查看日志」/设置按钮跳转。
    func openSettings(tab: SettingsTab) {
        settingsTab = tab
        showSettingsWindow?()
    }
}
