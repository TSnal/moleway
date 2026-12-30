import SwiftUI
import MolewayCore
import MolewayAppCore

struct WorkspaceEditorSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState var workspace: TunnelWorkspace
    @ViewState private var query = ""

    var body: some View {
        let editing = model.config.workspaces.contains { $0.id == workspace.id }
        let conflict = model.hasWorkspaceNameConflict(workspace)
        let empty = workspace.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t(editing ? "workspace.edit" : "workspace.new")).font(.title2.bold())
            TextField(L10n.t("workspace.name"), text: $workspace.name)
                .textFieldStyle(.roundedBorder)
            if conflict {
                Text(L10n.t("workspace.duplicate")).foregroundColor(Theme.accentRed)
            }
            HStack {
                TextField(L10n.t("overview.searchPlaceholder"), text: $query).textFieldStyle(.roundedBorder)
                Button(L10n.t("workspace.addFavorites")) {
                    workspace.tunnelIDs.formUnion(model.favoriteTunnelIDs)
                }.disabled(model.favoriteTunnelIDs.isEmpty)
                Button(L10n.t("workspace.addRunning")) {
                    workspace.tunnelIDs.formUnion(model.config.tunnels.filter { model.state(for: $0.id) == .running }.map(\.id))
                }.disabled(model.runningTunnelCount == 0)
            }
            ScrollView {
                TunnelChecklist(selected: $workspace.tunnelIDs, query: query)
            }
            Toggle(L10n.t("workspace.auto"), isOn: $workspace.autoStart)
            if workspace.autoStart && !model.settings.autoStartTunnelsOnLaunch {
                Text(L10n.t("startup.off")).font(.caption).foregroundColor(Theme.secondaryText)
            }
            Divider()
            HStack {
                Text(L10n.f("overview.selectedCount", workspace.tunnelIDs.count))
                    .foregroundColor(Theme.secondaryText)
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save")) {
                    if model.saveWorkspace(workspace) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(empty || conflict || workspace.tunnelIDs.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 560, height: 560)
        .background(Theme.pageBackground)
    }
}

struct StartupItemsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState var selection: StartupSelection
    @ViewState private var query = ""

    var body: some View {
        let included = selection.workspaceMembers(in: model.config)
        let count = selection.resolvedTunnels(in: model.config).count
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("startup.choose")).font(.title2.bold())
            Text(L10n.t("startup.hint")).foregroundColor(Theme.secondaryText)
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            if !model.settings.autoStartTunnelsOnLaunch {
                Text(L10n.t("startup.off")).foregroundColor(Theme.accentOrange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.config.workspaces.isEmpty {
                        Text(L10n.t("workspace.title")).font(.headline)
                        Card(padding: 12) {
                            VStack(spacing: 10) {
                                ForEach(model.config.workspaces) { workspace in
                                    Toggle(isOn: memberBinding($selection.workspaceIDs, workspace.id)) {
                                        HStack {
                                            Image(systemName: "folder.fill").foregroundColor(Theme.accentBlue)
                                            Text(workspace.name).lineLimit(1)
                                            Spacer()
                                            Text(L10n.f("workspace.members", workspace.tunnelIDs.count))
                                                .foregroundColor(Theme.secondaryText)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    HStack {
                        Text(L10n.t("startup.individual")).font(.headline)
                        Spacer()
                        TextField(L10n.t("overview.searchPlaceholder"), text: $query)
                            .textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    TunnelChecklist(selected: $selection.tunnelIDs, query: query, included: included)
                }
            }
            Divider()
            HStack {
                Text(L10n.f("startup.total", count)).font(.headline)
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save")) {
                    if model.saveStartupSelection(selection) { dismiss() }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560, height: 580)
        .background(Theme.pageBackground)
    }
}

private func memberBinding(_ ids: Binding<Set<String>>, _ id: String) -> Binding<Bool> {
    Binding(get: { ids.wrappedValue.contains(id) }, set: { enabled in
        if enabled { ids.wrappedValue.insert(id) }
        else { ids.wrappedValue.remove(id) }
    })
}

private struct TunnelChecklist: View {
    @EnvironmentObject var model: AppModel
    @Binding var selected: Set<String>
    let query: String
    var included: Set<String> = []

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = model.config.tunnels.filter { tunnel in
            let server = model.server(forTunnel: tunnel)
            return term.isEmpty || [tunnel.name, server?.name ?? "", server?.group ?? "", tunnel.bindAddress,
                String(tunnel.localPort), tunnel.remoteHost, String(tunnel.remotePort)]
                .joined(separator: " ").localizedCaseInsensitiveContains(term)
        }
        return Card(padding: 12) {
            if matches.isEmpty {
                Text(L10n.t("overview.noMatch")).foregroundColor(Theme.secondaryText)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(matches) { tunnel in
                        Toggle(isOn: memberBinding($selected, tunnel.id)) {
                            HStack(spacing: 8) {
                                StatusDot(state: model.state(for: tunnel.id), size: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tunnel.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    Text(verbatim: "\(model.server(forTunnel: tunnel)?.name ?? "") · \(tunnel.bindAddress):\(tunnel.localPort)")
                                        .font(.system(size: 11)).foregroundColor(Theme.secondaryText).lineLimit(1)
                                }
                                Spacer()
                                if included.contains(tunnel.id) {
                                    Text(L10n.t("startup.included")).font(.caption).foregroundColor(Theme.accentBlue)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
