import CoreKit
import ModuleAPI
import SwiftUI

/// 设置窗口：NavigationSplitView（通用设置 + 各启用模块设置页）。
struct SettingsWindowView: View {
    @ObservedObject var registry: ModuleRegistry
    @ObservedObject var updater: AppUpdateManager
    @State private var selection: String = "general"
    @State private var loginState: LoginItemState = LoginItemService.status

    private enum SectionID {
        static let general = "general"
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("通用", systemImage: "gearshape")
                    .tag(SectionID.general)
                if !registry.enabledModules.isEmpty {
                    Section("已启用模块") {
                        ForEach(registry.enabledModules, id: \.id) { module in
                            Label(module.displayName, systemImage: module.symbolName)
                                .tag(module.id)
                        }
                    }
                }
            }
            .navigationTitle("BarKit 设置")
            .frame(minWidth: 190)
        } detail: {
            Group {
                if selection == SectionID.general {
                    generalSettings
                } else if let module = registry.module(withID: selection), registry.isEnabled(selection) {
                    module.makeSettingsView()
                } else {
                    generalSettings
                }
            }
            .frame(minWidth: 440, minHeight: 320)
        }
        .frame(minWidth: 780, idealWidth: 900, minHeight: 520, idealHeight: 600)
        .onChange(of: registry.enabledModules.map(\.id)) { _, ids in
            if selection != SectionID.general && !ids.contains(selection) {
                selection = SectionID.general
            }
        }
        .task {
            loginState = LoginItemService.status
        }
    }

    private var generalSettings: some View {
        Form {
            Section("模块启停") {
                ForEach(registry.modules, id: \.id) { module in
                    Toggle(isOn: Binding(
                        get: { registry.isEnabled(module.id) },
                        set: { enabled in
                            Task { @MainActor in
                                await registry.setEnabled(enabled, for: module.id)
                            }
                        }
                    )) {
                        HStack(spacing: 6) {
                            Image(systemName: module.symbolName)
                            Text(module.displayName)
                        }
                    }
                }
                if registry.modules.isEmpty {
                    Text("当前尚无已注册模块。新增模块时只需新建 SPM Target 实现 ToolModule 并注册到宿主。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("登录启动") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录时自动启动")
                        Text(loginState.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { loginState == .enabled || loginState == .requiresApproval },
                        set: { newValue in
                            Task {
                                do {
                                    try await LoginItemService.setEnabled(newValue)
                                    loginState = LoginItemService.status
                                } catch {
                                    loginState = LoginItemService.status
                                }
                            }
                        }
                    ))
                    .labelsHidden()
                    .disabled(loginState == .unavailable)
                    .accessibilityLabel("登录时自动启动")
                }
            }

            Section("应用更新") {
                LabeledContent("当前版本", value: "v\(updater.currentVersion)")
                Toggle("启动时自动检查更新", isOn: $updater.autoCheckEnabled)
                HStack(spacing: 10) {
                    Button("检查更新") {
                        Task { await updater.checkForUpdates(manual: true) }
                    }
                    .disabled(updater.checkState == .checking)

                    if let update = updater.availableUpdate {
                        if update.dmgURL != nil && update.sha256URL != nil {
                            Button("下载并安装 v\(update.latestVersion)") {
                                updater.downloadAndInstallUpdate()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isInstalling)
                        }
                        Button("打开发布页") {
                            updater.openReleasePage()
                        }
                    }
                }
                updateStatusLine
            }

            Section("路径与标识") {
                LabeledContent("Bundle ID", value: BarKitPaths.bundleID)
                LabeledContent("配置目录", value: BarKitPaths.modulesDirectory.path)
                LabeledContent("日志目录", value: BarKitPaths.logsDirectory.path)
                LabeledContent("本地签名证书", value: BarKitPaths.signingIdentity)
            }
        }
        .formStyle(.grouped)
    }

    private var isInstalling: Bool {
        switch updater.installState {
        case .downloading, .verifying, .installing: return true
        case .idle, .failed: return false
        }
    }

    @ViewBuilder
    private var updateStatusLine: some View {
        switch updater.installState {
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 4) {
                Text("正在下载更新包（\(Int(progress * 100))%）…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
        case .verifying:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在校验 SHA-256 摘要…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在校验签名并替换应用…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
        case .idle:
            switch updater.checkState {
            case .checking:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在检查 GitHub Releases…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .upToDate:
                Text("已是最新版本（v\(updater.currentVersion)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let reason):
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
            case .idle:
                if let update = updater.availableUpdate {
                    Text("发现新版本 v\(update.latestVersion)，支持下载后自动校验 SHA-256 与代码签名并替换重启。")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }
}
