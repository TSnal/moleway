import Foundation
import Darwin

/// 子进程退出等待辅助。
/// 避免在多个进程并发启动/退出时直接依赖 `Process.waitUntilExit()` 可能出现的等待挂起问题，
/// 改为轮询 `isRunning` 并在超时后强制终止。
public enum ProcessWait {
    /// 等待进程退出；返回是否在超时前退出。
    @discardableResult
    public static func waitForExit(_ process: Process, timeout: TimeInterval = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while process.isRunning && Date() < deadline {
            usleep(5_000)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < killDeadline {
                usleep(5_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let finalDeadline = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < finalDeadline {
                    usleep(5_000)
                }
            }
        }
        return !process.isRunning
    }
}
