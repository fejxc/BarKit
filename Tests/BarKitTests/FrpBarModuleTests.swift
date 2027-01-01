import CoreKit
import Foundation
import ModuleAPI
@testable import FrpBarModule
import Testing

@MainActor
@Suite("FrpBarModule 迁移与生命周期")
struct FrpBarModuleTests {
    private func makeContext(dir: URL, bus: SystemEventBus) -> CoreContext {
        CoreContext(
            eventBus: bus,
            logStore: LogStore(directoryURL: nil, persistToDisk: false),
            modulesDirectory: dir
        )
    }

    @Test("旧 UserDefaults 的 frpc 二进制与 toml 路径无损迁移到 frpbar.json")
    func legacyConfigMigration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-frp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "test.frpbar.legacy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/opt/frp/frpc", forKey: FrpBarStoredConfig.legacyBinaryKey)
        defaults.set("/opt/frp/frpc.toml", forKey: FrpBarStoredConfig.legacyTomlKey)

        #expect(FrpBarStoredConfig.legacySuiteName == "com.sunyun.frpbar")
        let store = ModuleConfigStore(moduleID: "frpbar", directoryURL: dir)
        #expect(!store.exists)
        let migrated = FrpBarStoredConfig.load(store: store, legacyDefaults: defaults, standardDefaults: UserDefaults())
        #expect(migrated.configPath == "/opt/frp/frpc.toml")
        #expect(migrated.frpcBinaryPath == "/opt/frp/frpc")
        #expect(store.exists)
        #expect(store.fileURL.lastPathComponent == "frpbar.json")

        defaults.removeObject(forKey: FrpBarStoredConfig.legacyBinaryKey)
        defaults.removeObject(forKey: FrpBarStoredConfig.legacyTomlKey)
        #expect(FrpBarStoredConfig.load(store: store, legacyDefaults: defaults, standardDefaults: UserDefaults()) == migrated)
    }

    @Test("OverallState 到 ModuleHealth 状态映射")
    func healthMapping() {
        let expectations: [(OverallState, ModuleHealth)] = [
            (.runningOK, .running),
            (.starting, .checking),
            (.stopped, .idle),
            (.unknown, .idle),
            (.runningWithError, .warning),
            (.runningNoAdmin, .running),
            (.configError, .error),
            (.serverUnreachable, .error),
            (.adminAuthFailed, .error),
        ]
        for (state, expected) in expectations {
            #expect(FrpHealthMapper.health(for: state) == expected, "状态 \(state) 应映射为 \(expected)")
        }
    }

    @Test("面板可见轮询：健康稳态退避到 4s，异常或变化时保持 2s")
    func visiblePollingBackoff() {
        #expect(FrpMonitor.visiblePollInterval(state: .runningOK, stablePolls: 0) == 2.0)
        #expect(FrpMonitor.visiblePollInterval(state: .runningOK, stablePolls: 1) == 2.0)
        #expect(FrpMonitor.visiblePollInterval(state: .runningOK, stablePolls: 2) == 4.0)
        #expect(FrpMonitor.visiblePollInterval(state: .runningWithError, stablePolls: 5) == 2.0)
        #expect(FrpMonitor.visiblePollInterval(state: .starting, stablePolls: 5) == 2.0)
        #expect(FrpMonitor.visiblePollInterval(state: .serverUnreachable, stablePolls: 5) == 2.0)
    }

    @Test("后台轮询：健康 60s、停止 120s、降级 15s，低电量模式翻倍")
    func backgroundPollingIntervals() {
        #expect(FrpMonitor.backgroundPollInterval(state: .runningOK, lowPowerMode: false) == 60.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .runningNoAdmin, lowPowerMode: false) == 60.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .stopped, lowPowerMode: false) == 120.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .configError, lowPowerMode: false) == 120.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .runningWithError, lowPowerMode: false) == 15.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .serverUnreachable, lowPowerMode: false) == 15.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .adminAuthFailed, lowPowerMode: false) == 15.0)
        // 低电量模式：健康/停止/降级全部翻倍，进一步减少后台唤醒
        #expect(FrpMonitor.backgroundPollInterval(state: .runningOK, lowPowerMode: true) == 120.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .stopped, lowPowerMode: true) == 240.0)
        #expect(FrpMonitor.backgroundPollInterval(state: .runningWithError, lowPowerMode: true) == 30.0)
    }

    @Test("模块启停订阅系统事件并在 stop 时处理 frpc 退出")
    func lifecycleAndSystemEvents() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-frp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModuleConfigStore(moduleID: "frpbar", directoryURL: dir)
        var cfg = FrpBarStoredConfig()
        cfg.configPath = dir.appendingPathComponent("nonexistent.toml").path
        #expect(store.save(cfg))

        let bus = SystemEventBus(startMonitoring: false)
        let context = makeContext(dir: dir, bus: bus)
        let monitor = FrpMonitor(storedConfig: cfg, configStore: store)
        let module = FrpBarToolModule(context: context, monitor: monitor, store: store)

        try await module.start(context: context)
        #expect(bus.subscriberCount == 1)
        #expect(module.health == .error) // 配置文件不存在 → configError → .error

        bus.publish(.wake)
        bus.publish(.networkRestored)
        bus.publish(.locationChanged("Home"))

        module.stop(reason: .disabled)
        #expect(bus.subscriberCount == 0)
        #expect(module.health == .disabled)
        #expect(module.statusSummary == "已关闭")
    }
}
