import Foundation

/// 旧版 `TunnelMenuBar` 的 `tunnel_alias.sh` 解析错误。
public enum LegacyMigrationError: Error, LocalizedError, Equatable, Sendable {
    case fileUnreadable(String)

    public var errorDescription: String? {
        switch self {
        case let .fileUnreadable(message):
            return "读取 tunnel_alias.sh 失败: \(message)"
        }
    }
}

/// 解析 `tunnel_alias.sh` 得到的服务器与隧道（尚未与现有配置合并）。
public struct LegacyParsedScript: Equatable, Sendable {
    public var servers: [Server]
    public var tunnels: [Tunnel]
    public var warnings: [String]

    public init(servers: [Server] = [], tunnels: [Tunnel] = [], warnings: [String] = []) {
        self.servers = servers
        self.tunnels = tunnels
        self.warnings = warnings
    }
}

/// 迁移预览：只新增不覆盖，重复服务器/隧道自动跳过并列出冲突。
public struct LegacyMigrationPreview: Equatable, Sendable {
    public var serverAdditions: [Server]
    public var tunnelAdditions: [Tunnel]
    public var skippedServers: [String]
    public var skippedTunnels: [String]
    public var warnings: [String]
    public var parsedServerCount: Int
    public var parsedTunnelCount: Int

    public init(
        serverAdditions: [Server] = [],
        tunnelAdditions: [Tunnel] = [],
        skippedServers: [String] = [],
        skippedTunnels: [String] = [],
        warnings: [String] = [],
        parsedServerCount: Int = 0,
        parsedTunnelCount: Int = 0
    ) {
        self.serverAdditions = serverAdditions
        self.tunnelAdditions = tunnelAdditions
        self.skippedServers = skippedServers
        self.skippedTunnels = skippedTunnels
        self.warnings = warnings
        self.parsedServerCount = parsedServerCount
        self.parsedTunnelCount = parsedTunnelCount
    }

    /// 可合并的新增条目总数。
    public var totalNewCount: Int {
        serverAdditions.count + tunnelAdditions.count
    }
}

/// 解析并合并旧版 `TunnelMenuBar` 的 `tunnel_alias.sh` 配置。
///
/// 支持格式：
/// - `SERVER_<X>="user@host"` 或 `"user@host:port"`
/// - `LIST_<X>=( "<bindIP>:<localPort>" "<bindIP>:<localPort>:<remoteHost>:<remotePort>" ... )`
/// - 单行变量 `MYSQL_FORWARD="<bindIP>:<localPort>:<remoteHost>:<remotePort>"`
/// - 列表条目可引用变量（如 `"$MYSQL_FORWARD"`）
public struct LegacyTunnelMigrator: Sendable {
    /// 默认导入分组。
    public static let defaultGroup = "迁移"

    public init() {}

    // MARK: - 默认路径检测

    /// 常见默认脚本路径候选（可能不存在，只读检测）。
    public static func defaultCandidatePaths(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        let relativePaths = [
            "TunnelMenuBar/tunnel_alias.sh",
            "Desktop/TunnelMenuBar/tunnel_alias.sh",
            "Documents/TunnelMenuBar/tunnel_alias.sh",
            "Library/Application Support/TunnelMenuBar/tunnel_alias.sh",
            ".tunnelmenubar/tunnel_alias.sh",
            ".config/tunnelmenubar/tunnel_alias.sh"
        ]
        return relativePaths.map { homeDirectory.appendingPathComponent($0).path }
    }

    /// 在候选路径中查找首个可读的脚本；找不到返回 nil。
    public static func detectDefaultScriptPath(candidates: [String]? = nil) -> String? {
        let paths = candidates ?? defaultCandidatePaths()
        return paths.first { path in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            return exists && !isDirectory.boolValue && FileManager.default.isReadableFile(atPath: path)
        }
    }

    // MARK: - 解析入口

