import CoreKit
import ModuleAPI
import SwiftUI

/// 菜单栏 Popover 根视图：固定宽度 436pt，顶部为分段式「总览 + 已启用模块」切换条与设置按钮。
struct PopoverRootView: View {
    @ObservedObject var registry: ModuleRegistry
    @ObservedObject var updater: AppUpdateManager
    @State private var selectedTab: String = "overview"

    private let popoverWidth: CGFloat = 436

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
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }
            .frame(width: popoverWidth)
            .animation(.snappy(duration: 0.16), value: selectedTab)
        }
        .frame(width: popoverWidth)
        .onChange(of: enabledModules.map(\.id)) { _, ids in
            if selectedTab != "overview" && !ids.contains(selectedTab) {
                selectedTab = "overview"
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                tabButton(id: "overview", title: "总览", symbol: "square.grid.2x2", dotColor: nil, healthText: nil)
                ForEach(enabledModules, id: \.id) { module in
                    tabButton(
                        id: module.id,
                        title: module.displayName,
                        symbol: module.symbolName,
                        dotColor: tabDotColor(for: module.health),
                        healthText: module.health.displayName
                    )
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Spacer(minLength: 0)

            Button {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                    if updater.availableUpdate != nil {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                            .offset(x: -3, y: 4)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(updater.availableUpdate != nil ? "设置 · 有新版本可用 (⌘,)" : "设置 (⌘,)")
            .accessibilityLabel(updater.availableUpdate != nil ? "设置，有新版本可用" : "设置")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func tabDotColor(for health: ModuleHealth) -> Color? {
        switch health {
        case .warning: return .orange
        case .error: return .red
        case .running: return .green
        case .checking: return .blue
        case .idle, .disabled: return nil
        }
    }

    private func tabButton(id: String, title: String, symbol: String, dotColor: Color?, healthText: String?) -> some View {
        let isSelected = selectedTab == id
        return Button {
            selectedTab = id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let dotColor, !isSelected {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color(NSColor.controlBackgroundColor) : Color.clear)
                    .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 1.5, y: 0.5)
            )
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(healthText.map { "\(title)，\($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var overviewPage: some View {
        VStack(spacing: 0) {
            if enabledModules.count > 4 {
                ScrollView {
                    overviewContent
                }
                .frame(width: popoverWidth)
                .frame(maxHeight: 560)
            } else {
                overviewContent
                    .frame(width: popoverWidth)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                } label: {
                    Label("设置…", systemImage: "slider.horizontal.3")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                if updater.currentVersion != "0" {
                    Text("v\(updater.currentVersion)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Text("退出 BarKit")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private var overviewSummaryText: String {
        let total = enabledModules.count
        let running = enabledModules.filter { $0.health == .running }.count
        let issues = enabledModules.filter { $0.health == .warning || $0.health == .error }.count
        if issues > 0 {
            return "\(total) 个模块 · \(issues) 项需关注"
        }
        if running > 0 {
            return "\(total) 个模块 · \(running) 个运行中"
        }
        return "\(total) 个模块已就绪"
    }

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(overviewSummaryText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                healthPill(registry.aggregateHealth)
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 1)

            if let update = updater.availableUpdate {
                updateBanner(update)
            }

            if enabledModules.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text("尚未启用任何模块")
                        .font(.subheadline.weight(.medium))
                    Text("打开设置（⌘,）可启用已注册的功能模块。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                ForEach(enabledModules, id: \.id) { module in
                    OverviewModuleCard(module: module) {
                        selectedTab = module.id
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func updateBanner(_ update: AppUpdateInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("发现新版本 v\(update.latestVersion)")
                        .font(.caption.weight(.semibold))
                    Text("当前 v\(updater.currentVersion)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                switch updater.installState {
                case .downloading(let progress):
                    Text("\(Int(progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                case .verifying:
                    Text("校验中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .installing:
                    Text("安装中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .idle, .failed:
                    if update.dmgURL != nil && update.sha256URL != nil {
                        Button("立即更新") { updater.downloadAndInstallUpdate() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    Button("发布页") { updater.openReleasePage() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            if case .downloading(let progress) = updater.installState {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            } else if case .failed(let reason) = updater.installState {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
        )
    }

    private func healthPill(_ health: ModuleHealth) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(health.color)
                .frame(width: 6, height: 6)
            Text(health.displayName)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(health == .idle ? Color.secondary : health.color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(health.color.opacity(health == .idle ? 0.1 : 0.14))
        .clipShape(Capsule())
    }
}

/// 总览页统一模块卡片：柔和实体卡片底面 + 悬浮微提亮 + 紧凑一体化排版（无内部硬分割线）。
private struct OverviewModuleCard: View {
    let module: any ToolModule
    let onOpenDetail: () -> Void
    @State private var isHeaderHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onOpenDetail) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(module.health.color.opacity(module.health == .idle ? 0.1 : 0.14))
                        Image(systemName: module.symbolName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(module.health == .idle ? Color.accentColor : module.health.color)
                    }
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)

                    Text(module.displayName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    HStack(spacing: 4) {
                        Circle()
                            .fill(module.health.color)
                            .frame(width: 5.5, height: 5.5)
                            .accessibilityHidden(true)
                        Text(module.health.displayName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(module.health == .idle ? Color.secondary : module.health.color)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(module.health.color.opacity(module.health == .idle ? 0.08 : 0.12))
                    .clipShape(Capsule())

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isHeaderHovered ? .primary : .tertiary)
                        .offset(x: isHeaderHovered ? 1 : 0)
                        .animation(.easeOut(duration: 0.12), value: isHeaderHovered)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }
            .accessibilityLabel("\(module.displayName)，\(module.health.displayName)")
            .accessibilityHint("打开模块面板")

            module.makeOverviewRow()
        }
        .moduleCard(borderOpacity: isHeaderHovered ? 0.14 : 0.075)
    }
}
