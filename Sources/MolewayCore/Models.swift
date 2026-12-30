import Foundation

/// 认证方式。
public enum AuthType: String, Codable, CaseIterable, Sendable {
    case key
    case agent
    case password
    case keyboardInteractive
}

/// 服务器的认证配置。密码本身不落盘，只保存 Keychain 引用。
public struct AuthConfig: Codable, Equatable, Sendable {
    public var type: AuthType
    /// 私钥路径（type == .key 时使用，可包含 ~）。
    public var keyPath: String?
    /// Keychain 条目引用（type == .password 时使用）。
    public var keychainRef: String?

    public init(type: AuthType, keyPath: String? = nil, keychainRef: String? = nil) {
        self.type = type
        self.keyPath = keyPath
        self.keychainRef = keychainRef
    }

    private enum CodingKeys: String, CodingKey {
        case type, keyPath, keychainRef
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.type = try container.decodeIfPresent(AuthType.self, forKey: .type) ?? .agent
        self.keyPath = try container.decodeIfPresent(String.self, forKey: .keyPath)
        self.keychainRef = try container.decodeIfPresent(String.self, forKey: .keychainRef)
    }
}

/// 每条 SSH 连接的保活与压缩选项。
public struct ServerOptions: Codable, Equatable, Sendable {
    public var serverAliveInterval: Int
    public var serverAliveCountMax: Int
    public var compression: Bool

    public init(serverAliveInterval: Int = 30, serverAliveCountMax: Int = 3, compression: Bool = false) {
        self.serverAliveInterval = serverAliveInterval
        self.serverAliveCountMax = serverAliveCountMax
        self.compression = compression
    }

    private enum CodingKeys: String, CodingKey {
        case serverAliveInterval, serverAliveCountMax, compression
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.serverAliveInterval = try container.decodeIfPresent(Int.self, forKey: .serverAliveInterval) ?? 30
        self.serverAliveCountMax = try container.decodeIfPresent(Int.self, forKey: .serverAliveCountMax) ?? 3
        self.compression = try container.decodeIfPresent(Bool.self, forKey: .compression) ?? false
    }
}

