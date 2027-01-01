import SwiftUI

struct FrpSettingsView: View {
    @ObservedObject var monitor: FrpMonitor
    let onBack: () -> Void
    let onEdit: () -> Void

    @State private var showEnableAdminConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { onBack() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain)
                    .help("返回")
                    .accessibilityLabel("返回")
                    .keyboardShortcut(.cancelAction)
                Text("设置").font(.headline)
                Spacer()
                Text("frpBar \(appVersion)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    configSection
                    adminSection
                    appSection
                    logSection
                }
                .padding(14)
            }
            .frame(maxHeight: 470)
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private var configSelection: Binding<String> {
        Binding(
            get: { monitor.configPath },
            set: { monitor.selectConfig(path: $0) }
        )
    }

    private var configSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("配置文件")
            if !monitor.configFiles.isEmpty {
                Picker("配置文件", selection: configSelection) {
                    ForEach(monitor.configFiles, id: \.self) { path in
                        Text((path as NSString).lastPathComponent).tag(path)
                    }
                }
                .labelsHidden()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(monitor.configPath.isEmpty ? "未选择" : monitor.configPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    if monitor.config != nil {
                        Button("编辑配置文件…") { onEdit() }
                            .help("可视化编辑 serverAddr / 代理 / visitor，保存前先校验并预览改动")
                    }
                    Button("选择…") { pickConfig() }
                    Spacer()
                    Button { reveal(monitor.configPath) } label: { Image(systemName: "folder") }
                        .help("在 Finder 中显示")
                        .accessibilityLabel("在 Finder 中显示")
                        .disabled(monitor.configPath.isEmpty)
                }
                .controlSize(.small)
            }
            if let config = monitor.config {
                LabeledContent("服务器") {
                    Text(config.serverText).font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("frpc 程序") {
                    Text(config.frpcBinaryPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                LabeledContent("代理 / visitor") {
                    Text("\(config.proxies.count) / \(config.visitors.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = monitor.configError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var adminSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("管理接口")
            if let admin = monitor.config?.adminAPI {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("已开启：\(admin.baseURL.absoluteString)").font(.caption)
                }
                Text("来自配置文件的 webServer.*；仅本机可访问，密码只保存在 frpc.toml 中。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if monitor.config != nil {
                Text("未开启。开启后可以看到每个代理的运行状态与错误信息；将向配置文件写入 webServer 配置（自动备份、随机密码）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("一键开启管理接口") { showEnableAdminConfirm = true }
                    .confirmationDialog("开启管理接口？", isPresented: $showEnableAdminConfirm, titleVisibility: .visible) {
                        Button("写入并重启 frpc") { Task { await monitor.enableAdminAPIAndRestart() } }
                        Button("仅写入配置") { Task { monitor.notice = await monitor.enableAdminAPI() } }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("将修改 \(monitor.config?.fileName ?? "frpc.toml")，原文件自动备份；新配置需重启 frpc 后生效。")
                    }
            }
        }
    }

    private var appSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("frpc 生命周期")
            Toggle("启动 BarKit 模块时自动启动 frpc", isOn: $monitor.autoStartFrpc)
            Text("启用 FrpBar 模块后若发现 frpc 未运行则自动启动。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("关闭 FrpBar 模块或退出 BarKit 时，由宿主统一停止托管的 frpc 子进程与轮询任务。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("日志")
            HStack {
                Text(FrpProcessManager.logDirectory.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("打开") { NSWorkspace.shared.open(FrpProcessManager.logDirectory) }
            }
            Text("只有由 FrpBar 模块启动的 frpc 才会写日志到这里。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func pickConfig() {
        let panel = NSOpenPanel()
        panel.title = "选择 frpc 配置文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = true
        if !monitor.configPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: monitor.configPath).deletingLastPathComponent()
        }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            monitor.selectConfig(path: url.path)
        }
    }

    private func reveal(_ path: String) {
        guard !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
