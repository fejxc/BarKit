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
            let manager = NetSwitchNetworkManager(runner: shell.run, linkProbe: { _ in (true, "192.168.1.100") }, configSource: nil, arpCacheLookup: { [:] })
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
        let manager = NetSwitchNetworkManager(runner: shell.run, linkProbe: { _ in (true, "192.168.1.100") }, configSource: nil, arpCacheLookup: { [:] })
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
        let manager = NetSwitchNetworkManager(runner: shell.run, linkProbe: { _ in (true, "192.168.1.100") }, configSource: nil, arpCacheLookup: { [:] })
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
        let manager = NetSwitchNetworkManager(runner: shell.run, linkProbe: { _ in (true, "192.168.1.100") }, configSource: nil, arpCacheLookup: { [:] })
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

private let samplePreferencesPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CurrentSet</key>
  <string>/Sets/SET-HOME</string>
  <key>NetworkServices</key>
  <dict>
    <key>WIFI-HOME</key>
    <dict>
      <key>UserDefinedName</key><string>Wi-Fi</string>
      <key>Interface</key><dict><key>DeviceName</key><string>en0</string></dict>
      <key>IPv4</key>
      <dict>
        <key>ConfigMethod</key><string>Manual</string>
        <key>Router</key><string>192.168.1.2</string>
      </dict>
      <key>DNS</key>
      <dict><key>ServerAddresses</key><array><string>192.168.1.2</string><string>8.8.8.8</string></array></dict>
    </dict>
    <key>WIFI-AUTO</key>
    <dict>
      <key>UserDefinedName</key><string>Wi-Fi</string>
      <key>IPv4</key><dict><key>ConfigMethod</key><string>DHCP</string></dict>
      <key>DNS</key><dict/>
    </dict>
  </dict>
  <key>Sets</key>
  <dict>
    <key>SET-HOME</key>
    <dict>
      <key>UserDefinedName</key><string>Home</string>
      <key>Network</key>
      <dict>
        <key>Service</key>
        <dict>
          <key>WIFI-HOME</key><dict><key>__LINK__</key><string>/NetworkServices/WIFI-HOME</string></dict>
        </dict>
      </dict>
    </dict>
    <key>SET-AUTO</key>
    <dict>
      <key>UserDefinedName</key><string>Automatic</string>
      <key>Network</key>
      <dict>
        <key>Service</key>
        <dict>
          <key>WIFI-AUTO</key><dict><key>__LINK__</key><string>/NetworkServices/WIFI-AUTO</string></dict>
        </dict>
      </dict>
    </dict>
    <key>SET-INLINE</key>
    <dict>
      <key>UserDefinedName</key><string>Inline</string>
      <key>Network</key>
      <dict>
        <key>Service</key>
        <dict>
          <key>USB-0</key>
          <dict>
            <key>UserDefinedName</key><string>USB</string>
            <key>IPv4</key><dict><key>ConfigMethod</key><string>Manual</string><key>Router</key><string>10.0.0.1</string></dict>
          </dict>
        </dict>
      </dict>
    </dict>
  </dict>
