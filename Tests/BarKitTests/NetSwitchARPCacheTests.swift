import Darwin
import Foundation
@testable import NetSwitchModule
import Testing

/// 构造一条 IPv4 ARP 路由消息（`rt_msghdr` + `sockaddr_in` + `sockaddr_dl`），
/// 与内核 `NET_RT_FLAGS / RTF_LLINFO` 返回的布局一致，供解析器单测使用。
private func arpRecord(ip: String, mac: [UInt8]) -> [UInt8] {
    let headerSize = MemoryLayout<rt_msghdr>.size

    var sin = sockaddr_in()
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sin.sin_family = UInt8(AF_INET)
    inet_pton(AF_INET, ip, &sin.sin_addr)
    let sinBytes = withUnsafeBytes(of: sin) { Array($0) }

    var sdlBytes: [UInt8] = [
        UInt8(8 + mac.count), UInt8(AF_LINK), 0, 0, 0, 0, UInt8(mac.count), 0,
    ] + mac
    // 地址按 4 字节对齐
    let padding = (4 - (sdlBytes.count % 4)) % 4
    sdlBytes += [UInt8](repeating: 0, count: padding)

    var header = rt_msghdr()
    header.rtm_msglen = UInt16(headerSize + sinBytes.count + sdlBytes.count)
    header.rtm_version = UInt8(RTM_VERSION)
    header.rtm_type = UInt8(RTM_GET)
    header.rtm_addrs = RTA_DST | RTA_GATEWAY
    let headerBytes = withUnsafeBytes(of: header) { Array($0) }
    return headerBytes + sinBytes + sdlBytes
}

@Suite("NetSwitch ARP 缓存零 fork 查询")
struct NetSwitchARPCacheTests {
    @Test("解析路由消息流得到 IP → MAC")
    func parsesSyntheticRecords() {
        let bytes = arpRecord(ip: "192.168.0.1", mac: [0x9c, 0x47, 0x82, 0x94, 0x9f, 0x68])
            + arpRecord(ip: "192.168.0.2", mac: [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        let table = NetSwitchARPCache.parse(bytes)
        #expect(table["192.168.0.1"] == "9c:47:82:94:9f:68")
        #expect(table["192.168.0.2"] == "aa:bb:cc:dd:ee:ff")
        #expect(table.count == 2)
    }

    @Test("截断或非法的记录流安全返回")
    func handlesMalformedData() {
        let record = arpRecord(ip: "10.0.0.1", mac: [1, 2, 3, 4, 5, 6])
        #expect(NetSwitchARPCache.parse([]).isEmpty)
        #expect(NetSwitchARPCache.parse(Array(record.prefix(20))).isEmpty)
        #expect(NetSwitchARPCache.parse(Array(record.prefix(record.count - 3))).isEmpty)
        #expect(NetSwitchARPCache.parse(Array(repeating: 0xFF, count: 64)).isEmpty)
    }

    @Test("网关 MAC 命中 ARP 缓存时零 fork 直接判定")
    func probeRouterUsesARPCacheFastPath() {
        var calls = 0
        let manager = NetSwitchNetworkManager(
            runner: { _, _ in
                calls += 1
                return (1, "")
            },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: nil,
            arpCacheLookup: { ["192.168.1.2": "aa-bb-cc-dd-ee-ff"] }
        )
        let result = manager.probeRouter(ip: "192.168.1.2", expectedMAC: "AA:BB:CC:DD:EE:FF", retries: 2)
        #expect(result.reachable)
        #expect(result.matchesExpected)
        #expect(result.mac == "aa:bb:cc:dd:ee:ff")
        #expect(calls == 0)
    }

    @Test("ARP 缓存 MAC 不匹配时回退 ping + arp 实测")
    func probeRouterFallsBackOnCacheMismatch() {
        var commands: [String] = []
        let manager = NetSwitchNetworkManager(
            runner: { executable, args in
                commands.append("\(executable) \(args.joined(separator: " "))")
                if executable == "/sbin/ping" { return (0, "") }
                if executable == "/usr/sbin/arp" { return (0, "? (192.168.1.2) at aa:bb:cc:dd:ee:ff on en0") }
                return (1, "")
            },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: nil,
            arpCacheLookup: { ["192.168.1.2": "11:22:33:44:55:66"] }
        )
        let result = manager.probeRouter(ip: "192.168.1.2", expectedMAC: "aa:bb:cc:dd:ee:ff", retries: 1)
        #expect(result.reachable)
        #expect(result.matchesExpected)
        #expect(commands.count == 2)
        #expect(commands.first?.hasPrefix("/sbin/ping") == true)
        #expect(commands.last?.hasPrefix("/usr/sbin/arp") == true)
    }

    @Test("ARP 缓存未命中时回退 ping + arp 实测且空预期不误命中")
    func probeRouterFallsBackOnCacheMiss() {
        var pingCalls = 0
        let manager = NetSwitchNetworkManager(
            runner: { executable, _ in
                if executable == "/sbin/ping" { pingCalls += 1; return (0, "") }
                if executable == "/usr/sbin/arp" { return (0, "? (192.168.1.2) at aa:bb:cc:dd:ee:ff on en0") }
                return (1, "")
            },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: nil,
            arpCacheLookup: { [:] }
        )
        let matched = manager.probeRouter(ip: "192.168.1.2", expectedMAC: "aa:bb:cc:dd:ee:ff", retries: 1)
        #expect(matched.matchesExpected)
        #expect(pingCalls == 1)

        // expectedMAC 为空串时绝不因缓存短路
        let empty = NetSwitchNetworkManager(
            runner: { executable, _ in
                if executable == "/sbin/ping" { pingCalls += 1; return (0, "") }
                if executable == "/usr/sbin/arp" { return (0, "? (192.168.1.2) at aa:bb:cc:dd:ee:ff on en0") }
                return (1, "")
            },
            linkProbe: { _ in (true, "192.168.1.100") },
            configSource: nil,
            arpCacheLookup: { ["192.168.1.2": ""] }
        )
        let emptyResult = empty.probeRouter(ip: "192.168.1.2", expectedMAC: "", retries: 1)
        #expect(!emptyResult.matchesExpected)
        #expect(pingCalls == 2)
    }

    @Test("真实 ARP 表读取不崩溃且格式合法")
    func realTableReadIsWellFormed() {
        let table = NetSwitchARPCache.read()
        for (ip, mac) in table {
            let octets = ip.split(separator: ".")
            #expect(octets.count == 4)
            #expect(mac.count == 17)
        }
    }
}
