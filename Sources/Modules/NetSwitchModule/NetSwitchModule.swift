import AppKit
import CoreKit
import Foundation
import ModuleAPI
import SwiftUI

/// 一轮后台探测的纯结果：在非主线程计算，回主线程由模块应用。
struct NetSwitchEvaluationOutcome {
    var linkOffline = false
    var locationBefore = "Unknown"
    var probeSummary = "尚未检测"
    var snapshot: InterfaceSnapshot?
    var locations: [String] = []
    var switchedTo: String?
    var switchFailedTo: String?
    var missingLocation: String?
}

/// 阻塞探测与切换（networksetup / ping / arp）：必须离开主线程调用。
enum NetSwitchEvaluation {
    static func run(manager: NetSwitchNetworkManager, config: NetSwitchConfig, force: Bool) -> NetSwitchEvaluationOutcome {
        var outcome = NetSwitchEvaluationOutcome()
        let expectedMAC = config.sideRouterMAC.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expectedMAC.isEmpty else {
            outcome.probeSummary = "未配置旁路由 MAC"
            return outcome
        }

        let link = manager.getInterfaceIPv4(interface: config.wifiInterface)
        guard link.isActive, let currentIP = link.ip, !currentIP.isEmpty else {
            outcome.linkOffline = true
            outcome.probeSummary = "Wi-Fi 未连接"
            return outcome
        }
        _ = currentIP

        outcome.locationBefore = manager.getCurrentLocation()
        // 离家位置重试 2 次，避免旁路由瞬时不在线导致误回退
        let retries = (outcome.locationBefore == config.homeLocation) ? 2 : 1
        let probe = manager.probeRouter(ip: config.sideRouterIP, expectedMAC: expectedMAC, retries: retries)
        if probe.matchesExpected {
            outcome.probeSummary = "在线匹配 (\(probe.mac ?? ""))"
        } else if probe.reachable {
            outcome.probeSummary = "MAC 不匹配 (\(probe.mac ?? "未知"))"
        } else {
            outcome.probeSummary = "不在线"
        }
        outcome.snapshot = manager.getInterfaceSnapshot(interface: config.wifiInterface, serviceName: config.wifiServiceName)
        outcome.locations = manager.listLocations()

        guard config.autoSwitchEnabled || force else { return outcome }
        let targetLoc = probe.matchesExpected ? config.homeLocation : config.autoLocation
        guard outcome.locationBefore != targetLoc else { return outcome }
        guard outcome.locations.contains(targetLoc) else {
            outcome.missingLocation = targetLoc
            return outcome
        }

        if manager.switchLocation(to: targetLoc) {
            outcome.switchedTo = targetLoc
        } else {
            outcome.switchFailedTo = targetLoc
        }
        return outcome
    }
}

/// NetSwitch 插件：按旁路由 IP+MAC 自动切换 macOS 网络位置。
/// 不含单实例检查、独立 NWPathMonitor、NSWorkspace 监听、LaunchAgent 或 NSStatusItem；
/// 所有系统事件均通过 CoreKit.SystemEventBus 接收。
@MainActor
public final class NetSwitchToolModule: ToolModule, ObservableObject {
    public let id = NetSwitchConfig.moduleID
    public let displayName = "NetSwitch"
    public let symbolName = "wifi"

    @Published public private(set) var health: ModuleHealth = .idle
    @Published public private(set) var statusSummary: String = "尚未检测"
    @Published private(set) var config: NetSwitchConfig
    @Published private(set) var currentLocation: String = "Unknown"
    @Published private(set) var probeSummary: String = "尚未检测"
    @Published private(set) var snapshot: InterfaceSnapshot = InterfaceSnapshot()
    @Published private(set) var availableLocations: [String] = []

    let manager: NetSwitchNetworkManager
    private let injectedStore: ModuleConfigStore?
    private var store: ModuleConfigStore
    private var context: CoreContext?
    private var eventToken: UUID?
    private var pendingWorkItem: DispatchWorkItem?
    private var debouncer = NetSwitchDebouncer()
    private var isChecking = false
    private var lastCommandFailed = false

    public init(context: CoreContext? = nil, manager: NetSwitchNetworkManager? = nil, store: ModuleConfigStore? = nil) {
        self.manager = manager ?? NetSwitchNetworkManager()
        self.injectedStore = store
        let resolvedContext = context ?? CoreContext()
        let resolvedStore = store ?? resolvedContext.configStore(for: NetSwitchConfig.moduleID)
        self.store = resolvedStore
        self.config = NetSwitchConfig.load(store: resolvedStore)
        self.debouncer.cooldownSeconds = config.cooldownSeconds
    }