</dict>
</plist>
"""

private final class FakeSystemConfigSource: NetSwitchSystemConfigSource, @unchecked Sendable {
    var config: NetSwitchSystemConfig?
    var invalidateCount = 0
    func read() -> NetSwitchSystemConfig? { config }
    func invalidate() { invalidateCount += 1 }
}

@Suite("NetSwitch 系统配置零 fork 读取")
struct NetSwitchSystemConfigTests {
    @Test("解析位置、当前位置与链接/内联服务")
    func parserReadsSetsAndServices() throws {
        let data = Data(samplePreferencesPlist.utf8)
        let config = try #require(NetSwitchSystemConfigParser.parse(data: data))
        #expect(config.locations == ["Automatic", "Home", "Inline"])
        #expect(config.currentLocation == "Home")
        let wifi = try #require(config.service(named: "Wi-Fi"))
        #expect(wifi.isManual)
        #expect(wifi.router == "192.168.1.2")
        #expect(wifi.dns == "192.168.1.2, 8.8.8.8")

        let autoData = Data(samplePreferencesPlist.replacingOccurrences(of: "<string>/Sets/SET-HOME</string>", with: "<string>/Sets/SET-AUTO</string>").utf8)
        let auto = try #require(NetSwitchSystemConfigParser.parse(data: autoData))
        #expect(auto.currentLocation == "Automatic")
        let autoWifi = try #require(auto.service(named: "Wi-Fi"))
        #expect(!autoWifi.isManual)
        #expect(autoWifi.router.isEmpty)
        #expect(autoWifi.dns == "自动 (DHCP)")

        let inlineData = Data(samplePreferencesPlist.replacingOccurrences(of: "<string>/Sets/SET-HOME</string>", with: "<string>/Sets/SET-INLINE</string>").utf8)
        let inline = try #require(NetSwitchSystemConfigParser.parse(data: inlineData))
        #expect(inline.currentLocation == "Inline")
        let usb = try #require(inline.service(named: "USB"))
        #expect(usb.isManual)
        #expect(usb.router == "10.0.0.1")
        #expect(usb.dns == "自动 (DHCP)")

        #expect(NetSwitchSystemConfigParser.parse(data: Data("not a plist".utf8)) == nil)
    }

    @Test("系统配置可用时零 fork 读取位置与接口快照")
    func systemConfigAvoidsNetworksetupSubprocesses() {
        let source = FakeSystemConfigSource()
        source.config = NetSwitchSystemConfig(
            locations: ["Automatic", "Home"],
            currentLocation: "Home",
            services: ["Wi-Fi": .init(isManual: true, router: "192.168.1.2", dns: "192.168.1.2")]
        )
        var calls: [String] = []
        let manager = NetSwitchNetworkManager(
            runner: { _, args in calls.append(args.joined(separator: " ")); return (0, "") },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: source,
            arpCacheLookup: { [:] }
        )
        #expect(manager.listLocations() == ["Automatic", "Home"])
        #expect(manager.getCurrentLocation() == "Home")
        let snap = manager.getInterfaceSnapshot(interface: "en0", serviceName: "Wi-Fi")
        #expect(snap.isManual)
        #expect(snap.router == "192.168.1.2")
        #expect(snap.dns == "192.168.1.2")
        #expect(snap.ipAddress == "192.168.1.100")
        #expect(calls.isEmpty)
    }

    @Test("配置缺少服务时回退 networksetup，切换成功后使缓存失效")
    func fallsBackAndInvalidates() {
        let source = FakeSystemConfigSource()
        source.config = NetSwitchSystemConfig(locations: ["Automatic", "Home"], currentLocation: "Home", services: [:])
        var calls: [String] = []
        let manager = NetSwitchNetworkManager(
            runner: { _, args in
                calls.append(args.joined(separator: " "))
                if args.first == "-getinfo" { return (0, "Manual Configuration\nRouter: 192.168.1.9") }
                if args.first == "-getdnsservers" { return (0, "192.168.1.9") }
                return (0, "")
            },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: source,
            arpCacheLookup: { [:] }
        )
        let snap = manager.getInterfaceSnapshot(interface: "en0", serviceName: "Wi-Fi")
        #expect(snap.isManual)
        #expect(snap.router == "192.168.1.9")
        #expect(snap.dns == "192.168.1.9")
        #expect(calls.contains("-getinfo Wi-Fi"))
        #expect(calls.contains("-getdnsservers Wi-Fi"))

        #expect(manager.switchLocation(to: "Automatic"))
        #expect(source.invalidateCount == 1)
    }

    @Test("配置读取按 mtime 缓存并在文件变更后刷新")
    func readerCachesUntilFileChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-nscfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.plist")
        try samplePreferencesPlist.write(to: url, atomically: true, encoding: .utf8)

        let reader = NetSwitchSystemConfigReader(url: url)
        #expect(reader.read()?.currentLocation == "Home")
        #expect(reader.read()?.currentLocation == "Home")

        let updated = samplePreferencesPlist.replacingOccurrences(of: "<string>/Sets/SET-HOME</string>", with: "<string>/Sets/SET-AUTO</string>")
        try updated.write(to: url, atomically: true, encoding: .utf8)
        #expect(reader.read()?.currentLocation == "Automatic")
        reader.invalidate()
        #expect(reader.read()?.currentLocation == "Automatic")
    }
}
