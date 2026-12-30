import MolewayCore

/// 保留两种选择的来源。取消某个工作空间时，显式选择的单条隧道仍然生效。
public struct StartupSelection: Equatable, Sendable {
    public var workspaceIDs: Set<String>
    public var tunnelIDs: Set<String>

    public init(config: Config) {
        workspaceIDs = Set(config.workspaces.filter(\.autoStart).map(\.id))
        tunnelIDs = Set(config.tunnels.filter(\.autoStart).map(\.id))
    }

    public func workspaceMembers(in config: Config) -> Set<String> {
        config.workspaces.reduce(into: Set<String>()) { ids, workspace in
            if workspaceIDs.contains(workspace.id) { ids.formUnion(workspace.tunnelIDs) }
        }
    }

    public func resolvedTunnels(in config: Config) -> [Tunnel] {
        let ids = tunnelIDs.union(workspaceMembers(in: config))
        return config.tunnels.filter { ids.contains($0.id) }
    }
}
