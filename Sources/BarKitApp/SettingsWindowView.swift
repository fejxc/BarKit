import CoreKit
import ModuleAPI
import SwiftUI

/// 设置窗口：NavigationSplitView（通用设置 + 各启用模块设置页）。
struct SettingsWindowView: View {
    @ObservedObject var registry: ModuleRegistry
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
        .frame(width: 720, height: 480)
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
                        set: { registry.setEnabled($0, for: module.id) }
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
                }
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
}
