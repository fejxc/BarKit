import CoreKit
import Foundation
import ModuleAPI
import SwiftUI
import Testing

@MainActor
private final class StubModule: ToolModule {
    let id: String
    let displayName: String
    let symbolName: String = "circle"
    let health: ModuleHealth
    let statusSummary: String = "stub"
    var startCount = 0
    var stopCount = 0

    init(id: String, health: ModuleHealth) {
        self.id = id
        self.displayName = id
        self.health = health
    }

    func start(context: CoreContext) { startCount += 1 }
    func stop() { stopCount += 1 }
    func onSystemEvent(_ event: SystemEvent) {}
    func makeOverviewRow() -> AnyView { AnyView(EmptyView()) }
    func makePanelView() -> AnyView { AnyView(EmptyView()) }
    func makeSettingsView() -> AnyView { AnyView(EmptyView()) }
}

private struct PartialConfig: Codable, Equatable {
    var name: String
    var enabled: Bool
    init(name: String, enabled: Bool) {
        self.name = name
        self.enabled = enabled
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "default"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

@MainActor
@Suite("CoreKit 与模块协议")
struct CoreKitTests {
    // MARK: - ModuleHealth 聚合优先级

    @Test("ModuleHealth 严格递增且聚合取最高等级")
    func moduleHealthOrderingAndAggregation() {
        #expect(ModuleHealth.disabled < .idle)
        #expect(ModuleHealth.idle < .running)
        #expect(ModuleHealth.running < .checking)
        #expect(ModuleHealth.checking < .warning)
        #expect(ModuleHealth.warning < .error)

        #expect(ModuleHealth.aggregate([]) == .idle)
        let modules: [any ToolModule] = [
            StubModule(id: "a", health: .idle),
            StubModule(id: "b", health: .warning),
            StubModule(id: "c", health: .running),
        ]
        #expect(ModuleHealth.aggregate(modules) == .warning)
        #expect(modules.map(\.health).max() == .warning)
    }

    // MARK: - SingleInstanceGuard

    @Test("单实例锁阻止同锁文件二次获取，释放后可重新获取")
    func singleInstanceGuardLock() {
        let path = NSTemporaryDirectory() + "barkit-test-\(UUID().uuidString).lock"
        defer {
            SingleInstanceGuard.release()
            try? FileManager.default.removeItem(atPath: path)
        }
        #expect(SingleInstanceGuard.acquire(lockFilePath: path))
        #expect(!SingleInstanceGuard.acquire(lockFilePath: path))
        SingleInstanceGuard.release()
        #expect(SingleInstanceGuard.acquire(lockFilePath: path))
    }

    // MARK: - ModuleConfigStore

    @Test("配置读写、缺字段兼容与损坏 JSON 回落")
    func moduleConfigStoreReadWriteAndMissingFields() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("barkit-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ModuleConfigStore(moduleID: "demo", directoryURL: dir)
        #expect(store.fileURL.lastPathComponent == "demo.json")
        #expect(!store.exists)

        #expect(store.save(PartialConfig(name: "hello", enabled: false)))
        #expect(store.exists)
        #expect(store.load(PartialConfig.self, default: PartialConfig(name: "x", enabled: true))
                == PartialConfig(name: "hello", enabled: false))

        try store.writeJSON(["name": "only-name"])
        #expect(store.load(PartialConfig.self, default: PartialConfig(name: "x", enabled: true))
                == PartialConfig(name: "only-name", enabled: true))

        try Data("not-json".utf8).write(to: store.fileURL)
        #expect(store.load(PartialConfig.self, default: PartialConfig(name: "fallback", enabled: false)).name == "fallback")
    }

    // MARK: - SystemEventBus

    @Test("多订阅者广播与自定义 locationChanged 事件")
    func systemEventBusMultiSubscriberAndLocationChanged() {
        let bus = SystemEventBus(startMonitoring: false)
        var first: [SystemEvent] = []
        var second: [SystemEvent] = []
        let owner = NSObject()
        let token1 = bus.subscribe(owner: owner) { first.append($0) }
        bus.subscribe(owner: owner) { second.append($0) }

        bus.publish(.wake)
        bus.publish(.locationChanged("Home"))
        #expect(first == [.wake, .locationChanged("Home")])
        #expect(second == [.wake, .locationChanged("Home")])

        bus.unsubscribe(token1)
        bus.publish(.networkRestored)
        #expect(first.count == 2)
        #expect(second == [.wake, .locationChanged("Home"), .networkRestored])
    }

    @Test("订阅者释放后自动清理")
    func systemEventBusWeakOwnerCleanup() {
        let bus = SystemEventBus(startMonitoring: false)
        var received = 0
        do {
            let owner = NSObject()
            bus.subscribe(owner: owner) { _ in received += 1 }
            #expect(bus.subscriberCount == 1)
        }
        #expect(bus.subscriberCount == 0)
        bus.publish(.sleep)
        #expect(received == 0)
    }
}
