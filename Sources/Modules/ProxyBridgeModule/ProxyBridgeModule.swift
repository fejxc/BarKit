import AppKit
import CoreKit
import Foundation
import ModuleAPI
import Observation
import SwiftUI

/// ProxyBridge 健康度映射（按当前全部隧道相聚合）。
enum ProxyBridgeHealthMapper {
    static func health(for phases: [TunnelPhase]) -> ModuleHealth {
        if phases.contains(.error) { return .error }
        if phases.contains(.authRequired) || phases.contains(.degraded) { return .warning }
        if phases.contains(where: { [.checking, .connecting, .reconnecting, .disconnecting].contains($0) }) {
            return .checking
        }
        if phases.contains(.connected) { return .running }
        return .idle
    }

    static func modeBadge(for profile: ServerProfile) -> String {
        profile.connectionMode == .reverseDynamic ? "动态 SOCKS5" : "静态转发"
    }

    static func copyCommand(for profile: ServerProfile, endpoint: LocalProxyEndpoint?) -> String {
        if profile.connectionMode == .reverseDynamic {
            return "ssh -N -D \(profile.remoteSocksPort) \(profile.username)@\(profile.host) -p \(profile.sshPort)"
        }
        guard let endpoint else { return "export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890" }
        return "export https_proxy=\(endpoint.displayEndpoint) http_proxy=\(endpoint.displayEndpoint) all_proxy=\(endpoint.displayEndpoint)"
    }
}

/// ProxyBridge 插件：SSH 反向代理桥接。
/// 复用 CoreKit 的单实例锁、系统事件总线、Keychain、日志与脱敏；
/// 启动时执行 LocalOrphanSweeper；关闭时调用 viewModel.shutdown() 彻底清理 SSH 子进程。
public final class ProxyBridgeToolModule: ToolModule, ObservableObject {
    public let id = "proxybridge"
    public let displayName = "ProxyBridge"
    public let symbolName = "network.badge.shield.half.filled"

    @Published public private(set) var statusSummary: String = "尚未连接"
    @Published private(set) var viewModel: AppViewModel?

    public var health: ModuleHealth {
        guard context != nil else { return .disabled }
        return ProxyBridgeHealthMapper.health(for: phases)
    }

    private var context: CoreContext?
    private var injectedViewModel: AppViewModel?
    private var eventToken: UUID?
    private var settingsWindow: NSWindow?

    public convenience init() {
        self.init(context: nil, viewModel: nil)
    }

    init(context: CoreContext? = nil, viewModel: AppViewModel? = nil) {
        self.injectedViewModel = viewModel
    }

    private var phases: [TunnelPhase] {
        guard let viewModel else { return [] }
        return viewModel.profiles.compactMap { viewModel.snapshots[$0.id]?.phase }
    }

