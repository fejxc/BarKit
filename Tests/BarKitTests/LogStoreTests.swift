import Testing
import Foundation
@testable import ProxyBridgeModule

/// LogStore 容量/前缀/导出格式 与 AppSettingsStore 损坏回退。
@MainActor
@Suite("LogStoreTests")
final class LogStoreTests {

    @Test func testCapacityClampKeepsNewest() {
        let store = LogStore(persistToDisk: false)
        for i in 0..<(LogStore.capacity + 2) {
            store.append(raw: "event-\(i)", level: .info)
        }
        #expect(store.entries.count == LogStore.capacity, Comment(rawValue: "环形缓冲必须收敛在容量上限"))
        #expect(store.entries.first?.message == "event-2", Comment(rawValue: "最旧的 2 条被裁剪"))
        #expect(store.entries.last?.message == "event-\(LogStore.capacity + 1)", Comment(rawValue: "最新一条保留"))
    }

    @Test func testSanitizationPreservesNormalText() {
        let store = LogStore(persistToDisk: false)
        store.append(raw: "hello \u{1B}[31mworld\u{1B}[0m ~/.ssh/id_rsa", level: .info)
        let entry = store.entries.last
        #expect(entry?.message.hasPrefix("hello world ") == true, Comment(rawValue: "日志保留普通文本"))
        #expect(!(entry?.message.contains("\u{1B}") == true))
        #expect(!(entry?.message.contains(".ssh/") == true), Comment(rawValue: "密钥路径入库即遮挡"))
    }

    @Test func testExportTextFormatAndRedaction() {
        let store = LogStore(persistToDisk: false)
        store.append(raw: "connect 10.11.154.192 sunyun@10.11.154.192 ~/.ssh/id_ed25519", level: .success)
        let redacted = store.exportText(redacted: true)
        #expect(redacted.contains("[成功]"), Comment(rawValue: "行格式为 HH:mm:ss [级别] 正文"))
        #expect(!(redacted.contains("10.11.154.192")), Comment(rawValue: "脱敏导出遮挡 IP"))
        #expect(!(redacted.contains("sunyun@")), Comment(rawValue: "脱敏导出遮挡 用户@主机"))

        let raw = store.exportText(redacted: false)
        // 入库已全量脱敏：未脱敏导出展示的是入库后文本（身份已遮挡，无原文可泄）
        #expect(!(raw.contains("10.11.154.192")), Comment(rawValue: "入库即遮挡，导出无原文可泄"))
        #expect(raw.contains("[IP]"))
    }

