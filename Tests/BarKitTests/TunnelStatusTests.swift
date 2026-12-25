import Testing
import Foundation
@testable import ProxyBridgeModule

/// 三态语义（nil ≠ true）与状态→展示映射（03-UI-SPEC §2.1）。
@Suite("TunnelStatusTests")
final class TunnelStatusTests {

    private let pid = UUID()

    private func snap(
        phase: TunnelPhase,
        local: Bool? = nil,
        sshRunning: Bool = false,
        remote: Bool? = nil
    ) -> TunnelSnapshot {
        TunnelSnapshot(
            profileId: pid,
            phase: phase,
            localProxyVerified: local,
            sshProcessRunning: sshRunning,
            remoteProbeVerified: remote,
            lastRemoteProbeAt: nil,
            humanReadableDetail: "测试"
        )
    }

    // MARK: nil ≠ true（验收红线）

    @Test func testNilIsNeverTreatedAsVerified() {
        pinChineseForTesting()
        let s = snap(phase: .connected, local: nil, sshRunning: true, remote: nil)
        #expect(!(s.isEndToEndVerified), Comment(rawValue: "remoteProbeVerified == nil 绝不能算端到端已验证"))
        #expect(snap(phase: .connected, sshRunning: true, remote: true).isEndToEndVerified)
        #expect(!(snap(phase: .connected, sshRunning: true, remote: false).isEndToEndVerified))
        #expect(!(snap(phase: .degraded, sshRunning: true, remote: true).isEndToEndVerified), Comment(rawValue: "非 connected 相不算端到端验证"))
    }

    // MARK: 主状态文案表

    @Test func testIdlePresentation() {
        pinChineseForTesting()
        let p = TunnelStatusPresentation.overall(for: snap(phase: .idle))
        #expect(p.title == "未连接")
        #expect(p.tone == .gray)
        #expect(p.detail == "点击连接以建立转发")
    }

    @Test func testCheckingAndConnectingAreBlue() {
        pinChineseForTesting()
        #expect(TunnelStatusPresentation.overall(for: snap(phase: .checking)).tone == .blue)
        #expect(TunnelStatusPresentation.overall(for: snap(phase: .checking)).title == "检查中")
        let connecting = TunnelStatusPresentation.overall(for: snap(phase: .connecting))
        #expect(connecting.title == "连接中")
        #expect(connecting.tone == .blue)
        let reconnecting = TunnelStatusPresentation.overall(for: snap(phase: .reconnecting))
        #expect(reconnecting.title == "重连中")
        #expect(reconnecting.tone == .blue)
    }

    @Test func testConnectedRequiresRemoteVerificationForGreen() {
        pinChineseForTesting()
        // SSH 存活 + 远端已验证 → 绿
        let green = TunnelStatusPresentation.overall(for: snap(phase: .connected, local: true, sshRunning: true, remote: true))
        #expect(green.title == "已连接")
        #expect(green.tone == .green)
        #expect(green.detail == "测试", Comment(rawValue: "状态卡保留协调器给出的实际模式与验活细节"))

        // SSH 存活但远端未验证 → 橙（部分可用），绝不显示全绿
        let orange = TunnelStatusPresentation.overall(for: snap(phase: .connected, local: true, sshRunning: true, remote: nil))
        #expect(orange.title == "部分可用")
        #expect(orange.tone == .orange)

        // 远端验证失败同样是橙
        let orangeFail = TunnelStatusPresentation.overall(for: snap(phase: .connected, sshRunning: true, remote: false))
        #expect(orangeFail.tone == .orange)
    }

    @Test func testDegradedLocalProxyDown() {
        pinChineseForTesting()
        let p = TunnelStatusPresentation.overall(for: snap(phase: .degraded, local: false, sshRunning: true))
        #expect(p.title == "代理异常")
        #expect(p.tone == .orange)
    }

    @Test func testAuthRequiredAndErrorAreRed() {
        pinChineseForTesting()
        let auth = TunnelStatusPresentation.overall(for: snap(phase: .authRequired))
        #expect(auth.tone == .red)
        #expect(auth.title == "需要处理")
        #expect(auth.detail == "测试", Comment(rawValue: "authRequired 应透传具体原因（快照 detail）"))

        let empty = TunnelStatusPresentation.overall(for: TunnelSnapshot(
            profileId: pid, phase: .authRequired, localProxyVerified: nil,
            sshProcessRunning: false, remoteProbeVerified: nil,
            lastRemoteProbeAt: nil, humanReadableDetail: ""
        ))
        #expect(empty.detail == "检查服务器指纹或 SSH 密钥", Comment(rawValue: "空 detail 回退通用提示"))

        let err = TunnelStatusPresentation.overall(for: snap(phase: .error))
        #expect(err.title == "连接失败")
        #expect(err.tone == .red)
    }

