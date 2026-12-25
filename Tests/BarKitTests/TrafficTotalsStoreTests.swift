import Testing
import Foundation
@testable import ProxyBridgeModule

/// C1 流量按 profile 持久化：差值记账、会话分段、落盘回读与清账。
@MainActor
@Suite("TrafficTotalsStoreTests")
final class TrafficTotalsStoreTests {

    /// 每个测试自建临时目录（XCTestCase 的 setUp/tearDown 是 nonisolated，
    /// 不能碰 @MainActor 类的存储属性）。
    private func makeTempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("traffic-totals-\(UUID().uuidString)", isDirectory: true)
    }

    private func snapshot(_ id: UUID, _ session: UUID, up: UInt64, down: UInt64, running: Bool = true) -> TrafficSnapshot {
        var snap = TrafficSnapshot(profileID: id, sessionID: session)
        snap.uploadBytes = up
        snap.downloadBytes = down
        snap.isRunning = running
        return snap
    }

    @Test func testSameSessionAccumulatesDelta() {
        let store = TrafficTotalsStore()
        let id = UUID(), session = UUID()
        store.record(snapshot(id, session, up: 100, down: 0))
        store.record(snapshot(id, session, up: 350, down: 20))
        let totals = store.totals(for: id)
        #expect(totals.uploadBytes == 350)
        #expect(totals.downloadBytes == 20)
    }

    @Test func testNewSessionStartsFreshWithoutNegativeDoubleCount() {
        let store = TrafficTotalsStore()
        let id = UUID()
        let first = UUID(), second = UUID()
        store.record(snapshot(id, first, up: 1_000, down: 500))
        // 新会话从接近 0 的计数器重新起算：首个快照的字节全额计入
        store.record(snapshot(id, second, up: 30, down: 0))
        let totals = store.totals(for: id)
        #expect(totals.uploadBytes == 1_030)
        #expect(totals.downloadBytes == 500)
    }

    @Test func testCounterRewindCountsAsNewValue() {
        let store = TrafficTotalsStore()
        let id = UUID(), session = UUID()
        store.record(snapshot(id, session, up: 1_000, down: 0))
        store.record(snapshot(id, session, up: 10, down: 0))
        #expect(store.totals(for: id).uploadBytes == 1_010, Comment(rawValue: "回绕按新值整体计入，宁多勿丢"))
    }

    @Test func testNilSessionIDIgnored() {
        let store = TrafficTotalsStore()
        let id = UUID()
        store.record(snapshot(id, UUID(), up: 100, down: 100))
        // 无会话的快照（Relay 未启动等场景）不计入、不改变活跃时间
        var idle = TrafficSnapshot(profileID: id)
        idle.isRunning = false
        idle.uploadBytes = 500
        store.record(idle)
        let totals = store.totals(for: id)
        #expect(totals.uploadBytes == 100, Comment(rawValue: "无会话的快照不计入"))
        #expect(totals.downloadBytes == 100)
        #expect(totals.lastActiveAt != nil, Comment(rawValue: "活跃时间来自带会话的快照"))
    }

    @Test func testRemoveClearsMemoryAndDisk() {
        let id = UUID(), session = UUID()
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrafficTotalsStore(directoryURL: directory)
        store.record(snapshot(id, session, up: 100, down: 0))
        store.flush()
        #expect(store.hasData(for: id))
        store.remove(id)
        #expect(!(store.hasData(for: id)))

        let reloaded = TrafficTotalsStore(directoryURL: directory)
        #expect(!(reloaded.hasData(for: id)), Comment(rawValue: "删除后磁盘不再有该 profile 的记录"))
    }

    @Test func testFlushAndReloadRoundtrip() {
        let id = UUID(), session = UUID()
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrafficTotalsStore(directoryURL: directory)
        store.record(snapshot(id, session, up: 1_234, down: 5_678))
        store.flush()

        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(TrafficTotalsStore.fileName).path))
        let reloaded = TrafficTotalsStore(directoryURL: directory)
        let totals = reloaded.totals(for: id)
        #expect(totals.uploadBytes == 1_234)
        #expect(totals.downloadBytes == 5_678)
        #expect(totals.lastActiveAt != nil, Comment(rawValue: "最近活跃时间随累计持久化"))
    }

    @Test func testThrottleDelaysWriteUntilFlush() {
        let id = UUID(), session = UUID()
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrafficTotalsStore(directoryURL: directory)
        // 首次记录距上次 flush 超过节流间隔（distantPast）→ 记录内即落盘
        store.record(snapshot(id, session, up: 10, down: 0))
        #expect(TrafficTotalsStore(directoryURL: directory).totals(for: id).uploadBytes == 10)
        // 节流窗口内的后续记录只进内存，不主动落盘
        store.record(snapshot(id, session, up: 30, down: 0))
        #expect(TrafficTotalsStore(directoryURL: directory).totals(for: id).uploadBytes == 10, Comment(rawValue: "节流间隔内的新增量未落盘"))
        store.flush()
        #expect(TrafficTotalsStore(directoryURL: directory).totals(for: id).uploadBytes == 30, Comment(rawValue: "显式 flush 后增量落盘"))
    }
}
