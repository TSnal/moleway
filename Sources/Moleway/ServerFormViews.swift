import SwiftUI
import AppKit
import MolewayCore
import MolewayAppCore

/// 卡片 1：连接信息。
struct ConnectionInfoCard: View {
    @Binding var draft: ServerDraft
    let errors: [String]

    var body: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("server.section.connection")
                fieldRow(L10n.t("server.name"), errorKey: "nameRequired") {
                    TextField(L10n.t("server.name.placeholder"), text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("server.name")))
                }
                fieldRow(L10n.t("server.group"), errorKey: nil) {
                    TextField(L10n.t("server.group.placeholder"), text: $draft.group)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("server.group")))
                }
                HStack(spacing: 12) {
                    fieldRow(L10n.t("server.host"), errorKey: "hostRequired") {
                        TextField("1.2.3.4 或 host.example.com", text: $draft.host)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text(L10n.t("server.host")))
                    }
                    fieldRow(L10n.t("server.port"), errorKey: "portInvalid") {
                        TextField("22", text: $draft.portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .accessibilityLabel(Text(L10n.t("server.port")))
                    }
                }
                fieldRow(L10n.t("server.user"), errorKey: "userRequired") {
                    TextField("root", text: $draft.user)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("server.user")))
                }
            }
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
    }

    private func fieldRow<Content: View>(_ label: String, errorKey: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            content()
            if let errorKey, errors.contains(errorKey) {
                Text(L10n.t("server.error.\(errorKey)"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.accentRed)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 卡片 2：认证方式（私钥 / ssh-agent / 密码 / 键盘交互）。
struct AuthCard: View {
    @Binding var draft: ServerDraft
    let errors: [String]
    let agentKeyCount: Int?
    let onRefreshAgentKeys: () -> Void
    var onPasswordStoredChanged: (() -> Void)? = nil

    var body: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("server.section.auth")
                Picker("", selection: $draft.authType) {
                    Text(L10n.t("auth.key")).tag(AuthType.key)
                    Text(L10n.t("auth.agent")).tag(AuthType.agent)
                    Text(L10n.t("auth.password")).tag(AuthType.password)
                    Text(L10n.t("auth.keyboardInteractive")).tag(AuthType.keyboardInteractive)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel(Text(L10n.t("server.section.auth")))

                switch draft.authType {
                case .key:
                    keyForm
                case .agent:
                    agentForm
                case .password:
                    passwordForm
                case .keyboardInteractive:
                    keyboardForm
                }
            }
        }
    }

    private var keyForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(L10n.t("auth.key.pathPlaceholder"), text: $draft.keyPath)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(Text(L10n.t("auth.key.path")))
                Button(L10n.t("auth.key.choose")) {
                    chooseKeyFile()
                }
                .controlSize(.small)
            }
            if errors.contains("keyPathRequired") {
                Text(L10n.t("server.error.keyPathRequired"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.accentRed)
            }
            HStack(spacing: 8) {
                Text(L10n.t("auth.key.passphrase"))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
                SecureField(L10n.t("auth.key.passphrasePlaceholder"), text: $draft.keyPassphrase)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                    .accessibilityLabel(Text(L10n.t("auth.key.passphrase")))
                if !draft.keyPassphrase.isEmpty {
                    Label(L10n.t("auth.keychain.willStore"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.accentGreen)
                }
            }
            Text(L10n.t("auth.key.hint"))
                .font(.system(size: 10))
                .foregroundColor(Theme.secondaryText)
        }
    }

    private var agentForm: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "key.horizontal.fill")
                .foregroundColor(Theme.accentPurple)
            VStack(alignment: .leading, spacing: 2) {
                if let agentKeyCount {
                    if agentKeyCount > 0 {
                        Text(L10n.f("auth.agent.keyCount", agentKeyCount))
                            .font(.system(size: 12, weight: .medium))
                    } else {
                        Text(L10n.t("auth.agent.noKeys"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Theme.accentYellow)
                    }
                } else {
                    Text(L10n.t("auth.agent.unavailable"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.secondaryText)
                }
                Text(L10n.t("auth.agent.hint"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
            }
            Spacer()
            Button(L10n.t("common.refresh")) {
                onRefreshAgentKeys()
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.accentPurple.opacity(0.08))
        )
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if draft.showPassword {
                    TextField(L10n.t("auth.password.placeholder"), text: $draft.password)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("auth.password")))
                } else {
                    SecureField(L10n.t("auth.password.placeholder"), text: $draft.password)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("auth.password")))
                }
                Button {
                    draft.showPassword.toggle()
                } label: {
                    Image(systemName: draft.showPassword ? "eye.slash" : "eye")
                }
                .buttonStyle(.plain)
                .help(Text(L10n.t(draft.showPassword ? "auth.password.hide" : "auth.password.show")))
                .accessibilityLabel(Text(L10n.t(draft.showPassword ? "auth.password.hide" : "auth.password.show")))
            }
            HStack(spacing: 8) {
                if draft.keychainRef != nil {
                    Label(L10n.t("auth.password.stored"), systemImage: "checkmark.shield.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.accentGreen)
                }
                Label(L10n.t("auth.password.flowHint"), systemImage: "info.circle")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
            }
        }
    }

    private var keyboardForm: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .foregroundColor(Theme.accentOrange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("auth.keyboardInteractive.flowHint"))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
                Text(L10n.t("auth.keyboardInteractive.flowDetail"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.accentOrange.opacity(0.08))
        )
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            draft.keyPath = url.path
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
    }
}

/// 卡片 3：高级（跳板机、KeepAlive、压缩、备注）。
struct AdvancedCard: View {
    @Binding var draft: ServerDraft
    let servers: [Server]
    let errors: [String]

    var body: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("server.section.advanced")
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.t("server.jumpHost"))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                        Picker("", selection: Binding(
                            get: { draft.jumpHostId ?? "" },
                            set: { draft.jumpHostId = $0.isEmpty ? nil : $0 }
                        )) {
                            Text(L10n.t("server.jumpHost.none")).tag("")
                            ForEach(servers.filter { $0.id != draft.id }) { server in
                                Text(server.group.isEmpty ? server.name : "\(server.group) · \(server.name)")
                                    .tag(server.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                        .accessibilityLabel(Text(L10n.t("server.jumpHost")))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.t("server.aliveInterval"))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                        TextField("30", text: $draft.aliveIntervalText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .accessibilityLabel(Text(L10n.t("server.aliveInterval")))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.t("server.aliveCount"))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                        TextField("3", text: $draft.aliveCountText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .accessibilityLabel(Text(L10n.t("server.aliveCount")))
                    }
                }
                if errors.contains("jumpCycle") || errors.contains("jumpSelf") {
                    Label(L10n.t("server.error.jumpCycle"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                }
                if errors.contains("aliveIntervalInvalid") || errors.contains("aliveCountInvalid") {
                    Label(L10n.t("server.error.aliveInvalid"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                }
                Toggle(isOn: $draft.compression) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.t("server.compression")).font(.system(size: 12))
                        Text(L10n.t("server.compression.hint"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                .toggleStyle(.switch)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("server.note"))
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                    TextField(L10n.t("server.note.placeholder"), text: $draft.note)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(L10n.t("server.note")))
                }
            }
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
    }
}