    public private(set) var isRunning = false

    public func start(context: CoreContext) async throws {
        self.context = context
        if injectedStore == nil {
            store = context.configStore(for: id)
            config = NetSwitchConfig.load(store: store)
        }
        isRunning = true
        debouncer.cooldownSeconds = config.cooldownSeconds
        lastCommandFailed = false
        health = .idle
        updateSummary()
        context.logStore.append("NetSwitch 已启动", level: .info, moduleID: id)
        eventToken = context.eventBus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated { self?.onSystemEvent(event) }
        }
        context.cancellationScope(for: id).addCancelHandler { [weak self] in
            Task { @MainActor in self?.cancelPendingEvaluation() }
        }
        refreshSnapshotAsync()
        scheduleEvaluation(delay: 1.0, reason: "启动检测")
    }

    public func stop(reason: ModuleStopReason) {
        cancelPendingEvaluation()
        isRunning = false
        if let token = eventToken { context?.eventBus.unsubscribe(token) }
        eventToken = nil
        let notifier = context?.statusNotifier
        context = nil
        isChecking = false
        health = .disabled
        statusSummary = "已关闭"
        notifier?.notify()
    }

    private func cancelPendingEvaluation() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }

    public func onSystemEvent(_ event: SystemEvent) {
        switch event {
        case .sleep:
            cancelPendingEvaluation()
        case .wake:
            scheduleEvaluation(delay: 3.0, reason: "系统唤醒", force: true)
        case .networkRestored, .networkPathChanged(_):
            scheduleEvaluation(delay: 2.0, reason: "网络路径变化")
        case .locationChanged:
            break // 自身或其他模块发出的位置变更，不重复触发本模块切换
        }
    }

    // MARK: - 探测与切换

    func scheduleEvaluation(delay: TimeInterval, reason: String, force: Bool = false) {
        pendingWorkItem?.cancel()
        guard delay > 0 else {
            evaluateAndSwitch(reason: reason, force: force)
            return
        }
        // 主线程先快照决策所需状态，后台线程只做阻塞探测与切换；
        // 结果回主线程应用，避免跨线程改动 @MainActor 状态或发布事件。
        let cfg = config
        let manager = self.manager
        let cooldownOK = debouncer.shouldEvaluate(now: Date(), force: force, autoSwitchEnabled: cfg.autoSwitchEnabled)
        guard cooldownOK, !isChecking else { return }

        let item = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.context != nil, !self.isChecking else { return }
                self.isChecking = true
                self.health = NetSwitchHealthMapper.health(isChecking: true, lastCommandFailed: self.lastCommandFailed)
                self.updateSummary()
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = NetSwitchEvaluation.run(manager: manager, config: cfg, force: force)
                    DispatchQueue.main.async {
                        self.applyEvaluation(outcome, reason: reason)
                    }
                }
            }
        }
        pendingWorkItem = item
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 同步执行一轮评估；供单元测试直接验证结果。UI 按钮应走 `checkNow()` 异步触发。
    func evaluateAndSwitch(reason: String, force: Bool = false) {
        guard context != nil else { return }
        guard debouncer.shouldEvaluate(now: Date(), force: force, autoSwitchEnabled: config.autoSwitchEnabled) else { return }
        guard !isChecking else { return }

        isChecking = true
        health = NetSwitchHealthMapper.health(isChecking: true, lastCommandFailed: lastCommandFailed)
        statusSummary = "检测旁路由…"
        defer {
            isChecking = false
            health = NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: lastCommandFailed)
            updateSummary()
        }

        let outcome = NetSwitchEvaluation.run(manager: manager, config: config, force: force)
        applyEvaluation(outcome, reason: reason, deferHealthReset: true)
    }

    /// 把后台探测结果应用到主线程状态（发布事件、写日志、刷新汇总）。
    private func applyEvaluation(_ outcome: NetSwitchEvaluationOutcome, reason: String, deferHealthReset: Bool = false) {
        guard context != nil else {
            isChecking = false
            return
        }

        if let missing = outcome.missingLocation {
            log("[\(reason)] 找不到目标网络位置「\(missing)」", level: .warning)
        }

        if outcome.linkOffline {
            probeSummary = "Wi-Fi 未连接"
        } else {
            probeSummary = outcome.probeSummary
            currentLocation = outcome.switchedTo ?? outcome.locationBefore
            if let snap = outcome.snapshot { snapshot = snap }
            if !outcome.locations.isEmpty { availableLocations = outcome.locations }
        }

        if outcome.switchedTo != nil || outcome.switchFailedTo != nil {
            debouncer.recordSwitch()
            log("[\(reason)] 切换位置：\(outcome.locationBefore) → \(outcome.switchedTo ?? outcome.switchFailedTo ?? "")（旁路由：\(outcome.probeSummary)）", level: .info)
        }

        if let target = outcome.switchedTo {
            lastCommandFailed = false
            log("已切换到「\(target)」", level: .success)
            context?.eventBus.publish(.locationChanged(target))
        } else if let target = outcome.switchFailedTo {
            lastCommandFailed = true
            log("networksetup 切换「\(target)」失败", level: .error)
        }

        isChecking = false
        if !deferHealthReset {
            health = NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: lastCommandFailed)
        }
        updateSummary()
    }

    /// 总览「切换位置」：在 Home / Automatic 之间手动切换。
    func toggleLocation() {
        let target = (currentLocation == config.homeLocation) ? config.autoLocation : config.homeLocation
        switchToLocation(target)
    }

    func switchToLocation(_ target: String) {
        guard context != nil, !isChecking else { return }
        let manager = self.manager
        let wifiInterface = config.wifiInterface
        let wifiServiceName = config.wifiServiceName
        isChecking = true
        health = .checking
        updateSummary()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let locations = manager.listLocations()
            guard locations.contains(target) else {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isChecking = false
                    self.log("找不到目标网络位置「\(target)」", level: .warning)
                    self.health = NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: self.lastCommandFailed)
                    self.updateSummary()
                }
                return
            }
            let ok = manager.switchLocation(to: target)
            let snap = ok ? manager.getInterfaceSnapshot(interface: wifiInterface, serviceName: wifiServiceName) : nil
            DispatchQueue.main.async {
                guard let self, self.context != nil else { return }
                self.isChecking = false
                self.lastCommandFailed = !ok
                self.availableLocations = locations
                if ok {
                    self.debouncer.recordSwitch()
                    self.currentLocation = target
                    if let snap { self.snapshot = snap }
                    self.log("已手动切换到「\(target)」", level: .success)
                    self.context?.eventBus.publish(.locationChanged(target))
                } else {
                    self.log("networksetup 切换「\(target)」失败", level: .error)
                }
                self.health = NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: self.lastCommandFailed)
                self.updateSummary()
            }
        }
    }

    func setAutoSwitchEnabled(_ enabled: Bool) {
        config.autoSwitchEnabled = enabled
        config.save(to: store)
        log("自动切换已\(enabled ? "开启" : "暂停")", level: .info)
        updateSummary()
        if enabled { scheduleEvaluation(delay: 0.3, reason: "重新开启自动切换") }
    }

    func checkNow() {
        scheduleEvaluation(delay: 0.01, reason: "手动检测", force: true)
    }

    func saveConfig(_ newConfig: NetSwitchConfig) -> (Bool, String) {
        var normalized = newConfig
        normalized.sideRouterMAC = manager.normalizeMAC(normalized.sideRouterMAC)
        let result = manager.applyHomeManualConfig(normalized)
        if result.success {
            config = normalized
            config.save(to: store)
            debouncer.cooldownSeconds = config.cooldownSeconds
            refreshSnapshotAsync()
            log("配置已更新（旁路由：\(config.sideRouterIP) / \(config.sideRouterMAC)）", level: .success)
        }
        return result
    }

    /// 异步执行 networksetup 配置应用，避免保存时连续 fork 子进程阻塞主线程。
    func saveConfigAsync(_ newConfig: NetSwitchConfig) async -> (Bool, String) {
        var normalized = newConfig
        normalized.sideRouterMAC = manager.normalizeMAC(normalized.sideRouterMAC)
        let mgr = self.manager
        let result = await Task.detached(priority: .userInitiated) {
            mgr.applyHomeManualConfig(normalized)
        }.value
        if result.success {
            config = normalized
            config.save(to: store)
            debouncer.cooldownSeconds = config.cooldownSeconds
            refreshSnapshotAsync()
            log("配置已更新（旁路由：\(config.sideRouterIP) / \(config.sideRouterMAC)）", level: .success)
        }
        return result
    }

    private func refreshSnapshotAsync() {
        let manager = self.manager
        let wifiInterface = config.wifiInterface
        let wifiServiceName = config.wifiServiceName
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let current = manager.getCurrentLocation()
            let locations = manager.listLocations()
            let snap = manager.getInterfaceSnapshot(interface: wifiInterface, serviceName: wifiServiceName)
            DispatchQueue.main.async {
                guard let self, self.context != nil else { return }
                self.currentLocation = current
                self.availableLocations = locations
                self.snapshot = snap
                self.updateSummary()
            }
        }
    }

    private func updateSummary() {
        let nextSummary: String
        if isChecking {
            nextSummary = "检测中 · \(currentLocation)"
        } else if lastCommandFailed {
            nextSummary = "networksetup 失败 · \(currentLocation)"
        } else {
            nextSummary = "\(currentLocation) · \(probeSummary)"
        }
        if statusSummary != nextSummary {
            statusSummary = nextSummary
        }
        context?.statusNotifier.notify()
    }

    private func log(_ message: String, level: LogLevel) {
        context?.logStore.append(message, level: level, moduleID: id)
    }

    // MARK: - UI

    public func makeOverviewRow() -> AnyView {
        AnyView(NetSwitchOverviewRow(module: self))
    }

    public func makePanelView() -> AnyView {
        AnyView(NetSwitchPanelView(module: self))
    }

    public func makeSettingsView() -> AnyView {
        AnyView(NetSwitchSettingsView(
            config: config,
            manager: manager,
            logStore: context?.logStore ?? LogStore(directoryURL: nil, persistToDisk: false),
            onSave: { [weak self] cfg in
                guard let self else { return (false, "模块已关闭") }
                return await self.saveConfigAsync(cfg)
            },
            onRunCheckNow: { [weak self] in self?.checkNow() }
        ))
    }
}

