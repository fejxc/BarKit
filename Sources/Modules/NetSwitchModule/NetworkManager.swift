import CoreKit
import Foundation
import Darwin

/// 由 NetSwitch/src/NetworkManager.swift 迁入；移除了旧 LogStore 与 LaunchAgentHelper 胶水。
/// 通过注入命令执行器（默认真实 Shell.run）支持单元测试。
public enum NetSwitchShell {
    public static func run(_ executable: String, _ args: [String]) -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let result = ProcessRunLimit.collect(proc, stdout: pipe, timeout: 10)
            let output = String(data: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (proc.isRunning ? -1 : proc.terminationStatus, output)
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

/// 线程安全：仅持有初始化时注入的不可变闭包，探测/切换可安全在后台队列调用。
public final class NetSwitchNetworkManager: @unchecked Sendable {
    public typealias Runner = (String, [String]) -> (status: Int32, output: String)
    public typealias LinkProbe = (String) -> (isActive: Bool, ip: String?)
    public typealias ARPCacheLookup = () -> [String: String]
    private let run: Runner
    private let linkProbe: LinkProbe
    /// 只读查询优先走 preferences.plist（零 fork）；nil 表示仅使用 networksetup。
    private let configSource: NetSwitchSystemConfigSource?
    /// 网关 MAC 优先查内核 ARP 表（零 fork）；未命中或与预期不符时回退 ping + arp 实测。
    private let arpCacheLookup: ARPCacheLookup

    public init(
        runner: @escaping Runner = NetSwitchShell.run,
        linkProbe: LinkProbe? = nil,
        configSource: NetSwitchSystemConfigSource? = NetSwitchSystemConfigReader.shared,
        arpCacheLookup: ARPCacheLookup? = nil
    ) {
        self.run = runner
        self.linkProbe = linkProbe ?? { NetSwitchNetworkManager.realLinkProbe(interface: $0) }
        self.configSource = configSource
        self.arpCacheLookup = arpCacheLookup ?? { NetSwitchARPCache.read() }
    }

    static func realLinkProbe(interface: String) -> (isActive: Bool, ip: String?) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (false, nil) }
        defer { freeifaddrs(ifaddr) }
        var isActive = false
        var ip: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let info = current.pointee
            if String(cString: info.ifa_name) == interface {
                if (Int32(info.ifa_flags) & IFF_UP) != 0 && (Int32(info.ifa_flags) & IFF_RUNNING) != 0 { isActive = true }
                if let addr = info.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                    var hostname = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    if inet_ntop(AF_INET, &sin.sin_addr, &hostname, socklen_t(INET_ADDRSTRLEN)) != nil {
                        ip = String(cString: hostname)
                    }
                }
            }
            ptr = info.ifa_next
        }
        return (isActive, ip)
    }

    func normalizeMAC(_ raw: String) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: ":")
        let parts = cleaned.split(separator: ":").map { part -> String in
            part.count == 1 ? "0\(part)" : String(part)
        }
        return parts.joined(separator: ":")
    }

    func listLocations() -> [String] {
        if let cached = configSource?.read(), !cached.locations.isEmpty {
            return cached.locations
        }
        let res = run("/usr/sbin/networksetup", ["-listlocations"])
        guard res.status == 0 else { return [] }
        return res.output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func getCurrentLocation() -> String {
        if let cached = configSource?.read(), cached.currentLocation != "Unknown" {
            return cached.currentLocation
        }
        let res = run("/usr/sbin/networksetup", ["-getcurrentlocation"])
        return res.status == 0 ? res.output : "Unknown"
    }

    @discardableResult
    func switchLocation(to location: String) -> Bool {
        let ok = run("/usr/sbin/networksetup", ["-switchtolocation", location]).status == 0
        if ok { configSource?.invalidate() }
        return ok
    }

    func applyHomeManualConfig(_ config: NetSwitchConfig) -> (success: Bool, message: String) {
        let ip = config.homeIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let mask = config.homeSubnetMask.trimmingCharacters(in: .whitespacesAndNewlines)
        let gw = config.homeGateway.trimmingCharacters(in: .whitespacesAndNewlines)
        let dnsTokens = config.homeDNS
            .replacingOccurrences(of: "，", with: ",")
            .split { $0 == "," || $0 == " " || $0 == "\n" || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard isValidIPv4(ip) else { return (false, "本机 IP 格式不正确") }
        guard isValidIPv4(mask) else { return (false, "子网掩码格式不正确") }
        guard isValidIPv4(gw) else { return (false, "网关地址格式不正确") }
        for d in dnsTokens {
            guard isValidIPv4(d) else { return (false, "DNS 格式不正确：\(d)") }
        }

        let locations = listLocations()
        guard locations.contains(config.homeLocation) else {
            return (false, "找不到网络位置「\(config.homeLocation)」")
        }

        let originalLocation = getCurrentLocation()
        if originalLocation != config.homeLocation {
            guard switchLocation(to: config.homeLocation) else {
                return (false, "切换到「\(config.homeLocation)」失败")
            }
        }

        let manualRes = run("/usr/sbin/networksetup", ["-setmanual", config.wifiServiceName, ip, mask, gw])
        configSource?.invalidate()
        guard manualRes.status == 0 else {
            if originalLocation != config.homeLocation { switchLocation(to: originalLocation) }
            return (false, "设置手动 IP 失败：\(manualRes.output)")
        }

        let dnsArgs = ["-setdnsservers", config.wifiServiceName] + (dnsTokens.isEmpty ? ["Empty"] : dnsTokens)
        let dnsRes = run("/usr/sbin/networksetup", dnsArgs)
        configSource?.invalidate()
        guard dnsRes.status == 0 else {
            if originalLocation != config.homeLocation { switchLocation(to: originalLocation) }
            return (false, "设置 DNS 失败：\(dnsRes.output)")
        }

        if originalLocation != config.homeLocation { switchLocation(to: originalLocation) }
        return (true, "已保存并应用到「\(config.homeLocation)」")
    }

    func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard let num = Int(part), num >= 0, num <= 255 else { return false }
        }
        return true
    }

    /// Zero-fork in-process check using POSIX getifaddrs()（测试可注入 linkProbe）。
    func getInterfaceIPv4(interface: String) -> (isActive: Bool, ip: String?) {
        linkProbe(interface)
    }

    func getInterfaceSnapshot(interface: String, serviceName: String) -> InterfaceSnapshot {
        var snap = InterfaceSnapshot()
        let link = getInterfaceIPv4(interface: interface)
        snap.isActive = link.isActive
        if let ip = link.ip, !ip.isEmpty {
            snap.ipAddress = ip
        } else {
            snap.ipAddress = snap.isActive ? "正在获取…" : "未连接"
        }

        if let service = configSource?.read()?.service(named: serviceName) {
            snap.isManual = service.isManual
            snap.router = service.router
            snap.dns = service.dns
            return snap
        }

        let infoRes = run("/usr/sbin/networksetup", ["-getinfo", serviceName])
        if infoRes.status == 0 {
            snap.isManual = infoRes.output.contains("Manual Configuration")
            for line in infoRes.output.split(separator: "\n") where line.hasPrefix("Router:") {
                snap.router = line.replacingOccurrences(of: "Router:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }

        let dnsRes = run("/usr/sbin/networksetup", ["-getdnsservers", serviceName])
        if dnsRes.status == 0 {
            snap.dns = dnsRes.output.contains("There aren't any DNS Servers")
                ? "自动 (DHCP)"
                : dnsRes.output.split(separator: "\n").joined(separator: ", ")
        }
        return snap
    }

    func probeRouter(ip: String, expectedMAC: String, retries: Int = 2) -> RouterProbeResult {
        let normalizedExpected = normalizeMAC(expectedMAC)
        // 稳态快路径：网关 MAC 已在 ARP 表且与预期一致 —— 零 fork 直接命中，
        // 跳过 ping（最多 1s 等待）与 arp 两个子进程。仅在明确匹配时短路；
        // 缓存缺失或不匹配一律回退实测，避免陈旧条目误判。
        if !normalizedExpected.isEmpty,
           let cached = arpCacheLookup()[ip] {
            let normalizedCached = normalizeMAC(cached)
            if normalizedCached == normalizedExpected {
                return RouterProbeResult(reachable: true, mac: normalizedCached, matchesExpected: true)
            }
        }
        for attempt in 1...max(1, retries) {
            let pingRes = run("/sbin/ping", ["-c", "1", "-t", "1", ip])
            if pingRes.status == 0 {
                let arpRes = run("/usr/sbin/arp", ["-n", ip])
                if arpRes.status == 0, let rawMAC = extractMAC(from: arpRes.output) {
                    let norm = normalizeMAC(rawMAC)
                    return RouterProbeResult(reachable: true, mac: norm, matchesExpected: norm == normalizedExpected)
                }
                return RouterProbeResult(reachable: true, mac: nil, matchesExpected: false)
            }
            if attempt < retries { Thread.sleep(forTimeInterval: 0.8) }
        }
        return RouterProbeResult(reachable: false, mac: nil, matchesExpected: false)
    }

    private func extractMAC(from arpOutput: String) -> String? {
        guard let atRange = arpOutput.range(of: " at ") else { return nil }
        let rest = arpOutput[atRange.upperBound...]
        guard let token = rest.split(separator: " ").first else { return nil }
        let mac = String(token)
        return (mac == "(incomplete)" || mac.isEmpty) ? nil : mac
    }
}
