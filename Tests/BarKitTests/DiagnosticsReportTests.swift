import Testing
import Foundation
@testable import ProxyBridgeModule

/// 诊断包：markdown 装配与磁盘日志尾段读取（脱敏边界）。
@Suite("DiagnosticsReportTests")
final class DiagnosticsReportTests {

    private func makeContent(
        servers: [DiagnosticsReport.ServerInfo] = [DiagnosticsReport.ServerInfo(name: "hz", mode: "自动（推荐）", status: "已连接")],
        activeSummary: String? = "3/3 项已验证 · 刚刚验证",
        sessionLogs: String = "",
        diskTail: String? = nil
    ) -> DiagnosticsReport.Content {
        DiagnosticsReport.Content(
            appVersion: "1.8.1 (23)",
            systemVersion: "macOS Version 14.1 (Build 23B74)",
            servers: servers,
            activeSummary: activeSummary,
            sessionLogs: sessionLogs,
            diskLogPathLabel: diskTail == nil ? nil : "~/Library/Logs/ProxyBridge/app.log",
            diskLogTail: diskTail,
            diskLogTruncated: false
        )
    }

    @Test func testMarkdownContainsEnvironmentServersAndSummary() {
        let report = DiagnosticsReport.markdown(makeContent(), now: Date(timeIntervalSince1970: 0))
        #expect(report.contains("应用版本：1.8.1 (23)"), Comment(rawValue: "环境段必须含应用版本"))
        #expect(report.contains("macOS Version 14.1"), Comment(rawValue: "环境段必须含系统版本"))
        #expect(report.contains("「hz」") && report.contains("自动（推荐）"), Comment(rawValue: "服务器段必须含名称与模式"))
        #expect(report.contains("3/3 项已验证"), Comment(rawValue: "健康摘要必须入报告"))
        #expect(report.contains("github.com/fejxc/ProxyBridge/issues"), Comment(rawValue: "报告必须指向 issue 入口"))
    }

    @Test func testMarkdownEmbedsSessionLogsAndDiskTail() {
        let report = DiagnosticsReport.markdown(
            makeContent(sessionLogs: "12:00:00 [信息] 启动", diskTail: "disk-tail-line")
        )
        #expect(report.contains("12:00:00 [信息] 启动"))
        #expect(report.contains("disk-tail-line"))
        #expect(report.contains("app.log"), Comment(rawValue: "磁盘日志段落必须标注来源路径"))
    }

    @Test func testMarkdownEmptyStates() {
        let report = DiagnosticsReport.markdown(
            makeContent(servers: [], activeSummary: nil, sessionLogs: "", diskTail: nil)
        )
        #expect(report.contains("尚未配置服务器"))
        #expect(report.contains("（本次会话无日志）"))
        #expect(!(report.contains("## 磁盘日志末段")), Comment(rawValue: "无磁盘日志路径时不出现该段"))
    }

    @Test func testDiskLogTailReadsLastLinesAndRedacts() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diag-\(UUID().uuidString).log")
        var body = ""
        for i in 0..<200 { body += "line-\(i) token=abcdefgh12345678\n" }
        body += "connect 10.11.154.192\n"
        try body.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let tail = DiagnosticsReport.diskLogTail(url: url, maxLines: 50)
        #expect(tail != nil, Comment(rawValue: "应能读到磁盘日志尾段"))
        guard let tail else { return }
        let lines = tail.text.split(separator: "\n")
        #expect(lines.count == 50, Comment(rawValue: "行数上限收敛"))
        #expect(lines.last == "connect [IP]", Comment(rawValue: "末行保留且 IP 被遮挡"))
        #expect(tail.text.contains("token=[凭据]"), Comment(rawValue: "凭据形态必须被遮挡"))
        #expect(!(tail.text.contains("10.11.154.192")), Comment(rawValue: "原始 IP 不得出机"))
        #expect(tail.text.contains("line-199"), Comment(rawValue: "必须保留文件末尾"))
        #expect(tail.truncated, Comment(rawValue: "201 行 > maxLines 50，行数截断必须如实标注"))

        let full = DiagnosticsReport.diskLogTail(url: url, maxLines: 500)
        #expect(full?.truncated == false, Comment(rawValue: "maxLines 覆盖全部行时不标注截断"))
    }

    @Test func testDiskLogTailMarksTruncation() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diag-\(UUID().uuidString).log")
        var body = ""
        for i in 0..<100 { body += String(format: "L%03d\n", i) }
        try body.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        // 文件 500 字节；末 12 字节 = "097\nL098\nL099\n"，字节截断起点落在 L097 行中间。
        let tail = DiagnosticsReport.diskLogTail(url: url, maxLines: 1_000, maxBytes: 12)
        #expect(tail != nil)
        guard let tail else { return }
        #expect(tail.truncated, Comment(rawValue: "超过字节上限必须如实标注截断"))
        #expect(tail.text == "L098\nL099", Comment(rawValue: "残缺首行被丢弃，仅保留完整行"))
    }

    @Test func testDiskLogTailMissingFileReturnsNil() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diag-missing-\(UUID().uuidString).log")
        #expect(DiagnosticsReport.diskLogTail(url: url) == nil)
    }
}
