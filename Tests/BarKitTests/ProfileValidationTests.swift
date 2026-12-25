import Testing
import Foundation
@testable import ProxyBridgeModule

/// U06：端口 0/65536、非法 SSH hostname 必须拒绝保存/连接。
@Suite("ProfileValidationTests")
final class ProfileValidationTests {

    private func makeProfile(
        name: String = "实验室服务器",
        host: String = "10.11.154.192",
        sshPort: Int = 20064,
        username: String = "sunyun",
        remotePort: Int = 17891
    ) -> ServerProfile {
        ServerProfile(
            name: name, host: host, sshPort: sshPort,
            username: username, remotePort: remotePort
        )
    }

    // MARK: 基线

    @Test func testValidBaselineProfilePasses() {
        let v = ServerProfileRule.validate(makeProfile())
        #expect(v.isValid, Comment(rawValue: "基线配置必须通过：\(v.errors)"))
        #expect(v.warnings.isEmpty)
    }

    @Test func testStaticAndHTTPEntryCannotBindSameRemotePort() {
        var profile = makeProfile(remotePort: 7890)
        #expect(!(ServerProfileRule.validate(profile).isValid))
        profile.connectionMode = .staticForward
        #expect(!(ServerProfileRule.validate(profile).isValid))
        profile.remotePort = 17891
        #expect(ServerProfileRule.validate(profile).isValid)
    }

    // MARK: 端口边界（U06）

    @Test func testPortBoundaries() {
        #expect(!(ServerProfileRule.validate(makeProfile(sshPort: 0)).isValid), Comment(rawValue: "SSH 端口 0 必须拒绝"))
        #expect(!(ServerProfileRule.validate(makeProfile(sshPort: 65_536)).isValid), Comment(rawValue: "SSH 端口 65536 必须拒绝"))
        #expect(!(ServerProfileRule.validate(makeProfile(sshPort: -1)).isValid))
        #expect(ServerProfileRule.validate(makeProfile(sshPort: 1)).isValid)
        #expect(ServerProfileRule.validate(makeProfile(sshPort: 65_535)).isValid)

        #expect(!(ServerProfileRule.validate(makeProfile(remotePort: 0)).isValid), Comment(rawValue: "远程端口 0 必须拒绝"))
        #expect(!(ServerProfileRule.validate(makeProfile(remotePort: 65_536)).isValid), Comment(rawValue: "远程端口 65536 必须拒绝"))
        #expect(ServerProfileRule.validate(makeProfile(remotePort: 65_535)).isValid)
    }

    @Test func testPrivilegedRemotePortProducesWarningButNotError() {
        let v = ServerProfileRule.validate(makeProfile(remotePort: 80))
        #expect(v.isValid, Comment(rawValue: "<1024 端口允许保存（root 可绑定），但应有警告"))
        #expect(v.warnings.contains { $0.contains("1024") })
    }

    @Test func testV2PortsAndAdapterMustBeDistinct() {
        var profile = makeProfile()
        profile.remoteSocksPort = 0
        #expect(!(ServerProfileRule.validate(profile).isValid))

        profile.remoteSocksPort = 17_890
        profile.remoteHTTPPort = 17_890
        profile.httpAdapterEnabled = true
        #expect(!(ServerProfileRule.validate(profile).isValid))

        profile.remoteHTTPPort = 7_890
        #expect(ServerProfileRule.validate(profile).isValid)
    }

    // MARK: 主机白名单（U06：shell 控制字符）

    @Test func testIllegalHostsAreRejected() {
        let badHosts = [
            "bad host",              // 空格
            "host;rm -rf /",         // 分号注入
            "$(whoami).example.com", // 命令替换
            "`id`.example.com",      // 反引号
            "host|nc attacker 4444", // 管道
            "hÖst.example.com",      // 非 ASCII
            "",                      // 空
            "example..com",          // 空标签
            "-leadinghyphen.example.com",
            "[2001:db8::1",          // 未闭合方括号
            "[example.com]",         // 方括号只用于 IPv6
            "2001:db8:::1",          // 三连冒号（:: 多于一次）
            "12345::",               // 十六进制组超 4 位
            "1.2.3.4::",             // IPv4 尾巴必须在地址末尾
            "1:2:3:4:5:6:7:1.2.3.4", // 全写 + IPv4 尾巴 = 9 组超界
            "2001:db8::1%en0",       // zone-id 不支持
            "ｆｆ::1",                // 全角十六进制
        ]
        for host in badHosts {
            let v = ServerProfileRule.validate(makeProfile(host: host))
            #expect(!(v.isValid), Comment(rawValue: "主机「\(host)」必须被拒绝"))
        }
    }

