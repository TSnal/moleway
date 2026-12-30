import Foundation

/// 事件级别。
public enum EventLevel: String, Codable, Sendable {
    case info
    case success
    case warning
    case error
}

/// 事件种类（文案由 UI 层本地化）。
public enum EventKind: String, Codable, Sendable {
    case appStarted
    case started
    case running
    case stopped
    case disconnected
    case reconnecting
    case portBusy
    case authFailed
    case failed
    case testSucceeded
    case testFailed
    case configChanged
    case importedConfig
    case exportedConfig
    case orphanReaped
    case networkReconnect
    case legacyMigrated
    case routeRepaired
    case routeRepairFailed
}

/// 时间线事件。
public struct AppEvent: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var timestamp: Date
    public var tunnelID: String?
    public var tunnelName: String?
    public var level: EventLevel
    public var kind: EventKind
    /// 附加详情（例如失败原因、进程信息），不包含密码。
    public var detail: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        tunnelID: String? = nil,
        tunnelName: String? = nil,
        level: EventLevel,
        kind: EventKind,
        detail: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.tunnelID = tunnelID
        self.tunnelName = tunnelName
        self.level = level
        self.kind = kind
        self.detail = detail
    }
}

/// 日志脱敏与裁剪工具。
public enum LogSanitizer {
    /// 脱敏可能出现的敏感字段（password/passphrase/token），保留其余内容用于排错。
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let patterns: [String] = [
            #"(?i)(password\s*[=:]\s*)(\S+)"#,
            #"(?i)(passphrase\s*[=:]\s*)(\S+)"#,
            #"(?i)(token\s*[=:]\s*)(\S+)"#
        ]
        var result = text
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1***"
            )
        }
        return result
    }

    /// 追加一行/一块日志并按最大行数裁剪（保留最新）。
    public static func appendChunk(_ chunk: String, to existing: String, maxLines: Int) -> String {
        let safeChunk = redact(chunk)
        var combined = existing + safeChunk
        let limit = max(1, maxLines)
        let lines = combined.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > limit {
            combined = lines.suffix(limit).joined(separator: "\n")
        }
        // 限制单条日志总体积，避免异常输出占满内存。
        let maxCharacters = 200_000
        if combined.count > maxCharacters {
            combined = String(combined.suffix(maxCharacters))
        }
        return combined
    }
}

/// 按保留天数与最大条数裁剪事件。
public enum EventBuffer {
    public static func trim(events: [AppEvent], maxEvents: Int, retentionDays: Int, now: Date = Date()) -> [AppEvent] {
        let cutoff = now.addingTimeInterval(-Double(max(1, retentionDays)) * 86_400)
        var filtered = events.filter { $0.timestamp >= cutoff }
        let limit = max(1, maxEvents)
        if filtered.count > limit {
            filtered = Array(filtered.suffix(limit))
        }
        return filtered
    }
}

/// 活动数据持久化（事件时间线 + 每条隧道的最近日志）。
public struct ActivitySnapshot: Codable, Equatable, Sendable {
    public var events: [AppEvent]
    public var logs: [String: String]

    public init(events: [AppEvent] = [], logs: [String: String] = [:]) {
        self.events = events
        self.logs = logs
    }
}

public struct ActivityFileStore: Sendable {
    public let fileURL: URL

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("activity.json", isDirectory: false)
    }

    public func load() -> ActivitySnapshot {
        guard let data = try? Data(contentsOf: fileURL) else {
            return ActivitySnapshot()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(ActivitySnapshot.self, from: data) else {
            return ActivitySnapshot()
        }
        return snapshot
    }

    public func save(_ snapshot: ActivitySnapshot) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(snapshot)
        data.append(0x0A)
        let tempURL = directory.appendingPathComponent(".activity.tmp-\(UUID().uuidString)")
        try data.write(to: tempURL, options: [])
        if rename(tempURL.path, fileURL.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: tempURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }
}
