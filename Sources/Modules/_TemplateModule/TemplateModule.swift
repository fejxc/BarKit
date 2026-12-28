import CoreKit
import ModuleAPI
import SwiftUI

/// 新增模块占位模板（不编入 BarKitApp，供复制）。
///
/// 新增步骤：
/// 1. 复制本目录为 `Sources/Modules/<Your>Module/`，实现 `ToolModule` 协议；
/// 2. 在 `Package.swift` 新增 target（依赖 CoreKit、ModuleAPI），并挂入 BarKitApp / BarKitTests；
/// 3. 在 `BarKitApp/BarKitApp.swift` 的 `AppEnvironment.defaultModuleFactories()` 追加工厂闭包；
/// 4. 在数据目录 `~/Library/Application Support/BarKit/modules/<module_id>.json` 持久化配置，
///    日志经 `CoreContext.logStore` 按 moduleID 落盘，跨模块联动一律经 `CoreContext.eventBus`。
@MainActor
final class TemplateModule: ToolModule {
    let id = "template"
    let displayName = "示例模块"
    let symbolName = "puzzlepiece.extension"
    private(set) var health: ModuleHealth = .idle
    private(set) var statusSummary = "等待启用"
    private(set) var isRunning = false
    private var context: CoreContext?

    func start(context: CoreContext) async throws {
        self.context = context
        isRunning = true
        health = .running
        statusSummary = "运行中"
        context.logStore.append("示例模块已启动", level: .info, moduleID: id)
    }

    func stop(reason: ModuleStopReason) {
        context?.logStore.append("示例模块已停止（\(reason)）", level: .info, moduleID: id)
        context = nil
        isRunning = false
        health = .idle
        statusSummary = "等待启用"
    }

    func onSystemEvent(_ event: SystemEvent) {
        // 例如：case .wake, .networkRestored: 触发一次即时刷新
        _ = event
    }

    func makeOverviewRow() -> AnyView {
        AnyView(Text(statusSummary).font(.caption).foregroundStyle(.secondary))
    }

    func makePanelView() -> AnyView {
        AnyView(VStack(alignment: .leading) {
            Text(displayName).font(.headline)
            Text(statusSummary).font(.caption)
        }.padding(12))
    }

    func makeSettingsView() -> AnyView {
        AnyView(Text("示例模块设置（复制本模板后替换）").padding(12))
    }
}
