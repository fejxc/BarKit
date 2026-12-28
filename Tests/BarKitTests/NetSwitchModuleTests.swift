import CoreKit
import Foundation
import ModuleAPI
@testable import NetSwitchModule
import Testing

private final class FakeNetSwitchShell {
    var locations = ["Home", "Automatic"]
    var current = "Automatic"
    var routerMAC = "aa:bb:cc:dd:ee:ff"
    var routerOnline = true
    var failSwitch = false
    var switchCalls: [String] = []

    func run(_ executable: String, _ args: [String]) -> (status: Int32, output: String) {
        switch args.first {
        case "-listlocations": return (0, locations.joined(separator: "\n"))
        case "-getcurrentlocation": return (0, current)
        case "-switchtolocation":
            switchCalls.append(args[1])
            if failSwitch { return (1, "networksetup failed") }
            current = args[1]
            return (0, "")
        case "-getinfo": return (0, "Manual Configuration\nRouter: 192.168.1.2")
        case "-getdnsservers": return (0, "192.168.1.2")
        default:
            if executable == "/sbin/ping" { return (routerOnline ? 0 : 1, "") }
            if executable == "/usr/sbin/arp" { return (0, "? (192.168.1.2) at \(routerMAC) on en0") }
            return (0, "")
        }
    }
}

@MainActor
@Suite("NetSwitchModule 迁移与状态")
struct NetSwitchModuleTests {
    private func makeContext(dir: URL, bus: SystemEventBus) -> CoreContext {
        CoreContext(
            eventBus: bus,
            logStore: LogStore(directoryURL: nil, persistToDisk: false),
            modulesDirectory: dir
        )
    }

    @Test("旧 UserDefaults 配置无损迁移到 netswitch.json")
    func legacyConfigMigration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-ns-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "test.netswitch.legacy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }

        var legacy = NetSwitchConfig()
        legacy.homeLocation = "Home"
        legacy.sideRouterIP = "10.0.0.9"
        legacy.sideRouterMAC = "aa-bb-cc-dd-ee-ff"
        legacy.cooldownSeconds = 15
        defaults.set(try JSONEncoder().encode(legacy), forKey: NetSwitchConfig.legacyDefaultsKey)

        #expect(NetSwitchConfig.legacySuiteName == "com.user.netswitch")
        #expect(NetSwitchConfig.legacyDefaultsKey == "com.user.netswitch.config")

        let store = ModuleConfigStore(moduleID: "netswitch", directoryURL: dir)
        #expect(!store.exists)
        let loaded = NetSwitchConfig.load(store: store, legacyDefaults: defaults)
        #expect(loaded == legacy)
        #expect(store.exists)
        #expect(store.fileURL.lastPathComponent == "netswitch.json")

