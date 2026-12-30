import Foundation
import Darwin
import MolewayCore

/// 测试连接失败分类（文案由 UI 层本地化）。
public enum ServerTestFailureKind: String, Equatable, Sendable {
    case jumpHostError
    case missingSSH
    case sshFailure
    case hostKeyFailed
    case timeout
}

/// 测试连接结果。
public struct ServerTestResult: Equatable, Sendable {
    public let success: Bool
    public let latency: TimeInterval
    public let failureKind: ServerTestFailureKind?
    public let detail: String
    public let date: Date

    public init(
        success: Bool,
        latency: TimeInterval,
        failureKind: ServerTestFailureKind? = nil,
        detail: String = "",
        date: Date = Date()
    ) {
        self.success = success
        self.latency = latency
        self.failureKind = failureKind
        self.detail = detail
        self.date = date
    }
}

/// 执行 `ssh ... exit` 测试连接，显示耗时与错误信息。
public final class ServerConnectionTester: @unchecked Sendable {
    public let sshPath: String

    public init(sshPath: String) {
        self.sshPath = sshPath
    }

    public func test(
        server: Server,
        jumpHosts: [Server],
        connectTimeout: Int = 8,
        hardTimeout: TimeInterval = 12,
        environment: [String: String]? = nil
    ) async -> ServerTestResult {
        let start = Date()
        let arguments = SSHArguments.buildTestConnection(
            server: server,
            jumpHosts: jumpHosts,
            connectTimeout: connectTimeout
        )
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [sshPath] in
                let result = Self.runProcess(
                    sshPath: sshPath,
                    arguments: arguments,
                    environment: environment,
                    start: start,
                    hardTimeout: hardTimeout
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runProcess(
        sshPath: String,
        arguments: [String],
        environment: [String: String]?,
        start: Date,
        hardTimeout: TimeInterval
    ) -> ServerTestResult {
        guard FileManager.default.isExecutableFile(atPath: sshPath) else {
            return ServerTestResult(
                success: false,
                latency: Date().timeIntervalSince(start),
                failureKind: .missingSSH,
                detail: sshPath
            )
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
            return ServerTestResult(
                success: false,
                latency: Date().timeIntervalSince(start),
                failureKind: .sshFailure,
                detail: error.localizedDescription
            )
        }

        // 读取 stderr 并做硬超时保护。
        var stderrData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let deadline = Date().addingTimeInterval(hardTimeout)
        var timedOut = false
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < killDeadline {
                usleep(20_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        readGroup.wait()
        if process.isRunning {
            _ = ProcessWait.waitForExit(process, timeout: 1.0)
        }

        let latency = Date().timeIntervalSince(start)
        let stderrText = String(decoding: stderrData, as: UTF8.self)
        if timedOut {
            return ServerTestResult(
                success: false,
                latency: latency,
                failureKind: .timeout,
                detail: stderrText.isEmpty ? "连接超时" : stderrText
            )
        }
        if process.terminationStatus == 0 {
            return ServerTestResult(success: true, latency: latency)
        }
        let classified = SSHError.classify(stderr: stderrText)
        let detail: String
        var failureKind: ServerTestFailureKind = .sshFailure
        if let classified {
            detail = classified.userMessage
            if case .hostKeyFailed = classified {
                failureKind = .hostKeyFailed
            }
        } else if !stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            detail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            detail = "ssh 退出码 \(process.terminationStatus)"
        }
        return ServerTestResult(
            success: false,
            latency: latency,
            failureKind: failureKind,
            detail: detail
        )
    }
}
