import Foundation

/// 读取/解析 SSH config 时的错误。
public enum SSHConfigImportError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case unreadable(String, String)

    public var errorDescription: String? {
        switch self {
        case let .fileNotFound(path):
            return "找不到 SSH 配置文件: \(path)"
        case let .unreadable(path, reason):
            return "无法读取 SSH 配置文件 \(path): \(reason)"
        }
    }
}

/// 从 `~/.ssh/config` 解析出的具体主机条目。
public struct SSHConfigHost: Equatable, Sendable {
    public var alias: String
    public var hostName: String
    public var user: String
    public var port: Int
    public var identityFile: String?
    public var proxyJump: String?
    /// 从 ProxyJump 提取出的主机别名（已去掉 user@ 与 :port）。
    public var jumpHostAlias: String?
    public var serverAliveInterval: Int?
    public var compression: Bool?

    public init(
        alias: String,
        hostName: String,
        user: String,
        port: Int = 22,
        identityFile: String? = nil,
        proxyJump: String? = nil,
        jumpHostAlias: String? = nil,
        serverAliveInterval: Int? = nil,
        compression: Bool? = nil
    ) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.jumpHostAlias = jumpHostAlias
        self.serverAliveInterval = serverAliveInterval
        self.compression = compression
    }
}

/// 解析 OpenSSH 客户端配置文件（默认 `~/.ssh/config`，路径可注入用于测试）。
public struct SSHConfigImporter: Sendable {
    public init() {}

    /// 默认配置文件路径。
    public static var defaultConfigPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/config", isDirectory: false)
            .path
    }

    /// 从指定路径加载并解析。
    /// - Parameter path: SSH config 文件路径（支持 `~` 展开）。
    public func load(path: String = SSHConfigImporter.defaultConfigPath) throws -> [SSHConfigHost] {
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw SSHConfigImportError.fileNotFound(expanded)
        }
        let contents: String
        do {
            contents = try String(contentsOfFile: expanded, encoding: .utf8)
        } catch {
            throw SSHConfigImportError.unreadable(expanded, error.localizedDescription)
        }
        return parse(contents: contents)
    }

    /// 解析 SSH config 文本内容，只返回具体主机别名（忽略含 `*`/`?`/`!` 的模式）。
    public func parse(contents: String, defaultUser: String = NSUserName()) -> [SSHConfigHost] {
        struct Block {
            var aliases: [String] = []
            var hostName: String?
            var user: String?
            var port: Int?
            var identityFile: String?
            var proxyJump: String?
            var serverAliveInterval: Int?
            var compression: Bool?
        }

        var blocks: [Block] = []
        var current: Block?

        func flush() {
            if let block = current, !block.aliases.isEmpty {
                blocks.append(block)
            }
            current = nil
        }

        for rawLine in contents.components(separatedBy: .newlines) {
            let withoutComment = Self.stripComment(rawLine)
            let line = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let (rawKey, rawValue) = Self.splitKeyValue(line) else { continue }
            let key = rawKey.lowercased()
            let value = Self.unquote(rawValue.trimmingCharacters(in: .whitespacesAndNewlines))

            switch key {
            case "host":
                flush()
                var block = Block()
                block.aliases = Self.tokenize(rawValue)
                current = block
            case "hostname":
                if current?.hostName == nil { current?.hostName = value }
            case "user":
                if current?.user == nil { current?.user = value }
            case "port":
                if current?.port == nil, let port = Int(value), (1...65535).contains(port) {
                    current?.port = port
                }
            case "identityfile":
                if current?.identityFile == nil, !value.isEmpty, value.lowercased() != "none" {
                    current?.identityFile = (value as NSString).expandingTildeInPath
                }
            case "proxyjump":
                if current?.proxyJump == nil, !value.isEmpty {
                    current?.proxyJump = value
                }
            case "serveraliveinterval":
                if current?.serverAliveInterval == nil, let interval = Int(value), interval >= 0 {
                    current?.serverAliveInterval = interval
                }
            case "compression":
                if current?.compression == nil, let flag = Self.parseBool(value) {
                    current?.compression = flag
                }
            default:
                break
            }
        }
        flush()

        var hosts: [SSHConfigHost] = []
        for block in blocks {
            let concreteAliases = block.aliases.filter { alias in
                !alias.isEmpty
                    && !alias.contains("*")
                    && !alias.contains("?")
                    && !alias.hasPrefix("!")
            }
            guard !concreteAliases.isEmpty else { continue }
            let proxyJump = block.proxyJump
            let jumpAlias = proxyJump.flatMap(Self.parseJumpHostAlias)
            for alias in concreteAliases {
                hosts.append(SSHConfigHost(
                    alias: alias,
                    hostName: block.hostName?.isEmpty == false ? (block.hostName ?? alias) : alias,
                    user: block.user?.isEmpty == false ? (block.user ?? defaultUser) : defaultUser,
                    port: block.port ?? 22,
                    identityFile: block.identityFile,
                    proxyJump: proxyJump,
                    jumpHostAlias: jumpAlias,
                    serverAliveInterval: block.serverAliveInterval,
                    compression: block.compression
                ))
            }
        }
        return hosts
    }

    /// 返回 alias -> 跳板机 alias 的映射；仅当 ProxyJump 引用的别名也存在于给定主机列表中。
    public static func resolvedJumpHostAliases(for hosts: [SSHConfigHost]) -> [String: String] {
        let known = Set(hosts.map { $0.alias.lowercased() })
        var result: [String: String] = [:]
        for host in hosts {
            guard let jump = host.jumpHostAlias, !jump.isEmpty else { continue }
            if known.contains(jump.lowercased()) {
                result[host.alias] = jump
            }
        }
        return result
    }

    /// 从 ProxyJump 值提取目标主机别名：支持 `jump`、`user@jump`、`user@jump:22`、`a,b` 与 `ssh://...`。
    public static func parseJumpHostAlias(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return nil }
        let firstHop = trimmed.split(separator: ",", maxSplits: 1).first.map(String.init) ?? trimmed
        var value = firstHop.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("ssh://") {
            value = String(value.dropFirst("ssh://".count))
            if let slash = value.firstIndex(of: "/") {
                value = String(value[..<slash])
            }
        }
        if let at = value.lastIndex(of: "@") {
            value = String(value[value.index(after: at)...])
        }
        if value.hasPrefix("[") {
            if let close = value.firstIndex(of: "]") {
                value = String(value[value.index(after: value.startIndex)..<close])
            }
        } else if let colon = value.firstIndex(of: ":") {
            value = String(value[..<colon])
        }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    // MARK: - 行解析

    private static func stripComment(_ line: String) -> String {
        var result = ""
        var quote: Character?
        for character in line {
            if let currentQuote = quote {
                result.append(character)
                if character == currentQuote { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
                result.append(character)
            } else if character == "#" {
                break
            } else {
                result.append(character)
            }
        }
        return result
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        guard let separator = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else {
            return nil
        }
        let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces)
        var remainder = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        if remainder.hasPrefix("=") {
            remainder = String(remainder.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !key.isEmpty, !remainder.isEmpty else { return nil }
        return (key, remainder)
    }

    private static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        for character in raw {
            if let currentQuote = quote {
                if character == currentQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == " " || character == "\t" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, let first = value.first, let last = value.last else { return value }
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "yes", "true", "1", "on":
            return true
        case "no", "false", "0", "off":
            return false
        default:
            return nil
        }
    }
}
