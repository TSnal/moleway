import SwiftUI
import Combine
import AppKit
import MolewayCore
import MolewayAppCore

/// 添加/编辑隧道弹窗（F-T1 ~ F-T6）。
struct TunnelEditorSheet: View {
    @EnvironmentObject var model: AppModel
    let request: TunnelEditorRequest

    var body: some View {
        TunnelEditorContent(request: request, model: model)
    }
}

struct TunnelEditorContent: View {
    @ObservedObject var model: AppModel
    @StateObject private var form: TunnelFormModel
    let request: TunnelEditorRequest

    @ViewState private var bindChoice: String = ""
    @ViewState private var customAddress: String = ""
    @ViewState private var lastValidBindAddress: String = "127.0.0.1"
    @ViewState private var isSaving = false
    @ViewState private var showInvalidBindNote = false
    @ViewState private var bindRouteStatus: LoopbackRouteStatus = .ok

    private let interfaceTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    init(
        request: TunnelEditorRequest,
        model: AppModel,
        initialPort: String? = nil,
        initialName: String? = nil,
        initialBindAddress: String? = nil
    ) {
        self.request = request
        self.model = model
        let existing = request.tunnelID.flatMap { model.config.tunnel(withID: $0) }
        let form = TunnelFormModel(
            tunnel: existing,
            servers: model.config.servers,
            existingTunnels: model.config.tunnels,
            defaultServerId: request.serverID ?? model.config.servers.first?.id,
            ownRunningPID: existing.flatMap { model.processIdentifier(for: $0.id) }
        )
        if let initialName { form.name = initialName }
        if let initialBindAddress { form.bindAddress = initialBindAddress }
        if let initialPort { form.localPortText = initialPort }
        _form = StateObject(wrappedValue: form)
        let initialBind = initialBindAddress ?? existing?.bindAddress ?? "127.0.0.1"
        _bindChoice = ViewState(initialValue: initialBind)
        _customAddress = ViewState(initialValue: initialBind)
        _lastValidBindAddress = ViewState(initialValue: initialBind)
    }

