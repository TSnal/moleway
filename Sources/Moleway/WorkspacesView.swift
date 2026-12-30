import SwiftUI
import MolewayCore
import MolewayAppCore

struct WorkspacesView: View {
    @EnvironmentObject var model: AppModel
    let now: Date
    @ViewState private var draft: TunnelWorkspace?
    @ViewState private var showStartupItems = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: L10n.t("workspace.title"), subtitle: L10n.t("workspace.subtitle")) {
                Button {
                    draft = TunnelWorkspace()
                } label: {
                    Label(L10n.t("workspace.new"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.config.tunnels.isEmpty)
            }
            startupCard
            if model.config.workspaces.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(model.config.workspaces) { workspace in
                            WorkspaceCard(workspace: workspace, now: now, expanded: workspace.id == model.config.workspaces.first?.id) {
                                draft = workspace
                            }
                        }
                    }
                    .padding(.bottom, 16)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 42)
        .padding(.bottom, 16)
        .sheet(item: $draft) { workspace in
            WorkspaceEditorSheet(workspace: workspace).environmentObject(model)
        }
        .sheet(isPresented: $showStartupItems) {
            StartupItemsSheet(selection: model.startupSelection).environmentObject(model)
        }
    }

    private var startupCard: some View {
        let count = model.startupSelection.resolvedTunnels(in: model.config).count
        let enabled = model.settings.autoStartTunnelsOnLaunch
        return Card(padding: 16) {
            HStack(spacing: 12) {
                IconBlock(symbol: "power", colors: [Theme.accentBlue, Theme.accentPurple], size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("settings.autoStartTunnels")).font(.headline)
                    Text(enabled ? L10n.f("startup.count", count) : L10n.t("startup.off"))
                        .font(.system(size: 12)).foregroundColor(Theme.secondaryText)
                }
                Spacer()
                Button(L10n.t("startup.choose")) { showStartupItems = true }
                Toggle(L10n.t("settings.autoStartTunnels"), isOn: Binding(
                    get: { model.settings.autoStartTunnelsOnLaunch },
                    set: { enabled in model.updateSettings { $0.autoStartTunnelsOnLaunch = enabled } }
                ))
                .toggleStyle(.switch).labelsHidden()
            }
        }
    }

    private var emptyState: some View {
        Card {
            VStack(spacing: 14) {
                Spacer()
                IconBlock(symbol: "square.stack.3d.up.fill", colors: [Theme.accentTeal, Theme.accentBlue], size: 54)
                Text(L10n.t("workspace.empty")).font(.title3.bold())
                if model.config.tunnels.isEmpty {
                    Button(L10n.t("sidebar.newTunnel")) { model.requestNewTunnel() }
                } else {
                    Text(L10n.t("workspace.emptyHint")).foregroundColor(Theme.secondaryText)
                    HStack {
                        if !model.favoriteTunnelIDs.isEmpty {
                            Button {
                                draft = TunnelWorkspace(tunnelIDs: model.favoriteTunnelIDs)
                            } label: {
                                Label(L10n.t("workspace.fromFavorites"), systemImage: "star.fill")
                            }
                        }
                        Button(L10n.t("workspace.new")) { draft = TunnelWorkspace() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct WorkspaceCard: View {
    @EnvironmentObject var model: AppModel
    let workspace: TunnelWorkspace
    let now: Date
    @ViewState var expanded: Bool
    let edit: () -> Void

    private enum Action { case delete, stop, restart }
    @ViewState private var pending: Action?

    var body: some View {
        let members = model.tunnels(in: workspace)
        let running = members.filter { model.state(for: $0.id) == .running }.count
        let active = members.filter { model.state(for: $0.id).isActive }
        let shared = active.filter { member in
            model.config.workspaces.contains { $0.id != workspace.id && $0.tunnelIDs.contains(member.id) }
        }
        return Card(padding: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Theme.secondaryText).frame(width: 12)
                            Image(systemName: "folder.fill").foregroundColor(Theme.accentBlue)
                            Text(workspace.name).font(.headline).lineLimit(1)
                            if workspace.autoStart {
                                Label(L10n.t("startup.item"), systemImage: "power")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(Theme.accentBlue)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Capsule().fill(Theme.accentBlue.opacity(0.10)))
                            }
                            Spacer(minLength: 4)
                            Text(L10n.f("overview.serverSummary", running, members.count))
                                .font(.system(size: 11)).foregroundColor(Theme.secondaryText)
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button {
                        model.startWorkspace(id: workspace.id)
                    } label: {
                        Label(L10n.t("tunnel.start"), systemImage: "play.fill")
                    }
                    .disabled(active.count == members.count)
                    Button {
                        if shared.isEmpty { model.stopWorkspace(id: workspace.id) }
                        else { pending = .stop }
                    } label: {
                        Label(L10n.t("tunnel.stop"), systemImage: "stop.fill")
                    }
                    .disabled(active.isEmpty)
                    Menu {
                        Button(L10n.t("common.edit"), action: edit)
                        Button(L10n.t("menubar.restartAll")) {
                            if shared.isEmpty { model.restartWorkspace(id: workspace.id) }
                            else { pending = .restart }
                        }.disabled(members.isEmpty)
                        Divider()
                        Button(L10n.t("workspace.delete"), role: .destructive) { pending = .delete }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.system(size: 16))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text(L10n.t("workspace.actions")))
                }
                .controlSize(.small)
                .padding(15)
                if expanded {
                    if members.isEmpty {
                        Button(L10n.t("workspace.addMembers"), action: edit).padding(.bottom, 12)
                    }
                    ForEach(members) { tunnel in
                        RowDivider()
                        TunnelRowView(tunnel: tunnel, serverName: model.server(forTunnel: tunnel)?.name ?? "",
                                      now: now, allowDeletion: false)
                    }
                }
            }
        }
        .alert(workspace.name, isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            Button(L10n.t("common.cancel"), role: .cancel) {}
            switch action {
            case .delete:
                Button(L10n.t("workspace.delete"), role: .destructive) { model.deleteWorkspace(id: workspace.id) }
            case .stop:
                Button(L10n.t("tunnel.stop"), role: .destructive) { model.stopWorkspace(id: workspace.id) }
            case .restart:
                Button(L10n.t("menubar.restartAll")) { model.restartWorkspace(id: workspace.id) }
            }
        } message: { action in
            Text(action == .delete ? L10n.t("workspace.deleteHint") :
                L10n.f("workspace.shared", shared.map(\.name).joined(separator: ", ")))
        }
    }
}
