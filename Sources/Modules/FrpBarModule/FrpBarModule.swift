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
    public let symbolName = "arrow.left.arrow.right"

    @Published public private(set) var statusSummary: String = "尚未检测"

    public var health: ModuleHealth {
        context == nil ? .disabled : FrpHealthMapper.health(for: monitor.state)
    }

    let monitor: FrpMonitor
    private var context: CoreContext?
    private var eventToken: UUID?
    private var statusCancellable: AnyCancellable?
    private var lastReportedStatus: (health: ModuleHealth, summary: String)?
    private var editorWindow: NSWindow?

    public convenience init() {
        self.init(context: nil, monitor: nil, store: nil)
    }

    init(context: CoreContext? = nil, monitor: FrpMonitor? = nil, store: ModuleConfigStore? = nil) {
        let resolvedContext = context ?? CoreContext()
        let resolvedStore = store ?? resolvedContext.configStore(for: FrpBarStoredConfig.moduleID)
        self.monitor = monitor ?? FrpMonitor(storedConfig: nil, configStore: resolvedStore)
        self.statusCancellable = self.monitor.$state
            .combineLatest(self.monitor.$proxies)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, proxies in
                guard let self else { return }
                let nextSummary = FrpBarToolModule.summary(for: state, proxies: proxies, serverText: self.monitor.config?.serverText)
                let nextHealth = self.health
                if let last = self.lastReportedStatus, last.health == nextHealth, last.summary == nextSummary {
                    return
                }
                self.lastReportedStatus = (nextHealth, nextSummary)
                self.statusSummary = nextSummary
                self.context?.statusNotifier.notify()
            }
    }

    public private(set) var isRunning = false

    public func start(context: CoreContext) async throws {
        self.context = context
        isRunning = true
        monitor.start()
        monitor.applyInitialState()
        statusSummary = Self.summary(for: monitor.state, proxies: monitor.proxies, serverText: monitor.config?.serverText)
        lastReportedStatus = (health, statusSummary)
        context.logStore.append("FrpBar 已启动（配置：\(monitor.configPath)）", level: .info, moduleID: id)
        eventToken = context.eventBus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated { self?.onSystemEvent(event) }
        }
        context.statusNotifier.notify()
    }

    public func stop(reason: ModuleStopReason) {
        if let token = eventToken { context?.eventBus.unsubscribe(token) }
        eventToken = nil
        isRunning = false
        // 确保彻底停止托管的 frpc 子进程与定时任务
        monitor.handleAppQuit(forceStop: true)
        editorWindow?.close()
        editorWindow = nil
        let notifier = context?.statusNotifier
        context = nil
        statusSummary = "已关闭"
        lastReportedStatus = (.disabled, statusSummary)
        notifier?.notify()
    }

    public func onSystemEvent(_ event: SystemEvent) {
        switch event {
        case .wake, .networkRestored, .networkPathChanged(_), .locationChanged(_):
            monitor.refreshFromSystemEvent()
        case .sleep:
            monitor.handleSystemSleep()
        }
    }

    private static func summary(for state: OverallState, proxies: [ProxyDisplay], serverText: String?) -> String {
        let proxyText: String
        if proxies.isEmpty {
            proxyText = ""
        } else if state == .runningNoAdmin {
            proxyText = " · \(proxies.count) 个隧道"
        } else {
            let running = proxies.filter { $0.chip == .running }.count
            proxyText = " · \(running)/\(proxies.count) 运行中"
        }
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
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(proxyCountText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    if !stateDetail.isEmpty {
                        Text(stateDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(monitor.config?.serverText ?? "未选择配置文件")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if monitor.state.isRunning {
                Button("停止") {
                    Task { await monitor.stopFrpc() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("启动") {
                    Task { await monitor.startFrpc() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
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
        if monitor.state == .runningNoAdmin {
            return "\(monitor.proxies.count) 个隧道"
        }
        let ok = monitor.proxies.filter { $0.chip == .running }.count
        return "\(ok)/\(monitor.proxies.count) 在线"
    }

    private var stateDetail: String {
        switch monitor.state {
        case .runningOK: return "全部正常"
        case .runningWithError: return "有代理异常"
        case .runningNoAdmin: return "未开启管理接口"
        case .serverUnreachable: return "未连接服务器"
        case .adminAuthFailed: return "管理接口认证失败"
        case .starting: return "启动中…"
        case .stopped: return "未运行"
        case .configError: return "配置不可用"
        case .unknown: return "检测中…"
        }
    }
}