    /// 解析脚本文件（只读）。
    public static func parseFile(
        at url: URL,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) throws -> LegacyParsedScript {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw LegacyMigrationError.fileUnreadable(error.localizedDescription)
        }
        return parse(scriptText: text, group: group)
    }

    /// 解析脚本文本。
    public static func parse(
        scriptText: String,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) -> LegacyParsedScript {
        let parsed = parseAssignments(scriptText)
        var warnings = parsed.warnings

        // 1) 服务器：SERVER_<X>
        var servers: [Server] = []
        var serverByKey: [String: Server] = [:] // key lowercased -> server
        var serverOrder: [String] = []
        for name in parsed.scalarOrder where name.hasPrefix("SERVER_") {
            let key = String(name.dropFirst("SERVER_".count))
            guard !key.isEmpty else { continue }
            let rawValue = parsed.scalars[name] ?? ""
            guard let endpoint = parseServerValue(rawValue), !endpoint.host.isEmpty else {
                warnings.append("无法解析服务器 \(name): \(rawValue)")
                continue
            }
            let server = Server(
                id: UUID().uuidString,
                name: key,
                group: group,
                host: endpoint.host,
                port: endpoint.port,
                user: endpoint.user,
                auth: AuthConfig(type: .agent)
            )
            if let existingIndex = servers.firstIndex(where: {
                $0.name.caseInsensitiveCompare(key) == .orderedSame
            }) {
                servers[existingIndex] = server
            } else {
                servers.append(server)
                serverOrder.append(key)
            }
            serverByKey[key.lowercased()] = server
        }

        func server(forKey key: String) -> Server? {
            if let exact = serverByKey[key.lowercased()] {
                return exact
            }
            for candidate in servers where candidate.name.caseInsensitiveCompare(key) == .orderedSame {
                return candidate
            }
            return nil
        }

        // 2) LIST_<X> 条目
        var tunnels: [Tunnel] = []
        var consumedForwardVariables: Set<String> = []
        for listName in parsed.listOrder where listName.hasPrefix("LIST_") {
            let key = String(listName.dropFirst("LIST_".count))
            guard let targetServer = server(forKey: key) else {
                warnings.append("\(listName) 缺少对应的 SERVER_\(key)")
                continue
            }
            let rawTokens = parsed.lists[listName] ?? []
            for rawToken in rawTokens {
                let expanded = expandVariables(rawToken, values: parsed.scalars)
                let specText = expanded.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !specText.isEmpty else { continue }

                var tunnelName: String
                if let referenced = expanded.primaryVariable,
                   referenced.hasSuffix("_FORWARD") {
                    let prefix = String(referenced.dropLast("_FORWARD".count))
                    consumedForwardVariables.insert(referenced)
                    tunnelName = prefix.isEmpty ? "\(key)-\(specText)" : prefix
                } else {
                    tunnelName = "\(key)-\(specText)"
                }

                guard let spec = parseForwardSpec(specText) else {
                    warnings.append("无法解析转发条目 \(listName): \(specText)")
                    continue
                }
                if tunnelName == "\(key)-\(specText)" {
                    tunnelName = "\(key)-\(spec.localPort)"
                }
                tunnels.append(Tunnel(
                    id: UUID().uuidString,
                    serverId: targetServer.id,
                    name: tunnelName,
                    type: .local,
                    bindAddress: spec.bindAddress,
                    localPort: spec.localPort,
                    remoteHost: spec.remoteHost,
                    remotePort: spec.remotePort,
                    autoStart: false,
                    autoReconnect: true
                ))
            }
        }

        // 3) 未被 LIST 引用的单行 *_FORWARD 变量
        for name in parsed.scalarOrder where name.hasSuffix("_FORWARD") {
            guard !consumedForwardVariables.contains(name) else { continue }
            let prefix = String(name.dropLast("_FORWARD".count))
            guard let targetServer = server(forKey: prefix) else {
                warnings.append("\(name) 缺少对应的 SERVER_\(prefix)")
                continue
            }
            let rawValue = (parsed.scalars[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let spec = parseForwardSpec(rawValue) else {
                warnings.append("无法解析转发变量 \(name): \(rawValue)")
                continue
            }
            let tunnelName = prefix.isEmpty ? "FORWARD-\(spec.localPort)" : prefix
            tunnels.append(Tunnel(
                id: UUID().uuidString,
                serverId: targetServer.id,
                name: tunnelName,
                type: .local,
                bindAddress: spec.bindAddress,
                localPort: spec.localPort,
                remoteHost: spec.remoteHost,
                remotePort: spec.remotePort,
                autoStart: false,
                autoReconnect: true
            ))
        }

        _ = serverOrder
        return LegacyParsedScript(servers: servers, tunnels: tunnels, warnings: warnings)
    }

    // MARK: - 预览与应用前检查

    /// 计算与现有配置合并时的新增/跳过项（不覆盖现有项）。
    public static func preview(parsed: LegacyParsedScript, existing: Config) -> LegacyMigrationPreview {
        var preview = LegacyMigrationPreview(
            warnings: parsed.warnings,
            parsedServerCount: parsed.servers.count,
            parsedTunnelCount: parsed.tunnels.count
        )

        var serverIDMap: [String: String] = [:]
        var finalServers = existing.servers
        for server in parsed.servers {
            if let duplicate = existing.servers.first(where: { isDuplicateServer(server, $0) }) {
                serverIDMap[server.id] = duplicate.id
                preview.skippedServers.append(
                    "\(server.name) (\(server.user)@\(server.host):\(server.port))"
                )
                continue
            }
            if let duplicate = preview.serverAdditions.first(where: { isDuplicateServer(server, $0) }) {
                serverIDMap[server.id] = duplicate.id
                preview.skippedServers.append(
                    "\(server.name) (\(server.user)@\(server.host):\(server.port))"
                )
                continue
            }
            preview.serverAdditions.append(server)
            finalServers.append(server)
            serverIDMap[server.id] = server.id
        }

        var finalTunnels = existing.tunnels
        for tunnel in parsed.tunnels {
            var mapped = tunnel
            if let mappedServerID = serverIDMap[tunnel.serverId] {
                mapped.serverId = mappedServerID
            }
            guard finalServers.contains(where: { $0.id == mapped.serverId }) else {
                preview.warnings.append("隧道 \(tunnel.name) 缺少对应服务器，已跳过")
                continue
            }
            if let conflict = finalTunnels.first(where: { tunnelConflicts($0, mapped) }) {
                preview.skippedTunnels.append(
                    "\(mapped.name) (\(mapped.bindAddress):\(mapped.localPort) → \(mapped.remoteHost):\(mapped.remotePort)) 与「\(conflict.name)」冲突"
                )
                continue
            }
            preview.tunnelAdditions.append(mapped)
            finalTunnels.append(mapped)
        }
        return preview
    }

    /// 文件解析 + 合并预览。
    public static func previewFile(
        at url: URL,
        existing: Config,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) throws -> LegacyMigrationPreview {
        let parsed = try parseFile(at: url, group: group)
        return preview(parsed: parsed, existing: existing)
    }

    /// 文本解析 + 合并预览。
    public static func preview(
        scriptText: String,
        existing: Config,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) -> LegacyMigrationPreview {
        let parsed = parse(scriptText: scriptText, group: group)
        return preview(parsed: parsed, existing: existing)
    }

    private static func isDuplicateServer(_ lhs: Server, _ rhs: Server) -> Bool {
        if lhs.name.caseInsensitiveCompare(rhs.name) == .orderedSame {
            return true
        }
        return lhs.host.caseInsensitiveCompare(rhs.host) == .orderedSame
            && lhs.port == rhs.port
            && lhs.user.caseInsensitiveCompare(rhs.user) == .orderedSame
    }

    private static func tunnelConflicts(_ lhs: Tunnel, _ rhs: Tunnel) -> Bool {
        if lhs.bindAddress.caseInsensitiveCompare(rhs.bindAddress) == .orderedSame
            && lhs.localPort == rhs.localPort {
            return true
        }
        if lhs.localPort == rhs.localPort
            && (lhs.bindAddress == "0.0.0.0" || rhs.bindAddress == "0.0.0.0") {
            return true
        }
        return lhs.serverId == rhs.serverId
            && lhs.localPort == rhs.localPort
            && lhs.remoteHost.caseInsensitiveCompare(rhs.remoteHost) == .orderedSame
            && lhs.remotePort == rhs.remotePort
    }

    // MARK: - Shell 风格赋值解析

    private struct ParsedAssignments {
        var scalars: [String: String] = [:]
        var scalarOrder: [String] = []
        var lists: [String: [String]] = [:]
        var listOrder: [String] = []
        var warnings: [String] = []
    }

    private static func parseAssignments(_ text: String) -> ParsedAssignments {
        var result = ParsedAssignments()
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var currentListName: String?
        var currentListBody = ""

        func finishList(name: String, body: String) {
            let tokens = shellWords(body)
            if result.lists[name] != nil {
                result.warnings.append("重复的列表变量 \(name)，使用最后一次定义")
            } else {
                result.listOrder.append(name)
            }
            result.lists[name] = tokens
        }

        for rawLine in lines {
            let line = stripComment(rawLine)
            if let listName = currentListName {
                if let closeIndex = findClosingParen(in: line) {
                    currentListBody += String(line[..<closeIndex])
                    finishList(name: listName, body: currentListBody)
                    currentListName = nil
                    currentListBody = ""
                } else {
                    currentListBody += line
                    currentListBody += "\n"
                }
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let equalIndex = trimmed.firstIndex(of: "=") else { continue }
            let rawName = trimmed[..<equalIndex].trimmingCharacters(in: .whitespaces)
            guard isValidVariableName(rawName) else { continue }
            var value = trimmed[trimmed.index(after: equalIndex)...]
                .trimmingCharacters(in: .whitespaces)

            if value.hasPrefix("(") {
                value = String(value.dropFirst())
                if let closeIndex = findClosingParen(in: value) {
                    finishList(name: rawName, body: String(value[..<closeIndex]))
                } else {
                    currentListName = rawName
                    currentListBody = value + "\n"
                }
            } else {
                let unquoted = unquoteScalar(value)
                if result.scalars[rawName] == nil {
                    result.scalarOrder.append(rawName)
                }
                result.scalars[rawName] = unquoted
            }
        }

        if let listName = currentListName {
            result.warnings.append("列表变量 \(listName) 缺少右括号，按已有内容解析")
            finishList(name: listName, body: currentListBody)
        }
        return result
    }

    private static func isValidVariableName(_ name: String) -> Bool {
        guard let first = name.first else { return false }
        guard first == "_" || first.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    /// 去掉引号外的 `#` 注释。
    private static func stripComment(_ line: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if let q = quote {
                if ch == "\\" && q == "\"" {
                    escaped = true
                    result.append(ch)
                    continue
                }
                if ch == q {
                    quote = nil
                }
                result.append(ch)
                continue
            }
            if ch == "\\" {
                escaped = true
                result.append(ch)
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                result.append(ch)
                continue
            }
            if ch == "#" {
                break
            }
            result.append(ch)
        }
        return result
    }

    /// 查找引号外第一个 `)` 的位置。
    private static func findClosingParen(in text: String) -> String.Index? {
        var quote: Character?
        var escaped = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if escaped {
                escaped = false
                index = text.index(after: index)
                continue
            }
            if let q = quote {
                if ch == "\\" && q == "\"" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
                index = text.index(after: index)
                continue
            }
            if ch == "\\" {
                escaped = true
                index = text.index(after: index)
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                index = text.index(after: index)
                continue
            }
            if ch == ")" {
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func unquoteScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return trimmed }
        let first = trimmed.first
        let last = trimmed.last
        guard (first == "\"" && last == "\"") || (first == "'" && last == "'") else {
            return trimmed
        }
        let inner = String(trimmed.dropFirst().dropLast())
        if first == "'" {
            return inner
        }
        // 双引号：处理常见转义
        var result = ""
        var escaped = false
        for ch in inner {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped {
            result.append("\\")
        }
        return result
    }

    /// 将列表/文本拆分为 shell 风格单词（支持单双引号与反斜杠）。
    private static func shellWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                inWord = true
                continue
            }
            if let q = quote {
                if ch == "\\" && q == "\"" {
                    escaped = true
                    continue
                }
                if ch == q {
                    quote = nil
                    continue
                }
                current.append(ch)
                inWord = true
                continue
            }
            if ch == "\\" {
                escaped = true
                inWord = true
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                inWord = true
                continue
            }
            if ch.isWhitespace {
                if inWord {
                    words.append(current)
                    current = ""
                    inWord = false
                }
                continue
            }
            current.append(ch)
            inWord = true
        }
        if inWord {
            words.append(current)
        }
        return words
    }

    private static func expandVariables(
        _ token: String,
        values: [String: String]
    ) -> (value: String, primaryVariable: String?) {
        var result = ""
        var primary: String?
        var index = token.startIndex
        while index < token.endIndex {
            let ch = token[index]
            if ch == "$" {
                let afterDollar = token.index(after: index)
                if afterDollar < token.endIndex, token[afterDollar] == "{" {
                    if let close = token[afterDollar...].firstIndex(of: "}") {
                        let nameStart = token.index(after: afterDollar)
                        let name = String(token[nameStart..<close])
                        if let value = values[name] {
                            result += value
                            primary = name
                        } else {
                            result += String(token[index...close])
                        }
                        index = token.index(after: close)
                        continue
                    }
                } else {
                    var cursor = afterDollar
                    var name = ""
                    while cursor < token.endIndex {
                        let c = token[cursor]
                        if c == "_" || c.isLetter || c.isNumber {
                            name.append(c)
                            cursor = token.index(after: cursor)
                        } else {
                            break
                        }
                    }
                    if !name.isEmpty, let value = values[name] {
                        result += value
                        primary = name
                        index = cursor
                        continue
                    }
                }
            }
            result.append(ch)
            index = token.index(after: index)
        }
        return (result, primary)
    }

    // MARK: - 语义解析

    private struct ServerEndpoint {
        var user: String
        var host: String
        var port: Int
    }

    private static func parseServerValue(_ raw: String) -> ServerEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let user: String
        let hostPort: String
        if let atIndex = trimmed.firstIndex(of: "@") {
            user = String(trimmed[..<atIndex]).trimmingCharacters(in: .whitespaces)
            hostPort = String(trimmed[trimmed.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespaces)
        } else {
            user = "root"
            hostPort = trimmed
        }
        guard !hostPort.isEmpty else { return nil }

        var host = hostPort
        var port = 22
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return nil }
            let hostStart = hostPort.index(after: hostPort.startIndex)
            host = String(hostPort[hostStart..<close])
            let rest = hostPort[hostPort.index(after: close)...]
            if rest.hasPrefix(":") {
                guard let parsedPort = Int(rest.dropFirst()) else { return nil }
                port = parsedPort
            } else if !rest.isEmpty {
                return nil
            }
        } else if let colon = hostPort.lastIndex(of: ":") {
            let portText = String(hostPort[hostPort.index(after: colon)...])
            if let parsedPort = Int(portText) {
                port = parsedPort
                host = String(hostPort[..<colon])
            }
        }
        host = host.trimmingCharacters(in: .whitespaces)
        let resolvedUser = user.isEmpty ? "root" : user
        guard !host.isEmpty, (1...65535).contains(port) else { return nil }
        return ServerEndpoint(user: resolvedUser, host: host, port: port)
    }

    private struct ForwardSpec {
        var bindAddress: String
        var localPort: Int
        var remoteHost: String
        var remotePort: Int
    }

    private static func parseForwardSpec(_ raw: String) -> ForwardSpec? {
        let parts = splitColonOutsideBrackets(raw)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let bindAddress: String
        let localPort: Int
        let remoteHost: String
        let remotePort: Int
        switch parts.count {
        case 2:
            guard let lp = Int(parts[1]) else { return nil }
            bindAddress = normalizeHost(parts[0])
            localPort = lp
            remoteHost = normalizeHost(parts[0])
            remotePort = lp
        case 4:
            guard let lp = Int(parts[1]), let rp = Int(parts[3]) else { return nil }
            bindAddress = normalizeHost(parts[0])
            localPort = lp
            remoteHost = normalizeHost(parts[2])
            remotePort = rp
        default:
            return nil
        }
        guard !bindAddress.isEmpty, !remoteHost.isEmpty,
              (1...65535).contains(localPort), (1...65535).contains(remotePort) else {
            return nil
        }
        return ForwardSpec(
            bindAddress: bindAddress,
            localPort: localPort,
            remoteHost: remoteHost,
            remotePort: remotePort
        )
    }

    private static func normalizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func splitColonOutsideBrackets(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for ch in raw {
            if ch == "[" {
                depth += 1
                current.append(ch)
            } else if ch == "]" {
                depth = max(0, depth - 1)
                current.append(ch)
            } else if ch == ":" && depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }
}
