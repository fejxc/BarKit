import Foundation

/// 有界等待子进程退出，避免异常命令（如 GUI 弹窗、等待 stdin）永久挂起调用方。
public enum ProcessRunLimit {
    /// 等待 `process` 在 `timeout` 秒内退出；超时则终止子进程并返回 false。
    /// 应在调用 `process.run()` 之后使用，且先读取管道输出再等待退出。
    @discardableResult
    public static func wait(_ process: Process, timeout: TimeInterval) -> Bool {
        guard process.isRunning else { return true }
        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in semaphore.signal() }
        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            process.terminate()
            _ = semaphore.wait(timeout: .now() + 1.0)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return false
        }
        return true
    }
}
