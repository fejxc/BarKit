import AppKit
import CoreKit
import SwiftUI

/// 由 NetSwitch/src/SettingsView.swift 迁入并改名；移除独立 LaunchAgent 开关（由 BarKit 通用设置统一管理）。
struct NetSwitchSettingsView: View {
    @State var config: NetSwitchConfig
    @State private var availableLocations: [String] = []
    @State private var statusMessage: String = ""
    @State private var isCapturing: Bool = false
    @State private var isSaving: Bool = false
    @State private var logText: String = ""

    let manager: NetSwitchNetworkManager
    let logStore: LogStore
    let onSave: (NetSwitchConfig) async -> (Bool, String)
    let onRunCheckNow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("网络位置规则") {
                    Picker("家庭位置（旁路由）", selection: $config.homeLocation) {
                        ForEach(locationChoices(including: config.homeLocation), id: \.self) { loc in
                            Text(loc).tag(loc)
                        }
                    }
                    Picker("默认位置（其他 Wi-Fi）", selection: $config.autoLocation) {
                        ForEach(locationChoices(including: config.autoLocation), id: \.self) { loc in
                            Text(loc).tag(loc)
                        }
                    }
                    TextField("旁路由 IP", text: $config.sideRouterIP)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        TextField("旁路由 MAC 地址", text: $config.sideRouterMAC)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                        Button(isCapturing ? "捕获中…" : "捕获当前 MAC") { captureMAC() }
                            .disabled(isCapturing)
                    }
                    HStack {
                        TextField("Wi-Fi 网卡", text: $config.wifiInterface).textFieldStyle(.roundedBorder)
                        TextField("服务名", text: $config.wifiServiceName).textFieldStyle(.roundedBorder)
                    }
                }

                Section("家庭位置静态 IP 与 DNS") {
                    TextField("本机 IP 地址", text: $config.homeIP)
                        .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    TextField("子网掩码", text: $config.homeSubnetMask)
                        .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    TextField("网关（路由器）", text: $config.homeGateway)
                        .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    TextField("DNS（多个用逗号分隔）", text: $config.homeDNS)
                        .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                }

                Section("行为") {
                    Toggle("自动检测并切换网络位置", isOn: $config.autoSwitchEnabled)
                    Toggle("切换位置时发送系统通知", isOn: $config.notifyOnSwitch)
                }

                Section("最近日志") {
                    ScrollView {
                        Text(logText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(6)
                    }
                    .frame(height: 115)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(6)
                    HStack {
                        Button("刷新日志") { refreshLog() }
                        Button("打开日志文件") {
                            if let url = logStore.directoryURL?.appendingPathComponent("\(NetSwitchConfig.moduleID).log") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if !statusMessage.isEmpty {
                    Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(isSaving ? "正在应用…" : "保存并应用") {
                    guard !isSaving else { return }
                    isSaving = true
                    statusMessage = "正在应用网络位置配置…"
                    config.sideRouterMAC = manager.normalizeMAC(config.sideRouterMAC)
                    let snapshot = config
                    Task {
                        let result = await onSave(snapshot)
                        isSaving = false
                        statusMessage = result.1
                        if result.0 { onRunCheckNow() }
                        refreshLog()
                    }
                }
                .disabled(isSaving)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        // 尺寸由宿主设置窗口决定：此前固定 490×620 会在 480 高的窗口里被裁掉底部保存栏。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            refreshLog()
            let mgr = manager
            let locations = await Task.detached(priority: .utility) { mgr.listLocations() }.value
            availableLocations = locations
        }
    }

    private func refreshLog() {
        logText = logStore.exportText(moduleID: NetSwitchConfig.moduleID, redacted: false)
        if logText.isEmpty { logText = "暂无日志记录。" }
    }

    private func locationChoices(including current: String) -> [String] {
        var list = availableLocations
        if !list.contains(current), !current.isEmpty { list.append(current) }
        return list
    }

    private func captureMAC() {
        let ip = config.sideRouterIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else {
            statusMessage = "请先填写旁路由 IP"
            return
        }
        isCapturing = true
        statusMessage = "正在探测 \(ip)…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = manager.probeRouter(ip: ip, expectedMAC: "", retries: 2)
            DispatchQueue.main.async {
                isCapturing = false
                if result.reachable, let mac = result.mac {
                    config.sideRouterMAC = mac
                    statusMessage = "已捕获 MAC: \(mac)"
                } else if result.reachable {
                    statusMessage = "ping 通了 \(ip)，但未能读取 MAC"
                } else {
                    statusMessage = "无法连接到 \(ip)"
                }
            }
        }
    }
}
