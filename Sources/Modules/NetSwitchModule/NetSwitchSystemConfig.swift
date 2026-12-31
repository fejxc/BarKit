import Foundation

/// 从系统网络配置 `preferences.plist` 零 fork 解析出的位置与服务快照。
/// 语义对齐 `networksetup -listlocations / -getcurrentlocation / -getinfo / -getdnsservers`。
public struct NetSwitchSystemConfig: Sendable, Equatable {
    public struct Service: Sendable, Equatable {
        public var isManual: Bool
        public var router: String
        public var dns: String

        public init(isManual: Bool, router: String, dns: String) {
            self.isManual = isManual
            self.router = router
            self.dns = dns
        }
    }

    public var locations: [String]
    public var currentLocation: String
    public var services: [String: Service]

    public init(locations: [String], currentLocation: String, services: [String: Service]) {
        self.locations = locations
        self.currentLocation = currentLocation
        self.services = services
    }

    public func service(named name: String) -> Service? {
        services[name]
    }
}

/// 纯函数解析器，便于用固件样例做单元测试。
public enum NetSwitchSystemConfigParser {
    public static func parse(data: Data) -> NetSwitchSystemConfig? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = plist as? [String: Any] else { return nil }
        return parse(root: root)
    }

    static func parse(root: [String: Any]) -> NetSwitchSystemConfig? {
        guard let sets = root["Sets"] as? [String: [String: Any]], !sets.isEmpty else { return nil }
        let allServices = root["NetworkServices"] as? [String: [String: Any]] ?? [:]

        var locations: [String] = []
        for set in sets.values {
            if let name = set["UserDefinedName"] as? String, !name.isEmpty {
                locations.append(name)
            }
        }
        locations.sort()

        let currentKey = (root["CurrentSet"] as? String)
            .flatMap { $0.split(separator: "/").last }
            .map(String.init)
        let currentSet = currentKey.flatMap { sets[$0] }
        let currentLocation = (currentSet?["UserDefinedName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"

        var services: [String: NetSwitchSystemConfig.Service] = [:]
        if let entries = (currentSet?["Network"] as? [String: Any])?["Service"] as? [String: [String: Any]] {
            for (id, raw) in entries {
                let entry = resolve(raw, id: id, allServices: allServices)
                let name = (entry["UserDefinedName"] as? String)
                    ?? ((entry["Interface"] as? [String: Any])?["UserDefinedName"] as? String)
                guard let name, !name.isEmpty else { continue }

                let ipv4 = entry["IPv4"] as? [String: Any] ?? [:]
                let method = ipv4["ConfigMethod"] as? String ?? ""
                let router = ipv4["Router"] as? String ?? ""
                let dnsServers = ((entry["DNS"] as? [String: Any])?["ServerAddresses"] as? [String]) ?? []
                let dns = dnsServers.isEmpty ? "自动 (DHCP)" : dnsServers.joined(separator: ", ")
                services[name] = NetSwitchSystemConfig.Service(isManual: method == "Manual", router: router, dns: dns)
            }
        }
        return NetSwitchSystemConfig(locations: locations, currentLocation: currentLocation, services: services)
    }

    /// 位置内的服务条目可能只是 `__LINK__` 引用，内联字段则覆盖链接目标。
    private static func resolve(_ raw: [String: Any], id: String, allServices: [String: [String: Any]]) -> [String: Any] {
        guard let link = raw["__LINK__"] as? String else { return raw }
        let linkedID = link.split(separator: "/").last.map(String.init) ?? id
        guard let base = allServices[linkedID] else { return raw }
        return base.merging(raw) { _, override in override }
    }
}

/// 读取并缓存解析结果：以 `stat` 的 mtime + size 作为失效键，配置未变时零解析开销。
public protocol NetSwitchSystemConfigSource: AnyObject, Sendable {
    func read() -> NetSwitchSystemConfig?
    func invalidate()
}

public final class NetSwitchSystemConfigReader: NetSwitchSystemConfigSource, @unchecked Sendable {
    public static let defaultPlistURL = URL(fileURLWithPath: "/Library/Preferences/SystemConfiguration/preferences.plist")
    public static let shared = NetSwitchSystemConfigReader()

    private struct CacheEntry {
        var mtime: timespec
        var size: off_t
        var config: NetSwitchSystemConfig?
    }

    private let url: URL
    private let lock = NSLock()
    private var cache: CacheEntry?

    public init(url: URL = NetSwitchSystemConfigReader.defaultPlistURL) {
        self.url = url
    }

    public func read() -> NetSwitchSystemConfig? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }

        lock.lock()
        if let cache,
           cache.mtime.tv_sec == st.st_mtimespec.tv_sec,
           cache.mtime.tv_nsec == st.st_mtimespec.tv_nsec,
           cache.size == st.st_size {
            let config = cache.config
            lock.unlock()
            return config
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: url) else { return nil }
        let config = NetSwitchSystemConfigParser.parse(data: data)

        lock.lock()
        cache = CacheEntry(mtime: st.st_mtimespec, size: st.st_size, config: config)
        lock.unlock()
        return config
    }

    public func invalidate() {
        lock.lock()
        cache = nil
        lock.unlock()
    }
}
