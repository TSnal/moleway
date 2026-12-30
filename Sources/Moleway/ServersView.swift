import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import MolewayCore
import MolewayAppCore

/// 页面二：服务器（分组树 + 详情编辑 + 认证 + 测试连接 + 级联删除）。
struct ServersView: View {
    @EnvironmentObject var model: AppModel

    @ViewState private var selectedServerID: String?
    @ViewState private var draft = ServerDraft()
    @ViewState private var baseline = ServerDraft()
    @ViewState private var searchText = ""
    @ViewState private var collapsedGroups: Set<String> = []
    @ViewState private var showAddSheet = false
    @ViewState private var addSheetDefaultGroup = ""
    @ViewState private var showSSHConfigImport = false
    @ViewState private var showNewGroupSheet = false
    @ViewState private var newGroupName = ""
    @ViewState private var agentKeyCount: Int?
    @ViewState private var savedNotice = false
    @ViewState private var now = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var selectedServer: Server? {
        guard let selectedServerID else { return nil }
        return model.config.servers.first { $0.id == selectedServerID }
    }

    private var isDirty: Bool {
        draft != baseline
    }

    private var validationErrors: [String] {
        draft.validationErrorKeys(existingServers: model.config.servers)
    }

    var body: some View {
        HStack(spacing: 0) {
            serverListColumn
            Divider()
            detailColumn
        }
        .onAppear {
            if selectedServerID == nil {
                selectedServerID = model.config.servers.first?.id
            }
            syncDraftFromModel()
        }
        .onChange(of: selectedServerID) { _ in
            syncDraftFromModel()
        }
        .onChange(of: model.config.servers) { _ in
            handleConfigServersChange()
        }
        .onChange(of: draft.authType) { newValue in
            if newValue == .agent {
                refreshAgentKeys()
            }
        }
        .onReceive(timer) { date in
            now = date
        }
    }

    // MARK: - 左侧分组树

