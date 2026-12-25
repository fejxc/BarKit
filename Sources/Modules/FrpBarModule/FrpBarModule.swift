import AppKit
import Combine
import CoreKit
import Foundation
import ModuleAPI
import SwiftUI

/// frpBar 插件：frpc 客户端管理与 TOML 可视化编辑。
/// FrpMonitor 由本模块实例持有（非全局单例）；系统事件统一经 CoreKit.SystemEventBus 接收。
public final class FrpBarToolModule: ToolModule, ObservableObject {
    public let id = FrpBarStoredConfig.moduleID
    public let displayName = "FrpBar"
    public let symbolName = "tunnel"

    @Published public private(set) var statusSummary: String = "尚未检测"

    public var health: ModuleHealth {
        context == nil ? .disabled : FrpHealthMapper.health(for: monitor.state)
    }

    let monitor: FrpMonitor
    private var context: CoreContext?
    private var eventToken: UUID?
    private var statusCancellable: AnyCancellable?
    private var editorWindow: NSWindow?

    public convenience init() {
        self.init(context: nil, monitor: nil, store: nil)
    }

    init(context: CoreContext? = nil, monitor: FrpMonitor? = nil, store: ModuleConfigStore? = nil) {
        let resolvedContext = context ?? CoreContext()
        let resolvedStore = store ?? ModuleConfigStore(moduleID: FrpBarStoredConfig.moduleID, directoryURL: resolvedContext.modulesDirectory)
        self.monitor = monitor ?? FrpMonitor(storedConfig: nil, configStore: resolvedStore)
        self.statusCancellable = self.monitor.$state
            .combineLatest(self.monitor.$proxies)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, proxies in
                guard let self else { return }
                self.statusSummary = FrpBarToolModule.summary(for: state, proxies: proxies, serverText: self.monitor.config?.serverText)
                self.context?.statusNotifier.notify()
            }
    }

    public func start(context: CoreContext) {
        self.context = context
        monitor.start()
        monitor.applyInitialState()
        statusSummary = Self.summary(for: monitor.state, proxies: monitor.proxies, serverText: monitor.config?.serverText)
        context.logStore.append("FrpBar 已启动（配置：\(monitor.configPath)）", level: .info, moduleID: id)
        eventToken = context.eventBus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated { self?.onSystemEvent(event) }
        }
        context.statusNotifier.notify()
    }

    public func stop() {
        if let token = eventToken { context?.eventBus.unsubscribe(token) }
        eventToken = nil
        // 确保彻底停止托管的 frpc 子进程与定时任务
        monitor.handleAppQuit(forceStop: true)
        editorWindow?.close()
        editorWindow = nil
        statusSummary = "已关闭"
        context?.statusNotifier.notify()
        context = nil
    }

    public func onSystemEvent(_ event: SystemEvent) {
        switch event {
        case .wake, .networkRestored, .networkPathChanged(_), .locationChanged(_):
            monitor.refreshFromSystemEvent()
        case .sleep:
            break
        }
    }

    private static func summary(for state: OverallState, proxies: [ProxyDisplay], serverText: String?) -> String {
        let running = proxies.filter { $0.chip == .running }.count
        let proxyText = proxies.isEmpty ? "" : " · \(running)/\(proxies.count) 运行中"
        let server = serverText.map { " · \($0)" } ?? ""
        return state.label + proxyText + server
    }

    // MARK: - UI

    public func makeOverviewRow() -> AnyView {
        AnyView(FrpBarOverviewRow(module: self))
    }

    public func makePanelView() -> AnyView {
        AnyView(FrpPanelView(monitor: monitor))
    }

    public func makeSettingsView() -> AnyView {
        AnyView(FrpSettingsView(
            monitor: monitor,
            onBack: {},
            onEdit: { [weak self] in self?.openConfigEditor() }
        ))
    }

    ///「编辑 TOML」以独立窗口打开 ConfigEditorView。
    public func openConfigEditor() {
        if editorWindow == nil {
            let view = FrpConfigEditorView(monitor: monitor, onBack: { [weak self] in self?.editorWindow?.close() })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "FrpBar · 编辑 TOML"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.contentMinSize = NSSize(width: 640, height: 480)
            window.center()
            window.isReleasedWhenClosed = false
            editorWindow = window
        }
        editorWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - 总览卡片

private struct FrpBarOverviewRow: View {
    @ObservedObject var module: FrpBarToolModule
    @ObservedObject var monitor: FrpMonitor

    init(module: FrpBarToolModule) {
        self.module = module
        self.monitor = module.monitor
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(FrpHealthMapper.health(for: monitor.state).color)
                        .frame(width: 8, height: 8)
                    Text(proxyCountText)
                        .font(.caption.weight(.semibold))
                    Text(monitor.state.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(monitor.config?.serverText ?? "未选择配置文件")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(monitor.state.isRunning ? "停止" : "启动") {
                Task {
                    if monitor.state.isRunning { await monitor.stopFrpc() }
                    else { await monitor.startFrpc() }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("重启") {
                Task { await monitor.restartFrpc() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button {
                module.openConfigEditor()
            } label: {
                Image(systemName: "doc.text")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("编辑 TOML")
        }
    }

    private var proxyCountText: String {
        guard !monitor.proxies.isEmpty else { return "0 个隧道" }
        let ok = monitor.proxies.filter { $0.chip == .running }.count
        return "\(ok)/\(monitor.proxies.count) 运行中"
    }
}
