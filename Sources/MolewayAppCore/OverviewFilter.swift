import MolewayCore

/// 总览的统计卡片和筛选栏共用同一组筛选条件。
public enum OverviewFilter: String, CaseIterable, Sendable {
    case all, favorites, running, stopped, failed, reconnecting
}

extension AppModel {
    public func matchesOverviewFilter(_ filter: OverviewFilter, tunnelID: String) -> Bool {
        switch filter {
        case .all: return true
        case .favorites: return favoriteTunnelIDs.contains(tunnelID)
        case .running: return state(for: tunnelID) == .running
        case .stopped: return state(for: tunnelID) == .stopped
        case .failed:
            switch state(for: tunnelID) {
            case .portBusy, .authFailed, .failed: return true
            default: return false
            }
        case .reconnecting:
            if case .reconnecting = state(for: tunnelID) { return true }
            return false
        }
    }

    public func tunnelCount(matching filter: OverviewFilter) -> Int {
        config.tunnels.reduce(into: 0) { count, tunnel in
            if matchesOverviewFilter(filter, tunnelID: tunnel.id) { count += 1 }
        }
    }
}
