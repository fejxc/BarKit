import CoreKit
import Foundation
import ModuleAPI
@testable import ProxyBridgeModule
import Testing

/// ProxyBridgeModule 迁入后的载体适配、旧数据兼容与跨模块联动测试。
@MainActor
@Suite("ProxyBridgeModule 迁移与联动")
final class ProxyBridgeModuleTests {

    // MARK: - 健康度映射与总览文案

    @Test("TunnelPhase 到 ModuleHealth 的聚合优先级")
    func testHealthMapperPriority() {
        #expect(ProxyBridgeHealthMapper.health(for: []) == .idle)
        #expect(ProxyBridgeHealthMapper.health(for: [.idle]) == .idle)
        #expect(ProxyBridgeHealthMapper.health(for: [.connected]) == .running)
        #expect(ProxyBridgeHealthMapper.health(for: [.connected, .checking]) == .checking)
        #expect(ProxyBridgeHealthMapper.health(for: [.connected, .degraded]) == .warning)
        #expect(ProxyBridgeHealthMapper.health(for: [.connected, .authRequired]) == .warning)
        #expect(ProxyBridgeHealthMapper.health(for: [.connected, .degraded, .error]) == .error)
    }

    @Test("健康检查稳态退避：连续通过后放宽到 2/4 倍并以封顶收敛")
    func healthCheckSteadyBackoff() {
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 0) == 1)
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 1) == 1)
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 2) == 2)
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 4) == 2)
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 5) == 4)
        #expect(ManagedTunnelService.healthBackoffMultiplier(stableChecks: 8) == 4)

        // 默认 30s 本地 / 60s 远端：1x → 2x → 4x
        #expect(ManagedTunnelService.backoffInterval(base: 30, stableChecks: 0, cap: 240) == 30)
        #expect(ManagedTunnelService.backoffInterval(base: 30, stableChecks: 2, cap: 240) == 60)
        #expect(ManagedTunnelService.backoffInterval(base: 30, stableChecks: 5, cap: 240) == 120)
        #expect(ManagedTunnelService.backoffInterval(base: 60, stableChecks: 5, cap: 600) == 240)
        // 低电量翻倍后再退避仍受上限约束
        #expect(ManagedTunnelService.backoffInterval(base: 120, stableChecks: 5, cap: 240) == 240)
        #expect(ManagedTunnelService.backoffInterval(base: 600, stableChecks: 5, cap: 600) == 600)
    }

    @Test("模式徽章与复制代理命令使用真实字段")
    func testModeBadgeAndCopyCommand() {
        var profile = ServerProfile(name: "srv", host: "example.com", sshPort: 2222,
                                    username: "alice", remotePort: 7890)
        #expect(ProxyBridgeHealthMapper.modeBadge(for: profile) == "静态转发")

        let endpoint = LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http,
                                          origin: .systemHTTP, verifiedAt: Date())
        let staticCmd = ProxyBridgeHealthMapper.copyCommand(for: profile, endpoint: endpoint)
        #expect(staticCmd.contains("127.0.0.1:7897"), Comment(rawValue: "静态模式复制实际本地代理端点"))

        profile.connectionMode = .reverseDynamic
        #expect(ProxyBridgeHealthMapper.modeBadge(for: profile) == "动态 SOCKS5")
        let dynamicCmd = ProxyBridgeHealthMapper.copyCommand(for: profile, endpoint: nil)
        #expect(dynamicCmd.contains("alice@example.com"), Comment(rawValue: "使用 username 而非 user"))
        #expect(dynamicCmd.contains("-p 2222"), Comment(rawValue: "使用 sshPort 而非 port"))
        #expect(dynamicCmd.contains("-D \(profile.remoteSocksPort)"))
    }

    // MARK: - 旧配置无损迁移

    @Test("旧目录复制到 BarKit 模块目录且不删除旧目录")
    func testLegacyDirectoryMigration() throws {
        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let legacy = temp.url.appendingPathComponent("ProxyBridge", isDirectory: true)
        let target = temp.url.appendingPathComponent("BarKit/modules/proxybridge", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data(#"{"profiles":[]}"#.utf8).write(to: legacy.appendingPathComponent("profiles.json"))
        try Data("settings".utf8).write(to: legacy.appendingPathComponent("settings.json"))
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("nested", isDirectory: true), withIntermediateDirectories: true)
        try Data("ignore".utf8).write(to: legacy.appendingPathComponent("nested/deep.json"))

        let copied = ProxyBridgeDataMigrator.migrateIfNeeded(from: legacy, to: target)
        #expect(copied.count == 3, Comment(rawValue: "递归复制旧目录全部普通文件"))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("profiles.json").path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("settings.json").path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("nested/deep.json").path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent(ProxyBridgeDataMigrator.markerFileName).path))
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("profiles.json").path),
                Comment(rawValue: "旧目录保留，绝不删除"))

        // 迁移标记存在时不得重复覆盖
        try Data("custom".utf8).write(to: target.appendingPathComponent("profiles.json"))
        #expect(ProxyBridgeDataMigrator.migrateIfNeeded(from: legacy, to: target).isEmpty)
        #expect(try String(contentsOf: target.appendingPathComponent("profiles.json")) == "custom")

        // 断点续传：目标非空但无标记时补齐缺失文件，不覆盖已有文件
        try FileManager.default.removeItem(at: target.appendingPathComponent(ProxyBridgeDataMigrator.markerFileName))
        try FileManager.default.removeItem(at: target.appendingPathComponent("settings.json"))
        let resumed = ProxyBridgeDataMigrator.migrateIfNeeded(from: legacy, to: target)
        #expect(resumed.count == 1)
        #expect(try String(contentsOf: target.appendingPathComponent("profiles.json")) == "custom")
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("settings.json").path))
    }

    @Test("Keychain 兼容旧 service 名称读取上游代理密码")
    func testLegacyKeychainServiceIsRead() {
        let id = UUID()
        let legacy = CoreKit.KeychainStore(service: KeychainPasswordStore.legacyUpstreamService)
        defer {
            legacy.delete(for: id.uuidString)
            KeychainPasswordStore().delete(for: id)
        }
        #expect(legacy.save("legacy-secret", for: id.uuidString), Comment(rawValue: "写入旧 service 模拟历史凭据"))

        let store = KeychainPasswordStore()
        #expect(store.load(for: id) == "legacy-secret", Comment(rawValue: "旧 service 中已保存的密码无需重新录入"))
        #expect(store.exists(for: id))
    }

    // MARK: - 跨模块联动与生命周期

    @Test("位置切换、网络恢复与唤醒触发活跃隧道重扫重验，stop 彻底清理")
    func testCrossModuleEventsAndShutdown() async throws {
        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let profileID = UUID()
        var profile = ServerProfile(name: "联动测试", host: "example.com", sshPort: 22,
                                    username: "u", remotePort: 17_890)
        profile.id = profileID

        let repository = ProfileRepository(directoryURL: temp.url)
        try? repository.save(ProfilesDocument(schemaVersion: ProfilesDocument.currentSchemaVersion,
                                              profiles: [profile], currentProfileId: profileID))
        let settingsStore = AppSettingsStore(directoryURL: temp.url)
        let tunnel = LinkageTunnelService(activeProfileID: profileID)
        let detector = MockProxyDetector()
        detector.simulatedLatency = 0
        let logStore = LogStore(directoryURL: temp.url, persistToDisk: false)

        let model = AppViewModel(
            profileStore: repository,
            settingsStore: settingsStore,
            tunnel: tunnel,
            proxyDetector: detector,
            logStore: logStore,
            secrets: InMemoryPasswordStore(),
            upstreamSecrets: InMemoryPasswordStore(),
            trafficTotals: TrafficTotalsStore(directoryURL: temp.url)
        )
        // bootstrap 在后台队列读取磁盘，等待装载完成后再注入活跃快照
        let loaded = await waitUntilMain { model.profiles.count == 1 }
        #expect(loaded, Comment(rawValue: "测试 profile 应成功从临时目录装载"))
        var snapshot = TunnelSnapshot.idle(profileID)
        snapshot.phase = .connected
        snapshot.sshProcessRunning = true
        tunnel.onEvent?(.snapshot(snapshot))

        let bus = SystemEventBus()
        let context = CoreContext(
            eventBus: bus,
            logStore: logStore,
            statusNotifier: .shared,
            modulesDirectory: temp.url,
            logsDirectory: temp.url
        )
        let module = ProxyBridgeToolModule(context: nil, viewModel: model)
        try await module.start(context: context)
        #expect(module.health == .running)
        let baseDetects = detector.detectCalls

        // 由 NetSwitch 广播的位置切换事件
        bus.publish(.locationChanged("Home"))
        #expect(detector.detectCalls == baseDetects + 1, Comment(rawValue: "位置切换应重扫本地代理"))
        #expect(tunnel.healthCheckCalls >= 1, Comment(rawValue: "位置切换应重验活跃隧道"))
        #expect(logStore.allEntries().contains { $0.message.contains("网络位置切换至 Home") })

        let checksAfterLocation = tunnel.healthCheckCalls
        bus.publish(.wake)
        #expect(detector.detectCalls == baseDetects + 2)
        #expect(tunnel.resumeAfterWakeCalls == 1)
        #expect(tunnel.healthCheckCalls > checksAfterLocation)

        let checksAfterWake = tunnel.healthCheckCalls
        bus.publish(.networkRestored)
        #expect(detector.detectCalls == baseDetects + 3)
        #expect(tunnel.handleNetworkRestorationCalls == 1)
        #expect(tunnel.healthCheckCalls > checksAfterWake)

        module.stop(reason: .disabled)
        #expect(tunnel.terminateAllSessionsCalls == 1, Comment(rawValue: "关闭模块必须终止全部隧道子进程"))
        #expect(module.health == .disabled)
        let detectsAfterStop = detector.detectCalls
        bus.publish(.locationChanged("Automatic"))
        #expect(detector.detectCalls == detectsAfterStop, Comment(rawValue: "已关闭模块不再响应系统事件"))
    }
}