    private var serverListColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("servers.title"))
                    .font(.system(size: 18, weight: .bold))
                Spacer()
                Button {
                    addSheetDefaultGroup = ""
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(Text(L10n.t("servers.addServer")))
                .accessibilityLabel(Text(L10n.t("servers.addServer")))
            }

            searchField

            HStack(spacing: 6) {
                Button {
                    addSheetDefaultGroup = ""
                    showAddSheet = true
                } label: {
                    Label(L10n.t("servers.addServer"), systemImage: "plus")
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    newGroupName = ""
                    showNewGroupSheet = true
                } label: {
                    Label(L10n.t("servers.newGroup"), systemImage: "folder.badge.plus")
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                showSSHConfigImport = true
            } label: {
                Label(L10n.t("servers.importSSHConfig"), systemImage: "doc.text")
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(filteredGroups.enumerated()), id: \.offset) { _, pair in
                        groupSection(groupName: pair.group, servers: pair.servers)
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 42)
        .padding(.bottom, 12)
        .frame(width: 258)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        .sheet(isPresented: $showNewGroupSheet) {
            NewGroupSheet(name: $newGroupName) {
                model.addGroup(name: newGroupName)
                showNewGroupSheet = false
            } onCancel: {
                showNewGroupSheet = false
            }
            .environmentObject(model)
        }
        .sheet(isPresented: $showSSHConfigImport) {
            SSHConfigImportSheet(
                defaultGroup: "",
                onImported: { servers in
                    showSSHConfigImport = false
                    if let first = servers.first {
                        selectedServerID = first.id
                    }
                },
                onCancel: { showSSHConfigImport = false }
            )
            .environmentObject(model)
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            TextField(L10n.t("servers.searchPlaceholder"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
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
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Theme.separator.opacity(0.4), lineWidth: 1)
        )
        .accessibilityLabel(Text(L10n.t("servers.searchPlaceholder")))
    }

    private var filteredGroups: [(group: String, servers: [Server])] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result: [(String, [Server])] = []
        for pair in model.serverGroups {
            let filtered = pair.servers.filter { server in
                guard !query.isEmpty else { return true }
                let haystack = [server.name, server.group, server.host, server.user, "\(server.port)"]
                    .joined(separator: " ")
                    .lowercased()
                return haystack.contains(query)
            }
            if query.isEmpty {
                result.append((pair.group, filtered))
            } else if !filtered.isEmpty {
                result.append((pair.group, filtered))
            }
        }
        return result
    }

    private func groupSection(groupName: String, servers: [Server]) -> some View {
        let key = groupName.isEmpty ? "__ungrouped__" : groupName
        let expanded = !collapsedGroups.contains(key)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if expanded {
                        collapsedGroups.insert(key)
                    } else {
                        collapsedGroups.remove(key)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.secondaryText)
                        Image(systemName: "folder.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.accentPurple.opacity(0.85))
                        Text(groupName.isEmpty ? L10n.t("servers.ungrouped") : groupName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.secondaryText)
                        Text(verbatim: "\(servers.count)")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(L10n.t("servers.addInGroup")) {
                        addSheetDefaultGroup = groupName
                        showAddSheet = true
                    }
                }
                .onDrop(of: [UTType.text], delegate: ServerDropDelegate(
                    targetGroup: groupName,
                    targetServerID: nil,
                    model: model
                ))
            }

            if expanded {
                if servers.isEmpty {
                    Text(L10n.t("servers.emptyGroup"))
                        .font(.system(size: 10))
                        .foregroundColor(Theme.secondaryText)
                        .padding(.leading, 24)
                        .padding(.vertical, 2)
                } else {
                    ForEach(servers) { server in
                        serverRow(server)
                    }
                }
            }
        }
    }

    private func serverRow(_ server: Server) -> some View {
        let selected = selectedServerID == server.id
        let tunnelCount = model.tunnels(forServerID: server.id).count
        let indicator = testIndicator(for: server.id)
        return Button {
            selectedServerID = server.id
        } label: {
            HStack(spacing: 7) {
                Image(systemName: indicator.symbol)
                    .font(.system(size: 10))
                    .foregroundColor(indicator.color)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.name)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                    Text(verbatim: "\(server.user)@\(server.host):\(server.port)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if tunnelCount > 0 {
                    Text(verbatim: "\(tunnelCount)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.secondaryText.opacity(0.12)))
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Theme.accentPurple.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onDrag {
            NSItemProvider(object: server.id as NSString)
        }
        .onDrop(of: [UTType.text], delegate: ServerDropDelegate(
            targetGroup: server.group,
            targetServerID: server.id,
            model: model
        ))
        .contextMenu {
            Button(L10n.t("common.edit")) {
                selectedServerID = server.id
            }
            Button(L10n.t("servers.copy")) {
                if let copy = model.duplicateServer(id: server.id, copySuffix: L10n.t("server.copySuffix")) {
                    selectedServerID = copy.id
                }
            }
            Button(L10n.t("servers.testConnection")) {
                runTest(serverID: server.id)
            }
            Divider()
            Button(L10n.t("common.delete"), role: .destructive) {
                model.requestDeleteServer(serverID: server.id)
            }
        }
        .accessibilityLabel(Text(L10n.f("servers.row.accessibility", server.name, indicator.symbol)))
    }

    private func testIndicator(for serverID: String) -> (symbol: String, color: Color) {
        guard let result = model.testResults[serverID] else {
            return ("circle", Theme.accentGray)
        }
        if result.success {
            return ("checkmark.circle.fill", Theme.accentGreen)
        }
        return ("xmark.circle.fill", Theme.accentRed)
    }

    // MARK: - 右侧详情

    @ViewBuilder
    private var detailColumn: some View {
        if let server = selectedServer {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PageHeader(
                        title: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? server.name : draft.name,
                        subtitle: "\(server.user)@\(server.host):\(server.port)"
                    ) {
                        HStack(spacing: 8) {
                            if savedNotice {
                                Label(L10n.t("common.saved"), systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.accentGreen)
                            }
                            if isDirty {
                                Text(L10n.t("common.unsaved"))
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.accentYellow)
                            }
                            let testing = model.testingServerIDs.contains(server.id)
                            Button {
                                runDraftTest(serverID: server.id)
                            } label: {
                                if testing {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.small)
                                        Text(L10n.t("server.testing"))
                                    }
                                } else {
                                    Label(L10n.t("servers.testConnection"), systemImage: "antenna.radiowaves.left.and.right")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(testing || !validationErrors.isEmpty)
                            Button(L10n.t("common.cancel")) {
                                draft = baseline
                            }
                            .disabled(!isDirty)
                            Button(L10n.t("common.save")) {
                                saveDraft()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!isDirty || !validationErrors.isEmpty)
                        }
                    }

                    if let result = model.testResults[server.id] {
                        Card(padding: 10) {
                            HStack(spacing: 8) {
                                testResultView(result)
                                Spacer()
                            }
                        }
                    }

                    if !validationErrors.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(validationErrors, id: \.self) { key in
                                Label(L10n.t("server.error.\(key)"), systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.accentRed)
                            }
                        }
                    }

                    ConnectionInfoCard(draft: $draft, errors: validationErrors)
                    AuthCard(
                        draft: $draft,
                        errors: validationErrors,
                        agentKeyCount: agentKeyCount,
                        onRefreshAgentKeys: { refreshAgentKeys() }
                    )
                    AdvancedCard(draft: $draft, servers: model.config.servers, errors: validationErrors)
                    tunnelsCard(server: server)
                    bottomActions(server: server)
                }
                .padding(.horizontal, 22)
                .padding(.top, 42)
                .padding(.bottom, 24)
            }
            .sheet(isPresented: $showAddSheet) {
                AddServerSheet(
                    defaultGroup: addSheetDefaultGroup,
                    defaultKeepAliveInterval: model.settings.defaultKeepAliveInterval,
                    defaultKeepAliveCountMax: model.settings.defaultKeepAliveCountMax
                ) { created in
                    showAddSheet = false
                    if let created {
                        selectedServerID = created.id
                    }
                }
                .environmentObject(model)
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                AppGlyph(size: 64)
                Text(L10n.t("servers.empty.title"))
                    .font(.system(size: 16, weight: .semibold))
                Text(L10n.t("servers.empty.message"))
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondaryText)
                Button {
                    addSheetDefaultGroup = ""
                    showAddSheet = true
                } label: {
                    Label(L10n.t("servers.addServer"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(isPresented: $showAddSheet) {
                AddServerSheet(
                    defaultGroup: addSheetDefaultGroup,
                    defaultKeepAliveInterval: model.settings.defaultKeepAliveInterval,
                    defaultKeepAliveCountMax: model.settings.defaultKeepAliveCountMax
                ) { created in
                    showAddSheet = false
                    if let created {
                        selectedServerID = created.id
                    }
                }
                .environmentObject(model)
            }
        }
    }

    private func tunnelsCard(server: Server) -> some View {
        let tunnels = model.tunnels(forServerID: server.id)
        return Card(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("server.section.tunnels"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    Spacer()
                    Button {
                        model.tunnelEditorRequest = TunnelEditorRequest(tunnelID: nil, serverID: server.id)
                    } label: {
                        Label(L10n.t("server.addTunnel"), systemImage: "plus")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if tunnels.isEmpty {
                    Text(L10n.t("server.noTunnels"))
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                        .padding(.vertical, 4)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(tunnels.enumerated()), id: \.element.id) { index, tunnel in
                            TunnelRowView(
                                tunnel: tunnel,
                                serverName: server.name,
                                now: now,
                                showServerName: false
                            )
                            if index < tunnels.count - 1 {
                                Divider().opacity(0.5)
                            }
                        }
                    }
                }
            }
        }
    }

    private func bottomActions(server: Server) -> some View {
        let testing = model.testingServerIDs.contains(server.id)
        let result = model.testResults[server.id]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    runTest(serverID: server.id)
                } label: {
                    if testing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.t("server.testing"))
                        }
                    } else {
                        Label(L10n.t("servers.testConnection"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(testing)

                if let result {
                    testResultView(result)
                }
                Spacer()
                Button(role: .destructive) {
                    model.requestDeleteServer(serverID: server.id)
                } label: {
                    Label(L10n.t("servers.delete"), systemImage: "trash")
                        .foregroundColor(Theme.accentRed)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Theme.accentRed.opacity(0.10))
                )
            }
            if draft.authType == .password || draft.authType == .keyboardInteractive {
                Label(L10n.t("servers.authFlowHint"), systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
            }
        }
    }

    @ViewBuilder
    private func testResultView(_ result: ServerTestResult) -> some View {
        if result.success {
            Label(L10n.f("servers.test.success", Int((result.latency * 1000).rounded())), systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Theme.accentGreen)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                switch result.failureKind {
                case .jumpHostError:
                    Label(L10n.f("servers.test.jumpError", result.detail), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                case .missingSSH:
                    Label(L10n.f("servers.test.sshMissing", result.detail), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                case .timeout:
                    Label(L10n.t("servers.test.timeout"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                case .hostKeyFailed:
                    VStack(alignment: .leading, spacing: 2) {
                        Label(L10n.f("servers.test.hostKeyChanged", result.detail), systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Theme.accentRed)
                            .lineLimit(2)
                        Text(L10n.t("suggestion.hostKey"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                case .sshFailure, .none:
                    VStack(alignment: .leading, spacing: 2) {
                        Label(L10n.f("servers.test.failure", result.detail), systemImage: "xmark.circle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Theme.accentRed)
                            .lineLimit(2)
                        Text(TunnelStatePresentation.suggestion(forReason: result.detail))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
            }
        }
    }

    // MARK: - 逻辑

    private func syncDraftFromModel() {
        guard let server = selectedServer else {
            draft = ServerDraft()
            baseline = draft
            return
        }
        var loaded = ServerDraft(server: server)
        // 从 Keychain 读取已保存的密码/口令（仅本应用条目）。
        if server.auth.type == .password || server.auth.type == .keyboardInteractive,
           let ref = server.auth.keychainRef,
           let stored = try? model.keychain.password(for: ref) {
            loaded.password = stored
        }
        if server.auth.type == .key {
            let ref = server.auth.keychainRef.flatMap { $0.isEmpty ? nil : $0 } ?? "keypassphrase-\(server.id)"
            if let stored = try? model.keychain.password(for: ref) {
                loaded.keyPassphrase = stored
                loaded.keychainRef = ref
            }
        }
        draft = loaded
        baseline = loaded
        if loaded.authType == .agent {
            refreshAgentKeys()
        }
    }

    private func handleConfigServersChange() {
        if let selectedServerID, model.config.server(withID: selectedServerID) == nil {
            self.selectedServerID = model.config.servers.first?.id
            syncDraftFromModel()
            return
        }
        if !isDirty {
            let previousID = draft.id
            syncDraftFromModel()
            if draft.id != previousID, let id = draft.id {
                draft.id = id
            }
        }
    }

    private func refreshAgentKeys() {
        Task {
            let count = await AgentKeyProbe.count()
            await MainActor.run {
                agentKeyCount = count
            }
        }
    }

    private func saveDraft() {
        guard validationErrors.isEmpty else { return }
        var mutableDraft = draft
        if let _ = ServerPersistence.persist(draft: &mutableDraft, in: model, baseline: baseline) {
            draft = mutableDraft
            baseline = mutableDraft
            savedNotice = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run {
                    savedNotice = false
                }
            }
        }
    }

    private func runTest(serverID: String) {
        guard model.config.server(withID: serverID) != nil else { return }
        Task {
            _ = await model.testServer(id: serverID)
        }
    }

    private func runDraftTest(serverID: String) {
        if !isDirty {
            runTest(serverID: serverID)
            return
        }
        guard validationErrors.isEmpty else { return }
        var copy = draft
        copy.id = serverID
        guard let candidate = copy.makeServer() else { return }
        let secret: String? = {
            switch copy.authType {
            case .password: return copy.password
            case .key: return copy.keyPassphrase
            default: return nil
            }
        }()
        Task {
            _ = await model.testServer(candidate, inlineSecret: secret, persistResult: true)
        }
    }
}

/// 新建分组小弹窗。
struct NewGroupSheet: View {
    @Binding var name: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("servers.newGroup.title"))
                .font(.system(size: 15, weight: .semibold))
            TextField(L10n.t("servers.newGroup.placeholder"), text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text(L10n.t("servers.newGroup.placeholder")))
            HStack {
                Spacer()
                Button(L10n.t("common.cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save"), action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}

/// 添加服务器弹窗。
struct AddServerSheet: View {
    @EnvironmentObject var model: AppModel
    let defaultGroup: String
    let defaultKeepAliveInterval: Int
    let defaultKeepAliveCountMax: Int
    let onFinish: (Server?) -> Void

    @ViewState private var draft: ServerDraft
    @ViewState private var agentKeyCount: Int?
    @ViewState private var isTesting: Bool = false
    @ViewState private var testResult: ServerTestResult?

    init(
        defaultGroup: String,
        defaultKeepAliveInterval: Int,
        defaultKeepAliveCountMax: Int,
        onFinish: @escaping (Server?) -> Void
    ) {
        self.defaultGroup = defaultGroup
        self.defaultKeepAliveInterval = defaultKeepAliveInterval
        self.defaultKeepAliveCountMax = defaultKeepAliveCountMax
        self.onFinish = onFinish
        _draft = ViewState(initialValue: ServerDraft(
            server: nil,
            defaultGroup: defaultGroup,
            defaultAuthType: .agent,
            defaultKeepAliveInterval: defaultKeepAliveInterval,
            defaultKeepAliveCountMax: defaultKeepAliveCountMax
        ))
    }

    private var errors: [String] {
        draft.validationErrorKeys(existingServers: model.config.servers)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                IconBlock(symbol: "server.rack", colors: [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)], size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("servers.addServer"))
                        .font(.system(size: 16, weight: .semibold))
                    Text(L10n.t("servers.addServer.subtitle"))
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ConnectionInfoCard(draft: $draft, errors: errors)
                    AuthCard(
                        draft: $draft,
                        errors: errors,
                        agentKeyCount: agentKeyCount,
                        onRefreshAgentKeys: { refreshAgentKeys() }
                    )
                    AdvancedCard(draft: $draft, servers: model.config.servers, errors: errors)
                    if !errors.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(errors, id: \.self) { key in
                                Label(L10n.t("server.error.\(key)"), systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.accentRed)
                            }
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            if let testResult {
                HStack(spacing: 8) {
                    if testResult.success {
                        Label(
                            L10n.f("servers.test.success", Int((testResult.latency * 1000).rounded())),
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.accentGreen)
                    } else {
                        Label(testResult.detail, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.accentRed)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
            HStack {
                Button {
                    testDraft()
                } label: {
                    if isTesting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.t("server.testing"))
                        }
                    } else {
                        Label(L10n.t("servers.testConnection"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isTesting || !errors.isEmpty)

                Spacer()
                Button(L10n.t("common.cancel")) {
                    onFinish(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save")) {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!errors.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 580, height: 690)
        .background(Theme.pageBackground)
        .onAppear {
            refreshAgentKeys()
        }
        .onChange(of: draft.authType) { newValue in
            if newValue == .agent {
                refreshAgentKeys()
            }
        }
    }

    private func refreshAgentKeys() {
        Task {
            let count = await AgentKeyProbe.count()
            await MainActor.run {
                agentKeyCount = count
            }
        }
    }

    private func testDraft() {
        guard errors.isEmpty, !isTesting, let candidate = draft.makeServer() else { return }
        isTesting = true
        testResult = nil
        let secret: String? = {
            switch draft.authType {
            case .password: return draft.password
            case .key: return draft.keyPassphrase
            default: return nil
            }
        }()
        Task {
            let result = await model.testServer(candidate, inlineSecret: secret, persistResult: false)
            await MainActor.run {
                testResult = result
                isTesting = false
            }
        }
    }

    private func save() {
        guard errors.isEmpty else { return }
        var mutableDraft = draft
        let server = ServerPersistence.persist(draft: &mutableDraft, in: model)
        draft = mutableDraft
        onFinish(server)
    }
}

/// 服务器拖拽排序/移动分组（F-S2）。
struct ServerDropDelegate: DropDelegate {
    let targetGroup: String
    let targetServerID: String?
    let model: AppModel

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let identifier = object as? String else { return }
            Task { @MainActor in
                model.moveServer(id: identifier, toGroup: targetGroup, before: targetServerID)
            }
        }
        return true
    }
}
