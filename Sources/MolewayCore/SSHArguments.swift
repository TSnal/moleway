import Foundation

/// 构造 SSH 参数时可能出现的配置错误。
public enum SSHArgumentsError: Error, LocalizedError, Equatable, Sendable {
    case tunnelNotFound(String)
    case serverNotFound(String)
    case serverMismatch(tunnelId: String, serverId: String)
    case jumpHostNotFound(serverId: String, jumpHostId: String)
    case jumpHostCycle([String])
    case unsupportedTunnelType(TunnelType)

    public var errorDescription: String? {
        switch self {
        case let .tunnelNotFound(id):
            return "找不到隧道: \(id)"
        case let .serverNotFound(id):
            return "找不到服务器: \(id)"
        case let .serverMismatch(tunnelId, serverId):
            return "隧道 \(tunnelId) 不属于服务器 \(serverId)"
        case let .jumpHostNotFound(serverId, jumpHostId):
            return "服务器 \(serverId) 的跳板机 \(jumpHostId) 不存在"
        case let .jumpHostCycle(ids):
            return "跳板机存在循环引用: \(ids.joined(separator: " -> "))"
        case let .unsupportedTunnelType(type):
            return "v1 暂不支持隧道类型: \(type.rawValue)"
        }
    }
}

/// 构造 ssh 命令行参数数组（绝不拼接 shell 字符串）。
public enum SSHArguments {
    /// 根据隧道、服务器与已解析的跳板机链构造 ssh 参数。
    /// `jumpHosts` 的顺序应与 `-J` 一致：最外层跳板机在前，直接跳板机在后。
    public static func build(
        tunnel: Tunnel,
        server: Server,
        jumpHosts: [Server] = []
    ) throws -> [String] {
        guard tunnel.type == .local else {
            throw SSHArgumentsError.unsupportedTunnelType(tunnel.type)
        }
        guard tunnel.serverId == server.id else {
            throw SSHArgumentsError.serverMismatch(tunnelId: tunnel.id, serverId: server.id)
        }

        var args: [String] = ["-N", "-T"]
        args += ["-o", "ExitOnForwardFailure=yes"]
        args += ["-o", "ServerAliveInterval=\(server.options.serverAliveInterval)"]
        args += ["-o", "ServerAliveCountMax=\(server.options.serverAliveCountMax)"]
        args += ["-o", "StrictHostKeyChecking=ask"]

        if server.options.compression {
            args += ["-o", "Compression=yes"]
        }

        // 托管的 lo0 地址只使用 -L 的显式绑定地址。
        if !tunnel.manageLoopbackRoute && !isLoopbackAddress(tunnel.bindAddress) {
            args += ["-o", "GatewayPorts=yes"]
        }

        if server.auth.type == .key, let rawKeyPath = server.auth.keyPath, !rawKeyPath.isEmpty {
            let expandedKeyPath = NSString(string: rawKeyPath).expandingTildeInPath
            args += ["-i", expandedKeyPath]
            args += ["-o", "IdentitiesOnly=yes"]
        }

        if !jumpHosts.isEmpty {
            let chain = jumpHosts.map(formatJumpHost).joined(separator: ",")
            args += ["-J", chain]
        }

        let bindPart = formatForwardHost(tunnel.bindAddress)
        let remotePart = formatForwardHost(tunnel.remoteHost)
        args += [
            "-L",
            "\(bindPart):\(tunnel.localPort):\(remotePart):\(tunnel.remotePort)"
        ]

        args += ["-p", "\(server.port)"]
        args.append("\(server.user)@\(server.host)")

        return args
    }

    /// 构造「测试连接」参数：`ssh <options> -p port user@host exit`。
    /// 只执行一条 `exit` 远程命令，不建立转发；不包含 `-N`。
    public static func buildTestConnection(
        server: Server,
        jumpHosts: [Server] = [],
        connectTimeout: Int = 8
    ) -> [String] {
        var args: [String] = ["-T"]
        args += ["-o", "ConnectTimeout=\(connectTimeout)"]
        args += ["-o", "ServerAliveInterval=\(server.options.serverAliveInterval)"]
        args += ["-o", "ServerAliveCountMax=\(server.options.serverAliveCountMax)"]
        args += ["-o", "StrictHostKeyChecking=ask"]
        if server.options.compression {
            args += ["-o", "Compression=yes"]
        }
        if server.auth.type == .key, let rawKeyPath = server.auth.keyPath, !rawKeyPath.isEmpty {
            let expandedKeyPath = NSString(string: rawKeyPath).expandingTildeInPath
            args += ["-i", expandedKeyPath]
            args += ["-o", "IdentitiesOnly=yes"]
        }
        if !jumpHosts.isEmpty {
            let chain = jumpHosts.map(formatJumpHost).joined(separator: ",")
            args += ["-J", chain]
        }
        args += ["-p", "\(server.port)"]
        args.append("\(server.user)@\(server.host)")
        args.append("exit")
        return args
    }

    /// 按隧道 id 从配置中查找并构造参数。
    public static func build(tunnelID: String, config: Config) throws -> [String] {
        guard let tunnel = config.tunnel(withID: tunnelID) else {
            throw SSHArgumentsError.tunnelNotFound(tunnelID)
        }
        guard let server = config.server(withID: tunnel.serverId) else {
            throw SSHArgumentsError.serverNotFound(tunnel.serverId)
        }
        let chain = try jumpHosts(for: server, in: config)
        return try build(tunnel: tunnel, server: server, jumpHosts: chain)
    }

    /// 解析服务器的跳板机链，返回适用于 `-J` 的顺序（最外层在前）。
    /// 同时检测缺失引用与循环引用。
    public static func jumpHosts(for server: Server, in config: Config) throws -> [Server] {
        var chain: [Server] = []
        var orderedIDs: [String] = [server.id]
        var visited: Set<String> = [server.id]
        var current = server

        while let jumpID = current.jumpHostId, !jumpID.isEmpty {
            if visited.contains(jumpID) {
                throw SSHArgumentsError.jumpHostCycle(orderedIDs + [jumpID])
            }
            guard let jump = config.server(withID: jumpID) else {
                throw SSHArgumentsError.jumpHostNotFound(serverId: current.id, jumpHostId: jumpID)
            }
            visited.insert(jump.id)
            orderedIDs.append(jump.id)
            chain.append(jump)
            current = jump
        }

        // 收集顺序是「直接跳板机 → 更外层」，-J 需要外层在前。
        return Array(chain.reversed())
    }

    /// 判断绑定地址是否为本机回环地址。
    public static func isLoopbackAddress(_ address: String) -> Bool {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if value == "localhost" || value == "::1" {
            return true
        }
        return value.hasPrefix("127.")
    }

    private static func formatJumpHost(_ server: Server) -> String {
        let host = formatForwardHost(server.host)
        return "\(server.user)@\(host):\(server.port)"
    }

    /// IPv6 地址在 -L / -J 中需要用方括号包裹。
    private static func formatForwardHost(_ host: String) -> String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]"
        }
        return host
    }
}