    @Test func testDisconnectingIsBlue() {
        pinChineseForTesting()
        #expect(TunnelStatusPresentation.overall(for: snap(phase: .disconnecting)).title == "断开中")
    }

    // MARK: 三层健康映射

    @Test func testHealthTriadForVerifiedConnection() {
        pinChineseForTesting()
        let triad = TunnelStatusPresentation.healthTriad(
            for: snap(phase: .connected, local: true, sshRunning: true, remote: true)
        )
        #expect(triad.local == .ok)
        #expect(triad.ssh == .ok)
        #expect(triad.remote == .ok)
    }

    @Test func testHealthTriadForIdle() {
        pinChineseForTesting()
        let triad = TunnelStatusPresentation.healthTriad(for: snap(phase: .idle))
        #expect(triad.local == .unknown, Comment(rawValue: "idle 时本地未验证（nil）→ unknown，不是 failed"))
        #expect(triad.ssh == .failed)
        #expect(triad.remote == .unknown)
    }

    @Test func testHealthTriadSSHProcessDiedWhileConnected() {
        pinChineseForTesting()
        let triad = TunnelStatusPresentation.healthTriad(
            for: snap(phase: .connected, local: true, sshRunning: false, remote: true)
        )
        #expect(triad.ssh == .failed, Comment(rawValue: "进程退出时 SSH 层必须显示失败"))
    }

    @Test func testHealthTriadLocalProxyFailedIsFailed() {
        pinChineseForTesting()
        let triad = TunnelStatusPresentation.healthTriad(
            for: snap(phase: .degraded, local: false, sshRunning: true, remote: nil)
        )
        #expect(triad.local == .failed)
        #expect(triad.remote == .unknown)
    }

    // MARK: 健康摘要（折叠规则：全过摘要 / 未验证如实 / 失败展开）

    @Test func testHealthSummaryAllPassIsGreenCountWithFreshVerification() {
        pinChineseForTesting()
        let now = Date()
        let summary = TunnelStatusPresentation.healthSummary(
            checks: [
                (title: "Mac 网络出口", display: .ok),
                (title: "SSH 隧道", display: .ok),
                (title: "远端 SOCKS5", display: .ok)
            ],
            lastVerifiedAt: now.addingTimeInterval(-10),
            now: now
        )
        #expect(summary.title == "3 项检查通过")
        #expect(summary.detail == "刚刚验证")
        #expect(summary.tone == .green)
        #expect(!(summary.shouldExpandDetails))
        #expect(summary.failedTitles.isEmpty)
    }

    @Test func testHealthSummaryKeepsUnverifiedHonestNeverMergedIntoPassed() {
        pinChineseForTesting()
        let summary = TunnelStatusPresentation.healthSummary(
            checks: [
                (title: "Mac 网络出口", display: .ok),
                (title: "SSH 隧道", display: .ok),
                (title: "远端 SOCKS5", display: .unknown)
            ]
        )
        #expect(summary.title == "2/3 项已验证", Comment(rawValue: "unknown 绝不能并入「通过」"))
        #expect(summary.detail == "1 项尚未验证（未验证 ≠ 可用）")
        #expect(summary.tone == .orange)
        #expect(!(summary.shouldExpandDetails))
    }

    @Test func testHealthSummaryFailureExpandsAndNamesFailedRows() {
        pinChineseForTesting()
        let summary = TunnelStatusPresentation.healthSummary(
            checks: [
                (title: "本地代理", display: .ok),
                (title: "SSH 隧道", display: .failed),
                (title: "远端代理", display: .failed),
                (title: "HTTP 兼容入口", display: .unknown)
            ]
        )
        #expect(summary.title == "2 项检查未通过")
        #expect(summary.tone == .red)
        #expect(summary.shouldExpandDetails, Comment(rawValue: "含失败必须置位自动展开"))
        #expect(summary.failedTitles == ["SSH 隧道", "远端代理"])
        #expect(summary.detail == "SSH 隧道、远端代理；另 1 项未验证")
    }