/// 一台 SSH 服务器。
public struct Server: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var group: String
    public var host: String
    public var port: Int
    public var user: String
    public var auth: AuthConfig
    /// 跳板机服务器 id；为 nil 表示直连。
    public var jumpHostId: String?
    public var options: ServerOptions
    /// 可选备注。
    public var note: String

    public init(
        id: String = UUID().uuidString,
        name: String,
        group: String = "",
        host: String,
        port: Int = 22,
        user: String,
        auth: AuthConfig = AuthConfig(type: .agent),
        jumpHostId: String? = nil,
        options: ServerOptions = ServerOptions(),
        note: String = ""
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.host = host
        self.port = port
        self.user = user
        self.auth = auth
        self.jumpHostId = jumpHostId
        self.options = options
        self.note = note
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, group, host, port, user, auth, jumpHostId, options, note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.group = try container.decodeIfPresent(String.self, forKey: .group) ?? ""
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 22
        self.user = try container.decode(String.self, forKey: .user)
        self.auth = try container.decodeIfPresent(AuthConfig.self, forKey: .auth) ?? AuthConfig(type: .agent)
        self.jumpHostId = try container.decodeIfPresent(String.self, forKey: .jumpHostId)
        self.options = try container.decodeIfPresent(ServerOptions.self, forKey: .options) ?? ServerOptions()
        self.note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

/// 隧道转发类型（v1 只实现 local，remote/dynamic 为预留字段）。
public enum TunnelType: String, Codable, CaseIterable, Sendable {
    case local
    case remote
    case dynamic
}

/// 打开动作类型。
public enum OpenActionKind: String, Codable, CaseIterable, Sendable {
    case none
    case url
    case terminal
}

/// 隧道启动后的快捷打开动作。
public struct OpenAction: Codable, Equatable, Sendable {
    public var kind: OpenActionKind
    public var value: String

    public init(kind: OpenActionKind = .none, value: String = "") {
        self.kind = kind
        self.value = value
    }

    private enum CodingKeys: String, CodingKey {
        case kind, value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decodeIfPresent(OpenActionKind.self, forKey: .kind) ?? .none
        self.value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
    }
}

/// 一条本地端口转发隧道。
public struct Tunnel: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var serverId: String
    public var name: String
    public var type: TunnelType
    /// 本地绑定地址，默认 127.0.0.1。
    public var bindAddress: String
    public var localPort: Int
    public var remoteHost: String
    public var remotePort: Int
    public var autoStart: Bool
    public var autoReconnect: Bool
    /// 仅本机显式启用的 lo0 别名及单主机路由维护。
    public var manageLoopbackRoute: Bool
    public var openAction: OpenAction
    /// 可选备注（不参与 ssh 参数构造）。
    public var note: String

    public init(
        id: String = UUID().uuidString,
        serverId: String,
        name: String,
        type: TunnelType = .local,
        bindAddress: String = "127.0.0.1",
        localPort: Int,
        remoteHost: String = "127.0.0.1",
        remotePort: Int,
        autoStart: Bool = false,
        autoReconnect: Bool = true,
        manageLoopbackRoute: Bool = false,
        openAction: OpenAction = OpenAction(),
        note: String = ""
    ) {
        self.id = id
        self.serverId = serverId
        self.name = name
        self.type = type
        self.bindAddress = bindAddress
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.autoStart = autoStart
        self.autoReconnect = autoReconnect
        self.manageLoopbackRoute = manageLoopbackRoute
        self.openAction = openAction
        self.note = note
    }

    private enum CodingKeys: String, CodingKey {
        case id, serverId, name, type, bindAddress, localPort
        case remoteHost, remotePort, autoStart, autoReconnect, manageLoopbackRoute, openAction, note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.serverId = try container.decode(String.self, forKey: .serverId)
        self.name = try container.decode(String.self, forKey: .name)
        self.type = try container.decodeIfPresent(TunnelType.self, forKey: .type) ?? .local
        self.bindAddress = try container.decodeIfPresent(String.self, forKey: .bindAddress) ?? "127.0.0.1"
        self.localPort = try container.decode(Int.self, forKey: .localPort)
        self.remoteHost = try container.decodeIfPresent(String.self, forKey: .remoteHost) ?? "127.0.0.1"
        self.remotePort = try container.decode(Int.self, forKey: .remotePort)
        self.autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        self.autoReconnect = try container.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        self.manageLoopbackRoute = try container.decodeIfPresent(Bool.self, forKey: .manageLoopbackRoute) ?? false
        self.openAction = try container.decodeIfPresent(OpenAction.self, forKey: .openAction) ?? OpenAction()
        self.note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

/// 工作空间只引用隧道 ID，同一条隧道可供多个工作空间共用。
public struct TunnelWorkspace: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var tunnelIDs: Set<String>
    public var autoStart: Bool

    public init(id: String = UUID().uuidString, name: String = "", tunnelIDs: Set<String> = [], autoStart: Bool = false) {
        self.id = id
        self.name = name
        self.tunnelIDs = tunnelIDs
        self.autoStart = autoStart
    }
}

/// 配置文件根对象，对应 config.json。
public struct Config: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    /// 配置格式版本，用于后续迁移。
    public var version: Int
    public var servers: [Server]
    public var tunnels: [Tunnel]
    public var workspaces: [TunnelWorkspace]

    public init(version: Int = Config.currentVersion, servers: [Server] = [], tunnels: [Tunnel] = [],
                workspaces: [TunnelWorkspace] = []) {
        self.version = version
        self.servers = servers
        self.tunnels = tunnels
        self.workspaces = workspaces
    }

    private enum CodingKeys: String, CodingKey {
        case version, servers, tunnels, workspaces
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Config.currentVersion
        self.servers = try container.decodeIfPresent([Server].self, forKey: .servers) ?? []
        self.tunnels = try container.decodeIfPresent([Tunnel].self, forKey: .tunnels) ?? []
        self.workspaces = try container.decodeIfPresent([TunnelWorkspace].self, forKey: .workspaces) ?? []
        pruneWorkspaceMembers()
    }

    public mutating func pruneWorkspaceMembers() {
        guard !workspaces.isEmpty else { return }
        let valid = Set(tunnels.map(\.id))
        for index in workspaces.indices {
            workspaces[index].tunnelIDs.formIntersection(valid)
        }
    }

    /// 按 id 查找服务器。
    public func server(withID id: String) -> Server? {
        servers.first { $0.id == id }
    }

    /// 按 id 查找隧道。
    public func tunnel(withID id: String) -> Tunnel? {
        tunnels.first { $0.id == id }
    }
}
