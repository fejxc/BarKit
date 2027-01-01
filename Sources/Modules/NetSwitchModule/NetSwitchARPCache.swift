import Darwin
import Foundation

/// 内核 IPv4 ARP 表读取（`sysctl NET_RT_FLAGS / RTF_LLINFO`）：零 fork 取得 IP → MAC 映射。
/// 只读快照，不修改系统状态；任何失败返回空表，由调用方回退 `ping` + `arp` 实测。
enum NetSwitchARPCache {
    /// 读取当前 ARP 表：IPv4 地址 → 小写 MAC（`aa:bb:cc:dd:ee:ff`）。
    static func read() -> [String: String] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        // 表在两次 sysctl 之间可能增长：ENOMEM 时重试一次
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [:] }
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > 0 {
                return parse(Array(buffer[0..<min(size, buffer.count)]))
            }
            guard errno == ENOMEM else { return [:] }
        }
        return [:]
    }

    /// 纯解析（可单测）：`rt_msghdr` 记录流 → [ip: mac]。
    /// 记录布局：`rt_msghdr` 后按 `rtm_addrs` 位序排列 `sockaddr`（每条地址按 4 字节对齐）；
    /// RTA_DST 为 `sockaddr_in`（偏移 4 起 4 字节 IPv4），RTA_GATEWAY 为 `sockaddr_dl`
    ///（偏移 5/6 为名称/链路地址长度，数据区自偏移 8 起）。
    static func parse(_ bytes: [UInt8]) -> [String: String] {
        bytes.withUnsafeBytes { raw in
            var table: [String: String] = [:]
            let headerSize = MemoryLayout<rt_msghdr>.size
            let masks: [Int32] = [RTA_DST, RTA_GATEWAY, RTA_NETMASK, RTA_GENMASK, RTA_IFP, RTA_IFA, RTA_AUTHOR, RTA_BRD]
            var offset = 0
            while offset + headerSize <= raw.count {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let recordLength = Int(header.rtm_msglen)
                guard recordLength >= headerSize, offset + recordLength <= raw.count else { break }
                let recordEnd = offset + recordLength
                let flags = header.rtm_addrs
                var cursor = offset + headerSize
                var ip: String?
                var mac: String?
                for mask in masks where (flags & mask) != 0 {
                    guard cursor + 2 <= recordEnd else { break }
                    let addressLength = Int(raw.load(fromByteOffset: cursor, as: UInt8.self))
                    guard addressLength > 0 else { break }
                    let addressEnd = min(cursor + addressLength, recordEnd)
                    let family = raw.load(fromByteOffset: cursor + 1, as: UInt8.self)
                    if mask == RTA_DST, family == UInt8(AF_INET), cursor + 8 <= addressEnd {
                        ip = ipv4String(raw, at: cursor + 4)
                    } else if mask == RTA_GATEWAY, family == UInt8(AF_LINK), cursor + 8 <= addressEnd {
                        let nameLength = Int(raw.load(fromByteOffset: cursor + 5, as: UInt8.self))
                        let addressCount = Int(raw.load(fromByteOffset: cursor + 6, as: UInt8.self))
                        let macStart = cursor + 8 + nameLength
                        if addressCount == 6, macStart + 6 <= addressEnd {
                            mac = macString(raw, at: macStart)
                        }
                    }
                    cursor += (addressLength + 3) & ~3
                }
                if let ip, let mac { table[ip] = mac }
                offset = recordEnd
            }
            return table
        }
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func ipv4String(_ raw: UnsafeRawBufferPointer, at start: Int) -> String {
        let a = raw.load(fromByteOffset: start, as: UInt8.self)
        let b = raw.load(fromByteOffset: start + 1, as: UInt8.self)
        let c = raw.load(fromByteOffset: start + 2, as: UInt8.self)
        let d = raw.load(fromByteOffset: start + 3, as: UInt8.self)
        return "\(a).\(b).\(c).\(d)"
    }

    private static func macString(_ raw: UnsafeRawBufferPointer, at start: Int) -> String {
        var chars: [UInt8] = []
        chars.reserveCapacity(17)
        for index in 0..<6 {
            if index > 0 { chars.append(UInt8(ascii: ":")) }
            let value = raw.load(fromByteOffset: start + index, as: UInt8.self)
            chars.append(hexDigits[Int(value >> 4)])
            chars.append(hexDigits[Int(value & 0x0F)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}