    private var isEditing: Bool { form.isEditing }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !isEditing {
                        quickPresetsBar
                    }
                    basicCard
                    localForwardCard
                    remoteCard
                    flowPreviewCard
                    behaviorCard
                    if !form.validationErrorKeys.isEmpty {
                        validationSummary
                    }
                }
                .padding(20)
            }
            Divider()
            footer
        }
        .frame(width: 620, height: 730)
        .background(Theme.pageBackground)
        .onAppear {
            syncBindSelection()
            refreshBindRouteStatus()
        }
        .onReceive(interfaceTimer) { _ in
            form.refreshInterfaces()
        }
        .onChange(of: form.bindAddress) { _ in
            refreshBindRouteStatus()
        }
    }

    // MARK: - 头部/底部

    private var header: some View {
        HStack(spacing: 12) {
            IconBlock(
                symbol: isEditing ? "pencil" : "plus",
                colors: [Theme.accentBlue, Theme.accentPurple],
                size: 30
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(isEditing ? "tunnelEditor.editTitle" : "tunnelEditor.newTitle"))
                    .font(.system(size: 17, weight: .semibold))
                Text(L10n.t("tunnelEditor.subtitle"))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
            }
            Spacer()
            Button {
                model.tunnelEditorRequest = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundColor(Theme.secondaryText)
            }
            .buttonStyle(.plain)
            .help(Text(L10n.t("common.cancel")))
            .accessibilityLabel(Text(L10n.t("common.cancel")))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if isEditing, let original = form.originalTunnel, model.state(for: original.id).isActive,
               requiresRestart(original) {
                Label(L10n.t("tunnelEditor.runningHint"), systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentYellow)
            }
            Spacer()
            Button(L10n.t("common.cancel")) {
                model.tunnelEditorRequest = nil
            }
            .keyboardShortcut(.cancelAction)
            Button {
                save()
            } label: {
                if isSaving {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L10n.t("common.save"))
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!form.canSave || isSaving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func requiresRestart(_ original: Tunnel) -> Bool {
        var updated = form.makeTunnel()
        updated?.autoStart = original.autoStart
        return updated != original
    }

    // MARK: - 快捷模板与实时连接示意

    private static let presets: [(name: String, port: String)] = [
        ("MySQL", "3306"),
        ("Redis", "6379"),
        ("PostgreSQL", "5432"),
        ("MongoDB", "27017"),
        ("Web", "8080")
    ]

    private var quickPresetsBar: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(L10n.t("tunnelEditor.presets.title"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    Text(L10n.t("tunnelEditor.presets.subtitle"))
                        .font(.system(size: 10))
                        .foregroundColor(Theme.secondaryText)
                }
                HStack(spacing: 6) {
                    ForEach(Self.presets, id: \.name) { preset in
                        Button {
                            applyPreset(name: preset.name, port: preset.port)
                        } label: {
                            Text("\(preset.name) · \(preset.port)")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func applyPreset(name: String, port: String) {
        let trimmed = form.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || Self.presets.contains(where: { $0.name == trimmed }) {
            form.name = name
        }
        form.localPortText = port
        form.remotePortText = port
        if form.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            form.remoteHost = "127.0.0.1"
        }
    }

    private var flowPreviewCard: some View {
        let localPort = form.localPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = localPort.isEmpty ? "?" : localPort
        let remotePort = form.remotePortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteHost = form.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let bind = form.bindAddress.isEmpty ? "127.0.0.1" : form.bindAddress
        let displayLocal = (bind == "0.0.0.0") ? "127.0.0.1:\(portText)" : "\(bind):\(portText)"
        let remoteEndpoint = "\(remoteHost.isEmpty ? "127.0.0.1" : remoteHost):\(remotePort.isEmpty ? "?" : remotePort)"
        let serverName = form.availableServers.first(where: { $0.id == form.serverId })?.name ?? "SSH"
        let lanIPs = form.bindOptions
            .map(\.address)
            .filter { $0 != "127.0.0.1" && $0 != "0.0.0.0" && $0 != "::1" && $0 != "::" && !$0.contains(":") }

        return Card(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("tunnelEditor.preview.title"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.secondaryText)
                HStack(spacing: 8) {
                    flowNode(
                        title: L10n.t("tunnelEditor.preview.local"),
                        value: displayLocal,
                        color: Theme.accentBlue
                    )
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    flowNode(
                        title: L10n.t("tunnelEditor.preview.ssh"),
                        value: serverName,
                        color: Theme.accentPurple
                    )
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    flowNode(
                        title: L10n.t("tunnelEditor.preview.remote"),
                        value: remoteEndpoint,
                        color: Theme.accentGreen
                    )
                }
                Text(L10n.f("tunnelEditor.preview.sentence", displayLocal, serverName, remoteEndpoint))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(L10n.t("tunnelEditor.preview.exampleTitle"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.accentBlue)
                        Text(displayLocal)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            OpenActionHandler.copyToPasteboard(displayLocal)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(Theme.secondaryText)
                        .help(Text(L10n.t("tunnelEditor.copyAddress")))
                    }
                    if bind == "0.0.0.0" {
                        if let lanIP = lanIPs.first {
                            Text(L10n.f("tunnelEditor.preview.exampleLAN", "\(lanIP):\(portText)"))
                                .font(.system(size: 10))
                                .foregroundColor(Theme.secondaryText)
                        }
                        Text(L10n.t("tunnelEditor.preview.exampleWildcardNote"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.accentBlue.opacity(0.06))
                )
            }
        }
    }

    private func flowNode(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(color)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(color.opacity(0.08))
        )
    }

    // MARK: - 卡片：基本信息

    private var basicCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("tunnelEditor.section.basic")
                formRow(label: L10n.t("tunnelEditor.name")) {
                    TextField(L10n.t("tunnelEditor.name.placeholder"), text: $form.name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("tunnelEditor.name")))
                }
                formRow(label: L10n.t("tunnelEditor.server")) {
                    Picker("", selection: $form.serverId) {
                        ForEach(form.availableServers) { server in
                            Text(server.group.isEmpty ? server.name : "\(server.group) · \(server.name)")
                                .tag(server.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .accessibilityLabel(Text(L10n.t("tunnelEditor.server")))
                }
                formRow(label: L10n.t("tunnelEditor.note")) {
                    TextField(L10n.t("tunnelEditor.note.placeholder"), text: $form.note)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("tunnelEditor.note")))
                }
            }
        }
    }

    // MARK: - 卡片：本地转发与端口检测

    private var localForwardCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("tunnelEditor.section.local")
                Text(L10n.t("tunnelEditor.local.hint"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
                formRow(label: L10n.t("tunnelEditor.bindAddress")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("", selection: $bindChoice) {
                            ForEach(form.bindOptions) { option in
                                Text(bindOptionTitle(option)).tag(option.address)
                            }
                            Text(L10n.t("tunnelEditor.bind.custom")).tag("__custom__")
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        .onChange(of: bindChoice) { newValue in
                            handleBindSelection(newValue)
                        }
                        .accessibilityLabel(Text(L10n.t("tunnelEditor.bindAddress")))

                        if bindChoice == "__custom__" {
                            TextField(L10n.t("tunnelEditor.bind.customPlaceholder"), text: $customAddress)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 280)
                                .onChange(of: customAddress) { newValue in
                                    form.bindAddress = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                                .onSubmit {
                                    confirmNonLocalIfNeeded(previous: lastValidBindAddress)
                                }
                                .accessibilityLabel(Text(L10n.t("tunnelEditor.bind.custom")))
                        }

                        if form.canManageLoopbackRoute || form.manageLoopbackRoute {
                            Toggle(L10n.t("route.manage"), isOn: $form.manageLoopbackRoute)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                            if form.canManageLoopbackRoute {
                                Text(form.parsedLocalPort == nil
                                     ? L10n.t("route.manage.description")
                                     : L10n.f("route.manage.address", form.connectionAddressText))
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if form.manageLoopbackRoute {
                                Text(L10n.f(form.canManageLoopbackRoute ? "route.manage.hint" : "route.manage.conflict", form.bindAddress))
                                    .font(.system(size: 11))
                                    .foregroundColor(form.canManageLoopbackRoute ? Theme.secondaryText : Theme.accentRed)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if showInvalidBindNote && !form.manageLoopbackRoute {
                            Label(L10n.t("tunnelEditor.bind.localInvalid"), systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.accentYellow)
                        }

                        if bindRouteStatus.needsRepair && !form.manageLoopbackRoute {
                            RouteWarningBanner(status: bindRouteStatus) {
                                Task {
                                    _ = await model.repairRoute(forAddress: form.bindAddress)
                                    refreshBindRouteStatus()
                                }
                            }
                        }
                    }
                }

                if form.isNonLocalBinding && !form.manageLoopbackRoute {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(Theme.accentYellow)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.f("tunnelEditor.nonLocal.warning", form.bindAddress))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Color(red: 0.66, green: 0.44, blue: 0.02))
                            Text(L10n.t("tunnelEditor.nonLocal.gateway"))
                                .font(.system(size: 10))
                                .foregroundColor(Theme.secondaryText)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Theme.accentYellow.opacity(0.14))
                    )
                }

                formRow(label: L10n.t("tunnelEditor.localPort")) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            TextField(L10n.t("tunnelEditor.port.placeholder"), text: $form.localPortText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 86)
                                .accessibilityLabel(Text(L10n.t("tunnelEditor.localPort")))
                            PortStatusBadge(status: form.portStatus)
                            Button {
                                Task {
                                    await form.suggestAvailablePortAndCheck()
                                }
                            } label: {
                                Label(L10n.t("tunnelEditor.suggestPort"), systemImage: "sparkles")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(form.portStatus == .pendingAlias)
                            .help(Text(L10n.t("tunnelEditor.suggestPort.help")))
                            Button {
                                OpenActionHandler.copyToPasteboard(form.connectionAddressText)
                            } label: {
                                Label(L10n.t("tunnelEditor.copyAddress"), systemImage: "doc.on.doc")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(Text(L10n.t("tunnelEditor.copyAddress.help")))
                        }

                        if form.showForceSaveOption {
                            Toggle(isOn: $form.forceSaveWhileBusy) {
                                Text(L10n.t("tunnelEditor.forceSave"))
                                    .font(.system(size: 11))
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityLabel(Text(L10n.t("tunnelEditor.forceSave")))
                        }

                        if case let .conflict(tunnelName) = form.portStatus {
                            Text(L10n.f("tunnelEditor.conflict.note", tunnelName))
                                .font(.system(size: 10))
                                .foregroundColor(Theme.accentRed)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 卡片：远程目标

    private var remoteCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("tunnelEditor.section.remote")
                HStack(spacing: 12) {
                    formRow(label: L10n.t("tunnelEditor.remoteHost")) {
                        TextField("127.0.0.1", text: $form.remoteHost)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 190)
                            .accessibilityLabel(Text(L10n.t("tunnelEditor.remoteHost")))
                    }
                    formRow(label: L10n.t("tunnelEditor.remotePort")) {
                        TextField("3306", text: $form.remotePortText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .accessibilityLabel(Text(L10n.t("tunnelEditor.remotePort")))
                    }
                }
                Text(L10n.t("tunnelEditor.remote.hint"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
            }
        }
    }

    // MARK: - 卡片：行为与打开动作

    private var behaviorCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("tunnelEditor.section.behavior")
                Toggle(isOn: $form.autoStart) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.t("tunnelEditor.autoStart")).font(.system(size: 12))
                        Text(L10n.t("tunnelEditor.autoStart.hint"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                .toggleStyle(.switch)
                Toggle(isOn: $form.autoReconnect) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.t("tunnelEditor.autoReconnect")).font(.system(size: 12))
                        Text(L10n.t("tunnelEditor.autoReconnect.hint"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                .toggleStyle(.switch)

                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.t("tunnelEditor.openAction"))
                            .font(.system(size: 12, weight: .medium))
                        Picker("", selection: $form.openActionKind) {
                            Text(L10n.t("tunnelEditor.openAction.none")).tag(OpenActionKind.none)
                            Text(L10n.t("tunnelEditor.openAction.url")).tag(OpenActionKind.url)
                            Text(L10n.t("tunnelEditor.openAction.terminal")).tag(OpenActionKind.terminal)
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        .accessibilityLabel(Text(L10n.t("tunnelEditor.openAction")))
                    }
                    if form.openActionKind != .none {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t(form.openActionKind == .url ? "tunnelEditor.openAction.urlValue" : "tunnelEditor.openAction.terminalValue"))
                                .font(.system(size: 12, weight: .medium))
                            TextField(
                                L10n.t(form.openActionKind == .url ? "tunnelEditor.openAction.urlPlaceholder" : "tunnelEditor.openAction.terminalPlaceholder"),
                                text: $form.openActionValue
                            )
                            .textFieldStyle(.roundedBorder)
                        }
                    }
                }
            }
        }
    }

    private var validationSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(form.validationErrorKeys, id: \.self) { key in
                Label(L10n.t("tunnelEditor.validation.\(key)"), systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentRed)
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - 通用小布局

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
    }

    private func formRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .frame(width: 78, alignment: .leading)
                .padding(.top, 4)
            content()
            Spacer(minLength: 0)
        }
    }

    private func bindOptionTitle(_ option: BindAddressOption) -> String {
        switch option.kind {
        case .loopback:
            return "\(option.address)（\(L10n.t("bind.loopback"))）"
        case let .interface(name):
            return "\(name) – \(option.address)"
        case .wildcard:
            return "\(option.address)（\(L10n.t("bind.allInterfaces"))）"
        case .custom:
            return L10n.t("tunnelEditor.bind.custom")
        }
    }

    // MARK: - 绑定地址逻辑

    private func refreshBindRouteStatus() {
        let address = form.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address != "127.0.0.1", address != "0.0.0.0",
              LoopbackRouteHelper.isEligibleIPv4(address) else {
            bindRouteStatus = .ok
            return
        }
        bindRouteStatus = model.routeStatus(forAddress: address)
    }

    private func syncBindSelection() {
        let address = form.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if form.bindOptions.contains(where: { $0.address == address }) {
            bindChoice = address
        } else {
            bindChoice = "__custom__"
            customAddress = address
        }
        lastValidBindAddress = address
        showInvalidBindNote = !address.isEmpty && !BindAddressHelper.isOnLocalMachine(address, interfaces: form.interfaces)
    }

    private func handleBindSelection(_ newValue: String) {
        if newValue == "__custom__" {
            if customAddress.isEmpty {
                customAddress = form.bindAddress
            }
            return
        }
        let previous = lastValidBindAddress
        form.bindAddress = newValue
        lastValidBindAddress = newValue
        showInvalidBindNote = !BindAddressHelper.isOnLocalMachine(newValue, interfaces: form.interfaces)
        confirmNonLocalIfNeeded(previous: previous)
    }

    private func confirmNonLocalIfNeeded(previous: String) {
        let address = form.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BindAddressHelper.isNonLocal(address), !form.manageLoopbackRoute,
              !form.interfaces.contains(where: { $0.interfaceName == "lo0" && $0.address == address }) else { return }
        showInvalidBindNote = !BindAddressHelper.isOnLocalMachine(address, interfaces: form.interfaces)
        guard !model.settings.hasConfirmedNonLocalBind else { return }
        model.requestNonLocalBindConfirmation(address: address) { [previous] in
            let restored = previous.isEmpty ? "127.0.0.1" : previous
            bindChoice = restored
            customAddress = restored
            form.bindAddress = restored
            lastValidBindAddress = restored
            showInvalidBindNote = false
        }
    }

    // MARK: - 保存（F-T5）

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        Task {
            // 保存前再次校验端口，防止与运行中进程竞态。
            let status = await form.validateImmediately()
            guard status.allowsSaving(forceSave: form.forceSaveWhileBusy), form.canSave else {
                isSaving = false
                return
            }
            guard let tunnel = form.makeTunnel() else {
                isSaving = false
                return
            }
            if isEditing {
                let wasActive = model.updateTunnel(tunnel, restartIfRunning: false)
                model.tunnelEditorRequest = nil
                if wasActive {
                    model.requestTunnelRestart(tunnelID: tunnel.id)
                }
            } else {
                model.addTunnel(tunnel)
                model.tunnelEditorRequest = nil
            }
            isSaving = false
        }
    }
}

