import CoreKit
import ModuleAPI
import SwiftUI

/// 菜单栏 Popover 根视图：固定宽度 380pt，顶部为「总览 + 已启用模块」分段切换条与设置齿轮。
struct PopoverRootView: View {
    @ObservedObject var registry: ModuleRegistry
    @State private var selectedTab: String = "overview"

    private var enabledModules: [any ToolModule] { registry.enabledModules }
    private var selectedModule: (any ToolModule)? {
        enabledModules.first { $0.id == selectedTab }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            Group {
                if selectedTab == "overview" || selectedModule == nil {
                    overviewPage
                } else if let module = selectedModule {
                    module.makePanelView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(width: 380)
        }
        .frame(width: 380)
        .onChange(of: enabledModules.map(\.id)) { _, ids in
            if selectedTab != "overview" && !ids.contains(selectedTab) {
                selectedTab = "overview"
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    tabButton(id: "overview", title: "总览", symbol: "square.grid.2x2")
                    ForEach(enabledModules, id: \.id) { module in
                        tabButton(id: module.id, title: module.displayName, symbol: module.symbolName)
                    }
                }
                .padding(.horizontal, 2)
            }
            .frame(height: 30)

            Button {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 14))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .help("设置 (⌘,)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func tabButton(id: String, title: String, symbol: String) -> some View {
        Button {
            selectedTab = id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 11))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(selectedTab == id ? Color.accentColor.opacity(0.18) : Color.clear)
            .foregroundStyle(selectedTab == id ? Color.accentColor : Color.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    private var overviewPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("BarKit 总览")
                        .font(.headline)
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: registry.aggregateHealth.symbolName)
                            .foregroundStyle(registry.aggregateHealth.color)
                        Text(registry.aggregateHealth.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if enabledModules.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 28))
                            .foregroundStyle(.tertiary)
                        Text("尚未启用任何模块")
                            .font(.subheadline)
                        Text("打开设置（⌘,）可启用已注册的功能模块。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    ForEach(enabledModules, id: \.id) { module in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: module.health.symbolName)
                                    .foregroundStyle(module.health.color)
                                    .font(.system(size: 12))
                                Text(module.displayName)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(module.health.displayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            module.makeOverviewRow()
                        }
                        .padding(10)
                        .background(.thinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 380)
    }
}