/// 联动测试专用隧道替身：仅记录调用，绝不启动 SSH 进程。
@MainActor
private final class LinkageTunnelService: TunnelService {
    let activeProfileID: UUID
    var onEvent: (@MainActor (TunnelEvent) -> Void)?
    private(set) var healthCheckCalls = 0
    private(set) var resumeAfterWakeCalls = 0
    private(set) var handleNetworkRestorationCalls = 0
    private(set) var terminateAllSessionsCalls = 0

    init(activeProfileID: UUID) { self.activeProfileID = activeProfileID }

    func connect(configuration: TunnelConfiguration) {}
    func disconnect(profileID: UUID) {}
    func disconnectForSystemReason(profileID: UUID, reason: String) {}
    func runHealthCheck(profileID: UUID) { healthCheckCalls += 1 }
    func retargetLocalEndpoint(profileID: UUID, endpoint: LocalProxyEndpoint) {}
    func runLocalHealthCheck(profileID: UUID) { healthCheckCalls += 1 }
    func updateRuntimeSettings(_ settings: AppSettings) {}
    func updateReconnectPreference(profileID: UUID, enabled: Bool, rememberPassword: Bool) {}
    func prepareForSleep() {}
    func resumeAfterWake() { resumeAfterWakeCalls += 1 }
    func handleNetworkRestoration() { handleNetworkRestorationCalls += 1 }
    func isActive(profileID: UUID) -> Bool { profileID == activeProfileID }
    func terminateAllSessions() { terminateAllSessionsCalls += 1 }
    func submitPassword(profileID: UUID, password: String, remember: Bool) {}
    func cancelPasswordPrompt(profileID: UUID) {}
}
