import Darwin
import Foundation

/// SSH 连接复用（ControlMaster）：把隧道 ssh 作为复用主连接，远端一次性探测经
/// 其控制套接字复用同一连接，避免每分钟重新做 TCP/SSH 握手与认证。
///
/// 套接字放在 `/tmp/barkit-ssh-<uid>/`（0700，按用户隔离；路径短于 UNIX socket 104 字节上限），
/// 文件名由 profile UUID 派生，跨启动稳定。套接字不存在/已失效时调用方直接回退普通连接。
enum SSHMultiplexControl {

    /// 每用户独立的控制套接字目录。
    nonisolated static func directoryURL() -> URL {
        URL(fileURLWithPath: "/tmp/barkit-ssh-\(getuid())", isDirectory: true)
    }

    /// 每个 profile 一个控制套接字（稳定、短路径）。
    nonisolated static func socketPath(for profile: ServerProfile) -> String {
        let compact = profile.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        return directoryURL().appendingPathComponent("\(compact).sock").path
    }

    /// 隧道 ssh 的主连接参数（须插在 destination 之前）。
    nonisolated static func masterOptions(for profile: ServerProfile) -> [String] {
        [
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=no",
            "-o", "ControlPath=\(socketPath(for: profile))",
        ]
    }

    /// 启动隧道前准备：创建 0700 目录、清理陈旧套接字，并实测该路径能否 bind UNIX socket。
    /// 返回 false 表示当前环境无法使用连接复用（调用方应退回普通 ssh，不影响连接）。
    @discardableResult
    nonisolated static func prepare(for profile: ServerProfile) -> Bool {
        let directory = directoryURL()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // 目录可能早已存在（其它属性），确保权限仍为仅当前用户可访问
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let path = socketPath(for: profile)
        removeSocket(for: profile)
        return canBindSocket(atPath: path)
    }

    /// 用真实 bind 验证路径长度/目录权限可用（随后 unlink，不在磁盘留下内容）。
    nonisolated private static func canBindSocket(atPath path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer {
            close(fd)
            unlink(path)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        _ = withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: bytes)
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }

    nonisolated static func removeSocket(for profile: ServerProfile) {
        try? FileManager.default.removeItem(atPath: socketPath(for: profile))
    }

    /// 可复用的控制套接字路径；不存在或不是 socket（如残留普通文件）时返回 nil。
    nonisolated static func usableSocketPath(for profile: ServerProfile) -> String? {
        let path = socketPath(for: profile)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return path
    }
}