    @Test func testLegalHostsAreAccepted() {
        let goodHosts = [
            "10.11.154.192",
            "192.168.1.100",
            "gpu-server.lab.example.com",
            "localhost",
            "host-1.example.com",
            "a.io",
            "xn--e1afmkfd.example.com", // punycode IDN 是合法主机名
        ]
        for host in goodHosts {
            let v = ServerProfileRule.validate(makeProfile(host: host))
            #expect(v.isValid, Comment(rawValue: "主机「\(host)」应被接受：\(v.errors)"))
        }
    }

    @Test func testIPv4EdgeCases() {
        #expect(!(ServerProfileRule.isValidIPv4("256.1.1.1")))
        #expect(!(ServerProfileRule.isValidIPv4("1.2.3")))
        #expect(!(ServerProfileRule.isValidIPv4("01.2.3.4")))
        #expect(!(ServerProfileRule.isValidIPv4("1.2.3.4.5")))
        #expect(ServerProfileRule.isValidIPv4("0.0.0.0")) // 语法合法（是否可用是另一回事）
        #expect(ServerProfileRule.isValidIPv4("255.255.255.255"))
    }

    /// IPv6 字面量（1.10.0 起）：裸形式合法、解析器纯函数边界、展示形加括号。
    @Test func testIPv6LiteralHostsAreAccepted() {
        let good = [
            "::1",
            "fe80::1",
            "2001:db8::1",
            "2001:0db8:0000:0000:0000:0000:0000:0001", // 全写
            "1:2:3:4:5:6:1.2.3.4",                     // 全写 + IPv4 尾巴（7 段计 8 组）
            "2001:db8::192.0.2.1",                     // 压缩 + IPv4 尾巴
            "::ffff:192.0.2.128",                      // IPv4 映射地址
            "::",                                      // 全零地址（语法合法）
            "1::",                                     // 末尾压缩
        ]
        for host in good {
            let v = ServerProfileRule.validate(makeProfile(host: host))
            #expect(v.isValid, Comment(rawValue: "IPv6「\(host)」应被接受：\(v.errors)"))
        }
        // 方括号输入在模型层归一为裸字面量（validateHost 接受、存储为规范形）
        #expect(ServerProfileRule.validateHost("[2001:db8::1]") == nil, Comment(rawValue: "括号形式应被接受"))
        #expect(ServerProfile.normalizedHost("[2001:db8::1]") == "2001:db8::1")
        let bracketed = ServerProfile(name: "v6", host: "[2001:db8::1]", sshPort: 22, username: "u", remotePort: 17891)
        #expect(bracketed.host == "2001:db8::1", Comment(rawValue: "构造即归一：下游（destination/keyscan）只见裸字面量"))
        // 「host:port 合写」与合法压缩地址无法区分（2001:db8::1:22 本就是合法 IPv6），按地址接受
        #expect(ServerProfileRule.isValidIPv6Literal("2001:db8::1:22"))
    }

    @Test func testIPv6ParserBoundary() {
        #expect(ServerProfileRule.isValidIPv6Literal("::"))
        #expect(ServerProfileRule.isValidIPv6Literal("::1"))
        #expect(!(ServerProfileRule.isValidIPv6Literal("")))
        #expect(!(ServerProfileRule.isValidIPv6Literal(":")))
        #expect(!(ServerProfileRule.isValidIPv6Literal(":::")))
        #expect(!(ServerProfileRule.isValidIPv6Literal("1::2::3")))
        #expect(!(ServerProfileRule.isValidIPv6Literal("::1.2.3.4.5")))
        #expect(!(ServerProfileRule.isValidIPv6Literal("1.2.3.4::")))
        #expect(!(ServerProfileRule.isValidIPv6Literal("::ffff:01.2.3.4"))) // IPv4 前导零
    }

    @Test func testDisplayTargetBracketsIPv6Literal() {
        var profile = makeProfile(host: "2001:db8::1")
        #expect(profile.displayHost == "[2001:db8::1]")
        #expect(profile.displayTarget == "sunyun@[2001:db8::1]:20064")
        profile.host = "10.11.154.192"
        #expect(profile.displayHost == "10.11.154.192", Comment(rawValue: "IPv4/主机名不加括号"))
    }

    // MARK: 用户名（U06/U07：不得拼 shell）

    @Test func testUsernameRules() {
        #expect(ServerProfileRule.validate(makeProfile(username: "sunyun")).isValid)
        #expect(ServerProfileRule.validate(makeProfile(username: "dev_01")).isValid)
        #expect(ServerProfileRule.validate(makeProfile(username: "a.b-c")).isValid)

        #expect(!(ServerProfileRule.validate(makeProfile(username: "")).isValid))
        #expect(!(ServerProfileRule.validate(makeProfile(username: "user;id")).isValid))
        #expect(!(ServerProfileRule.validate(makeProfile(username: "user name")).isValid))
        #expect(!(ServerProfileRule.validate(makeProfile(username: "user$(id)")).isValid))
        #expect(!(ServerProfileRule.validate(makeProfile(username: "-root")).isValid), Comment(rawValue: "数字/符号开头拒绝"))
        #expect(!(ServerProfileRule.validate(makeProfile(username: "1root")).isValid))
    }