    @Test func testAppSettingsCorruptionFallsBackAndReports() throws {
        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let store = AppSettingsStore(directoryURL: temp.url)
        #expect(store.load().remoteCheckIntervalSeconds == 60, Comment(rawValue: "无文件 → 默认"))
        #expect(!(store.lastLoadWasCorrupted), Comment(rawValue: "首启不算损坏"))

        try "{broken json".data(using: .utf8)!.write(to: temp.url.appendingPathComponent("settings.json"))
        let settings = store.load()
        #expect(settings.remoteCheckIntervalSeconds == 60, Comment(rawValue: "损坏 → 回退默认"))
        #expect(store.lastLoadWasCorrupted, Comment(rawValue: "损坏必须可被调用方感知（写日志）"))
        #expect(store.lastLoadStatus == .quarantined)
        // 损坏文件必须保底留存（改名隔离），否则下一次 save 会覆盖掉人工排查现场
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: temp.url.path)) ?? []
        #expect(leftovers.contains { $0.hasPrefix("settings.corrupt-") }, Comment(rawValue: "损坏文件应被改名隔离，实际目录内容：\(leftovers)"))

        var custom = AppSettings.defaults()
        custom.redactLogsOnCopy = false
        custom.remoteCheckIntervalSeconds = 120
        try store.save(custom)
        let reloaded = store.load()
        #expect(!(reloaded.redactLogsOnCopy))
        #expect(reloaded.remoteCheckIntervalSeconds == 120)
        #expect(!(store.lastLoadWasCorrupted), Comment(rawValue: "正常重载不算损坏"))
    }

    @Test func testAppSettingsQuarantineFailureProtectsOriginalUntilMoved() throws {
        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let file = temp.url.appendingPathComponent("settings.json")
        let broken = Data("{broken".utf8)
        try broken.write(to: file)
        let store = AppSettingsStore(directoryURL: temp.url) { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        #expect(store.load() == .defaults())
        #expect(store.lastLoadWasCorrupted)
        #expect(store.lastLoadStatus == .quarantineFailed)
        #expect(throws: (any Error).self) { try store.save(.defaults()) }
        #expect(try Data(contentsOf: file) == broken)

        try FileManager.default.moveItem(at: file, to: temp.url.appendingPathComponent("backup"))
        try store.save(.defaults())
        var custom = AppSettings.defaults()
        custom.showNotifications = false
        try store.save(custom)
        #expect(store.load() == custom)
        #expect(store.lastLoadStatus == .normal)
    }

    /// 落盘副本：live 构造写入文件、包含脱敏内容、超限轮转；内存构造不触碰磁盘。
    @Test func testPersistentLogWritesAndRotates() async throws {
        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let store = LogStore.live(directoryURL: temp.url)
        store.append(raw: "连接 10.11.154.192 失败 sunyun@10.11.154.192 Bearer abcdef1234567890", level: .warning)
        // 磁盘写入在串行后台队列：等待落盘完成再断言
        try await waitUntilFileContains(temp.url.appendingPathComponent("app.log"), "Bearer")
        let file = temp.url.appendingPathComponent("app.log")
        let content = try String(contentsOf: file, encoding: .utf8)
        // 入库即全量脱敏：身份类信息（IP/用户@主机）不得明文落盘
        #expect(!(content.contains("10.11.154.192")), Comment(rawValue: "IP 入库即遮挡"))
        #expect(!(content.contains("sunyun@")), Comment(rawValue: "用户@主机入库即遮挡"))
        #expect(!(content.contains("abcdef1234567890")), Comment(rawValue: "凭据必须脱敏"))
        #expect(content.contains("BarKit 启动"), Comment(rawValue: "启动分隔行应落盘"))

        store.fileSizeLimit = 64 // 极小阈值触发轮转
        store.append(raw: "再写一条触发轮转", level: .info)
        try await waitUntilFileContains(temp.url.appendingPathComponent("app.log"), "再写一条触发轮转")
        #expect(FileManager.default.fileExists(atPath: temp.url.appendingPathComponent("app.log.1").path), Comment(rawValue: "超限后归档为 app.log.1"))
        let rotated = try String(contentsOf: file, encoding: .utf8)
        #expect(rotated.contains("再写一条触发轮转"), Comment(rawValue: "轮转后新内容写入新文件"))

        // 内存构造不落盘（测试/冒烟默认，不污染用户目录）
        let memoryOnly = LogStore(persistToDisk: false)
        memoryOnly.append(raw: "仅内存", level: .info)
        #expect(memoryOnly.fileURL == nil)
    }

    /// 等待文件出现指定子串（磁盘写入异步化后的同步点）；超时则失败。
    private func waitUntilFileContains(_ url: URL, _ substring: String, timeout: TimeInterval = 2) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains(substring) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(Bool(false), Comment(rawValue: "等待落盘超时：\(url.lastPathComponent) 未包含「\(substring)」"))
    }

    // MARK: LogDiagnostics（修复建议纯函数）

    @Test func testHintMatchesAuthFailureCaseInsensitively() {
        pinChineseForTesting()
        let hint = LogDiagnostics.hint(for: "SSH 连接失败: permission denied (publickey,password)")
        #expect(hint?.title == "SSH 认证失败")
        #expect(hint?.suggestion.contains("核对用户名") ?? false)

        let zh = LogDiagnostics.hint(for: "认证失败，已自动清除已存密码")
        #expect(zh?.title == "SSH 认证失败")
    }

    @Test func testHintForHostKeyChangePortConflictTimeoutAndRefused() {
        pinChineseForTesting()
        #expect(LogDiagnostics.hint(for: "REMOTE HOST IDENTIFICATION HAS CHANGED")?.title == "主机指纹变化")
        #expect(LogDiagnostics.hint(for: "bind 127.0.0.1:17891: Address already in use")?.title == "远端端口冲突")
        #expect(LogDiagnostics.hint(for: "Connection timed out")?.title == "连接超时")
        #expect(LogDiagnostics.hint(for: "ssh: connect to host 127.0.0.1 port 1: Connection refused")?.title == "SSH 端口拒连")
    }

    @Test func testHintNilForPlainMessages() {
        pinChineseForTesting()
        #expect(LogDiagnostics.hint(for: "ProxyBridge 启动") == nil)
        #expect(LogDiagnostics.hint(for: "已保存服务器「测试机」") == nil)
        #expect(LogDiagnostics.hint(for: "") == nil, Comment(rawValue: "空消息不给建议"))
    }

    @Test func testNeedsCollapseRules() {
        #expect(LogDiagnostics.needsCollapse("第一行\n第二行"), Comment(rawValue: "多行原始输出默认折叠"))
        #expect(LogDiagnostics.needsCollapse(String(repeating: "长", count: 121)))
        #expect(!(LogDiagnostics.needsCollapse("短消息")))
    }
}