    @Test func testHealthSummaryVerificationAgeSteps() {
        pinChineseForTesting()
        let now = Date()
        #expect(TunnelStatusPresentation.healthSummary(
                checks: [(title: "SSH 隧道", display: .ok)],
                lastVerifiedAt: now.addingTimeInterval(-5 * 60),
                now: now
            ).detail == "5 分钟前验证")
        #expect(TunnelStatusPresentation.healthSummary(
                checks: [(title: "SSH 隧道", display: .ok)],
                lastVerifiedAt: nil,
                now: now
            ).detail == nil, Comment(rawValue: "没有验证时间就不硬造一条"))
        let old = TunnelStatusPresentation.healthSummary(
            checks: [(title: "SSH 隧道", display: .ok)],
            lastVerifiedAt: now.addingTimeInterval(-2 * 3600),
            now: now
        )
        #expect(old.detail != nil)
        #expect(old.detail != "刚刚验证", Comment(rawValue: "超过一小时回退绝对时间而非「刚刚」"))
    }

    @Test func testHealthSummaryAllUnknownCountsEverythingUnverified() {
        pinChineseForTesting()
        let summary = TunnelStatusPresentation.healthSummary(
            checks: [
                (title: "本地代理", display: .unknown),
                (title: "SSH 隧道", display: .unknown),
                (title: "远端代理", display: .unknown)
            ]
        )
        #expect(summary.title == "0/3 项已验证")
        #expect(summary.tone == .orange)
    }

    @Test func testHealthSummaryEmptyChecksIsGrayPlaceholder() {
        pinChineseForTesting()
        let summary = TunnelStatusPresentation.healthSummary(checks: [])
        #expect(summary.title == "暂无检查结果")
        #expect(summary.tone == .gray)
        #expect(!(summary.shouldExpandDetails))
    }

    // MARK: Idle 快照初值

    @Test func testIdleSnapshotDefaults() {
        pinChineseForTesting()
        let s = TunnelSnapshot.idle(pid)
        #expect(s.localProxyVerified == nil)
        #expect(s.remoteProbeVerified == nil)
        #expect(!(s.sshProcessRunning))
        #expect(s.lastRemoteProbeAt == nil)
        #expect(s.phase == .idle)
    }

    // MARK: 自愈决策展示

    private func recovery(
        state: TunnelRecoveryState,
        action: TunnelRecoveryAction = .rebuildTunnel,
        failures: Int = 3,
        remaining: Int = 1,
        next: Date? = nil
    ) -> TunnelRecoveryDecision {
        TunnelRecoveryDecision(
            scope: .remotePath,
            action: action,
            state: state,
            reason: "远端代理请求失败",
            decidedAt: Date(timeIntervalSince1970: 0),
            nextActionAt: next,
            consecutiveFailures: failures,
            remainingRecoveries: remaining
        )
    }

    @Test func testScheduledRecoveryDecisionPresentation() {
        pinChineseForTesting()
        let now = Date()
        var snapshot = snap(phase: .reconnecting, sshRunning: false)
        snapshot.lastRecoveryDecision = recovery(
            state: .scheduled,
            next: now.addingTimeInterval(3)
        )
        let presentation = TunnelStatusPresentation.recoveryDecision(for: snapshot, now: now)
        #expect(presentation?.title == "自愈决策")
        #expect(presentation?.display == .unknown)
        #expect(presentation?.detail.contains("远端业务通路") ?? false)
        #expect(presentation?.detail.contains("3 秒后执行") ?? false)
        #expect(presentation?.detail.contains("剩余重建预算 1 次") ?? false)
    }

    @Test func testRecoveryDecisionStateMapsToHealthDisplay() {
        pinChineseForTesting()
        var recovered = snap(phase: .connected, local: true, sshRunning: true, remote: true)
        recovered.lastRecoveryDecision = recovery(state: .succeeded, failures: 0, remaining: 1)
        #expect(TunnelStatusPresentation.recoveryDecision(for: recovered)?.display == .ok)

        var executed = snap(phase: .connecting, sshRunning: false)
        executed.lastRecoveryDecision = recovery(state: .executed, next: nil)
        #expect(TunnelStatusPresentation.recoveryDecision(for: executed)?.display == .unknown)

        var exhausted = snap(phase: .degraded, sshRunning: true)
        exhausted.lastRecoveryDecision = recovery(
            state: .budgetExhausted,
            action: .probeOnly,
            remaining: 0
        )
        #expect(TunnelStatusPresentation.recoveryDecision(for: exhausted)?.display == .failed)
    }

    @Test func testSnapshotWithoutRecoveryDecisionHasNoRow() {
        #expect(TunnelStatusPresentation.recoveryDecision(for: snap(phase: .degraded, sshRunning: true)) == nil)
    }

    /// UI 时间线只保留短环形历史，避免长期故障刷爆菜单栏状态。
    @Test func testRecoveryHistoryKeepsBoundedNewestDecisions() {
        let pid = UUID()
        var snapshot = TunnelSnapshot.idle(pid)
        for index in 0..<8 {
            snapshot.appendRecoveryDecision(recovery(
                state: index % 2 == 0 ? .scheduled : .executed,
                failures: index
            ))
        }
        #expect(snapshot.recoveryHistory.count == 6)
        #expect(snapshot.recoveryHistory.first?.consecutiveFailures == 2)
        #expect(snapshot.recoveryHistory.last?.consecutiveFailures == 7)
        #expect(snapshot.lastRecoveryDecision?.consecutiveFailures == 7)
    }
}
