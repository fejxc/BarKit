import Testing
import Foundation
@testable import ProxyBridgeModule

/// U17：日志脱敏 —— 不泄露凭据、密钥路径；过滤 ANSI 控制字符。
@Suite("LogRedactionTests")
final class LogRedactionTests {

    // MARK: ANSI / 控制字符过滤

    @Test func testCSIEscapeSequencesAreStripped() {
        #expect(LogRedaction.sanitize("\u{1B}[31mRED\u{1B}[0m text") == "RED text")
        #expect(LogRedaction.sanitize("\u{1B}[1;31;42mbold\u{1B}[m") == "bold")
    }

    @Test func testOSCEscapeSequencesAreStripped() {
        #expect(LogRedaction.sanitize("before\u{1B}]0;window title\u{07}after") == "beforeafter")
        #expect(LogRedaction.sanitize("x\u{1B}]2;t\u{1B}\\y") == "xy", Comment(rawValue: "ST 形式（ESC \\）也要清除"))
    }

    @Test func testControlCharactersRemovedButNewlineAndTabKept() {
        #expect(LogRedaction.sanitize("a\rb\nc\td\u{7}e") == "ab\nc\td" + "e", Comment(rawValue: "CR/BEL 删除，\\n\\t 保留"))
        let sanitized = LogRedaction.sanitize("line1\nline2")
        #expect(sanitized.contains("\n"))
    }

    @Test func testLoneEscapeConsumesNextChar() {
        // 刻意语义：孤立 ESC 按双字节转义序列消费（ESC + 下一字符整体丢弃），
        // 与 ANSI 单字符转义（如 ESC c 清屏）的处理一致。
        #expect(LogRedaction.sanitize("keep\u{1B}drop-next-char?ok") == "keeprop-next-char?ok")
        #expect(!(LogRedaction.sanitize("a\u{1B}Eb").contains("\u{1B}")))
    }

    @Test func testC1AndUnicodeFormatControlsAreStripped() {
        // C1 控制字符（0x80–0x9F，VT100 8 位转义形态）
        #expect(LogRedaction.sanitize("a\u{9B}31mb") == "a31mb", Comment(rawValue: "CSI 的 C1 形态 0x9B 必须删除"))
        // Unicode 格式/双向控制符（Cf）：零宽连接符、RLO、BOM 等
        let bidi = "visually\u{202E}safe"
        #expect(!(LogRedaction.sanitize(bidi).contains("\u{202E}")), Comment(rawValue: "RLO 双向覆盖符必须删除"))
        #expect(!(LogRedaction.sanitize("zero\u{200D}width").contains("\u{200D}")), Comment(rawValue: "ZWJ 必须删除"))
        #expect(!(LogRedaction.sanitize("b\u{FEFF}om").contains("\u{FEFF}")), Comment(rawValue: "BOM 必须删除"))
    }

    @Test func testBroaderKeyPathPatterns() {
        // 任意家目录形态的 .ssh 路径
        #expect(LogRedaction.redact("/home/deploy/.ssh/id_rsa", options: .keyPaths).contains("[密钥路径]"))
        #expect(LogRedaction.redact("/Users/carol/.ssh/my key", options: .keyPaths).contains("[密钥路径]"))
        // 常见私钥/证书后缀（无论目录）
        #expect(LogRedaction.redact("cert /etc/tls/server.pem loaded", options: .keyPaths).contains("[密钥文件]"))
        #expect(LogRedaction.redact("reading ./secrets/token.key", options: .keyPaths).contains("[密钥文件]"))
    }

    @Test func testOverlongMessagesAreTruncated() {
        let long = String(repeating: "a", count: LogRedaction.maxMessageLength + 500)
        let out = LogRedaction.sanitize(long)
        #expect(out.hasSuffix("…(截断)"))
        #expect(out.count <= LogRedaction.maxMessageLength + 10)
    }

    // MARK: 敏感内容遮挡

    @Test func testKeyPathsMasked() {
        let out = LogRedaction.redact("identity file /Users/alice/.ssh/id_ed25519 missing", options: .keyPaths)
        #expect(!(out.contains(".ssh/id_ed25519")))
        #expect(out.contains("[密钥路径]"))
        let out2 = LogRedaction.redact("cannot read ~/.ssh/id_rsa", options: .keyPaths)
        #expect(out2.contains("[密钥路径]"))
    }

