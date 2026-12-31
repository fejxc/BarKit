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

    private static let keyPathSSHRegex = try! NSRegularExpression(pattern: #"(?:~|/[\w.\-]+(?:/[\w.\-]+)*)/\.ssh/[^\s"']+"#)
    private static let keyPathFileRegex = try! NSRegularExpression(pattern: #"[^\s"]+\.(pem|key|p12|pfx)\b"#)
    private static let userHostRegex = try! NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z0-9._-]*@[A-Za-z0-9.-]+"#)
    private static let ipAddressRegex = try! NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
    private static let bearerTokenRegex = try! NSRegularExpression(pattern: #"(?i)(bearer|basic|token)\s+[A-Za-z0-9._~+/=-]{8,}"#)
    private static let kvSecretRegex = try! NSRegularExpression(pattern: #"(?i)\b(access[_-]?token|api[_-]?key|apikey|client[_-]?secret|token|password)[\"']?\s*[:=]\s*[\"']?[A-Za-z0-9._~+/=-]{8,}"#)
    private static let prefixedTokenRegex = try! NSRegularExpression(pattern: #"(?i)\b(sk|gh[pousr])-[A-Za-z0-9_-]{16,}"#)
    private static let hexTokenRegex = try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{32,}\b"#)
    private static let sshPublicKeyRegex = try! NSRegularExpression(pattern: #"ssh-(rsa|ed25519|dss|ecDSA) [A-Za-z0-9+/=]{20,}"#)

    public static func redact(_ message: String, options: Options = .all) -> String {
        guard !message.isEmpty else { return message }

        // 单遍 UTF-8 扫描提取字符特征，跳过不可能命中的正则，普通日志实现零正则零拷贝。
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

        // 关键词前置判断：仅在消息里真的出现对应关键词时才跑正则（绝大多数日志零正则）。
        // 关键词匹配用纯字节扫描（ASCII 不区分大小写），避免 lowercased()/String.contains 的分配与 Unicode 迭代。
        let checkKeyPaths = options.contains(.keyPaths) && hasDot
            && ((hasSlash && message.contains("/.ssh/")) || containsAnyASCII(message, Self.keyFileKeywords))
        let checkUserHost = options.contains(.userHost) && hasAt
        let checkIP = options.contains(.ipAddresses) && hasDot && hasDigit
        let checkBearer = options.contains(.tokens) && hasSpace && asciiAlnumCount >= 13
            && containsAnyASCII(message, Self.bearerKeywords)
        let checkKV = options.contains(.tokens) && hasColonOrEq && asciiAlnumCount >= 13
            && containsAnyASCII(message, Self.kvKeywords)
        let checkPrefixed = options.contains(.tokens) && hasDash && asciiAlnumCount >= 18
            && containsAnyASCII(message, Self.prefixedKeywords)
        let checkHex = options.contains(.tokens) && maxHexRun >= 32
        let checkSSHPubKey = hasDash && hasSpace && asciiAlnumCount >= 26
            && containsAnyASCII(message, Self.sshKeyKeywords)

        guard checkKeyPaths || checkUserHost || checkIP || checkBearer || checkKV || checkPrefixed || checkHex || checkSSHPubKey else {
            return message
        }

        let ns = NSMutableString(string: message)
        if checkKeyPaths {
            if hasSlash && message.contains("/.ssh/") {
                replace(keyPathSSHRegex, in: ns, with: "[密钥路径]")
            }
            replace(keyPathFileRegex, in: ns, with: "[密钥文件]")
        }
        if checkUserHost {
            replace(userHostRegex, in: ns, with: "[用户@主机]")
        }
        if checkIP {
            replace(ipAddressRegex, in: ns, with: "[IP]")
        }
        if checkBearer {
            replace(bearerTokenRegex, in: ns, with: "$1 [凭据]")
        }
        if checkKV {
            replace(kvSecretRegex, in: ns, with: "$1=[凭据]")
        }
        if checkPrefixed {
            replace(prefixedTokenRegex, in: ns, with: "[凭据]")
        }
        if checkHex {
            replace(hexTokenRegex, in: ns, with: "[十六进制串]")
        }
        if checkSSHPubKey {
            replace(sshPublicKeyRegex, in: ns, with: "[公钥内容]")
        }
        return ns as String
    }

    public static func sanitizeForStorage(_ raw: String) -> String {
        redact(sanitize(raw), options: .all)
    }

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

    private static func replace(_ regex: NSRegularExpression, in text: NSMutableString, with replacement: String) {
        regex.replaceMatches(in: text, range: NSRange(location: 0, length: text.length), withTemplate: replacement)
    }
}
