import Testing
import Foundation
@testable import ProxyBridgeModule

/// stderr/exitCode 分类（U09/U10）与远端探测解析。
@Suite("SSHErrorClassifierTests")
final class SSHErrorClassifierTests {

    // MARK: U09：Permission denied → authRequired 且停止无意义重连

    @Test func testU09PermissionDeniedIsAuthRequired() {
        let c = SSHErrorClassifier.classify(
            exitCode: 255,
            stderr: "sunyun@10.11.154.192: Permission denied (publickey)."
        )
        guard case .authRequired(let detail) = c else {
            return #expect(Bool(false), Comment(rawValue: "应为 authRequired，实际 \(c)"))
        }
        #expect(detail.contains("认证"))
    }

    @Test func testUnknownHostKeyIsTofuEligibleAuthRequired() {
        let c = SSHErrorClassifier.classify(
            exitCode: 255,
            stderr: "Host key verification failed."
        )
        // P0 起未知主机细分为 hostKeyUnknown（应用内 TOFU 引导可用），
        // 状态机相仍为 authRequired（终态，等用户动作）
        guard case .hostKeyUnknown(let detail) = c else {
            return #expect(Bool(false), Comment(rawValue: "应为 hostKeyUnknown，实际 \(c)"))
        }
        #expect(detail.contains("known_hosts") || detail.contains("指纹"))
        let (phase, _) = SSHErrorClassifier.phaseAndDetail(for: c)
        #expect(phase == .authRequired)
    }

    // MARK: U10：remote port forwarding failed → error

    @Test func testU10ForwardFailureIsError() {
        let c = SSHErrorClassifier.classify(
            exitCode: 255,
            stderr: "Warning: remote port forwarding failed for listen port 7890"
        )
        guard case .error(let detail, let kind) = c else {
            return #expect(Bool(false), Comment(rawValue: "应为 error，实际 \(c)"))
        }
        #expect(detail.contains("端口") || detail.contains("转发"))
        // 结构化分类：转发绑定失败进限时冲突窗口，不走普通退避重试
        #expect(kind == .remoteBindConflict)
    }

    @Test func testAdministrativelyProhibitedIsError() {
        let c = SSHErrorClassifier.classify(exitCode: 255, stderr: "channel: administratively prohibited")
        guard case .error = c else { return #expect(Bool(false), Comment(rawValue: "应为 error，实际 \(c)")) }
    }

    @Test func testNetworkFailuresAreError() {
        for stderr in [
            "ssh: connect to host 10.11.154.192 port 20064: Connection timed out",
            "ssh: Could not resolve hostname bad.example.com: Name or service not known",
            "ssh: connect to host 127.0.0.1 port 1: Connection refused",
            "ssh: connect to host 10.9.9.9 port 22: No route to host",
        ] {
            let c = SSHErrorClassifier.classify(exitCode: 255, stderr: stderr)
            guard case .error = c else { return #expect(Bool(false), Comment(rawValue: "「\(stderr)」应为 error，实际 \(c)")) }
        }
    }

    @Test func testAgentRelatedAuthFailures() {
        let tooMany = SSHErrorClassifier.classify(exitCode: 255, stderr: "Too many authentication failures")
        guard case .authRequired = tooMany else { return #expect(Bool(false), Comment(rawValue: "实际 \(tooMany)")) }
        let none = SSHErrorClassifier.classify(exitCode: 255, stderr: "no supported authentication methods left to try")
        guard case .authRequired = none else { return #expect(Bool(false), Comment(rawValue: "实际 \(none)")) }
    }

    @Test func testUnknownFailureIsGeneric() {
        let c = SSHErrorClassifier.classify(exitCode: 74, stderr: "")
        guard case .genericFailure(let code) = c else { return #expect(Bool(false), Comment(rawValue: "实际 \(c)")) }
        #expect(code == 74)
    }

    @Test func testPhaseMapping() {
        let auth = SSHErrorClassifier.phaseAndDetail(for: .authRequired(detail: "x"))
        #expect(auth.phase == .authRequired)
        let err = SSHErrorClassifier.phaseAndDetail(for: .error(detail: "y", kind: .permanent))
        #expect(err.phase == .error)
        let generic = SSHErrorClassifier.phaseAndDetail(for: .genericFailure(exitCode: 9))
        #expect(generic.phase == .error)
        #expect(generic.detail.contains("9"))
    }

    // MARK: 远端探测解析

    @Test func testRemoteParseVerified() {
        #expect(SSHRemoteProbe.parse(exitCode: 0, stdout: "200", stderr: "") == .verified(statusCode: 200))
        #expect(SSHRemoteProbe.parse(exitCode: 0, stdout: "204\n", stderr: "") == .verified(statusCode: 204))
        #expect(SSHRemoteProbe.parse(exitCode: 0, stdout: "401", stderr: "") == .verified(statusCode: 401), Comment(rawValue: "未认证的 API models 请求返回 401 仍证明 HTTPS 代理路径可达"))
    }

    /// U11 语义：远端 curl 未安装 → unknown（不得显示「全部正常」）。
    @Test func testRemoteParseCurlMissingIsUnknown() {
        let outcome = SSHRemoteProbe.parse(
            exitCode: 0,
            stdout: RemoteProbeCommand.noCurlMarker,
            stderr: ""
        )
        #expect(outcome == .remoteCurlMissing)
        #expect(!(outcome.isVerified))
    }

    @Test func testBusinessFailureClassificationDoesNotRebuildOnTargetHTTPStatus() {
        #expect(RemoteProbeOutcome.connectionFailure(reason: "curl exit 7").isHardBusinessFailure)
        #expect(!(RemoteProbeOutcome.notProxy(statusCode: 403).isHardBusinessFailure))
        #expect(!(RemoteProbeOutcome.unknown(reason: "timeout").isHardBusinessFailure))
        #expect(!(RemoteProbeOutcome.remoteCurlMissing.isHardBusinessFailure))
    }

    @Test func testRemoteParseSSHFailures() {
        let auth = SSHRemoteProbe.parse(exitCode: 255, stdout: "", stderr: "Permission denied (publickey).")
        guard case .authRequired = auth else { return #expect(Bool(false), Comment(rawValue: "实际 \(auth)")) }

        let refused = SSHRemoteProbe.parse(exitCode: 255, stdout: "", stderr: "Connection refused")
        guard case .connectionFailure = refused else { return #expect(Bool(false), Comment(rawValue: "实际 \(refused)")) }
    }

    @Test func testRemoteParseNonProxyStatus() {
        #expect(SSHRemoteProbe.parse(exitCode: 0, stdout: "502", stderr: "") == .notProxy(statusCode: 502))
    }

    @Test func testRemoteParseGarbageIsUnknown() {
        if case .unknown = SSHRemoteProbe.parse(exitCode: 0, stdout: "", stderr: "") {} else {
            #expect(Bool(false), Comment(rawValue: "空输出应为 unknown"))
        }
        if case .unknown = SSHRemoteProbe.parse(exitCode: 0, stdout: "garbage", stderr: "") {} else {
            #expect(Bool(false), Comment(rawValue: "垃圾输出应为 unknown"))
        }
    }
}