// MARK: - 总览卡片

private struct NetSwitchOverviewRow: View {
    @ObservedObject var module: NetSwitchToolModule

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(module.currentLocation)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.13))
                    .clipShape(Capsule())
                Text(module.probeSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                Toggle(isOn: Binding(
                    get: { module.config.autoSwitchEnabled },
                    set: { module.setAutoSwitchEnabled($0) }
                )) {
                    Text("自动切换")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Spacer(minLength: 4)

                Button("切换位置") { module.toggleLocation() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button {
                    module.checkNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("立即检测")
            }
        }
    }
}

// MARK: - 模块详情面板

private struct NetSwitchPanelView: View {
    @ObservedObject var module: NetSwitchToolModule
    @State private var copiedLogs = false

    private var locations: [String] {
        module.availableLocations.isEmpty
            ? [module.config.homeLocation, module.config.autoLocation]
            : module.availableLocations
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(module.currentLocation)
                                    .font(.system(size: 14, weight: .semibold))
                                Text(module.config.autoSwitchEnabled ? "自动切换开" : "自动切换关")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(module.config.autoSwitchEnabled ? Color.accentColor : Color.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((module.config.autoSwitchEnabled ? Color.accentColor : Color.secondary).opacity(0.12))
                                    .clipShape(Capsule())
                            }
                            Text("旁路由 \(module.config.sideRouterIP) · \(module.probeSummary)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { module.config.autoSwitchEnabled },
                            set: { module.setAutoSwitchEnabled($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .help("自动切换网络位置")
                    }

                    HStack(spacing: 6) {
                        ForEach(locations, id: \.self) { loc in
                            let isCurrent = loc == module.currentLocation
                            Button {
                                module.switchToLocation(loc)
                            } label: {
                                HStack(spacing: 4) {
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                    }
                                    Text(loc)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(isCurrent ? Color.accentColor : Color.secondary.opacity(0.28))
                            .foregroundStyle(isCurrent ? Color.white : Color.primary)
                            .controlSize(.small)
                            .disabled(isCurrent)
                        }
                        Button {
                            module.checkNow()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("立即检测")
                    }
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.84))
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
                )

                VStack(alignment: .leading, spacing: 7) {
                    Text("接口详情")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    infoRow("网卡", value: "\(module.config.wifiInterface) (\(module.config.wifiServiceName))")
                    infoRow("IP 地址", value: module.snapshot.isManual ? "\(module.snapshot.ipAddress) · 手动" : "\(module.snapshot.ipAddress) · DHCP")
                    infoRow("网关", value: module.snapshot.router)
                    infoRow("DNS", value: module.snapshot.dns)
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.84))
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
                )

                VStack(alignment: .leading, spacing: 6) {
                    let logs = module.contextLogText()
                    HStack {
                        Text("最近日志")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !logs.isEmpty {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(logs, forType: .string)
                                copiedLogs = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                                    copiedLogs = false
                                }
                            } label: {
                                Label(copiedLogs ? "已复制" : "复制", systemImage: copiedLogs ? "checkmark" : "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(copiedLogs ? Color.green : Color.secondary)
                        }
                    }

                    ScrollView {
                        Text(logs.isEmpty ? "暂无日志" : logs)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(logs.isEmpty ? .tertiary : .secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 140)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.84))
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
                )
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: 460)
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

private extension NetSwitchToolModule {
    func contextLogText() -> String {
        context?.logStore.exportText(moduleID: id, redacted: false, limit: 80) ?? ""
    }
}
