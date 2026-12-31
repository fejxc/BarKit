import Testing
import Foundation
@testable import ProxyBridgeModule

/// 端点解析优先级（U05）：手动指定 > 已验证自动候选 > 未发现。
@Suite("EndpointResolverTests")
final class EndpointResolverTests {

    private func profile(mode: ProxySelectionMode = .automatic,
                         manual: LocalProxyEndpoint? = nil,
                         preferred: ProxyProtocol = .http) -> ServerProfile {
        ServerProfile(
            name: "t", host: "h.example.com", sshPort: 22, username: "u",
            remotePort: 7890, proxySelectionMode: mode,
            manualEndpoint: manual, preferredProtocol: preferred
        )
    }

    private var detectedState: ProxyDetectionState {
        var state = ProxyDetectionState()
        state.candidates = [
            ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP),
                capability: .verified
            ),
            ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .socks5, origin: .systemSOCKS),
                capability: .verified
            ),
        ]
        return state
    }

    @Test func testManualOverridesAutoDetection() {
        let manual = LocalProxyEndpoint(host: "127.0.0.1", port: 1080, protocol: .socks5, origin: .manual)
        let resolved = EndpointResolver.resolve(profile: profile(mode: .manual, manual: manual), detection: detectedState)
        #expect(resolved == .manual(manual), Comment(rawValue: "手动指定优先（U05）"))
    }

    @Test func testManualModeWithoutEndpointIsExplicitNone() {
        let resolved = EndpointResolver.resolve(profile: profile(mode: .manual, manual: nil), detection: detectedState)
        guard case .none(let reason) = resolved else {
            return #expect(Bool(false), Comment(rawValue: "应为 none，实际 \(resolved)"))
        }
        #expect(reason.contains("手动"))
    }

    @Test func testAutoPicksVerifiedEndpoint() {
        let resolved = EndpointResolver.resolve(profile: profile(), detection: detectedState)
        guard case .auto(let ep) = resolved else {
            return #expect(Bool(false), Comment(rawValue: "应为 auto，实际 \(resolved)"))
        }
        #expect(ep.port == 7897)
        #expect(ep.protocol == .http, Comment(rawValue: "默认首选 HTTP"))
    }

    @Test func testAutoRespectsPreferredProtocol() {
        let resolved = EndpointResolver.resolve(
            profile: profile(preferred: .socks5),
            detection: detectedState
        )
        guard case .auto(let ep) = resolved else {
            return #expect(Bool(false), Comment(rawValue: "应为 auto，实际 \(resolved)"))
        }
        #expect(ep.protocol == .socks5)
    }

    /// 未验证候选作为回退返回——连接时由协调器 curl 实测定生死（修复缓存假阴性）。
    @Test func testAutoWithOnlyUnverifiedCandidatesFallsBackForLiveProbe() {
        var state = detectedState
        state.candidates = state.candidates.map { ProxyCandidate(endpoint: $0.endpoint, capability: .failed) }
        let resolved = EndpointResolver.resolve(profile: profile(), detection: state)
        guard case .auto(let ep) = resolved else {
            return #expect(Bool(false), Comment(rawValue: "应有回退候选，实际 \(resolved)"))
        }
        #expect(ep.port == 7897, Comment(rawValue: "回退候选是回环端点，可用性由连接时实测决定"))
    }

    @Test func testAutoFallbackSkipsNonLoopbackCandidates() {
        var state = ProxyDetectionState()
        state.candidates = [
            ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "10.0.0.2", port: 3128, protocol: .http, origin: .systemHTTP),
                capability: .untested
            ),
        ]
        let resolved = EndpointResolver.resolve(profile: profile(), detection: state)
        guard case .none = resolved else {
            return #expect(Bool(false), Comment(rawValue: "非回环候选不得回退，实际 \(resolved)"))
        }
    }

    @Test func testNoCandidatesExplainsNotFound() {
        let resolved = EndpointResolver.resolve(profile: profile(), detection: ProxyDetectionState())
        guard case .none(let reason) = resolved else {
            return #expect(Bool(false), Comment(rawValue: "应为 none，实际 \(resolved)"))
        }
        #expect(reason.contains("未发现"))
    }

    @Test func testDescribeStrings() {
        let manual = LocalProxyEndpoint(host: "127.0.0.1", port: 1080, protocol: .socks5, origin: .manual)
        #expect(EndpointResolver.describe(.manual(manual), preferred: .http).contains("手动指定"))
        #expect(EndpointResolver.describe(.manual(manual), preferred: .http).contains("SOCKS5"))
        if case .auto(let ep) = EndpointResolver.resolve(profile: profile(), detection: detectedState) {
            #expect(EndpointResolver.describe(.auto(ep), preferred: .http).contains("自动检测"))
        }
        if case .none(let reason) = EndpointResolver.resolve(profile: profile(), detection: ProxyDetectionState()) {
            #expect(EndpointResolver.describe(.none(reason: reason), preferred: .http) == reason)
        }
    }
}
