import Foundation
import Darwin

/// ssh 进程相关错误分类。
public enum SSHError: Error, Equatable, LocalizedError, Sendable {
    case portBusy(String)
    case authFailed(String)
    case timeout(String)
    case hostKeyFailed(String)
    case connectionFailed(String)
    case executableNotFound(String)
    case launchFailed(String)
    case unknown(String)

    public var errorDescription: String? {
        userMessage
    }

    /// 面向上层展示的简短说明。
    public var userMessage: String {
        switch self {
        case let .portBusy(detail):
            return "端口被占用: \(detail)"
        case let .authFailed(detail):
            return "认证失败: \(detail)"
        case let .timeout(detail):
            return "连接超时: \(detail)"
        case let .hostKeyFailed(detail):
            return "主机密钥校验失败: \(detail)"
        case let .connectionFailed(detail):
            return "连接失败: \(detail)"
        case let .executableNotFound(path):
            return "找不到可执行的 ssh: \(path)"
        case let .launchFailed(detail):
            return "启动 ssh 失败: \(detail)"
        case let .unknown(detail):
            return "ssh 失败: \(detail)"
        }
    }

    /// 根据 ssh stderr 文本分类错误；无匹配时返回 nil。
    public static func classify(stderr: String) -> SSHError? {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if let line = firstLine(in: stderr, matching: [
            "address already in use",
            "could not request local forwarding",
            "cannot listen to port",
            "channel_setup_fwd_listener",
            "bind failed"
        ]) {
            return .portBusy(line)
        }

        // 本地绑定权限不足（非 <1024 端口时通常是系统限制），不要误判成 SSH 认证失败。
        if let line = firstLine(in: stderr, matching: ["bind ["]) {
            if line.lowercased().contains("permission denied") {
                return .connectionFailed(line)
            }
        }

        if let line = firstLine(in: stderr, matching: [
            "remote host identification has changed",
            "host key verification failed"
        ]) {
            return .hostKeyFailed(line)
        }

        if let line = firstLine(in: stderr, matching: [
            "permission denied",
            "authentication failed",
            "too many authentication failures",
            "no supported authentication methods"
        ]) {
            return .authFailed(line)
        }

        if let line = firstLine(in: stderr, matching: [
            "connection timed out",
            "operation timed out",
            "timed out"
        ]) {
            return .timeout(line)
        }

        if let line = firstLine(in: stderr, matching: [
            "connection refused",
            "could not resolve hostname",
            "no route to host",
            "network is unreachable",
            "connection reset",
            "connection closed",
            "kex_exchange_identification",
            "banner exchange",
            "connection failed"
        ]) {
            return .connectionFailed(line)
        }

        if lower.contains("permission denied") {
            return .authFailed(firstLine(in: stderr, matching: ["permission denied"]) ?? trimmed)
        }

        let summary = trimmed.count > 500 ? String(trimmed.prefix(500)) : trimmed
        return .unknown(summary)
    }

    /// classify 的别名，便于调用方按 parse 语义使用。
    public static func parse(stderr: String) -> SSHError? {
        classify(stderr: stderr)
    }

    private static func firstLine(in text: String, matching keywords: [String]) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if keywords.contains(where: { lower.contains($0) }) {
                return line
            }
        }
        return nil
    }
}

/// 一个正在运行的 ssh 子进程句柄。
public final class RunningSSHProcess: @unchecked Sendable {
    public let process: Process
    private let lock = NSLock()
    private var didTerminate = false

    init(process: Process) {
        self.process = process
    }

    /// 子进程 PID。
    public var processIdentifier: Int32 {
        process.processIdentifier
    }

    /// 子进程是否仍在运行。
    public var isRunning: Bool {
        process.isRunning
    }

    /// 终止子进程：先 SIGTERM，超时后 SIGKILL，并等待其退出。
    public func terminate(wait: TimeInterval = 2.0) {
        lock.lock()
        if didTerminate {
            lock.unlock()
            return
        }
        didTerminate = true
        lock.unlock()

        let pid = process.processIdentifier
        if process.isRunning {
            process.terminate()
        }

        let gracefulDeadline = Date().addingTimeInterval(max(0, wait))
        while process.isRunning && Date() < gracefulDeadline {
            usleep(10_000)
        }

        if process.isRunning {
            kill(pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < killDeadline {
                usleep(10_000)
            }
        }
    }
}

/// 使用 `Process` 启动/终止 ssh，并异步收集 stderr、解析错误。
public final class TunnelRunner: @unchecked Sendable {
    public let sshPath: String

    public init(sshPath: String = "/usr/bin/ssh") {
        self.sshPath = sshPath
    }

    /// 终止由本 runner 启动的 ssh 子进程（委托给句柄的 terminate）。
    public func stop(_ process: RunningSSHProcess, wait: TimeInterval = 2.0) {
        process.terminate(wait: wait)
    }

    /// 启动 ssh 子进程。
    /// - Parameters:
    ///   - arguments: 参数数组（不经过 shell）。
    ///   - environment: 可选的环境变量覆盖（如 SSH_ASKPASS）；nil 时保持进程默认继承行为。
    ///   - onStderrChunk: 实时收到的 stderr 分块（由后台队列回调，用于日志面板）。
    ///   - onStderr: 进程结束时收到的完整 stderr 文本（由后台队列回调）。
    ///   - onExit: 进程退出后的回调，包含退出码与分类后的错误（状态码为 0 且无错误时为 nil）。
    @discardableResult
    public func start(
        arguments: [String],
        environment: [String: String]? = nil,
        onStderrChunk: ((String) -> Void)? = nil,
        onStderr: ((String) -> Void)? = nil,
        onExit: @escaping (Int32, SSHError?) -> Void
    ) throws -> RunningSSHProcess {
        guard FileManager.default.isExecutableFile(atPath: sshPath) else {
            throw SSHError.executableNotFound(sshPath)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshPath)
        process.arguments = arguments
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in environment {
                merged[key] = value
            }
            process.environment = merged
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        let stderrPipe = Pipe()
        _ = fcntl(stderrPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw SSHError.launchFailed("无法启动 \(sshPath): \(error.localizedDescription)")
        }

        let running = RunningSSHProcess(process: process)

        // 后台线程循环读取 stderr：有数据就实时回调分块，管道 EOF 后再等待退出状态。
        DispatchQueue.global(qos: .utility).async {
            let handle = stderrPipe.fileHandleForReading
            var fullText = ""
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                let text = String(decoding: chunk, as: UTF8.self)
                fullText += text
                onStderrChunk?(text)
            }
            let text = fullText
            if !text.isEmpty {
                onStderr?(text)
            }
            _ = ProcessWait.waitForExit(process, timeout: 3.0)
            let status = process.terminationStatus
            let classified = SSHError.classify(stderr: text)
            let finalError: SSHError?
            if status == 0 && classified == nil {
                finalError = nil
            } else if let classified {
                finalError = classified
            } else {
                finalError = .unknown("ssh 进程退出(状态码 \(status))")
            }
            onExit(status, finalError)
        }

        return running
    }
}
