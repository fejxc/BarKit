import Testing
import Foundation
@testable import ProxyBridgeModule

/// 出口 IP 探测节流：系统配置抖动引发的连续重扫复用窗口内结果，手动刷新强制重测。
@MainActor
@Suite("LocalProxyDetector 出口探测节流")
final class LocalProxyDetectorTests {
    private final class Provider: SystemProxyProviding, @unchecked Sendable {
        var snapshot = SystemProxySnapshot(http: .init(host: "127.0.0.1", port: 7890))
        func readProxies() -> SystemProxySnapshot { snapshot }
    }

    private final class Prober: ProxyProbeExecuting, @unchecked Sendable {
        func probe(host: String, port: Int, protocol: ProxyProtocol, credentials: ProxyCredentials?) async -> ProbeOutcome {
            .verified(statusCode: 200)
        }
    }

    private final class Monitor: SystemProxyChangeMonitoring {
        var onChange: (@MainActor () -> Void)?
        func start() -> Bool { true }
        func stop() {}
    }

    private final class Environment: ProxyEnvironmentProviding, @unchecked Sendable {
        func readEnvironment() -> [String: String] { [:] }
    }

    private final class CountingEgressProber: EgressIPProbing, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calls: Int {
            lock.lock(); defer { lock.unlock() }
            return count
        }
        func probe(host: String, port: Int, protocol: ProxyProtocol) async -> String? {
            lock.lock(); count += 1; lock.unlock()
            return "203.0.113.7"
        }
    }

    private final class ScanTracker {
        var lastState: ProxyDetectionState?
    }

    private func makeDetector(provider: Provider, egress: CountingEgressProber) -> (LocalProxyDetector, ScanTracker) {
        let detector = LocalProxyDetector(
            provider: provider,
            prober: Prober(),
            monitor: Monitor(),
            environmentProvider: Environment(),
            egressProber: egress
        )
        detector.debounceSeconds = 0.01
        detector.egressProbeMinInterval = 60
        let tracker = ScanTracker()
        detector.onStateChange = { state in tracker.lastState = state }
        return (detector, tracker)
    }

    /// 等到一次完整扫描结束（扫描只通过 isScanning=false 的快照表示完成）。
    private func waitForScanEnd(_ tracker: ScanTracker, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = tracker.lastState, !state.isScanning { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func triggerAndWait(_ detector: LocalProxyDetector, _ tracker: ScanTracker, manual: Bool) async {
        tracker.lastState = nil
        if manual {
            detector.detect()
        } else {
            detector.scheduleDebouncedScan()
        }
        await waitForScanEnd(tracker)
    }

    @Test func debouncedScansReuseEgressWithinWindowAndManualDetectForces() async {
        let egress = CountingEgressProber()
        let provider = Provider()
        let (detector, tracker) = makeDetector(provider: provider, egress: egress)

        await triggerAndWait(detector, tracker, manual: false)
        #expect(egress.calls == 1, Comment(rawValue: "首次系统变化扫描探测一次出口 IP"))

        await triggerAndWait(detector, tracker, manual: false)
        #expect(egress.calls == 1, Comment(rawValue: "同一端点在节流窗口内复用结果，不重复探测"))

        await triggerAndWait(detector, tracker, manual: true)
        #expect(egress.calls == 2, Comment(rawValue: "手动刷新强制重新探测出口 IP"))
    }

    @Test func endpointChangeBypassesThrottle() async {
        let egress = CountingEgressProber()
        let provider = Provider()
        let (detector, tracker) = makeDetector(provider: provider, egress: egress)

        await triggerAndWait(detector, tracker, manual: false)
        #expect(egress.calls == 1)

        provider.snapshot = SystemProxySnapshot(http: .init(host: "127.0.0.1", port: 7891))
        await triggerAndWait(detector, tracker, manual: false)
        #expect(egress.calls == 2, Comment(rawValue: "端点变化后不沿用旧端点的出口结果"))
    }
}
