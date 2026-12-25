import Foundation
import Darwin

/// 启动前单实例锁：open(O_CREAT) + flock(LOCK_EX | LOCK_NB)。
///
/// 参考 ProxyBridge/Services/InstanceGuard.swift：
/// - 绝不用 FileManager.createFile 预建文件（它对已存在文件走临时文件 + rename 原子替换，
///   每次产生新 inode，旧 inode 上的 flock 随之失效）；open(O_CREAT) 原子创建且不重建已有文件。
/// - 进程退出（含崩溃）时内核自动释放锁，无需清理逻辑。
public enum SingleInstanceGuard {
    public static let activateNotificationName = "dev.sunyun.barkit.activate"
    private static var lockFD: Int32 = -1

    @discardableResult
    public static func acquire() -> Bool {
        acquire(lockFilePath: BarKitPaths.defaultLockFilePath)
    }

    @discardableResult
    public static func acquire(lockFilePath path: String) -> Bool {
        BarKitPaths.ensureDirectory(URL(fileURLWithPath: path).deletingLastPathComponent())
        let fd = open(path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return true } // 锁文件不可用时放行，不阻断启动
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        if lockFD >= 0 { close(lockFD) }
        lockFD = fd
        return true
    }

    /// 释放锁（主要用于测试隔离；正常进程生命周期内应一直持有）。
    public static func release() {
        guard lockFD >= 0 else { return }
        close(lockFD)
        lockFD = -1
    }

    /// 已有实例运行时，唤醒它（由宿主监听通知并激活主窗口）。
    public static func notifyExistingInstance() {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(activateNotificationName), object: nil, deliverImmediately: true
        )
    }
}
