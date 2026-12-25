import Testing
import Foundation
@testable import ProxyBridgeModule

/// B2 上游代理认证：报文字节格式、curl 配置转义、模型兼容与校验。
@Suite("UpstreamAuthTests")
final class UpstreamAuthTests {

    // MARK: - SOCKS5 RFC 1929 / HTTP Basic 报文构造

    @Test func testSocks5Greeting() {
        #expect(Array(UpstreamAuthWire.socks5Greeting(credentials: nil)) == [0x05, 0x01, 0x00], Comment(rawValue: "无凭据仅提供 NO-AUTH（回环惯例不变）"))
        #expect(Array(UpstreamAuthWire.socks5Greeting(credentials: ProxyCredentials(username: "u", password: "p"))) == [0x05, 0x02, 0x00, 0x02], Comment(rawValue: "有凭据同时提供 NO-AUTH 与 USERPASS（服务器任选）"))
    }

    @Test func testSocks5UserPassRequestFormat() {
        let request = UpstreamAuthWire.socks5UserPassRequest(username: "user", password: "p@ss")
        #expect(request != nil)
        let expected: [UInt8] = [0x01, 0x04] + Array("user".utf8) + [0x04] + Array("p@ss".utf8)
        #expect(Array(request!) == expected, Comment(rawValue: "VER=1 ULEN UNAME PLEN PASSWD"))
    }

    @Test func testSocks5UserPassRequestLimits() {
        #expect(UpstreamAuthWire.socks5UserPassRequest(username: "", password: "p") == nil, Comment(rawValue: "空用户名拒绝（认证没有意义）"))
        #expect(UpstreamAuthWire.socks5UserPassRequest(username: String(repeating: "u", count: 256), password: "p") == nil, Comment(rawValue: "用户名超 255 字节拒绝"))
        #expect(UpstreamAuthWire.socks5UserPassRequest(username: "u", password: String(repeating: "p", count: 256)) == nil, Comment(rawValue: "密码超 255 字节拒绝"))
        #expect(UpstreamAuthWire.socks5UserPassRequest(username: String(repeating: "u", count: 255), password: "") != nil, Comment(rawValue: "255 字节恰好可表达；空密码允许（有些代理只验用户名）"))
    }

    @Test func testProxyAuthorizationValue() {
        let value = UpstreamAuthWire.proxyAuthorizationValue(username: "user", password: "pass")
        #expect(value == "Basic dXNlcjpwYXNz", Comment(rawValue: "base64(\"user:pass\")"))
        #expect(value == "Basic " + Data("user:pass".utf8).base64EncodedString())
    }

    // MARK: - curl 凭据配置文件

    @Test func testCredentialConfigEscaping() {
        let contents = CurlProxyProbe.credentialConfigContents(
            ProxyCredentials(username: "user", password: "p\"a\\ss")
        )
        #expect(contents == "proxy-user = \"user:p\\\"a\\\\ss\"\n", Comment(rawValue: "引号与反斜杠按 curl 配置语法转义"))
    }

    @Test func testCredentialConfigRejectsLineBreaks() {
        #expect(CurlProxyProbe.credentialConfigContents(
            ProxyCredentials(username: "u", password: "a\nb")
        ) == nil, Comment(rawValue: "换行密码无法在单行配置中表达，如实失败"))
        #expect(CurlProxyProbe.credentialConfigContents(
            ProxyCredentials(username: "u", password: "a\rb")
        ) == nil)
    }

    // MARK: - 模型兼容与校验

    private func decodeProfile(_ json: String) throws -> ServerProfile {
        try JSONDecoder().decode(ServerProfile.self, from: Data(json.utf8))
    }

    @Test func testOldProfileJSONDecodesWithoutUpstreamAuth() throws {
        let json = """
        {"id":"DEADBEEF-1111-2222-3333-444455556666","name":"srv","host":"example.com",
         "sshPort":22,"username":"root","authMode":"agent","remotePort":7890}
        """
        let profile = try decodeProfile(json)
        #expect(profile.upstreamAuthUsername == nil, Comment(rawValue: "旧文件缺失该键时按 nil 兼容"))
    }

    @Test func testUpstreamUsernameNormalization() throws {
        let json = """
        {"id":"DEADBEEF-1111-2222-3333-444455556666","name":"srv","host":"example.com",
         "sshPort":22,"username":"root","authMode":"agent","remotePort":7890,
         "upstreamAuthUsername":"  user  "}
        """
        let decoded = try decodeProfile(json)
        #expect(decoded.upstreamAuthUsername == "user", Comment(rawValue: "解码时 trim"))
        let profile = ServerProfile(name: "s", host: "example.com", sshPort: 22, username: "root", remotePort: 7890, upstreamAuthUsername: "   ")
        #expect(profile.upstreamAuthUsername == nil, Comment(rawValue: "纯空白归一化为 nil（不使用认证）"))
    }

    @Test func testValidationRejectsInvalidUpstreamUsername() {
        // remotePort 不能与默认 remoteHTTPPort(7890) 相同（校验规则）
        func profile(username: String?) -> ServerProfile {
            ServerProfile(name: "s", host: "example.com", sshPort: 22, username: "root", remotePort: 17_897, upstreamAuthUsername: username)
        }
        #expect(ServerProfileRule.validate(profile(username: "corp-user")).isValid)
        #expect(!(ServerProfileRule.validate(profile(username: "us:er")).isValid), Comment(rawValue: "冒号会被 curl 当作用户名分隔"))
        #expect(!(ServerProfileRule.validate(profile(username: "us er")).isValid))
        #expect(!(ServerProfileRule.validate(profile(username: String(repeating: "u", count: 129))).isValid))
    }
}