    @Test func testUserAtHostMasked() {
        let out = LogRedaction.redact("Connecting to sunyun@10.11.154.192 failed", options: .userHost)
        #expect(out.contains("[用户@主机]"))
        #expect(!(out.contains("sunyun@")))
    }

    @Test func testIPMasked() {
        let out = LogRedaction.redact("host 192.168.1.100 unreachable", options: .ipAddresses)
        #expect(out.contains("[IP]"))
        #expect(!(out.contains("192.168.1.100")))
        // 版本号不应被误伤
        let v = LogRedaction.redact("OpenSSH_9.6p1", options: .ipAddresses)
        #expect(v.contains("OpenSSH_9.6p1"), Comment(rawValue: "非 IP 形态（单点）不应被遮挡"))
    }

    @Test func testTokensMasked() {
        #expect(LogRedaction.redact("Bearer abcdef1234567890", options: .tokens) == "Bearer [凭据]")
        #expect(LogRedaction.redact("token deadbeefdeadbeef", options: .tokens) == "token [凭据]")
        let pub = LogRedaction.redact("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyGoesHere", options: .tokens)
        #expect(pub.contains("[公钥内容]"), Comment(rawValue: "公钥内容不落日志：\(pub)"))
    }

    @Test func testExportRedactsEverythingByDefault() {
        let raw = "user sunyun@10.11.154.192 key ~/.ssh/id_ed25519 Bearer abcdef123456"
        let out = LogRedaction.redact(raw, options: .all)
        #expect(!(out.contains("sunyun@10.11.154.192")))
        #expect(!(out.contains(".ssh/")))
        #expect(!(out.contains("abcdef123456")))
    }

    @Test func testKVAndPrefixedTokensMasked() {
        #expect(LogRedaction.redact("api_key=\"abcdef1234567890\" ok", options: .tokens) == "api_key=[凭据]\" ok")
        #expect(LogRedaction.redact("password: supersecret123", options: .tokens) == "password=[凭据]")
        #expect(LogRedaction.redact("use sk-abcdefghijklmnop1234 here", options: .tokens) == "use [凭据] here")
        #expect(LogRedaction.redact("token=0123456789abcdef0123456789abcdef", options: .tokens) == "token=[凭据]")
        #expect(LogRedaction.redact("hash d41d8cd98f00b204e9800998ecf8427e end", options: .tokens) == "hash [十六进制串] end")
        // 非敏感词 / 非凭据形态不误伤
        #expect(LogRedaction.redact("monkey=abcdef1234567890", options: .tokens) == "monkey=abcdef1234567890")
        #expect(LogRedaction.redact("tokens: abcdef1234567890", options: .tokens) == "tokens: abcdef1234567890")
    }

    @Test func testKeyPathVariantsAndSSHKeyOptionGating() {
        #expect(LogRedaction.redact("path /Users/a/.ssh/key.pem", options: .keyPaths) == "path [密钥路径]")
        #expect(LogRedaction.redact("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ", options: .tokens) == "[公钥内容]")
        #expect(
            LogRedaction.redact("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ", options: .keyPaths) == "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ",
            Comment(rawValue: "公钥脱敏属于 tokens 选项")
        )
    }

    @Test func testSanitizeForStorageMasksIdentityAndCredentials() {
        let stored = LogRedaction.sanitizeForStorage(
            "ssh -i /Users/bob/.ssh/id_ed25519 sunyun@10.11.154.192 10.11.154.193 Bearer abcdef1234567890 \u{1B}[31merr\u{1B}[0m"
        )
        #expect(!(stored.contains("\u{1B}")))
        #expect(!(stored.contains(".ssh/")))
        #expect(!(stored.contains("abcdef1234567890")))
        // 身份类信息（用户名/主机/IP）入库即遮挡：磁盘审计日志与 OSLog
        // 长期留存且可被其他进程读取，不得明文落盘
        #expect(!(stored.contains("10.11.154.192")), Comment(rawValue: "入库遮挡 IP"))
        #expect(!(stored.contains("sunyun@")), Comment(rawValue: "入库遮挡 用户@主机"))
        #expect(stored.contains("[用户@主机]"))
        #expect(!(stored.contains("10.11.154.193")))
        #expect(stored.contains("[IP]"))
        #expect(stored.contains("err"), Comment(rawValue: "普通文本保留可读性"))
    }
}
