import Foundation
import Darwin

/// 单个 ssh 子进程的持久化记录，写入 `<runDirectory>/<tunnelId>.pid`。
/// 应用异常退出后，下次启动据此安全校验并回收仍存活的孤儿 ssh 进程。
public struct OrphanProcessRecord: Codable, Equatable, Sendable {
    public var pid: Int32
    public var executablePath: String
    public var bindAddress: String
    public var localPort: Int
    /// 命令行中应出现的转发特征（例如 `-L 127.0.0.1:3306:`）。
    public var commandSubstring: String
    public var tunnelID: String?

    public init(
        pid: Int32,
        executablePath: String,
        bindAddress: String,
        localPort: Int,
        commandSubstring: String? = nil,
        tunnelID: String? = nil
    ) {
        self.pid = pid
        self.executablePath = executablePath
        self.bindAddress = bindAddress
        self.localPort = localPort
        self.commandSubstring = commandSubstring
            ?? OrphanProcessReaper.forwardingSubstring(bindAddress: bindAddress, localPort: localPort)
        self.tunnelID = tunnelID
    }

    private enum CodingKeys: String, CodingKey {
        case pid, executablePath, bindAddress, localPort, commandSubstring, tunnelID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.pid = try container.decode(Int32.self, forKey: .pid)
        self.executablePath = try container.decodeIfPresent(String.self, forKey: .executablePath) ?? ""
        self.bindAddress = try container.decodeIfPresent(String.self, forKey: .bindAddress) ?? ""
        self.localPort = try container.decodeIfPresent(Int.self, forKey: .localPort) ?? 0
        self.commandSubstring = try container.decodeIfPresent(String.self, forKey: .commandSubstring)
            ?? OrphanProcessReaper.forwardingSubstring(
                bindAddress: self.bindAddress,
                localPort: self.localPort
            )
        self.tunnelID = try container.decodeIfPresent(String.self, forKey: .tunnelID)
    }
}

/// 孤儿进程回收结果。
public enum OrphanReapOutcome: String, Equatable, Sendable {
    /// 校验匹配后发送 SIGTERM 并退出。
    case terminated
    /// SIGTERM 等待后仍存活，升级为 SIGKILL。
    case killed
    /// PID 不存在、记录损坏或命令行不匹配：只清理记录，绝不发信号。
    case staleRecordRemoved
}

/// 一条孤儿记录的回收结果详情。
public struct OrphanReapResult: Equatable, Sendable {
    public let record: OrphanProcessRecord
    public let recordURL: URL
    public let outcome: OrphanReapOutcome
    /// 附带原因（如 `process-not-running`、`command-mismatch`），不含凭据。
    public let reason: String?

    public init(
        record: OrphanProcessRecord,
        recordURL: URL,
        outcome: OrphanReapOutcome,
        reason: String? = nil
    ) {
        self.record = record
        self.recordURL = recordURL
        self.outcome = outcome
        self.reason = reason
    }
}

/// 启动时扫描并安全回收残留的孤儿 ssh 进程。
///
/// 安全校验：绝不盲目 `kill(pid)`。必须先通过 `ps -p <pid> -o command=` 确认 PID 仍存在、
/// 可执行文件名与记录匹配、且命令行带有该隧道的 `-L <bind>:<localPort>:` 特征；
/// 任一条件不满足只删除 pid 记录，不向进程发送任何信号。
public struct OrphanProcessReaper: @unchecked Sendable {
    public let runDirectory: URL
    /// SIGTERM 后等待优雅退出的时长。
    public let terminationWait: TimeInterval
    /// SIGKILL 后等待进程消失的时长。
    public let killWait: TimeInterval
    private let commandLookup: ((Int32) -> String?)?

    /// 创建回收器。
    /// - Parameters:
    ///   - runDirectory: 进程记录所在目录（通常是 `<dataDir>/run`）。
    ///   - terminationWait: SIGTERM 后等待退出时长（默认 0.5s）。
    ///   - killWait: SIGKILL 后等待消失时长（默认 0.3s）。
    ///   - commandLookup: 可注入的 PID 命令行查询（测试用）；nil 时使用系统 `ps`。
    public init(
        runDirectory: URL,
        terminationWait: TimeInterval = 0.5,
        killWait: TimeInterval = 0.3,
        commandLookup: ((Int32) -> String?)? = nil
    ) {
        self.runDirectory = runDirectory
        self.terminationWait = max(0, terminationWait)
        self.killWait = max(0, killWait)
        self.commandLookup = commandLookup
    }

    // MARK: - 记录文件读写

