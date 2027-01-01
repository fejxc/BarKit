import CoreKit
import Foundation
import ModuleAPI
import SwiftUI
import Testing

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@MainActor
private final class StubModule: ToolModule {
    let id: String
    let displayName: String
    let symbolName: String = "circle"
    let health: ModuleHealth
    let statusSummary: String = "stub"
    let isRunning: Bool = false
    var startCount = 0
    var stopCount = 0

    init(id: String, health: ModuleHealth) {
        self.id = id
        self.displayName = id
        self.health = health
    }

    func start(context: CoreContext) async throws { startCount += 1 }
    func stop(reason: ModuleStopReason) { stopCount += 1 }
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

    // MARK: - 最小权限作用域与取消域

    @Test("CoreContext 按 moduleID 隔离配置、数据、日志与 Keychain 服务")
    func coreContextScopedCapabilities() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("barkit-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ctx = CoreContext(
            logStore: LogStore(persistToDisk: false),
            modulesDirectory: root.appendingPathComponent("modules", isDirectory: true),
            logsDirectory: root.appendingPathComponent("logs", isDirectory: true)
        )
        let a = ctx.configStore(for: "alpha")
        let b = ctx.configStore(for: "beta")
        #expect(a.fileURL.lastPathComponent == "alpha.json")
        #expect(b.fileURL.lastPathComponent == "beta.json")
        #expect(a.fileURL != b.fileURL)
        #expect(ctx.dataDirectory(for: "alpha").lastPathComponent == "alpha")
        #expect(ctx.dataDirectory(for: "alpha") != ctx.dataDirectory(for: "beta"))
        #expect(ctx.logsDirectory(for: "alpha").lastPathComponent == "alpha")

        let scope1 = ctx.cancellationScope(for: "alpha")
        let scope2 = ctx.cancellationScope(for: "beta")
        #expect(scope1 !== scope2)
        #expect(ctx.cancellationScope(for: "alpha") === scope1)
    }

    @Test("配置 schema 版本、写前备份与回滚")
    func configSchemaBackupAndRollback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barkit-schema-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModuleConfigStore(moduleID: "demo", directoryURL: dir)

        try store.writeJSON(["name": "v1"])
        #expect(store.schemaVersion == ModuleConfigStore.currentSchemaVersion)
        try store.writeJSON(["name": "v2"])
        #expect(store.readJSON()?["name"] as? String == "v2")
        #expect(store.restoreBackup())
        #expect(store.readJSON()?["name"] as? String == "v1")

        // 高于当前版本的配置拒绝降级解码，避免新旧版本互相损坏
        let future = "{\"name\":\"future\",\"_schemaVersion\":\(ModuleConfigStore.currentSchemaVersion + 5)}"
        try Data(future.utf8).write(to: store.fileURL, options: .atomic)
        #expect(store.load(PartialConfig.self, default: PartialConfig(name: "fallback", enabled: false)).name == "fallback")
    }

    @Test("子进程等待轮询间隔退避并封顶")
    func processRunLimitPollDelayBacksOff() {
        // 2ms → 4 → 8 → 16 → 32 → 50ms 上限；负数与超大 attempt 都安全夹取
        #expect(ProcessRunLimit.pollDelay(attempt: 0) == 0.002)
        #expect(ProcessRunLimit.pollDelay(attempt: 1) == 0.004)
        #expect(ProcessRunLimit.pollDelay(attempt: 4) == 0.032)
        #expect(ProcessRunLimit.pollDelay(attempt: 5) == 0.05)
        #expect(ProcessRunLimit.pollDelay(attempt: 64) == 0.05)
        #expect(ProcessRunLimit.pollDelay(attempt: -3) == 0.002)
    }

    @Test("子进程等待具备超时保护")
    func processRunLimitTerminatesHangingChild() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["30"]
        guard (try? proc.run()) != nil else { return }
        #expect(!ProcessRunLimit.wait(proc, timeout: 0.2))
        #expect(!proc.isRunning)
    }

    @Test("子进程输出收集：并发排空大输出不阻塞，超时及时终止")
    func processRunLimitCollectsAndTimesOut() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "yes 0123456789 | head -c 200000"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        guard (try? proc.run()) != nil else { return }
        let result = ProcessRunLimit.collect(proc, stdout: pipe, timeout: 5)
        #expect(result.completed)
        #expect(result.stdout.count == 200_000)
        #expect(proc.terminationStatus == 0)

        let streams = Process()
        streams.executableURL = URL(fileURLWithPath: "/bin/sh")
        streams.arguments = ["-c", "printf out; printf err >&2"]
        let outPipe = Pipe(), errPipe = Pipe()
        streams.standardOutput = outPipe
        streams.standardError = errPipe
        guard (try? streams.run()) != nil else { return }
        let captured = ProcessRunLimit.collect(streams, stdout: outPipe, stderr: errPipe, timeout: 5)
        #expect(captured.completed)
        #expect(String(decoding: captured.stdout, as: UTF8.self) == "out")
        #expect(String(decoding: captured.stderr, as: UTF8.self) == "err")

        let hang = Process()
        hang.executableURL = URL(fileURLWithPath: "/bin/sh")
        hang.arguments = ["-c", "exec sleep 30"]
        let hangPipe = Pipe()
        hang.standardOutput = hangPipe
        guard (try? hang.run()) != nil else { return }
        let start = Date()
        let timedOut = ProcessRunLimit.collect(hang, stdout: hangPipe, timeout: 0.3)
        #expect(!timedOut.completed)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(!hang.isRunning)
    }

    @Test("模块取消域统一取消任务并执行清理闭包")
    func cancellationScopeCancelsRegisteredWork() async {
        let scope = ModuleCancellationScope()
        let handlerCalls = LockedCounter()
        scope.addCancelHandler { handlerCalls.increment() }
        let task = Task.detached {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return
        }
        scope.add(task)
        scope.cancelAll()
        #expect(handlerCalls.value == 1)
        #expect(task.isCancelled)
        scope.cancelAll()
        #expect(handlerCalls.value == 1)
    }
}
