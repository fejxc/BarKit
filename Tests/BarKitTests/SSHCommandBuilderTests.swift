import Testing
import Foundation
import Darwin
@testable import ProxyBridgeModule

/// SSH 参数构建与远端探测命令（U07/U08 + 注入面）。
@Suite("SSHCommandBuilderTests")
final class SSHCommandBuilderTests {

    private func profile(
        port: Int = 20064,
        authMode: AuthenticationMode = .agent,
        identityPath: String? = nil
    ) -> ServerProfile {
        ServerProfile(
            name: "实验室", host: "10.11.154.192", sshPort: port,
            username: "sunyun", authMode: authMode,
            identityFilePath: identityPath, remotePort: 7890
        )
    }

    private let endpoint = LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP)

    /// U08：严格参数（host key + loopback + BatchMode）。
    @Test func testU08StrictArgumentsExactArray() {
        let args = SSHCommandBuilder.arguments(profile: profile(), localEndpoint: endpoint)
        #expect(args == [
            "-p", "20064",
            "-N", "-T",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StrictHostKeyChecking=yes",      // 安全红线：强制主机密钥校验
            "-o", "ConnectTimeout=10",
            "-o", "BatchMode=yes",
            "-R", "127.0.0.1:7890:127.0.0.1:7897",  // 安全红线：远端固定 loopback
            "sunyun@10.11.154.192",
        ])
    }

    @Test func testAgentModeHasNoIdentityFileFlag() {
        let args = SSHCommandBuilder.arguments(profile: profile(), localEndpoint: endpoint)
        #expect(!(args.contains("-i")), Comment(rawValue: "agent 模式不得默认加 -i（尊重用户 OpenSSH config）"))
    }

    /// 密码模式：无 BatchMode（需交互应答）、强制密码路径、只允许一次尝试。
    @Test func testPasswordModeArguments() {
        let args = SSHCommandBuilder.arguments(
            profile: profile(authMode: .password), localEndpoint: endpoint
        )
        #expect(!(args.contains("BatchMode=yes")), Comment(rawValue: "密码模式不得启用 BatchMode（会直接失败）"))
        #expect(args.contains("-o") && args.contains("PubkeyAuthentication=no"))
        #expect(args.contains("PreferredAuthentications=keyboard-interactive,password"))
        #expect(args.contains("NumberOfPasswordPrompts=1"), Comment(rawValue: "错密码必须立即失败"))
        #expect(args.contains("-o") && args.contains("StrictHostKeyChecking=yes"), Comment(rawValue: "密码模式同样强制主机密钥校验"))
        #expect(!(args.contains("-i")))
    }

    /// 密码模式的远端探测参数与隧道一致（无 BatchMode + 密码限制 + 无 -i）。
    @Test func testRemoteProbePasswordModeArguments() {
        let args = RemoteProbeCommand.arguments(
            profile: profile(authMode: .password), remotePort: 7890,
            protocol: .http, urlString: "https://www.example.com/"
        )
        #expect(!(args.contains("BatchMode=yes")))
        #expect(args.contains("NumberOfPasswordPrompts=1"))
        #expect(!(args.contains("-i")))
    }

    /// U07：含空格的密钥路径逐字保真（单参数，无拆词/转义）。
    @Test func testU07SpacedKeyPathPreservedVerbatim() {
        let spaced = "/Users/sunyun/My Keys/server key.pem"
        let args = SSHCommandBuilder.arguments(
            profile: profile(authMode: .identityFile, identityPath: spaced),
            localEndpoint: endpoint
        )
        guard let index = args.firstIndex(of: "-i") else {
            return #expect(Bool(false), Comment(rawValue: "identityFile 模式必须有 -i"))
        }
        #expect(args[index + 1] == spaced, Comment(rawValue: "路径必须作为独立参数逐字保真"))
        #expect(args.count - 1 == index + 2, Comment(rawValue: "-i 后是一个路径参数及目的地参数"))
        #expect(args[index + 2] == "sunyun@10.11.154.192")
    }

    @Test func testLocalEndpointForwardedExactly() {
        let local = LocalProxyEndpoint(host: "localhost", port: 1080, protocol: .socks5, origin: .manual)
        let args = SSHCommandBuilder.arguments(profile: profile(), localEndpoint: local)
        guard let index = args.firstIndex(of: "-R") else {
            return #expect(Bool(false), Comment(rawValue: "必须有 -R"))
        }
        #expect(args[index + 1] == "127.0.0.1:7890:localhost:1080")
    }

    @Test func testReverseDynamicUsesNativeRemoteSocksSyntaxWithoutLocalEndpoint() {
        let args = SSHCommandBuilder.arguments(profile: profile(), mode: .reverseDynamic)
        guard let index = args.firstIndex(of: "-R"), args.indices.contains(index + 1) else {
            return #expect(Bool(false), Comment(rawValue: "必须包含远端动态 SOCKS 转发参数"))
        }
        #expect(args[index + 1] == "127.0.0.1:17890")
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(!(args[index + 1].contains("127.0.0.1:7897")))
    }

    @Test func testMixedProtocolUsesHTTPConnectForVerification() {
        let args = CurlProxyProbe.arguments(
            host: "127.0.0.1", port: 8890, protocol: .mixed,
            urlString: CurlProxyProbe.verificationURL, connectTimeout: 2, maxTime: 8
        )
        #expect(args.contains("--proxy"))
        #expect(args.contains("http://127.0.0.1:8890"))
    }

    @Test func testRemoteManagementCommandsKeepHostKeyVerificationAndCommandAsOneArgument() {
        let args = SSHCommandBuilder.remoteCommandArguments(profile: profile(), command: "printf safe")
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(args.contains("BatchMode=yes"))
        #expect(args.last == "printf safe")
        #expect(args[args.count - 2] == "sunyun@10.11.154.192")
    }

    @Test func testHTTPEntryForwardIsLoopbackOnlyAndAppendedAfterMainForward() {
        let entry = SSHCommandBuilder.httpEntryForwardArgument(profile: profile(), localPort: 51_234)
        #expect(entry == "127.0.0.1:7890:127.0.0.1:51234")
        // 动态模式附加入口转发：两条 -R 并存（远端均只绑定 127.0.0.1）
        let args = SSHCommandBuilder.arguments(profile: profile(), mode: .reverseDynamic, httpEntryLocalPort: 51_234)
        let forwards = args.indices.filter { args[$0] == "-R" }.map { args[$0 + 1] }
        #expect(forwards == ["127.0.0.1:17890", "127.0.0.1:7890:127.0.0.1:51234"])
        // 未启用入口时保持单条转发
        let plain = SSHCommandBuilder.arguments(profile: profile(), mode: .reverseDynamic)
        #expect(plain.indices.filter { plain[$0] == "-R" }.count == 1)
    }

    @Test func testPortsAreNumericOnlyInPosition() {
        let args = SSHCommandBuilder.arguments(profile: profile(port: 22), localEndpoint: endpoint)
        // -p 的值参数必须是纯数字
        guard let p = args.firstIndex(of: "-p") else { return #expect(Bool(false), Comment(rawValue: "必须有 -p")) }
        #expect(args[p + 1] == "22")
        #expect(args[p + 1].allSatisfy { $0.isNumber })
        // 端口只能出现在 -p 值与 -R 转发串中
        guard let r = args.firstIndex(of: "-R") else { return #expect(Bool(false), Comment(rawValue: "必须有 -R")) }
        #expect(args[r + 1].contains(":7890:"))
    }

    // MARK: 远端探测命令（无用户自由文本）

    @Test func testRemoteProbeArgumentsShape() {
        let args = RemoteProbeCommand.arguments(
            profile: profile(), remotePort: 7890,
            protocol: .http, urlString: "https://www.example.com/"
        )
        // agent 模式：10 元素，逐字精确断言
        #expect(args == [
            "-p", "20064",
            "-o", "StrictHostKeyChecking=yes",   // 远端探测同样强制主机密钥校验
            "-o", "ConnectTimeout=10",
            "-o", "BatchMode=yes",
            "sunyun@10.11.154.192",
            RemoteProbeCommand.script(remotePort: 7890, protocol: .http, urlString: "https://www.example.com/"),
        ])
        let script = args.last ?? ""
        #expect(script.contains("command -v curl"))
        #expect(script.contains("--proxy http://127.0.0.1:7890"))
        #expect(script.contains("https://www.example.com/"))
        #expect(script.contains(RemoteProbeCommand.noCurlMarker))
    }

    /// identityFile 模式：远端探测与隧道命令的 -i 行为必须一致（否则探测必然认证失败）。
    @Test func testRemoteProbeIdentityFileMatchesTunnelCommand() {
        let spaced = "/Users/sunyun/My Keys/server key.pem"
        let idProfile = profile(authMode: .identityFile, identityPath: spaced)
        let probeArgs = RemoteProbeCommand.arguments(
            profile: idProfile, remotePort: 7890,
            protocol: .http, urlString: "https://www.example.com/"
        )
        let tunnelArgs = SSHCommandBuilder.arguments(profile: idProfile, localEndpoint: endpoint)
        // 两条命令都必须带 -i 且路径逐字一致
        for args in [probeArgs, tunnelArgs] {
            guard let i = args.firstIndex(of: "-i") else {
                return #expect(Bool(false), Comment(rawValue: "identityFile 模式下必须有 -i"))
            }
            #expect(args[i + 1] == spaced)
        }
    }

    @Test func testRemoteProbeSOCKSUsesSocks5Hostname() {
        let script = RemoteProbeCommand.script(
            remotePort: 7891, protocol: .socks5, urlString: "https://www.example.com/"
        )
        #expect(script.contains("--socks5-hostname 127.0.0.1:7891"), Comment(rawValue: "DNS 必须经代理解析"))
        #expect(!(script.contains("--proxy http")))
    }

    /// 远端脚本是最终权威形态：全等断言（任何成分变化都必须显式更新此断言，
    /// 杜绝「审计白名单过宽放行注入成分」的假阴性）。
    @Test func testRemoteProbeScriptIsExactConstant() {
        #expect(RemoteProbeCommand.script(
                remotePort: 7890, protocol: .http, urlString: "https://www.example.com/"
            ) == "if ! command -v curl >/dev/null 2>&1; then echo \(RemoteProbeCommand.noCurlMarker); exit 0; fi; "
                + "exec curl --noproxy \"\" --proxy http://127.0.0.1:7890 "
                + "--connect-timeout 8 --max-time 8 --silent --show-error "
                + "--output /dev/null --write-out '%{http_code}' 'https://www.example.com/'")
        #expect(RemoteProbeCommand.script(
                remotePort: 1080, protocol: .socks5, urlString: "https://www.example.com/"
            ) == "if ! command -v curl >/dev/null 2>&1; then echo \(RemoteProbeCommand.noCurlMarker); exit 0; fi; "
                + "exec curl --noproxy \"\" --socks5-hostname 127.0.0.1:1080 "
                + "--connect-timeout 8 --max-time 8 --silent --show-error "
                + "--output /dev/null --write-out '%{http_code}' 'https://www.example.com/'")
    }

    /// 带查询串（含 `&`）的业务目标必须整体留在 curl 参数里：
    /// 未加引号时远端 shell 会把 `&` 当后台操作符截断命令，探测恒失败。
    @Test func testRemoteProbeScriptQuotesURLWithQueryParameters() {
        let script = RemoteProbeCommand.script(
            remotePort: 7890, protocol: .http,
            urlString: "https://www.example.com/v1/messages?foo=1&bar=2"
        )
        #expect(script.contains("'https://www.example.com/v1/messages?foo=1&bar=2'"))
        // 引号必须落在 URL 前后，shell 词法下 curl 只收到一个参数
        #expect(!(script.contains("bar=2 ")))
    }

    // MARK: SSH 连接复用（ControlMaster）

    /// 复用套接字路径稳定、按用户隔离、长度低于 UNIX socket 上限，且不同 profile 互不冲突。
    @Test func testMultiplexSocketPathIsStableShortAndUnique() {
        var a = profile()
        a.id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var b = profile()
        b.id = UUID(uuidString: "66666666-7777-8888-9999-AAAAAAAAAAAA")!
        let pathA = SSHMultiplexControl.socketPath(for: a)
        #expect(pathA == SSHMultiplexControl.socketPath(for: a))
        #expect(pathA != SSHMultiplexControl.socketPath(for: b))
        #expect(pathA.hasPrefix("/tmp/barkit-ssh-\(getuid())/"))
        #expect(pathA.hasSuffix(".sock"))
        #expect(pathA.utf8.count < 104, Comment(rawValue: "UNIX socket 路径必须短于 104 字节"))
    }

    /// 主连接参数：启用 ControlMaster、禁用 ControlPersist、ControlPath 指向该 profile 套接字。
    @Test func testMultiplexMasterOptions() {
        let p = profile()
        let options = SSHMultiplexControl.masterOptions(for: p)
        #expect(options.contains("ControlMaster=yes"))
        #expect(options.contains("ControlPersist=no"))
        #expect(options.contains("ControlPath=\(SSHMultiplexControl.socketPath(for: p))"))
        // 真实启动时这些参数必须位于 destination 之前（ssh 在 destination 后不再解析 -o）
        var args = SSHCommandBuilder.arguments(profile: p, localEndpoint: endpoint)
        args.insert(contentsOf: options, at: args.count - 1)
        #expect(args.last == "sunyun@10.11.154.192")
        #expect(args.firstIndex(of: "ControlMaster=yes")! < args.count - 1)
    }

    /// 无控制套接字时探测不启用复用；显式 controlPath 时 -S 必须位于 destination 之前。
    @Test func testRemoteProbeUsesControlSocketOnlyWhenProvided() {
        var p = profile()
        p.id = UUID()
        #expect(SSHMultiplexControl.usableSocketPath(for: p) == nil)
        let base = RemoteProbeCommand.arguments(
            profile: p, remotePort: 7890, protocol: .http, urlString: "https://www.example.com/"
        )
        #expect(!(base.contains("-S")))
        let socket = SSHMultiplexControl.socketPath(for: p)
        let muxed = RemoteProbeCommand.arguments(
            profile: p, remotePort: 7890, protocol: .http,
            urlString: "https://www.example.com/", controlPath: socket
        )
        guard let s = muxed.firstIndex(of: "-S") else {
            return #expect(Bool(false), Comment(rawValue: "复用探测必须带 -S"))
        }
        #expect(muxed[s + 1] == socket)
        #expect(muxed[muxed.count - 2] == "sunyun@10.11.154.192")
        #expect(muxed.last == base.last)
        #expect(muxed.contains("StrictHostKeyChecking=yes"), Comment(rawValue: "复用路径同样保留主机密钥校验"))
    }

    /// 只有真实 UNIX socket 才被视为可复用主连接；普通文件/不存在都不算。
    @Test func testUsableSocketPathDetectsRealSocket() throws {
        var p = profile()
        p.id = UUID()
        let path = SSHMultiplexControl.socketPath(for: p)
        #expect(SSHMultiplexControl.prepare(for: p))
        defer { SSHMultiplexControl.removeSocket(for: p) }
        #expect(SSHMultiplexControl.usableSocketPath(for: p) == nil)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            dest.copyBytes(from: bytes)
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(rc == 0, Comment(rawValue: "测试用 UNIX socket 应能绑定：\(String(cString: strerror(errno)))"))
        #expect(SSHMultiplexControl.usableSocketPath(for: p) == path)

        // 换成同名普通文件 → 不再视为可用套接字
        close(fd)
        SSHMultiplexControl.removeSocket(for: p)
        FileManager.default.createFile(atPath: path, contents: Data())
        #expect(SSHMultiplexControl.usableSocketPath(for: p) == nil)
    }
}