    public func start(context: CoreContext) {
        self.context = context
        // 旧目录一次性无损复制迁移（不删旧目录）
        _ = ProxyBridgeDataMigrator.migrateIfNeeded(to: context.modulesDirectory.appendingPathComponent("proxybridge", isDirectory: true))

        let model = injectedViewModel ?? AppViewModel.live()
        model.isEmbeddedInHost = true
        model.showSettingsWindow = { [weak self] in self?.openSettingsWindow() }
        self.viewModel = model

        // 启动清扫上次实例崩溃遗留的孤儿 ssh
        let orphans = LocalOrphanSweeper.sweep()
        if !orphans.isEmpty {
            let detail = orphans.map { "PID \($0.pid)" }.joined(separator: "、")
            model.logStore.append(
                raw: "启动清扫：终止了上次实例遗留的孤儿 ssh（\(detail)），远端端口随之释放",
                level: .warning
            )
        }

        // 订阅宿主事件总线，响应跨模块联动
        eventToken = context.eventBus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated { self?.onSystemEvent(event) }
        }
        armStateObservation(model, context: context)
        refreshSummary()
        context.statusNotifier.notify()
    }

    /// AppViewModel 采用 @Observable（Observation），不提供 Combine 的 $snapshots。
    /// 用 withObservationTracking 在隧道快照/服务器列表/选中项变化时通知宿主刷新聚合健康度。
    private func armStateObservation(_ model: AppViewModel, context: CoreContext) {
        withObservationTracking {
            _ = model.snapshots
            _ = model.profiles
            _ = model.currentProfileId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.viewModel === model,
                      self.context?.statusNotifier === context.statusNotifier else { return }
                self.refreshSummary()
                context.statusNotifier.notify()
                self.armStateObservation(model, context: context)
            }
        }
    }

    public func stop() {
        if let token = eventToken { context?.eventBus.unsubscribe(token) }
        eventToken = nil
        // 终止全部本模块拥有的 ssh 子进程与定时任务
        viewModel?.shutdown()
        viewModel = nil
        settingsWindow?.close()
        settingsWindow = nil
        statusSummary = "已关闭"
        context?.statusNotifier.notify()
        context = nil
    }

    public func onSystemEvent(_ event: SystemEvent) {
        guard let viewModel else { return }
        switch event {
        case .locationChanged(let location):
            viewModel.rescanAndReverifyActiveTunnels(reason: "网络位置切换至 \(location)")
        case .networkRestored:
            viewModel.rescanAndReverifyActiveTunnels(reason: "网络恢复")
            viewModel.tunnel.handleNetworkRestoration()
        case .wake:
            viewModel.rescanAndReverifyActiveTunnels(reason: "系统唤醒")
            viewModel.tunnel.resumeAfterWake()
        case .networkPathChanged(_), .sleep:
            break
        }
    }

    private func refreshSummary() {
        guard let viewModel else { return }
        let server = viewModel.currentProfile?.name ?? viewModel.profiles.last?.name ?? "未配置服务器"
        let mode = viewModel.currentProfile.map { ProxyBridgeHealthMapper.modeBadge(for: $0) } ?? ""
        let phase = viewModel.currentProfile.flatMap { viewModel.snapshots[$0.id]?.phase }
        let phaseText = phase.map { "· \($0.rawValue)" } ?? ""
        statusSummary = "\(server) · \(mode) \(phaseText)".trimmingCharacters(in: .whitespaces)
    }

    // MARK: - UI

    public func makeOverviewRow() -> AnyView {
        guard let viewModel else {
            return AnyView(Text("ProxyBridge 已关闭").font(.caption).foregroundStyle(.secondary))
        }
        return AnyView(ProxyBridgeOverviewRow(module: self).environment(viewModel))
    }

    public func makePanelView() -> AnyView {
        AnyView(
            Group {
                if let viewModel {
                    MenuBarView().environment(viewModel)
                } else {
                    Text("ProxyBridge 已关闭").font(.caption).foregroundStyle(.secondary)
                }
            }
        )
    }

    public func makeSettingsView() -> AnyView {
        AnyView(
            Group {
                if let viewModel {
                    SettingsView().environment(viewModel)
                } else {
                    Text("ProxyBridge 已关闭").font(.caption).foregroundStyle(.secondary)
                }
            }
        )
    }

    private func openSettingsWindow() {
        guard let viewModel else { return }
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView().environment(viewModel)))
            window.title = "BarKit · ProxyBridge 设置"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.contentMinSize = NSSize(width: 860, height: 600)
            window.center()
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - 总览卡片

private struct ProxyBridgeOverviewRow: View {
    @ObservedObject var module: ProxyBridgeToolModule
    @Environment(AppViewModel.self) private var viewModel

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle().fill(module.health.color).frame(width: 8, height: 8)
                    Text(serverName).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(modeBadge).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14)).clipShape(Capsule())
                }
                Text(phaseText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(isConnected ? "断开" : "连接") {
                if isConnected { viewModel.disconnect() }
                else { viewModel.connect() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button {
                viewModel.writeToPasteboard(copyCommand)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("复制代理命令")
        }
    }

    private var serverName: String {
        viewModel.currentProfile?.name ?? viewModel.profiles.last?.name ?? "未配置服务器"
    }

    private var modeBadge: String {
        viewModel.currentProfile.map { ProxyBridgeHealthMapper.modeBadge(for: $0) } ?? "静态转发"
    }

    private var isConnected: Bool {
        guard let profile = viewModel.currentProfile else { return false }
        return viewModel.snapshots[profile.id]?.phase == .connected
    }

    private var phaseText: String {
        guard let profile = viewModel.currentProfile else { return "未配置服务器" }
        return viewModel.snapshots[profile.id]?.humanReadableDetail ?? "就绪"
    }

    private var copyCommand: String {
        guard let profile = viewModel.currentProfile else { return "" }
        let endpoint = viewModel.connectionEndpoint(for: profile.id)
        return ProxyBridgeHealthMapper.copyCommand(for: profile, endpoint: endpoint)
    }
}
