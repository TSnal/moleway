import SwiftUI
import MolewayCore
import MolewayAppCore

/// 页面一：隧道总览（F-O1 ~ F-O9）。
struct TunnelOverviewView: View {
    @EnvironmentObject var model: AppModel
    let now: Date

    @ViewState private var searchText = ""
    @ViewState private var filter: OverviewFilter
    @ViewState private var collapsedServers: Set<String> = []
    @ViewState private var batchMode = false
    @ViewState private var selection: Set<String> = []
    @FocusState private var searchFocused: Bool

    init(now: Date, filter: OverviewFilter = .all) {
        self.now = now
        _filter = ViewState(initialValue: filter)
    }

    enum OverviewFilter: String, CaseIterable, Identifiable {
        case all
        case favorites
        case running
        case failed

        var id: String { rawValue }

        var titleKey: String {
            switch self {
            case .favorites: return "favorites.title"
            case .all: return "overview.filter.all"
            case .running: return "overview.filter.running"
            case .failed: return "overview.filter.failed"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: L10n.t("overview.title"), subtitle: L10n.t("overview.subtitle")) {
                HStack(spacing: 8) {
                    searchField
                    Button {
                        batchMode.toggle()
                        if !batchMode { selection.removeAll() }
                    } label: {
                        Label(L10n.t("overview.batch"), systemImage: "checklist")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    Button {
                        model.requestNewTunnel()
                    } label: {
                        Label(L10n.t("sidebar.newTunnel"), systemImage: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

            statsRow

            if allRouteIssues.count > 1 {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(Theme.accentYellow)
                    Text(L10n.f("route.banner.batchCount", allRouteIssues.count))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(red: 0.66, green: 0.44, blue: 0.02))
                    Spacer()
                    Button(L10n.t("route.repairAll")) {
                        Task { await model.repairAllHijackedRoutes() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.accentYellow.opacity(0.14))
                )
            } else if let routeIssue = allRouteIssues.first {
                RouteWarningBanner(status: routeIssue.status) {
                    Task { await model.repairRoute(for: routeIssue.tunnel.id) }
                }
            }

            HStack(spacing: 8) {
                Picker("", selection: $filter) {
                    ForEach(OverviewFilter.allCases) { item in
                        Text(L10n.t(item.titleKey)).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 316)
                Spacer()
                favoriteControls
            }

            if batchMode {
                HStack(spacing: 8) {
                    Text(L10n.f("overview.selectedCount", selection.count))
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                    Button(L10n.t("menubar.startAll")) {
                        for id in selection { model.startTunnel(id: id) }
                    }
                    .controlSize(.small)
                    Button(L10n.t("menubar.stopAll")) {
                        for id in selection { model.stopTunnel(id: id) }
                    }
                    .controlSize(.small)
                    Button(role: .destructive) {
                        for id in selection { model.deleteTunnel(id: id) }
                        selection.removeAll()
                    } label: {
                        Text(L10n.t("overview.deleteSelected"))
                    }
                    .controlSize(.small)
                    Spacer()
                    Button(L10n.t("overview.clearSelection")) {
                        selection.removeAll()
                    }
                    .controlSize(.small)
                }
            }

            if model.config.tunnels.isEmpty {
                emptyState
            } else if filter == .favorites && model.favoriteTunnelIDs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "star")
                        .font(.system(size: 28))
                        .foregroundColor(Theme.accentYellow)
                    Text(L10n.t("favorites.empty"))
                        .foregroundColor(Theme.secondaryText)
                    Button(L10n.t("favorites.showAll")) { filter = .all }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredServerTunnelPairs.isEmpty {
                noMatchState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if filter == .favorites {
                            Card(padding: 0) {
                                tunnelRows(filteredServerTunnelPairs.flatMap(\.tunnels))
                            }
                        } else {
                            ForEach(filteredServerTunnelPairs, id: \.server.id) { pair in
                                serverSection(server: pair.server, tunnels: pair.tunnels)
                            }
                        }
                    }
                    .padding(.bottom, 16)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 42)
        .padding(.bottom, 12)
        .onChange(of: model.focusSearchToken) { _ in
            searchFocused = true
        }
    }

    // MARK: - 搜索与筛选

    @ViewBuilder
    private var favoriteControls: some View {
        let favorites = model.favoriteTunnels
        if !favorites.isEmpty {
            let running = favorites.filter { model.state(for: $0.id) == .running }.count
            Label(L10n.f("favorites.summary", running, favorites.count), systemImage: "star.fill")
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            Button {
                model.startFavorites()
            } label: {
                Label(L10n.t("favorites.start"), systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!model.canStartFavorites)
            .help(Text(L10n.t("favorites.startHelp")))
        } else if model.runningTunnelCount > 0 {
            Button {
                model.addRunningToFavorites()
                filter = .favorites
                searchText = ""
            } label: {
                Label(L10n.t("favorites.addRunning"), systemImage: "star")
            }
            .controlSize(.small)
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            TextField(L10n.t("overview.searchPlaceholder"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .frame(minWidth: 100, idealWidth: 170, maxWidth: 170)
                .focused($searchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Theme.separator.opacity(0.4), lineWidth: 1)
        )
        .accessibilityLabel(Text(L10n.t("overview.searchLabel")))
    }

    private var allRouteIssues: [(tunnel: Tunnel, status: LoopbackRouteStatus)] {
        var issues: [(Tunnel, LoopbackRouteStatus)] = []
        for pair in filteredServerTunnelPairs {
            for tunnel in pair.tunnels {
                guard case .running = model.state(for: tunnel.id) else { continue }
                let status = model.routeStatus(for: tunnel)
                if status.needsRepair {
                    issues.append((tunnel, status))
                }
            }
        }
        return issues
    }

    private var filteredServerTunnelPairs: [(server: Server, tunnels: [Tunnel])] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var pairs: [(Server, [Tunnel])] = []
        for server in model.config.servers {
            var tunnels = model.tunnels(forServerID: server.id)
            tunnels = tunnels.filter { tunnel in
                let state = model.state(for: tunnel.id)
                switch filter {
                case .all:
                    break
                case .favorites:
                    guard model.favoriteTunnelIDs.contains(tunnel.id) else { return false }
                case .running:
                    if case .running = state {} else { return false }
                case .failed:
                    switch state {
                    case .portBusy, .authFailed, .failed:
                        break
                    default:
                        return false
                    }
                }
                if query.isEmpty { return true }
                let haystack = [
                    tunnel.name,
                    server.name,
                    server.group,
                    "\(tunnel.localPort)",
                    "\(tunnel.remotePort)",
                    tunnel.bindAddress,
                    "\(tunnel.bindAddress):\(tunnel.localPort)"
                ].joined(separator: " ").lowercased()
                return haystack.contains(query)
            }
            if !tunnels.isEmpty {
                pairs.append((server, tunnels))
            }
        }
        return pairs
    }

    // MARK: - 统计卡片（F-O1）

    private var statsRow: some View {
        HStack(spacing: 12) {
            statCard(
                title: L10n.t("overview.stat.running"),
                count: model.runningTunnelCount,
                symbol: "play.circle.fill",
                colors: [Theme.accentGreen, Color(red: 0.08, green: 0.55, blue: 0.28)],
                filterTarget: .running
            )
            statCard(
                title: L10n.t("overview.stat.stopped"),
                count: model.stoppedTunnelCount,
                symbol: "stop.circle.fill",
                colors: [Theme.accentGray, Color(red: 0.45, green: 0.48, blue: 0.52)],
                filterTarget: .all
            )
            statCard(
                title: L10n.t("overview.stat.failed"),
                count: model.failedTunnelCount,
                symbol: "exclamationmark.circle.fill",
                colors: [Theme.accentRed, Color(red: 0.70, green: 0.12, blue: 0.14)],
                filterTarget: .failed
            )
            statCard(
                title: L10n.t("overview.stat.reconnecting"),
                count: model.reconnectingTunnelCount,
                symbol: "arrow.clockwise.circle.fill",
                colors: [Theme.accentYellow, Color(red: 0.82, green: 0.47, blue: 0.04)],
                filterTarget: .all
            )
        }
    }

    private func statCard(
        title: String,
        count: Int,
        symbol: String,
        colors: [Color],
        filterTarget: OverviewFilter
    ) -> some View {
        Button {
            filter = filterTarget
        } label: {
            Card(padding: 14) {
                HStack(spacing: 12) {
                    IconBlock(symbol: symbol, colors: colors, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(count)")
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                        Text(title)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.f("overview.stat.accessibility", title, count)))
    }

    // MARK: - 分组列表（F-O2 ~ F-O7）

    private func serverSection(server: Server, tunnels: [Tunnel]) -> some View {
        let expanded = !collapsedServers.contains(server.id)
        return Card(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    if expanded {
                        collapsedServers.insert(server.id)
                    } else {
                        collapsedServers.remove(server.id)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.secondaryText)
                        Text(server.group.isEmpty ? server.name : "\(server.group) · \(server.name)")
                            .font(.system(size: 13, weight: .semibold))
                        Text(verbatim: "\(server.host):\(server.port)")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                        Spacer()
                        let running = tunnels.filter { model.state(for: $0.id) == .running }.count
                        Text(L10n.f("overview.serverSummary", running, tunnels.count))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    Divider().opacity(0.6)
                    tunnelRows(tunnels)
                }
            }
        }
    }

    private func tunnelRows(_ tunnels: [Tunnel]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(tunnels.enumerated()), id: \.element.id) { index, tunnel in
                TunnelRowView(
                    tunnel: tunnel,
                    serverName: model.server(forTunnel: tunnel)?.name ?? "",
                    now: now,
                    showServerName: true,
                    batchMode: batchMode,
                    isSelected: selection.contains(tunnel.id),
                    onToggleSelection: {
                        if selection.contains(tunnel.id) {
                            selection.remove(tunnel.id)
                        } else {
                            selection.insert(tunnel.id)
                        }
                    }
                )
                if index < tunnels.count - 1 {
                    Divider().opacity(0.5).padding(.leading, 14)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 空状态（F-O8）

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Theme.accentBlue.opacity(0.18), Theme.accentPurple.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: 92, height: 92)
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundColor(Theme.accentBlue)
            }
            Text(L10n.t("overview.empty.title"))
                .font(.system(size: 17, weight: .semibold))
            Text(L10n.t("overview.empty.message"))
                .font(.system(size: 12))
                .foregroundColor(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                Button {
                    model.selectedSection = .servers
                } label: {
                    Label(L10n.t("servers.addServer"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                if !model.config.servers.isEmpty {
                    Button {
                        model.requestNewTunnel()
                    } label: {
                        Label(L10n.t("sidebar.newTunnel"), systemImage: "plus.square.on.square")
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .background(Card(padding: 0) { Color.clear.frame(maxWidth: .infinity, minHeight: 300) })
    }

    private var noMatchState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28))
                .foregroundColor(Theme.secondaryText)
            Text(L10n.t("overview.noMatch"))
                .font(.system(size: 13))
                .foregroundColor(Theme.secondaryText)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
