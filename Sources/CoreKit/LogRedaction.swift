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
        var out = String.UnicodeScalarView()
        var iter = raw.unicodeScalars.makeIterator()
        var pending: [Unicode.Scalar] = []

        func flushPending() {
            out.append(contentsOf: pending)
            pending.removeAll()
        }

        while let c = iter.next() {
            if c == "\u{1B}" { // ESC
                flushPending()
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
            pending.append(c)
            if pending.count > 64 { flushPending() }
        }
        flushPending()
        var s = String(out)
        if s.count > maxMessageLength {
            s = String(s.prefix(maxMessageLength)) + "…(截断)"
        }
        return s
    }

    public static func redact(_ message: String, options: Options = .all) -> String {
        var s = message
        if options.contains(.keyPaths) {
            s = replace(pattern: #"(?:~|/[\w.\-]+(?:/[\w.\-]+)*)/\.ssh/[^\s"']+"#, in: s, with: "[密钥路径]")
            s = replace(pattern: #"[^\s"]+\.(pem|key|p12|pfx)\b"#, in: s, with: "[密钥文件]")
        }
        if options.contains(.userHost) {
            s = replace(pattern: #"[A-Za-z_][A-Za-z0-9._-]*@[A-Za-z0-9.-]+"#, in: s, with: "[用户@主机]")
        }
        if options.contains(.ipAddresses) {
            s = replace(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, in: s, with: "[IP]")
        }
        if options.contains(.tokens) {
            s = replace(pattern: #"(?i)(bearer|basic|token)\s+[A-Za-z0-9._~+/=-]{8,}"#, in: s, with: "$1 [凭据]")
            s = replace(pattern: #"(?i)\b(access[_-]?token|api[_-]?key|apikey|client[_-]?secret|token|password)[\"']?\s*[:=]\s*[\"']?[A-Za-z0-9._~+/=-]{8,}"#, in: s, with: "$1=[凭据]")
            s = replace(pattern: #"(?i)\b(sk|gh[pousr])-[A-Za-z0-9_-]{16,}"#, in: s, with: "[凭据]")
            s = replace(pattern: #"\b[0-9a-fA-F]{32,}\b"#, in: s, with: "[十六进制串]")
        }
        s = replace(pattern: #"ssh-(rsa|ed25519|dss|ecDSA) [A-Za-z0-9+/=]{20,}"#, in: s, with: "[公钥内容]")
        return s
    }

    public static func sanitizeForStorage(_ raw: String) -> String {
        redact(sanitize(raw), options: .all)
    }

    private static func replace(pattern: String, in text: String, with replacement: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = NSMutableString(string: text)
        re.replaceMatches(in: ns, range: NSRange(location: 0, length: ns.length), withTemplate: replacement)
        return ns as String
    }
}