        // 第二次加载直接读新文件
        defaults.removeObject(forKey: NetSwitchConfig.legacyDefaultsKey)
        #expect(NetSwitchConfig.load(store: store, legacyDefaults: defaults) == legacy)
    }

    @Test("状态映射：Home / Automatic 均为 idle，探测中 checking，networksetup 失败 error")
    func healthMapping() async throws {
        #expect(NetSwitchHealthMapper.health(isChecking: true, lastCommandFailed: false) == .checking)
        #expect(NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: false) == .idle)
        #expect(NetSwitchHealthMapper.health(isChecking: false, lastCommandFailed: true) == .error)
        #expect(NetSwitchHealthMapper.health(isChecking: true, lastCommandFailed: true) == .checking)

        // 两种位置都属正常态（非 warning）
        for location in ["Home", "Automatic"] {
            let shell = FakeNetSwitchShell()
            shell.current = location
            let manager = NetSwitchNetworkManager(runner: shell.run) { _ in (true, "192.168.1.100") }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-ns-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let bus = SystemEventBus(startMonitoring: false)
            let module = NetSwitchToolModule(context: makeContext(dir: dir, bus: bus), manager: manager, store: ModuleConfigStore(moduleID: "netswitch", directoryURL: dir))
            try await module.start(context: makeContext(dir: dir, bus: bus))
            #expect(module.health != .warning)
            module.stop(reason: .disabled)
        }
    }

    @Test("防抖切换：冷却期内不重复切换，成功后广播 locationChanged")
    func debounceAndEventBroadcast() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-ns-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModuleConfigStore(moduleID: "netswitch", directoryURL: dir)
        var config = NetSwitchConfig()
        config.sideRouterMAC = "aa:bb:cc:dd:ee:ff"
        config.autoSwitchEnabled = true
        config.cooldownSeconds = 8
        #expect(store.save(config))

        let shell = FakeNetSwitchShell()
        shell.current = "Automatic"
        shell.routerOnline = true
        let manager = NetSwitchNetworkManager(runner: shell.run) { _ in (true, "192.168.1.100") }
        let bus = SystemEventBus(startMonitoring: false)
        let owner = NSObject()
        var events: [SystemEvent] = []
        bus.subscribe(owner: owner) { events.append($0) }

        let context = makeContext(dir: dir, bus: bus)
        let module = NetSwitchToolModule(context: context, manager: manager, store: store)
        try await module.start(context: context)

        module.evaluateAndSwitch(reason: "测试", force: false)
        #expect(shell.switchCalls == ["Home"])
        #expect(module.currentLocation == "Home")
        #expect(module.health == .idle)
        #expect(events.contains(.locationChanged("Home")))

        // 模拟网络回到 Home 但旁路由离线（应切到 Automatic），冷却期内应被拦截
        shell.current = "Home"
        shell.routerOnline = false
        module.evaluateAndSwitch(reason: "冷却期内", force: false)
        #expect(shell.switchCalls.count == 1, "冷却期内不应重复执行 networksetup")

        // force 绕过冷却
        module.evaluateAndSwitch(reason: "强制检测", force: true)
        #expect(shell.switchCalls == ["Home", "Automatic"])
        #expect(events.contains(.locationChanged("Automatic")))
        module.stop(reason: .disabled)
    }

    @Test("networksetup 执行失败时映射为 error，恢复后回到 idle")
    func shellFailureMapsToError() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-ns-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModuleConfigStore(moduleID: "netswitch", directoryURL: dir)
        var config = NetSwitchConfig()
        config.sideRouterMAC = "aa:bb:cc:dd:ee:ff"
        #expect(store.save(config))

        let shell = FakeNetSwitchShell()
        shell.current = "Automatic"
        shell.failSwitch = true
        let manager = NetSwitchNetworkManager(runner: shell.run) { _ in (true, "192.168.1.100") }
        let bus = SystemEventBus(startMonitoring: false)
        let context = makeContext(dir: dir, bus: bus)
        let module = NetSwitchToolModule(context: context, manager: manager, store: store)
        try await module.start(context: context)

        module.evaluateAndSwitch(reason: "失败测试", force: true)
        #expect(module.health == .error)

        shell.failSwitch = false
        module.evaluateAndSwitch(reason: "恢复测试", force: true)
        #expect(module.health == .idle)
        module.stop(reason: .disabled)
    }

    @Test("关闭模块立即停止并复位状态")
    func stopResetsModule() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-ns-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shell = FakeNetSwitchShell()
        let manager = NetSwitchNetworkManager(runner: shell.run) { _ in (true, "192.168.1.100") }
        let bus = SystemEventBus(startMonitoring: false)
        let context = makeContext(dir: dir, bus: bus)
        let module = NetSwitchToolModule(context: context, manager: manager)
        try await module.start(context: context)
        #expect(bus.subscriberCount == 1)
        module.stop(reason: .disabled)
        #expect(bus.subscriberCount == 0)
        #expect(module.health == .disabled)
    }
}