    // MARK: 名称长度

    @Test func testNameLength() {
        #expect(!(ServerProfileRule.validate(makeProfile(name: "")).isValid))
        #expect(!(ServerProfileRule.validate(makeProfile(name: String(repeating: "字", count: 41))).isValid))
        #expect(ServerProfileRule.validate(makeProfile(name: String(repeating: "字", count: 40))).isValid)
    }

    // MARK: 认证与手动代理

    @Test func testIdentityFileModeRequiresPath() {
        var p = makeProfile()
        p.authMode = .identityFile
        p.identityFilePath = nil
        #expect(!(ServerProfileRule.validate(p).isValid), Comment(rawValue: "identityFile 模式缺少路径必须报错"))

        p.identityFilePath = "~/.ssh/id_ed25519"
        let v = ServerProfileRule.validate(p)
        #expect(v.isValid, Comment(rawValue: "路径不存在只警告不报错：\(v.errors)"))
        #expect(v.warnings.contains { $0.contains("不存在") })
    }

    @Test func testManualModeRequiresValidEndpoint() {
        var p = makeProfile()
        p.connectionMode = .staticForward
        p.proxySelectionMode = .manual
        p.manualEndpoint = nil
        #expect(!(ServerProfileRule.validate(p).isValid), Comment(rawValue: "手动模式缺端点必须报错"))

        p.manualEndpoint = LocalProxyEndpoint(host: "0.0.0.0", port: 7897, protocol: .http, origin: .manual)
        #expect(!(ServerProfileRule.validate(p).isValid), Comment(rawValue: "非回环地址必须报错"))

        p.manualEndpoint = LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .manual)
        #expect(ServerProfileRule.validate(p).isValid)
    }

    // MARK: 回环端点规则

    @Test func testLoopbackEndpointRule() {
        #expect(LocalProxyEndpointRule.isValid(host: "127.0.0.1", port: 7897))
        #expect(LocalProxyEndpointRule.isValid(host: "LOCALHOST", port: 1))
        #expect(LocalProxyEndpointRule.isValid(host: "::1", port: 65_535))
        #expect(!(LocalProxyEndpointRule.isValid(host: "192.168.1.1", port: 7897)))
        #expect(!(LocalProxyEndpointRule.isValid(host: "127.0.0.1", port: 0)))
        #expect(!(LocalProxyEndpointRule.isValid(host: "127.0.0.1", port: 65_536)))
        #expect(LocalProxyEndpointRule.validate(host: "10.0.0.1", port: 0).count == 2, Comment(rawValue: "地址与端口各一条错误"))
    }

    // MARK: U07 等价：含空格的密钥路径放行且保真（阶段 A 无 Process，校验/持久化等价覆盖）

    @Test func testSpacedKeyPathPassesValidationAndRoundTrip() throws {
        var p = makeProfile()
        p.authMode = .identityFile
        let spaced = "/Users/sunyun/My Keys/server key.pem"
        p.identityFilePath = spaced
        #expect(ServerProfileRule.validate(p).isValid, Comment(rawValue: "含空格路径是合法输入，不得拒绝"))

        let temp = TempDirectory.make()
        defer { temp.removeAll() }
        let repo = ProfileRepository(directoryURL: temp.url)
        try repo.save(ProfilesDocument(schemaVersion: 1, profiles: [p], currentProfileId: p.id))
        let reloaded = try repo.load()
        #expect(reloaded.profiles.first?.identityFilePath == spaced, Comment(rawValue: "路径必须逐字符保真（不拆词）"))
    }

    // MARK: Tilde 展开

    @Test func testTildeExpansion() {
        #expect(ServerProfileRule.expandTilde("/absolute/path") == "/absolute/path")
        #expect(ServerProfileRule.expandTilde("~") == NSHomeDirectory())
        #expect(ServerProfileRule.expandTilde("~/.ssh/id_ed25519") == NSHomeDirectory() + "/.ssh/id_ed25519")
        #expect(ServerProfileRule.expandTilde("~otheruser/key") == nil, Comment(rawValue: "跨用户 ~ 语法不展开"))
    }

    // MARK: Remote bind 固定回环（安全红线）

    @Test func testRemoteBindHostIsLoopbackOnly() {
        #expect(ServerProfile.remoteBindHost == "127.0.0.1", Comment(rawValue: "MVP 远程绑定必须固定 loopback"))
    }
}
