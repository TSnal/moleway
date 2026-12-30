import SwiftUI
import AppKit
import MolewayCore
import MolewayAppCore

/// 首次启动引导（简版 3 步，PAGES §8）。
struct OnboardingView: View {
    @EnvironmentObject var model: AppModel
    @ViewState private var step: Int = 0
    @ViewState private var savedServerID: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch step {
                case 0:
                    welcomeStep
                case 1:
                    serverStep
                default:
                    tunnelStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 640, height: 620)
        .background(Theme.pageBackground)
    }

    private var header: some View {
        HStack(spacing: 10) {
            AppGlyph(size: 28)
            Text(L10n.t("onboarding.title"))
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(index == step ? Theme.accentBlue : Theme.secondaryText.opacity(0.25))
                        .frame(width: index == step ? 8 : 6, height: index == step ? 8 : 6)
                }
            }
            Button(L10n.t("onboarding.skip")) {
                model.completeOnboarding()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(Theme.secondaryText)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var footer: some View {
        HStack {
            if step > 0 {
                Button(L10n.t("onboarding.back")) {
                    step -= 1
                }
                .controlSize(.regular)
            }
            Spacer()
            Text(L10n.f("onboarding.step", step + 1))
                .font(.system(size: 10))
                .foregroundColor(Theme.secondaryText)
            if step == 0 {
                Button(L10n.t("onboarding.start")) {
                    step = 1
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - 步骤 1：欢迎

    private var welcomeStep: some View {
        VStack(spacing: 16) {
            Spacer()
            AppGlyph(size: 96)
            Text(L10n.t("onboarding.welcome.title"))
                .font(.system(size: 22, weight: .bold))
            Text(L10n.t("onboarding.welcome.message"))
                .font(.system(size: 13))
                .foregroundColor(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            HStack(spacing: 18) {
                featureBadge("lock.shield.fill", "onboarding.welcome.feature1")
                featureBadge("bolt.fill", "onboarding.welcome.feature2")
                featureBadge("bell.badge.fill", "onboarding.welcome.feature3")
            }
            .padding(.top, 6)
            Spacer()
        }
        .padding(20)
    }

    private func featureBadge(_ symbol: String, _ key: String) -> some View {
        VStack(spacing: 6) {
            IconBlock(symbol: symbol, colors: [Theme.accentBlue, Theme.accentPurple], size: 30)
            Text(L10n.t(key))
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
        }
    }

    // MARK: - 步骤 2：添加第一台服务器

    private var serverStep: some View {
        OnboardingServerStep(
            initialServerID: savedServerID,
            onServerSaved: { savedServerID = $0 },
            onNext: {
                if savedServerID != nil {
                    step = 2
                }
            }
        )
        .environmentObject(model)
    }

    // MARK: - 步骤 3：添加第一条隧道

    private var tunnelStep: some View {
        OnboardingTunnelStep(serverID: savedServerID ?? model.config.servers.first?.id ?? "") {
            step = 2
        }
        .environmentObject(model)
    }
}

/// 引导步骤 2：简化服务器表单 + 测试连接 + 跳过。
struct OnboardingServerStep: View {
    @EnvironmentObject var model: AppModel
    let initialServerID: String?
    let onServerSaved: (String) -> Void
    let onNext: () -> Void

    @ViewState private var draft: ServerDraft
    @ViewState private var agentKeyCount: Int?
    @ViewState private var testing = false
    @ViewState private var errorText: String?
    @ViewState private var showSSHConfigImport = false

    init(initialServerID: String?, onServerSaved: @escaping (String) -> Void, onNext: @escaping () -> Void) {
        self.initialServerID = initialServerID
        self.onServerSaved = onServerSaved
        self.onNext = onNext
        _draft = ViewState(initialValue: ServerDraft(server: nil))
    }

    private var errors: [String] {
        draft.validationErrorKeys(existingServers: model.config.servers)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("onboarding.server.title"))
                .font(.system(size: 18, weight: .bold))
            Text(L10n.t("onboarding.server.subtitle"))
                .font(.system(size: 12))
                .foregroundColor(Theme.secondaryText)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ConnectionInfoCard(draft: $draft, errors: errors)
                    AuthCard(
                        draft: $draft,
                        errors: errors,
                        agentKeyCount: agentKeyCount,
                        onRefreshAgentKeys: { refreshAgentKeys() }
                    )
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
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }

            HStack(spacing: 10) {
                Button {
                    showSSHConfigImport = true
                } label: {
                    Label(L10n.t("onboarding.server.importSSHConfig"), systemImage: "doc.text")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let errorText {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                }
                if let result = draft.id.flatMap({ model.testResults[$0] }) {
                    OnboardingTestResultLabel(result: result)
                }
                Spacer()
                Button {
                    testConnection()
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
                .controlSize(.small)
                .disabled(testing)
                Button(L10n.t("onboarding.next")) {
                    saveAndContinue()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .onAppear {
            if draft.id == nil, let id = initialServerID, let server = model.server(withID: id) {
                draft = ServerDraft(server: server)
            }
            refreshAgentKeys()
        }
        .onChange(of: draft.authType) { newValue in
            if newValue == .agent { refreshAgentKeys() }
        }
        .sheet(isPresented: $showSSHConfigImport) {
            SSHConfigImportSheet(
                defaultGroup: "",
                onImported: { servers in
                    showSSHConfigImport = false
                    if let first = servers.first {
                        draft = ServerDraft(server: first)
                        onServerSaved(first.id)
                        errorText = nil
                    }
                },
                onCancel: { showSSHConfigImport = false }
            )
            .environmentObject(model)
        }
    }

    private func refreshAgentKeys() {
        Task {
            let count = await AgentKeyProbe.count()
            await MainActor.run { agentKeyCount = count }
        }
    }

    private func saveServerIfNeeded() -> Bool {
        guard draft.validationErrorKeys(existingServers: model.config.servers).isEmpty else {
            errorText = L10n.t("onboarding.server.invalid")
            return false
        }
        var mutableDraft = draft
        guard let server = ServerPersistence.persist(draft: &mutableDraft, in: model) else {
            errorText = L10n.t("onboarding.server.invalid")
            return false
        }
        draft = mutableDraft
        onServerSaved(server.id)
        errorText = nil
        return true
    }

    private func testConnection() {
        guard saveServerIfNeeded(), let serverID = draft.id else { return }
        Task {
            await MainActor.run { testing = true }
            _ = await model.testServer(id: serverID)
            await MainActor.run {
                testing = false
            }
        }
    }

    private func saveAndContinue() {
        guard saveServerIfNeeded() else { return }
        onNext()
    }
}

struct OnboardingTestResultLabel: View {
    let result: ServerTestResult

    var body: some View {
        if result.success {
            Label(L10n.f("servers.test.success", Int((result.latency * 1000).rounded())), systemImage: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(Theme.accentGreen)
        } else {
            Label(L10n.f("servers.test.failure", result.detail), systemImage: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(Theme.accentRed)
                .lineLimit(1)
        }
    }
}

/// 引导步骤 3：简化隧道表单（含端口检测与绑定地址）。
struct OnboardingTunnelStep: View {
    @EnvironmentObject var model: AppModel
    let serverID: String
    let onBack: () -> Void

    @StateObject private var form: TunnelFormModel
    @ViewState private var bindChoice: String
    @ViewState private var errorText: String?

    init(serverID: String, onBack: @escaping () -> Void) {
        self.serverID = serverID
        self.onBack = onBack
        let form = TunnelFormModel(
            tunnel: nil,
            servers: [],
            existingTunnels: [],
            defaultServerId: serverID
        )
        _form = StateObject(wrappedValue: form)
        _bindChoice = ViewState(initialValue: "127.0.0.1")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("onboarding.tunnel.title"))
                .font(.system(size: 18, weight: .bold))
            Text(L10n.t("onboarding.tunnel.subtitle"))
                .font(.system(size: 12))
                .foregroundColor(Theme.secondaryText)

            ScrollView {
                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        fieldRow(L10n.t("tunnelEditor.name")) {
                            TextField(L10n.t("tunnelEditor.name.placeholder"), text: $form.name)
                                .textFieldStyle(.roundedBorder)
                        }
                        fieldRow(L10n.t("tunnelEditor.bindAddress")) {
                            Picker("", selection: $bindChoice) {
                                ForEach(form.bindOptions) { option in
                                    Text(verbatim: "\(option.address)\(option.kind == .loopback ? "（\(L10n.t("bind.loopback"))）" : "")")
                                        .tag(option.address)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 240)
                            .onChange(of: bindChoice) { newValue in
                                form.bindAddress = newValue
                                if BindAddressHelper.isNonLocal(newValue) {
                                    model.requestNonLocalBindConfirmation(address: newValue) {
                                        bindChoice = "127.0.0.1"
                                        form.bindAddress = "127.0.0.1"
                                    }
                                }
                            }
                        }
                        fieldRow(L10n.t("tunnelEditor.localPort")) {
                            HStack(spacing: 8) {
                                TextField(L10n.t("tunnelEditor.port.placeholder"), text: $form.localPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 86)
                                PortStatusBadge(status: form.portStatus)
                                Button {
                                    Task { await form.suggestAvailablePortAndCheck() }
                                } label: {
                                    Label(L10n.t("tunnelEditor.suggestPort"), systemImage: "sparkles")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        if form.showForceSaveOption {
                            Toggle(L10n.t("tunnelEditor.forceSave"), isOn: $form.forceSaveWhileBusy)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                        }
                        HStack(spacing: 12) {
                            fieldRow(L10n.t("tunnelEditor.remoteHost")) {
                                TextField("127.0.0.1", text: $form.remoteHost)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 160)
                            }
                            fieldRow(L10n.t("tunnelEditor.remotePort")) {
                                TextField("3306", text: $form.remotePortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                            }
                        }
                        HStack(spacing: 18) {
                            Toggle(L10n.t("tunnelEditor.autoStart"), isOn: $form.autoStart)
                                .toggleStyle(.checkbox)
                            Toggle(L10n.t("tunnelEditor.autoReconnect"), isOn: $form.autoReconnect)
                                .toggleStyle(.checkbox)
                        }
                        .font(.system(size: 11))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }

            HStack {
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                }
                Spacer()
                Button(L10n.t("onboarding.back"), action: onBack)
                    .controlSize(.small)
                Button(L10n.t("onboarding.tunnel.finishStart")) {
                    save(start: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!form.canSave)
                Button(L10n.t("onboarding.tunnel.finish")) {
                    save(start: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!form.canSave)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .onAppear {
            form.availableServers = model.config.servers
            form.existingTunnels = model.config.tunnels
            if serverID.isEmpty {
                form.serverId = model.config.servers.first?.id ?? ""
            }
        }
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .frame(width: 82, alignment: .leading)
                .padding(.top, 4)
            content()
            Spacer(minLength: 0)
        }
    }

    private func save(start: Bool) {
        Task {
            let status = await form.validateImmediately()
            guard status.allowsSaving(forceSave: form.forceSaveWhileBusy), form.canSave else {
                await MainActor.run {
                    errorText = L10n.t("onboarding.tunnel.invalid")
                }
                return
            }
            await MainActor.run {
                guard let tunnel = form.makeTunnel() else {
                    errorText = L10n.t("onboarding.tunnel.invalid")
                    return
                }
                model.addTunnel(tunnel)
                model.completeOnboarding()
                if start {
                    model.selectedSection = .overview
                    model.startTunnel(id: tunnel.id)
                }
            }
        }
    }
}
