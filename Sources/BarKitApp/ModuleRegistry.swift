import Combine
import CoreKit
import Foundation
import FrpBarModule
import ModuleAPI
import NetSwitchModule
import ProxyBridgeModule
import SwiftUI

/// 模块注册表与启停状态持久化。
/// 关闭某模块时立即调用 `stop()` 并隐藏其总览卡片与顶部 Tab。
@MainActor
final class ModuleRegistry: ObservableObject {
    private struct RegistryState: Codable {
        var enabled: [String: Bool] = [:]
    }

    @Published private(set) var modules: [any ToolModule] = []
    @Published private(set) var enabledIDs: Set<String> = []

    private let context: CoreContext
    private let stateStore: ModuleConfigStore
    private var statusCancellable: AnyCancellable?
    private var lastStatusDigest: (health: ModuleHealth, tooltip: String)?

    init(context: CoreContext? = nil, factories: [() -> any ToolModule] = []) {
        let resolved = context ?? CoreContext()
        self.context = resolved
        self.stateStore = ModuleConfigStore(moduleID: "registry", directoryURL: resolved.modulesDirectory)
        self.modules = factories.map { $0() }
        let saved = stateStore.load(RegistryState.self, default: RegistryState())
        self.enabledIDs = Set(modules.filter { saved.enabled[$0.id] ?? true }.map(\.id))
        // 各模块在 start/stop 内部自行管理 eventBus 订阅，宿主不再重复转发，避免系统事件双发。
        self.statusCancellable = resolved.statusNotifier.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let digest = (self.aggregateHealth, self.tooltipText)
                if let last = self.lastStatusDigest, last.health == digest.0, last.tooltip == digest.1 {
                    return
                }
                self.lastStatusDigest = digest
                self.objectWillChange.send()
            }
    }

    var enabledModules: [any ToolModule] {
        modules.filter { enabledIDs.contains($0.id) }
    }

    var aggregateHealth: ModuleHealth {
        ModuleHealth.aggregate(enabledModules)
    }

    /// 悬停 Tooltip：汇总等级 + 各启用模块一行摘要。
    var tooltipText: String {
        guard !enabledModules.isEmpty else { return "BarKit · \(ModuleHealth.idle.displayName)\n尚未启用任何模块" }
        let header = "BarKit · \(aggregateHealth.displayName)"
        let rows = enabledModules.map { "• \($0.displayName)：\($0.statusSummary)" }
        return ([header] + rows).joined(separator: "\n")
    }

    func module(withID id: String) -> (any ToolModule)? {
        modules.first { $0.id == id }
    }

    func isEnabled(_ id: String) -> Bool {
        enabledIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard let module = module(withID: id), isEnabled(id) != enabled else { return }
        if enabled {
            var next = enabledIDs
            next.insert(id)
            enabledIDs = next
            module.start(context: context)
            context.logStore.append("已启用模块 \(module.displayName)", level: .info, moduleID: id)
        } else {
            // 立刻停止后台任务与子进程；UI 随 enabledIDs 变化同步隐藏
            module.stop()
            var next = enabledIDs
            next.remove(id)
            enabledIDs = next
            context.logStore.append("已关闭模块 \(module.displayName)", level: .info, moduleID: id)
        }
        persist()
    }

    func startAllEnabled() {
        for module in enabledModules {
            module.start(context: context)
        }
    }

    /// 退出时并发调用所有已启用模块的 `stop()`。
    func stopAllEnabled() async {
        let snapshot = enabledModules
        await withTaskGroup(of: Void.self) { group in
            for module in snapshot {
                group.addTask { @MainActor in module.stop() }
            }
            await group.waitForAll()
        }
    }

    /// `applicationWillTerminate` 的同步兜底（幂等）。
    func stopAllEnabledImmediately() {
        for module in enabledModules { module.stop() }
    }

    private func persist() {
        let state = RegistryState(enabled: Dictionary(uniqueKeysWithValues: modules.map { ($0.id, enabledIDs.contains($0.id)) }))
        stateStore.save(state)
    }
}

extension ModuleRegistry {
    /// 模块注册表：新增模块时只需在此追加工厂闭包，宿主壳其余代码无需改动。
    static func defaultModuleFactories() -> [() -> any ToolModule] {
        [
            { NetSwitchToolModule() },
            { FrpBarToolModule() },
            { ProxyBridgeToolModule() },
        ]
    }
}