/// 端口检测徽标：✅ 可用 / ❌ 被占用（进程名·PID）/ ⚠️ 特权端口 / ⚠️ 冲突。
struct PortStatusBadge: View {
    let status: PortFieldStatus

    var body: some View {
        HStack(spacing: 4) {
            switch status {
            case .idle:
                Text(L10n.t("port.badge.idle"))
                    .foregroundColor(Theme.secondaryText)
            case .checking:
                ProgressView().controlSize(.mini)
                Text(L10n.t("port.badge.checking"))
                    .foregroundColor(Theme.secondaryText)
            case .available:
                Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.accentGreen)
                Text(L10n.t("port.badge.available")).foregroundColor(Theme.accentGreen)
            case .pendingAlias:
                Image(systemName: "clock").foregroundColor(Theme.accentBlue)
                Text(L10n.t("port.badge.pendingAlias")).foregroundColor(Theme.accentBlue)
            case .ownRunning:
                Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.accentBlue)
                Text(L10n.t("port.badge.ownRunning")).foregroundColor(Theme.accentBlue)
            case let .inUse(pid, name):
                Image(systemName: "xmark.circle.fill").foregroundColor(Theme.accentRed)
                Text(inUseText(pid: pid, name: name)).foregroundColor(Theme.accentRed)
            case .privileged:
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.accentYellow)
                Text(L10n.t("port.badge.privileged")).foregroundColor(Color(red: 0.66, green: 0.44, blue: 0.02))
            case let .conflict(tunnelName):
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.accentRed)
                Text(L10n.f("port.badge.conflict", tunnelName)).foregroundColor(Theme.accentRed)
            case let .invalid(message):
                Image(systemName: "xmark.circle.fill").foregroundColor(Theme.accentRed)
                Text(message).foregroundColor(Theme.accentRed)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(badgeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityLabel(Text(accessibilityText))
    }

    private var badgeBackground: Color {
        switch status {
        case .available:
            return Theme.accentGreen.opacity(0.12)
        case .ownRunning, .pendingAlias:
            return Theme.accentBlue.opacity(0.12)
        case .inUse, .conflict, .invalid:
            return Theme.accentRed.opacity(0.10)
        case .privileged:
            return Theme.accentYellow.opacity(0.16)
        default:
            return Theme.secondaryText.opacity(0.08)
        }
    }

    private var accessibilityText: String {
        switch status {
        case .idle: return L10n.t("port.badge.idle")
        case .checking: return L10n.t("port.badge.checking")
        case .available: return L10n.t("port.badge.available")
        case .pendingAlias: return L10n.t("port.badge.pendingAlias")
        case .ownRunning: return L10n.t("port.badge.ownRunning")
        case let .inUse(pid, name): return inUseText(pid: pid, name: name)
        case .privileged: return L10n.t("port.badge.privileged")
        case let .conflict(name): return L10n.f("port.badge.conflict", name)
        case let .invalid(message): return message
        }
    }

    private func inUseText(pid: Int32?, name: String?) -> String {
        let process = AppModel.processDescription(pid: pid, name: name)
        if process.isEmpty {
            return L10n.t("port.badge.inUseUnknown")
        }
        return L10n.f("port.badge.inUse", process)
    }
}
