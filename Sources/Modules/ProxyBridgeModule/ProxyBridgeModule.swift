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
    public let symbolName = "shield.lefthalf.filled"

    @Published public private(set) var statusSummary: String = "尚未连接"
    @Published private(set) var viewModel: AppViewModel?

    public var health: ModuleHealth {
        guard context != nil else { return .disabled }
        return ProxyBridgeHealthMapper.health(for: phases)
    }

    private var context: CoreContext?
    private var injectedViewModel: AppViewModel?
    private var eventToken: UUID?
    private var lastReportedStatus: (health: ModuleHealth, summary: String)?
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

    public private(set) var isRunning = false

    public func start(context: CoreContext) async throws {
        self.context = context
        isRunning = true
        // 旧目录一次性无损复制迁移（不删旧目录）；放到后台队列，避免启动时阻塞主线程。
        let targetDirectory = context.dataDirectory(for: id)
        _ = await Task.detached(priority: .utility) {
            ProxyBridgeDataMigrator.migrateIfNeeded(to: targetDirectory)
        }.value

        // 复用宿主共享 LogStore，避免对 app.log 打开双份 FileHandle；
        // 关闭 CoreKitSystemServices 的内部事件总线订阅，统一由本模块 onSystemEvent 单点分发。
        let model = injectedViewModel ?? AppViewModel.live(
            logStore: context.logStore,
            eventBus: context.eventBus,
            subscribeToSystemEvents: false
        )
        model.showSettingsWindow = { [weak self] in self?.openSettingsWindow() }
        self.viewModel = model

        // 后台异步清扫上次实例崩溃遗留的孤儿 ssh，避免启动期阻塞主线程；
        // 纳入模块取消域，关闭模块时统一取消。
        let sweepTask = Task.detached(priority: .utility) {
            let orphans = LocalOrphanSweeper.sweep()
            guard !orphans.isEmpty else { return }
            let detail = orphans.map { "PID \($0.pid)" }.joined(separator: "、")
            await MainActor.run {
                _ = model.logStore.append(
                    raw: "启动清扫：终止了上次实例遗留的孤儿 ssh（\(detail)），远端端口随之释放",
                    level: .warning
                )
            }
        }
        context.cancellationScope(for: id).add(sweepTask)

        // 订阅宿主事件总线，响应跨模块联动
        eventToken = context.eventBus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated { self?.onSystemEvent(event) }
        }
        refreshSummary()
        lastReportedStatus = (health, statusSummary)
        armStateObservation(model, context: context)
        context.statusNotifier.notify()
    }

    /// AppViewModel 采用 @Observable（Observation），不提供 Combine 的 $snapshots。
    /// 用 withObservationTracking 在隧道快照/服务器列表/选中项变化时通知宿主刷新聚合健康度；
    /// 仅当健康等级或摘要文本实际变化时才通知宿主，避免高频快照更新触发全局重绘。
    private func armStateObservation(_ model: AppViewModel, context: CoreContext) {
        let scope = context.cancellationScope(for: id)
        withObservationTracking {
            _ = model.snapshots
            _ = model.profiles
            _ = model.currentProfileId
        } onChange: { [weak self] in
            let task = Task { @MainActor [weak self] in
                guard let self, self.viewModel === model,
                      self.context?.statusNotifier === context.statusNotifier else { return }
                self.refreshSummary()
                let next = (self.health, self.statusSummary)
                if self.lastReportedStatus?.health != next.0 || self.lastReportedStatus?.summary != next.1 {
                    self.lastReportedStatus = next
                    context.statusNotifier.notify()
                }
                self.armStateObservation(model, context: context)
            }
            scope.add(task)
        }
    }

    public func stop(reason: ModuleStopReason) {
        if let token = eventToken { context?.eventBus.unsubscribe(token) }
        eventToken = nil
        isRunning = false
        // 终止全部本模块拥有的 ssh 子进程与定时任务
        viewModel?.shutdown()
        viewModel = nil
        settingsWindow?.close()
        settingsWindow = nil
        let notifier = context?.statusNotifier
        context = nil
        statusSummary = "已关闭"
        lastReportedStatus = (.disabled, statusSummary)
        notifier?.notify()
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
        case .networkPathChanged(let fp):
            viewModel.handleNetworkPathChanged(fp)
        case .sleep:
            viewModel.handleSystemSleep()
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
                    SettingsView(embedded: true).environment(viewModel)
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
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(serverName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(modeBadge)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.14))
                        .clipShape(Capsule())
                }
                Text(phaseText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if isConnected {
                Button("断开") { viewModel.disconnect() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button("连接") { viewModel.connect() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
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