    /// 将隧道 id 转换为安全的记录文件名（只保留常见文件名安全字符）。
    public static func recordFileName(tunnelID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let scalars = tunnelID.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(String(scalar)) : "_"
        }
        let sanitized = String(scalars)
        let base = sanitized.isEmpty ? "tunnel" : sanitized
        return "\(base).pid"
    }

    /// 隧道对应的 pid 记录路径。
    public static func recordURL(runDirectory: URL, tunnelID: String) -> URL {
        runDirectory.appendingPathComponent(recordFileName(tunnelID: tunnelID), isDirectory: false)
    }

    /// 写入进程记录；目录不存在时自动创建。
    public static func writeRecord(
        _ record: OrphanProcessRecord,
        runDirectory: URL,
        tunnelID: String
    ) throws {
        var stored = record
        if stored.tunnelID == nil {
            stored.tunnelID = tunnelID
        }
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        let url = recordURL(runDirectory: runDirectory, tunnelID: tunnelID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(stored)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    /// 删除进程记录（不存在时忽略）。
    public static func removeRecord(runDirectory: URL, tunnelID: String) {
        let url = recordURL(runDirectory: runDirectory, tunnelID: tunnelID)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 命令行特征

    /// 将绑定地址格式化为命令行 `-L` 使用的形式（IPv6 自动加方括号）。
    public static func formatHostForForward(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    /// 该隧道应出现在命令行中的 `-L` 特征。
    public static func forwardingSubstring(bindAddress: String, localPort: Int) -> String {
        let host = formatHostForForward(bindAddress)
        return "-L \(host):\(localPort):"
    }

    /// 校验命令行是否同时匹配记录的可执行文件名与 `-L <bind>:<localPort>:` 特征。
    public static func matches(record: OrphanProcessRecord, command: String) -> Bool {
        let tokens = command
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .map(String.init)
        let recordedPath = record.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedName = URL(fileURLWithPath: recordedPath).lastPathComponent
        guard !recordedName.isEmpty else { return false }

        var executableMatches = false
        for rawToken in tokens {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            if token == recordedPath || URL(fileURLWithPath: token).lastPathComponent == recordedName {
                executableMatches = true
                break
            }
        }
        guard executableMatches else { return false }

        let host = formatHostForForward(record.bindAddress)
        let expectedPrefix = "\(host):\(record.localPort):"
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token == "-L", index + 1 < tokens.count {
                if tokens[index + 1].hasPrefix(expectedPrefix) {
                    return true
                }
            } else if token.hasPrefix("-L"), token.count > 2 {
                let spec = String(token.dropFirst(2))
                if spec.hasPrefix(expectedPrefix) {
                    return true
                }
            }
            index += 1
        }
        return false
    }

    // MARK: - 系统查询

    private static func runPS(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 查询指定 PID 的完整命令行（`ps -p <pid> -o command=`）；不存在时返回 nil。
    public static func commandLine(for pid: Int32) -> String? {
        guard pid > 1, pid != getpid() else { return nil }
        return runPS(["-p", "\(pid)", "-o", "command="])
    }

    /// PID 是否仍存活；僵尸进程视为已终止，避免误升级为 SIGKILL。
    public static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) != 0 {
            return errno == EPERM
        }
        if let state = runPS(["-p", "\(pid)", "-o", "stat="]) {
            let trimmed = state.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("Z") {
                return false
            }
        }
        return true
    }

    // MARK: - 扫描与回收

    /// 扫描 `runDirectory` 下所有 `.pid` 记录并逐一安全检查/回收。
    public func scanAndReap() -> [OrphanReapResult] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: runDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let recordFiles = entries
            .filter { $0.pathExtension == "pid" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var results: [OrphanReapResult] = []
        for file in recordFiles {
            guard let data = try? Data(contentsOf: file) else {
                try? fileManager.removeItem(at: file)
                continue
            }
            let record: OrphanProcessRecord
            if let decoded = try? JSONDecoder().decode(OrphanProcessRecord.self, from: data) {
                record = decoded
            } else {
                try? fileManager.removeItem(at: file)
                let invalid = OrphanProcessRecord(
                    pid: 0,
                    executablePath: "",
                    bindAddress: "",
                    localPort: 0,
                    commandSubstring: ""
                )
                results.append(OrphanReapResult(
                    record: invalid,
                    recordURL: file,
                    outcome: .staleRecordRemoved,
                    reason: "invalid-record"
                ))
                continue
            }

            guard record.pid > 1, record.pid != getpid(), record.pid != getppid() else {
                try? fileManager.removeItem(at: file)
                results.append(OrphanReapResult(
                    record: record,
                    recordURL: file,
                    outcome: .staleRecordRemoved,
                    reason: "invalid-pid"
                ))
                continue
            }

            let command = commandLookup?(record.pid) ?? Self.commandLine(for: record.pid)
            guard let command, !command.isEmpty else {
                try? fileManager.removeItem(at: file)
                results.append(OrphanReapResult(
                    record: record,
                    recordURL: file,
                    outcome: .staleRecordRemoved,
                    reason: "process-not-running"
                ))
                continue
            }

            guard Self.matches(record: record, command: command) else {
                // PID 已复用或并非本应用启动的进程：只清理记录，绝不杀进程。
                try? fileManager.removeItem(at: file)
                results.append(OrphanReapResult(
                    record: record,
                    recordURL: file,
                    outcome: .staleRecordRemoved,
                    reason: "command-mismatch"
                ))
                continue
            }

            if kill(record.pid, SIGTERM) != 0 {
                let code = errno
                try? fileManager.removeItem(at: file)
                results.append(OrphanReapResult(
                    record: record,
                    recordURL: file,
                    outcome: .staleRecordRemoved,
                    reason: code == ESRCH ? "process-not-running" : "signal-failed-\(code)"
                ))
                continue
            }

            let termDeadline = Date().addingTimeInterval(terminationWait)
            while Self.isProcessAlive(record.pid) && Date() < termDeadline {
                usleep(20_000)
            }
            if !Self.isProcessAlive(record.pid) {
                try? fileManager.removeItem(at: file)
                results.append(OrphanReapResult(
                    record: record,
                    recordURL: file,
                    outcome: .terminated
                ))
                continue
            }

            _ = kill(record.pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(killWait)
            while Self.isProcessAlive(record.pid) && Date() < killDeadline {
                usleep(20_000)
            }
            try? fileManager.removeItem(at: file)
            results.append(OrphanReapResult(
                record: record,
                recordURL: file,
                outcome: .killed
            ))
        }
        return results
    }
}
