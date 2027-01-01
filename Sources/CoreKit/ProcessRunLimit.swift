import Darwin
import Foundation

/// 有界等待与输出收集：避免异常子进程（GUI 弹窗、等待 stdin、写满管道）永久挂起调用方。
public enum ProcessRunLimit {
    /// 轮询等待的退避间隔：短命令保持低延迟（2ms 起），长等待逐步放宽到 50ms 上限——
    /// 挂起的 curl / ssh 从每秒 100 次唤醒降到约 20 次，超时判定精度仍在 50ms 内。
    public static func pollDelay(attempt: Int) -> TimeInterval {
        let capped = min(max(attempt, 0), 6)
        return min(0.05, 0.002 * Double(1 << capped))
    }

    /// 等待 `process` 在 `timeout` 秒内退出；超时则终止子进程（必要时 SIGKILL）并返回 false。
    ///
    /// 采用短间隔轮询而非 `terminationHandler`：后者若在进程已退出后才注册会丢失回调，
    /// 导致等待方空等到超时。轮询间隔按 `pollDelay` 递增退避，降低长等待的 CPU 唤醒能耗。
    @discardableResult
    public static func wait(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var pollAttempt = 0
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                let killDeadline = Date().addingTimeInterval(1.0)
                var killAttempt = 0
                while process.isRunning && Date() < killDeadline {
                    Thread.sleep(forTimeInterval: pollDelay(attempt: killAttempt))
                    killAttempt += 1
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    let reapDeadline = Date().addingTimeInterval(1.0)
                    var reapAttempt = 0
                    while process.isRunning && Date() < reapDeadline {
                        Thread.sleep(forTimeInterval: pollDelay(attempt: reapAttempt))
                        reapAttempt += 1
                    }
                }
                return false
            }
            Thread.sleep(forTimeInterval: pollDelay(attempt: pollAttempt))
            pollAttempt += 1
        }
        return true
    }

    /// 并发排空管道并施加超时，返回是否在超时前正常退出以及收集到的 stdout / stderr。
    ///
    /// 必须边读边等：先读后等会在子进程挂起时永久阻塞（超时逻辑永远轮不到）；
    /// 先等后读会在输出写满管道缓冲时与子进程互相等待。超时后子进程被终止、写端关闭，
    /// 读线程随之返回，不会泄漏阻塞线程。
    public static func collect(
        _ process: Process,
        stdout: Pipe?,
        stderr: Pipe? = nil,
        timeout: TimeInterval
    ) -> (completed: Bool, stdout: Data, stderr: Data) {
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        if let stdout {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                outBox.set(stdout.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
        }
        if let stderr {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                errBox.set(stderr.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
        }

        let completed = wait(process, timeout: timeout)
        // 进程退出（或被终止）后写端关闭；若后代进程仍持有写端，最多再等 1 秒取已读部分。
        _ = group.wait(timeout: .now() + 1.0)
        return (completed, outBox.get(), errBox.get())
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.withLock { data = value }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}
