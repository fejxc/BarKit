import CoreKit
import Foundation
import ModuleAPI

/// 由 NetSwitch/src/Config.swift 迁入并改名为 NetSwitchConfig。
/// 缺字段兼容：所有字段均通过 decodeIfPresent 回落到默认值。
struct NetSwitchConfig: Codable, Equatable {
    var homeLocation: String = "Home"
    var autoLocation: String = "Automatic"
    var wifiInterface: String = "en0"
    var wifiServiceName: String = "Wi-Fi"
    var sideRouterIP: String = "192.168.1.2"
    var sideRouterMAC: String = ""
    var homeIP: String = "192.168.1.100"
    var homeSubnetMask: String = "255.255.255.0"
    var homeGateway: String = "192.168.1.2"
    var homeDNS: String = "192.168.1.2"
    var autoSwitchEnabled: Bool = true
    var notifyOnSwitch: Bool = true
    var cooldownSeconds: Int = 8

    static let legacySuiteName = "com.user.netswitch"
    static let legacyDefaultsKey = "com.user.netswitch.config"
    static let moduleID = "netswitch"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        homeLocation = try c.decodeIfPresent(String.self, forKey: .homeLocation) ?? "Home"
        autoLocation = try c.decodeIfPresent(String.self, forKey: .autoLocation) ?? "Automatic"
        wifiInterface = try c.decodeIfPresent(String.self, forKey: .wifiInterface) ?? "en0"
        wifiServiceName = try c.decodeIfPresent(String.self, forKey: .wifiServiceName) ?? "Wi-Fi"
        sideRouterIP = try c.decodeIfPresent(String.self, forKey: .sideRouterIP) ?? "192.168.1.2"
        sideRouterMAC = try c.decodeIfPresent(String.self, forKey: .sideRouterMAC) ?? ""
        homeIP = try c.decodeIfPresent(String.self, forKey: .homeIP) ?? "192.168.1.100"
        homeSubnetMask = try c.decodeIfPresent(String.self, forKey: .homeSubnetMask) ?? "255.255.255.0"
        homeGateway = try c.decodeIfPresent(String.self, forKey: .homeGateway) ?? "192.168.1.2"
        homeDNS = try c.decodeIfPresent(String.self, forKey: .homeDNS) ?? "192.168.1.2"
        autoSwitchEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSwitchEnabled) ?? true
        notifyOnSwitch = try c.decodeIfPresent(Bool.self, forKey: .notifyOnSwitch) ?? true
        cooldownSeconds = try c.decodeIfPresent(Int.self, forKey: .cooldownSeconds) ?? 8
    }

    /// 首次加载 `netswitch.json` 不存在时，从旧 UserDefaults 无损迁移并落盘。
    static func load(
        store: ModuleConfigStore,
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacySuiteName)
    ) -> NetSwitchConfig {
        if !store.exists,
           let data = legacyDefaults?.data(forKey: legacyDefaultsKey),
           let legacy = try? JSONDecoder().decode(NetSwitchConfig.self, from: data) {
            store.save(legacy)
            return legacy
        }
        return store.load(NetSwitchConfig.self, default: NetSwitchConfig())
    }

    func save(to store: ModuleConfigStore) {
        store.save(self)
    }
}

struct InterfaceSnapshot {
    var isActive: Bool = false
    var ipAddress: String = "未连接"
    var router: String = "-"
    var dns: String = "-"
    var isManual: Bool = false
}

struct RouterProbeResult {
    var reachable: Bool
    var mac: String?
    var matchesExpected: Bool
}

/// 防抖决策纯逻辑（供单元测试覆盖）。
struct NetSwitchDebouncer {
    var cooldownSeconds: Int = 8
    private(set) var lastSwitchDate: Date = .distantPast

    mutating func shouldEvaluate(now: Date, force: Bool, autoSwitchEnabled: Bool) -> Bool {
        if !force && !autoSwitchEnabled { return false }
        if !force && now.timeIntervalSince(lastSwitchDate) < TimeInterval(max(0, cooldownSeconds)) {
            return false
        }
        return true
    }

    mutating func recordSwitch(now: Date = Date()) {
        lastSwitchDate = now
    }
}

/// 状态映射：Automatic 与 Home 都是正常态（.idle），探测/切换中 .checking，仅 networksetup 失败 .error。
enum NetSwitchHealthMapper {
    static func health(isChecking: Bool, lastCommandFailed: Bool) -> ModuleHealth {
        if isChecking { return .checking }
        if lastCommandFailed { return .error }
        return .idle
    }
}
