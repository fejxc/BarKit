import Foundation

/// 日志脱敏（纯函数）：过滤 ANSI 控制序列、截断超长行，并遮挡密钥路径 / user@host / IP / 凭据。
public enum LogRedaction {
    public static let maxMessageLength = 2_000

    public struct Options: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let keyPaths = Options(rawValue: 1 << 0)
        public static let userHost = Options(rawValue: 1 << 1)
        public static let ipAddresses = Options(rawValue: 1 << 2)
        public static let tokens = Options(rawValue: 1 << 3)
        public static let all: Options = [.keyPaths, .userHost, .ipAddresses, .tokens]
    }

    public static func sanitize(_ raw: String) -> String {
        // 快速路径：绝大多数日志不含控制字符且未超长，直接零拷贝返回。
        var needsFiltering = false
        var scalarCount = 0
        for c in raw.unicodeScalars {
            scalarCount += 1
            if scalarCount > maxMessageLength {
                needsFiltering = true
                break
            }
            let v = c.value
            if v == 0x1B || v == 0x7F || (v < 0x20 && v != 0x0A && v != 0x09)
                || (v >= 0x80 && v <= 0x9F) || (v >= 0xAD && c.properties.generalCategory == .format) {
                needsFiltering = true
                break
            }
        }
        guard needsFiltering else { return raw }

        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(raw.unicodeScalars.count, maxMessageLength))
        var iter = raw.unicodeScalars.makeIterator()

        while let c = iter.next() {
            if c == "\u{1B}" { // ESC
                var depth = 0
                while let n = iter.next() {
                    if n == "[" && depth == 0 { depth = 1; continue }
                    if n == "]" && depth == 0 { depth = 2; continue }
                    if depth == 1 {
                        if n.value >= 0x40 && n.value <= 0x7E { break }
                    } else if depth == 2 {
                        if n == "\u{07}" || n == "\n" { break }
                        if n == "\u{1B}" {
                            if let next = iter.next(), next == "\\" { break }
                            continue
                        }
                        continue
                    } else {
                        break
                    }
                }
                continue
            }
            let isAllowedControl = (c == "\n" || c == "\t")
            let isC1 = (c.value >= 0x80 && c.value <= 0x9F)
            let isUnicodeFormat = c.properties.generalCategory == .format
            if !isAllowedControl && ((c.value < 0x20) || c.value == 0x7F || isC1 || isUnicodeFormat) { continue }
            out.append(c)
        }
        var s = String(out)
        if s.count > maxMessageLength {
            s = String(s.prefix(maxMessageLength)) + "…(截断)"
        }
        return s
    }

    public static func redact(_ message: String, options: Options = .all) -> String {
        guard !message.isEmpty else { return message }

        // 单遍 UTF-8 扫描提取字符特征，跳过不可能命中的规则，普通日志实现零扫描零拷贝。
        var hasDot = false
        var hasAt = false
        var hasSlash = false
        var hasDigit = false
        var hasColonOrEq = false
        var hasDash = false
        var hasSpace = false
        var hexRun = 0
        var maxHexRun = 0
        var asciiAlnumCount = 0

        for byte in message.utf8 {
            switch byte {
            case 0x2E: hasDot = true; hexRun = 0       // '.'
            case 0x40: hasAt = true; hexRun = 0        // '@'
            case 0x2F: hasSlash = true; hexRun = 0     // '/'
            case 0x3A, 0x3D: hasColonOrEq = true; hexRun = 0 // ':' '='
            case 0x2D: hasDash = true; hexRun = 0      // '-'
            case 0x20, 0x09: hasSpace = true; hexRun = 0
            case 0x30...0x39:
                hasDigit = true
                asciiAlnumCount += 1
                hexRun += 1
                if hexRun > maxHexRun { maxHexRun = hexRun }
            case 0x41...0x46, 0x61...0x66:
                asciiAlnumCount += 1
                hexRun += 1
                if hexRun > maxHexRun { maxHexRun = hexRun }
            case 0x47...0x5A, 0x67...0x7A:
                asciiAlnumCount += 1
                hexRun = 0
            default:
                hexRun = 0
            }
        }

        // 关键词前置判断：仅在消息里真的出现对应特征/关键词时才执行脱敏（绝大多数日志零处理）。
        // 关键词匹配用纯字节扫描（ASCII 不区分大小写），避免 lowercased()/String.contains 的分配与 Unicode 迭代。
        let checkKeySSH = options.contains(.keyPaths) && hasSlash && message.contains("/.ssh/")
        let checkKeyFile = options.contains(.keyPaths) && hasDot && containsAnyASCII(message, Self.keyFileKeywords)
        let checkUserHost = options.contains(.userHost) && hasAt
        let checkIP = options.contains(.ipAddresses) && hasDot && hasDigit
        let checkBearer = options.contains(.tokens) && hasSpace && asciiAlnumCount >= 13
            && containsAnyASCII(message, Self.bearerKeywords)
        let checkKV = options.contains(.tokens) && hasColonOrEq && asciiAlnumCount >= 13
            && containsAnyASCII(message, Self.kvKeywords)
        let checkPrefixed = options.contains(.tokens) && hasDash && asciiAlnumCount >= 18
            && containsAnyASCII(message, Self.prefixedKeywords)
        let checkHex = options.contains(.tokens) && maxHexRun >= 32
        let checkSSHPubKey = options.contains(.tokens) && hasDash && hasSpace && asciiAlnumCount >= 26
            && containsAnyASCII(message, Self.sshKeyKeywords)

        guard checkKeySSH || checkKeyFile || checkUserHost || checkIP || checkBearer || checkKV || checkPrefixed || checkHex || checkSSHPubKey else {
            return message
        }

        // 纯 Swift 字节级匹配，避免 NSMutableString / NSRegularExpression（ICU）的桥接与多趟全串扫描。
        var bytes = Array(message.utf8)
        if checkKeySSH { bytes = applyPass(bytes, Self.findKeyPathSSH) }
        if checkKeyFile { bytes = applyPass(bytes, Self.findKeyPathFile) }
        if checkUserHost { bytes = applyPass(bytes, Self.findUserHost) }
        if checkIP { bytes = applyPass(bytes, Self.findIPv4) }
        if checkBearer { bytes = applyPass(bytes, Self.findBearer) }
        if checkKV { bytes = applyPass(bytes, Self.findKV) }
        if checkPrefixed { bytes = applyPass(bytes, Self.findPrefixed) }
        if checkHex { bytes = applyPass(bytes, Self.findHex) }
        if checkSSHPubKey { bytes = applyPass(bytes, Self.findSSHPubKey) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func sanitizeForStorage(_ raw: String) -> String {
        redact(sanitize(raw), options: .all)
    }

    // MARK: - 前置特征判断

    private static let keyFileKeywords: [[UInt8]] = ["pem", "key", "p12", "pfx"].map { Array($0.utf8) }
    private static let bearerKeywords: [[UInt8]] = ["bearer", "basic", "token"].map { Array($0.utf8) }
    private static let kvKeywords: [[UInt8]] = ["token", "key", "secret", "password"].map { Array($0.utf8) }
    private static let prefixedKeywords: [[UInt8]] = ["sk-", "gh"].map { Array($0.utf8) }
    private static let sshKeyKeywords: [[UInt8]] = ["ssh-"].map { Array($0.utf8) }

    /// 纯字节关键词匹配（ASCII 不区分大小写）；无分配，替代 lowercased()+contains 的前置判断。
    private static func containsAnyASCII(_ message: String, _ keywords: [[UInt8]]) -> Bool {
        let contiguous = message.utf8.withContiguousStorageIfAvailable { hay in
            scan(hay, keywords)
        }
        if let contiguous { return contiguous }
        let bytes = Array(message.utf8)
        return bytes.withUnsafeBufferPointer { scan($0, keywords) }
    }

    private static func scan(_ hay: UnsafeBufferPointer<UInt8>, _ keywords: [[UInt8]]) -> Bool {
        let n = hay.count
        guard n > 0 else { return false }
        for keyword in keywords {
            let m = keyword.count
            guard m <= n else { continue }
            var i = 0
            outer: while i <= n - m {
                var j = 0
                while j < m {
                    var b = hay[i + j]
                    if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                    if b != keyword[j] { i += 1; continue outer }
                    j += 1
                }
                return true
            }
        }
        return false
    }

    // MARK: - 字节级匹配引擎

    private struct RedactionMatch {
        var start: Int
        var end: Int
        var replacement: [UInt8]
    }

    private typealias Finder = (UnsafeBufferPointer<UInt8>, Int) -> RedactionMatch?

    /// 对输入应用一趟替换；无命中时原样返回（不产生新数组）。
    private static func applyPass(_ input: [UInt8], _ finder: Finder) -> [UInt8] {
        input.withUnsafeBufferPointer { buf -> [UInt8] in
            let n = buf.count
            var out: [UInt8]?
            var cursor = 0
            var search = 0
            while search < n, let m = finder(buf, search) {
                if out == nil {
                    out = []
                    out!.reserveCapacity(n)
                }
                out!.append(contentsOf: buf[cursor..<m.start])
                out!.append(contentsOf: m.replacement)
                cursor = m.end
                search = m.end
            }
            guard var result = out else { return input }
            result.append(contentsOf: buf[cursor..<n])
            return result
        }
    }

    private static let keyPathReplacement = Array("[密钥路径]".utf8)
    private static let keyFileReplacement = Array("[密钥文件]".utf8)
    private static let userHostReplacement = Array("[用户@主机]".utf8)
    private static let ipReplacement = Array("[IP]".utf8)
    private static let credentialReplacement = Array("[凭据]".utf8)
    private static let hexReplacement = Array("[十六进制串]".utf8)
    private static let pubKeyReplacement = Array("[公钥内容]".utf8)
    private static let bearerSuffix = Array(" [凭据]".utf8)
    private static let kvSuffix = Array("=[凭据]".utf8)

    @inline(__always) private static func lowerByte(_ b: UInt8) -> UInt8 {
        b >= 0x41 && b <= 0x5A ? b &+ 0x20 : b
    }

    @inline(__always) private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    @inline(__always) private static func isSpaceByte(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// `[\w.\-]` 与路径分隔符；非 ASCII 字节按 `\w`（Unicode 单词字符）一并纳入。
    @inline(__always) private static func isPathByte(_ b: UInt8) -> Bool {
        b >= 0x80 || isWordByte(b) || b == 0x2E || b == 0x2D || b == 0x2F
    }

    @inline(__always) private static func isTokenByte(_ b: UInt8) -> Bool {
        isWordByte(b) || b == 0x2E || b == 0x7E || b == 0x2B || b == 0x2F || b == 0x3D || b == 0x2D
    }

    @inline(__always) private static func isHostByte(_ b: UInt8) -> Bool {
        isWordByte(b) && b != 0x5F || b == 0x2E || b == 0x2D
    }

    @inline(__always) private static func isUserByte(_ b: UInt8) -> Bool {
        isHostByte(b) || b == 0x5F
    }

    @inline(__always) private static func isUserStartByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    @inline(__always) private static func isHexByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    @inline(__always) private static func isBase64Byte(_ b: UInt8) -> Bool {
        isWordByte(b) || b == 0x2B || b == 0x2F || b == 0x3D
    }

    @inline(__always) private static func isPrefixedTokenByte(_ b: UInt8) -> Bool {
        isWordByte(b) || b == 0x2D
    }

    /// ASCII 字面量不区分大小写匹配（字面量需为小写）。
    private static func matchASCII(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, _ literal: StaticString) -> Int? {
        let len = literal.utf8CodeUnitCount
        guard i >= 0, i + len <= buf.count else { return nil }
        return literal.utf8Start.withMemoryRebound(to: UInt8.self, capacity: len) { ptr in
            for k in 0..<len where lowerByte(buf[i + k]) != ptr[k] { return nil }
            return len
        }
    }

    /// ASCII 字面量区分大小写匹配。
    private static func matchExact(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, _ literal: StaticString) -> Int? {
        let len = literal.utf8CodeUnitCount
        guard i >= 0, i + len <= buf.count else { return nil }
        return literal.utf8Start.withMemoryRebound(to: UInt8.self, capacity: len) { ptr in
            for k in 0..<len where buf[i + k] != ptr[k] { return nil }
            return len
        }
    }

    // MARK: - 各脱敏规则

    /// `(?:~|/[\w.\-]+(?:/[\w.\-]+)*)/\.ssh/[^\s"']+` → `[密钥路径]`
    private static func findKeyPathSSH(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i + 6 <= n {
            if buf[i] == 0x2F, buf[i + 1] == 0x2E, buf[i + 2] == 0x73, buf[i + 3] == 0x73, buf[i + 4] == 0x68, buf[i + 5] == 0x2F {
                var e = i + 6
                while e < n {
                    let b = buf[e]
                    if isSpaceByte(b) || b == 0x22 || b == 0x27 { break }
                    e += 1
                }
                if e > i + 6 {
                    var s = i
                    while s > from, isPathByte(buf[s - 1]) { s -= 1 }
                    while s < i, buf[s] != 0x2F, buf[s] != 0x7E { s += 1 }
                    if s < i {
                        let valid = buf[s] == 0x7E ? (s + 1 == i) : (i - s >= 2)
                        if valid { return RedactionMatch(start: s, end: e, replacement: keyPathReplacement) }
                    } else if i > from, buf[i - 1] == 0x7E {
                        return RedactionMatch(start: i - 1, end: e, replacement: keyPathReplacement)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// `[^\s"]+\.(pem|key|p12|pfx)\b` → `[密钥文件]`
    private static func findKeyPathFile(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i + 4 <= n {
            if buf[i] == 0x2E {
                let a = buf[i + 1], b = buf[i + 2], c = buf[i + 3]
                let isKeyExt = (a == 0x70 && ((b == 0x65 && c == 0x6D) || (b == 0x31 && c == 0x32) || (b == 0x66 && c == 0x78)))
                    || (a == 0x6B && b == 0x65 && c == 0x79)
                if isKeyExt {
                    let end = i + 4
                    if end == n || !isWordByte(buf[end]) {
                        var s = i
                        while s > from {
                            let p = buf[s - 1]
                            if isSpaceByte(p) || p == 0x22 { break }
                            s -= 1
                        }
                        if s < i {
                            return RedactionMatch(start: s, end: end, replacement: keyFileReplacement)
                        }
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// `[A-Za-z_][A-Za-z0-9._-]*@[A-Za-z0-9.-]+` → `[用户@主机]`
    private static func findUserHost(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i + 1 < n {
            if buf[i] == 0x40, isHostByte(buf[i + 1]) {
                var e = i + 1
                while e < n, isHostByte(buf[e]) { e += 1 }
                var s = i
                while s > from, isUserByte(buf[s - 1]) { s -= 1 }
                while s < i, !isUserStartByte(buf[s]) { s += 1 }
                if s < i {
                    return RedactionMatch(start: s, end: e, replacement: userHostReplacement)
                }
            }
            i += 1
        }
        return nil
    }

    /// `\b(?:\d{1,3}\.){3}\d{1,3}\b` → `[IP]`
    private static func findIPv4(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i < n {
            let b = buf[i]
            if b >= 0x30 && b <= 0x39, i == 0 || !isWordByte(buf[i - 1]) {
                var p = i
                var ok = true
                for octet in 0..<4 {
                    let start = p
                    while p < n, buf[p] >= 0x30, buf[p] <= 0x39 { p += 1 }
                    let len = p - start
                    if len < 1 || len > 3 { ok = false; break }
                    if octet < 3 {
                        if p < n, buf[p] == 0x2E { p += 1 } else { ok = false; break }
                    }
                }
                if ok, p == n || !isWordByte(buf[p]) {
                    return RedactionMatch(start: i, end: p, replacement: ipReplacement)
                }
            }
            i += 1
        }
        return nil
    }

    /// `(?i)(bearer|basic|token)\s+[A-Za-z0-9._~+/=-]{8,}` → `$1 [凭据]`
    private static func findBearer(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i < n {
            if let kwLen = matchASCII(buf, at: i, "bearer") ?? matchASCII(buf, at: i, "basic") ?? matchASCII(buf, at: i, "token") {
                var j = i + kwLen
                let wsStart = j
                while j < n, isSpaceByte(buf[j]) { j += 1 }
                if j > wsStart {
                    let tokenStart = j
                    while j < n, isTokenByte(buf[j]) { j += 1 }
                    if j - tokenStart >= 8 {
                        var rep = Array(buf[i..<(i + kwLen)])
                        rep.append(contentsOf: bearerSuffix)
                        return RedactionMatch(start: i, end: j, replacement: rep)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// `(?i)\b(access[_-]?token|api[_-]?key|apikey|client[_-]?secret|token|password)["']?\s*[:=]\s*["']?[A-Za-z0-9._~+/=-]{8,}` → `$1=[凭据]`
    private static func findKV(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i < n {
            if isWordByte(buf[i]), i == 0 || !isWordByte(buf[i - 1]), let kwLen = matchKVKeyword(buf, at: i) {
                var j = i + kwLen
                if j < n, buf[j] == 0x22 || buf[j] == 0x27 { j += 1 }
                while j < n, isSpaceByte(buf[j]) { j += 1 }
                if j < n, buf[j] == 0x3A || buf[j] == 0x3D {
                    j += 1
                    while j < n, isSpaceByte(buf[j]) { j += 1 }
                    if j < n, buf[j] == 0x22 || buf[j] == 0x27 { j += 1 }
                    let tokenStart = j
                    while j < n, isTokenByte(buf[j]) { j += 1 }
                    if j - tokenStart >= 8 {
                        var rep = Array(buf[i..<(i + kwLen)])
                        rep.append(contentsOf: kvSuffix)
                        return RedactionMatch(start: i, end: j, replacement: rep)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func matchKVKeyword(_ buf: UnsafeBufferPointer<UInt8>, at i: Int) -> Int? {
        if let l = matchASCII(buf, at: i, "access") {
            var j = i + l
            if j < buf.count, buf[j] == 0x5F || buf[j] == 0x2D { j += 1 }
            if let t = matchASCII(buf, at: j, "token") { return (j - i) + t }
        }
        if let l = matchASCII(buf, at: i, "api") {
            var j = i + l
            if j < buf.count, buf[j] == 0x5F || buf[j] == 0x2D { j += 1 }
            if let k = matchASCII(buf, at: j, "key") { return (j - i) + k }
        }
        if let l = matchASCII(buf, at: i, "apikey") { return l }
        if let l = matchASCII(buf, at: i, "client") {
            var j = i + l
            if j < buf.count, buf[j] == 0x5F || buf[j] == 0x2D { j += 1 }
            if let s = matchASCII(buf, at: j, "secret") { return (j - i) + s }
        }
        if let l = matchASCII(buf, at: i, "token") { return l }
        if let l = matchASCII(buf, at: i, "password") { return l }
        return nil
    }

    /// `(?i)\b(sk|gh[pousr])-[A-Za-z0-9_-]{16,}` → `[凭据]`
    private static func findPrefixed(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i < n {
            if i == 0 || !isWordByte(buf[i - 1]) {
                var prefixEnd: Int?
                if let l = matchASCII(buf, at: i, "sk-") {
                    prefixEnd = i + l
                } else if let l = matchASCII(buf, at: i, "gh"), i + l + 1 < n {
                    let c = lowerByte(buf[i + l])
                    if c == 0x70 || c == 0x6F || c == 0x75 || c == 0x73 || c == 0x72, buf[i + l + 1] == 0x2D {
                        prefixEnd = i + l + 2
                    }
                }
                if let p = prefixEnd {
                    var j = p
                    while j < n, isPrefixedTokenByte(buf[j]) { j += 1 }
                    if j - p >= 16 {
                        return RedactionMatch(start: i, end: j, replacement: credentialReplacement)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// `\b[0-9a-fA-F]{32,}\b` → `[十六进制串]`
    private static func findHex(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i < n {
            if isHexByte(buf[i]), i == 0 || !isWordByte(buf[i - 1]) {
                var j = i
                while j < n, isHexByte(buf[j]) { j += 1 }
                if j - i >= 32, j == n || !isWordByte(buf[j]) {
                    return RedactionMatch(start: i, end: j, replacement: hexReplacement)
                }
                i = j
                continue
            }
            i += 1
        }
        return nil
    }

    /// `ssh-(rsa|ed25519|dss|ecDSA) [A-Za-z0-9+/=]{20,}` → `[公钥内容]`
    private static func findSSHPubKey(_ buf: UnsafeBufferPointer<UInt8>, _ from: Int) -> RedactionMatch? {
        let n = buf.count
        var i = from
        while i + 4 <= n {
            if buf[i] == 0x73, buf[i + 1] == 0x73, buf[i + 2] == 0x68, buf[i + 3] == 0x2D {
                var j = i + 4
                let typeLen = matchExact(buf, at: j, "rsa")
                    ?? matchExact(buf, at: j, "ed25519")
                    ?? matchExact(buf, at: j, "dss")
                    ?? matchExact(buf, at: j, "ecDSA")
                if let typeLen {
                    j += typeLen
                    if j < n, buf[j] == 0x20 {
                        j += 1
                        let start = j
                        while j < n, isBase64Byte(buf[j]) { j += 1 }
                        if j - start >= 20 {
                            return RedactionMatch(start: i, end: j, replacement: pubKeyReplacement)
                        }
                    }
                }
            }
            i += 1
        }
        return nil
    }
}
