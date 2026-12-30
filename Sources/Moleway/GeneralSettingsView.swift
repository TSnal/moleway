import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MolewayCore
import MolewayAppCore

/// 页面四：通用设置（外观、启动行为、重连、通知、日志、导入导出、清除配置）。
struct GeneralSettingsView: View {
    @EnvironmentObject var model: AppModel
    @ViewState private var notificationStatusText: String = ""
    @ViewState private var loginItemEnabled: Bool?
    @ViewState private var includeKeychainRefs: Bool = false
    @ViewState private var statusNotice: String?
    @ViewState private var importData: Data?
    @ViewState private var showImportSheet = false
    @ViewState private var sshPathStatus: String?
    @ViewState private var legacyScriptPath: String?
    @ViewState private var legacyPreview: LegacyMigrationPreview?
    @ViewState private var showStartupItems = false
    @ViewState private var showLegacySheet = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: L10n.t("settings.title"), subtitle: L10n.t("settings.subtitle"))

                if let statusNotice {
                    Label(statusNotice, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentGreen)
                }

                appearanceCard
                startupCard
                reconnectCard
                notificationCard
                logCard
                dataCard
                dangerCard
            }
            .padding(.horizontal, 24)
            .padding(.top, 42)
            .padding(.bottom, 28)
        }
        .onAppear {
            // 升级后旧版的登录项可能仍在，按当前应用的系统注册状态显示。
            if Bundle.main.bundleIdentifier == MolewayIdentity.current {
                loginItemEnabled = LaunchAtLoginService.isEnabled
            }
            refreshNotificationStatus()
            refreshLegacyMigrationDetection()
        }
        .sheet(isPresented: $showStartupItems) {
            StartupItemsSheet(selection: model.startupSelection)
                .environmentObject(model)
        }
        .sheet(isPresented: $showLegacySheet) {
            if let legacyPreview {
                LegacyMigrationPreviewSheet(preview: legacyPreview) { imported in
                    showLegacySheet = false
                    if imported {
                        statusNotice = L10n.t("settings.migrateLegacy.done")
                    }
                }
                .environmentObject(model)
            }
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { newValue in
                model.updateSettings { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    // MARK: - 外观（F-G1 / F-G2）

    private var appearanceCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("settings.section.appearance")
                HStack(spacing: 12) {
                    ForEach(AppearanceMode.allCases, id: \.self) { mode in
                        appearancePreview(mode)
                    }
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.menubarStyle"),
                    subtitle: L10n.t("settings.menubarStyle.hint")
                ) {
                    IconBlock(symbol: "menubar.rectangle", colors: [Theme.accentBlue, Theme.accentPurple], size: 26)
                } trailing: {
                    Picker("", selection: binding(\.menuBarIconStyle)) {
                        Text(L10n.t("settings.menubarStyle.monochrome")).tag(MenuBarIconStyle.monochrome)
                        Text(L10n.t("settings.menubarStyle.colored")).tag(MenuBarIconStyle.colored)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 180)
                    .accessibilityLabel(Text(L10n.t("settings.menubarStyle")))
                }
            }
        }
    }

    private func appearancePreview(_ mode: AppearanceMode) -> some View {
        let selected = model.settings.appearance == mode
        let scheme: ColorScheme? = {
            switch mode {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }()
        return Button {
            binding(\.appearance).wrappedValue = mode
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(Color(nsColor: .windowBackgroundColor).opacity(0.9))
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 4) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.accentColor.opacity(0.45))
                                .frame(width: 34, height: 5)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .frame(width: 58, height: 22)
                        }
                        .padding(6)
                    }
                    .frame(width: 96, height: 52)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(selected ? Theme.accentBlue : Theme.separator.opacity(0.5), lineWidth: selected ? 2 : 1)
                    )
                    .environment(\.colorScheme, scheme ?? currentScheme)

                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(Theme.accentBlue)
                            .background(Circle().fill(Color.white).frame(width: 11, height: 11))
                            .offset(x: 4, y: -4)
                    }
                }
                Text(L10n.t("appearance.\(mode.rawValue)"))
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? Theme.accentBlue : Color.primary)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Theme.accentBlue.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.t("appearance.\(mode.rawValue)")))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var currentScheme: ColorScheme {
        switch model.settings.appearance {
        case .system: return ColorScheme.light
        case .light: return .light
        case .dark: return .dark
        }
    }

    // MARK: - 启动与行为（F-G3 ~ F-G6）

    private var startupCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.startup")
                SettingRow(
                    title: L10n.t("settings.launchAtLogin"),
                    subtitle: L10n.t("settings.launchAtLogin.hint")
                ) {
                    IconBlock(symbol: "power", colors: [Theme.accentGreen, Color(red: 0.08, green: 0.55, blue: 0.28)], size: 26)
                } trailing: {
                    Toggle("", isOn: Binding(
                        get: { loginItemEnabled ?? model.settings.launchAtLogin },
                        set: { newValue in
                            do {
                                try LaunchAtLoginService.setEnabled(newValue)
                            } catch {
                                model.presentAlert(AppAlert(
                                    kind: .generic(
                                        title: L10n.t("settings.launchAtLogin.error.title"),
                                        message: error.localizedDescription
                                    ),
                                    actions: [AppAlertAction(actionID: "ok")]
                                ))
                            }
                            let enabled = LaunchAtLoginService.isEnabled
                            loginItemEnabled = enabled
                            model.updateSettings { $0.launchAtLogin = enabled }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(Text(L10n.t("settings.launchAtLogin")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.autoStartTunnels"),
                    subtitle: L10n.t("settings.autoStartTunnels.hint")
                ) {
                    IconBlock(symbol: "play.circle.fill", colors: [Theme.accentBlue, Color(red: 0.16, green: 0.36, blue: 0.90)], size: 26)
                } trailing: {
                    Button(L10n.t("startup.choose")) { showStartupItems = true }
                        .controlSize(.small)
                    Toggle("", isOn: binding(\.autoStartTunnelsOnLaunch))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.autoStartTunnels")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.hideDock"),
                    subtitle: L10n.t("settings.hideDock.hint")
                ) {
                    IconBlock(symbol: "menubar.arrow.up.rectangle", colors: [Theme.accentTeal, Color(red: 0.06, green: 0.52, blue: 0.60)], size: 26)
                } trailing: {
                    Toggle("", isOn: Binding(
                        get: { model.settings.hideDockIcon },
                        set: { newValue in
                            model.updateSettings { $0.hideDockIcon = newValue }
                            NSApp.setActivationPolicy(newValue ? .accessory : .regular)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(Text(L10n.t("settings.hideDock")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.quitBehavior"),
                    subtitle: L10n.t("settings.quitBehavior.hint")
                ) {
                    IconBlock(symbol: "escape", colors: [Theme.accentGray, Color(red: 0.45, green: 0.48, blue: 0.52)], size: 26)
                } trailing: {
                    Picker("", selection: binding(\.quitBehavior)) {
                        Text(L10n.t("quit.stopAll")).tag(QuitBehavior.stopAll)
                        Text(L10n.t("quit.ask")).tag(QuitBehavior.ask)
                        Text(L10n.t("quit.keepRunning")).tag(QuitBehavior.keepRunning)
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    .accessibilityLabel(Text(L10n.t("settings.quitBehavior")))
                }
            }
        }
    }

    // MARK: - 连接与重连（F-G7 ~ F-G10）

    private var reconnectCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.reconnect")
                SettingRow(
                    title: L10n.t("settings.autoReconnect"),
                    subtitle: L10n.t("settings.autoReconnect.hint")
                ) {
                    IconBlock(symbol: "arrow.clockwise", colors: [Theme.accentOrange, Color(red: 0.93, green: 0.40, blue: 0.10)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.autoReconnectEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.autoReconnect")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.reconnectOnNetworkChange"),
                    subtitle: L10n.t("settings.reconnectOnNetworkChange.hint")
                ) {
                    IconBlock(symbol: "wifi", colors: [Theme.accentBlue, Color(red: 0.16, green: 0.36, blue: 0.90)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.reconnectOnNetworkChange))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.reconnectOnNetworkChange")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.maxBackoff"),
                    subtitle: L10n.t("settings.maxBackoff.hint")
                ) {
                    IconBlock(symbol: "timer", colors: [Theme.accentYellow, Color(red: 0.82, green: 0.47, blue: 0.04)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        Stepper("", value: binding(\.reconnectMaxDelay), in: 2...600, step: 1)
                            .labelsHidden()
                        Text(L10n.f("settings.seconds", Int(model.settings.reconnectMaxDelay)))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.maxAttempts"),
                    subtitle: L10n.t("settings.maxAttempts.hint")
                ) {
                    IconBlock(symbol: "repeat", colors: [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)], size: 26)
                } trailing: {
                    HStack(spacing: 8) {
                        Toggle(L10n.t("settings.unlimited"), isOn: Binding(
                            get: { model.settings.maxReconnectAttempts == nil },
                            set: { unlimited in
                                model.updateSettings { settings in
                                    settings.maxReconnectAttempts = unlimited ? nil : 5
                                }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        if let attempts = model.settings.maxReconnectAttempts {
                            Stepper("", value: Binding(
                                get: { attempts },
                                set: { newValue in
                                    model.updateSettings { settings in
                                        settings.maxReconnectAttempts = max(1, newValue)
                                    }
                                }
                            ), in: 1...99)
                            .labelsHidden()
                            Text(verbatim: "\(attempts)")
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 22, alignment: .trailing)
                        }
                    }
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.sshPath"),
                    subtitle: L10n.t("settings.sshPath.hint")
                ) {
                    IconBlock(symbol: "terminal.fill", colors: [Theme.accentBlue, Theme.accentPurple], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        TextField("/usr/bin/ssh", text: binding(\.sshPath))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                            .accessibilityLabel(Text(L10n.t("settings.sshPath")))
                        Button(L10n.t("settings.sshPath.check")) {
                            checkSSHPath()
                        }
                        .controlSize(.small)
                    }
                }
                if let sshPathStatus {
                    Text(sshPathStatus)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.secondaryText)
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.defaultKeepAlive"),
                    subtitle: L10n.t("settings.defaultKeepAlive.hint")
                ) {
                    IconBlock(symbol: "heart.fill", colors: [Theme.accentRed, Color(red: 0.70, green: 0.12, blue: 0.14)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        Text(L10n.t("settings.aliveInterval"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                        Stepper("", value: binding(\.defaultKeepAliveInterval), in: 1...600)
                            .labelsHidden()
                        Text(verbatim: "\(model.settings.defaultKeepAliveInterval)s")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 34, alignment: .trailing)
                        Text(L10n.t("settings.aliveCount"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                        Stepper("", value: binding(\.defaultKeepAliveCountMax), in: 1...30)
                            .labelsHidden()
                        Text(verbatim: "\(model.settings.defaultKeepAliveCountMax)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 18, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func checkSSHPath() {
        let path = model.resolvedSSHPath
        if FileManager.default.isExecutableFile(atPath: path) {
            sshPathStatus = L10n.f("settings.sshPath.available", path)
        } else {
            sshPathStatus = L10n.f("settings.sshPath.unavailable", path)
            model.presentAlert(AppAlert(
                kind: .sshUnavailable(path),
                actions: [AppAlertAction(actionID: "ok")]
            ))
        }
    }

    // MARK: - 通知（F-G11 / F-G12）

    private var notificationCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.notifications")
                SettingRow(title: L10n.t("settings.notify.portBusy")) {
                    IconBlock(symbol: "exclamationmark.circle.fill", colors: [Theme.accentRed, Color(red: 0.70, green: 0.12, blue: 0.14)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.notifyPortBusy))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.notify.portBusy")))
                }
                RowDivider()
                SettingRow(title: L10n.t("settings.notify.disconnect")) {
                    IconBlock(symbol: "wifi.slash", colors: [Theme.accentOrange, Color(red: 0.93, green: 0.40, blue: 0.10)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.notifyDisconnect))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.notify.disconnect")))
                }
                RowDivider()
                SettingRow(title: L10n.t("settings.notify.reconnectSuccess")) {
                    IconBlock(symbol: "checkmark.circle.fill", colors: [Theme.accentGreen, Color(red: 0.08, green: 0.55, blue: 0.28)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.notifyReconnectSuccess))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.notify.reconnectSuccess")))
                }
                RowDivider()
                SettingRow(title: L10n.t("settings.notify.authFailed")) {
                    IconBlock(symbol: "lock.fill", colors: [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)], size: 26)
                } trailing: {
                    Toggle("", isOn: binding(\.notifyAuthFailed))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel(Text(L10n.t("settings.notify.authFailed")))
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.notificationPermission"),
                    subtitle: notificationStatusText
                ) {
                    IconBlock(symbol: "bell.badge.fill", colors: [Theme.accentOrange, Color(red: 0.93, green: 0.40, blue: 0.10)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        Button(L10n.t("settings.notificationPermission.request")) {
                            NotificationService.shared.requestAuthorization { _ in
                                refreshNotificationStatus()
                            }
                        }
                        .controlSize(.small)
                        Button(L10n.t("settings.notificationPermission.open")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                OpenActionHandler.openURL(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func refreshNotificationStatus() {
        NotificationService.shared.authorizationStatus { status in
            switch status {
            case .authorized, .provisional, .ephemeral:
                notificationStatusText = L10n.t("settings.notificationPermission.authorized")
            case .denied:
                notificationStatusText = L10n.t("settings.notificationPermission.denied")
            case .notDetermined:
                notificationStatusText = L10n.t("settings.notificationPermission.notDetermined")
            @unknown default:
                notificationStatusText = L10n.t("settings.notificationPermission.unknown")
            }
        }
    }

    // MARK: - 日志保留（F-L3）

    private var logCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.logs")
                SettingRow(
                    title: L10n.t("settings.logRetentionDays"),
                    subtitle: L10n.t("settings.logRetentionDays.hint")
                ) {
                    IconBlock(symbol: "calendar", colors: [Theme.accentTeal, Color(red: 0.06, green: 0.52, blue: 0.60)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        Stepper("", value: binding(\.logRetentionDays), in: 1...90)
                            .labelsHidden()
                        Text(L10n.f("settings.days", model.settings.logRetentionDays))
                            .font(.system(size: 11))
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.maxLogLines"),
                    subtitle: L10n.t("settings.maxLogLines.hint")
                ) {
                    IconBlock(symbol: "text.alignleft", colors: [Theme.accentOrange, Color(red: 0.93, green: 0.40, blue: 0.10)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        Stepper("", value: binding(\.maxLogLines), in: 100...10000, step: 100)
                            .labelsHidden()
                        Text(verbatim: "\(model.settings.maxLogLines)")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 46, alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: - 数据（F-G13 ~ F-G15 / F-G17）

    private var dataCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.data")
                SettingRow(
                    title: L10n.t("settings.export"),
                    subtitle: L10n.t("settings.export.hint")
                ) {
                    IconBlock(symbol: "square.and.arrow.up", colors: [Theme.accentBlue, Color(red: 0.16, green: 0.36, blue: 0.90)], size: 26)
                } trailing: {
                    HStack(spacing: 8) {
                        Toggle(L10n.t("settings.export.includeRefs"), isOn: $includeKeychainRefs)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10))
                        Button(L10n.t("settings.export.button")) {
                            exportConfig()
                        }
                        .controlSize(.small)
                    }
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.import"),
                    subtitle: L10n.t("settings.import.hint")
                ) {
                    IconBlock(symbol: "square.and.arrow.down", colors: [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)], size: 26)
                } trailing: {
                    Button(L10n.t("settings.import.button")) {
                        pickImportFile()
                    }
                    .controlSize(.small)
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.openConfigFolder"),
                    subtitle: model.configStore.fileURL.path
                ) {
                    IconBlock(symbol: "folder.fill", colors: [Theme.accentYellow, Color(red: 0.82, green: 0.47, blue: 0.04)], size: 26)
                } trailing: {
                    Button(L10n.t("settings.openConfigFolder.button")) {
                        OpenActionHandler.revealInFinder(model.configStore.fileURL)
                    }
                    .controlSize(.small)
                }
                RowDivider()
                SettingRow(
                    title: L10n.t("settings.migrateLegacy"),
                    subtitle: legacyMigrationSubtitle
                ) {
                    IconBlock(symbol: "arrow.triangle.2.circlepath", colors: [Theme.accentTeal, Color(red: 0.06, green: 0.52, blue: 0.60)], size: 26)
                } trailing: {
                    HStack(spacing: 6) {
                        if let legacyScriptPath {
                            Button(L10n.t("settings.migrateLegacy.importDetected")) {
                                openLegacyPreview(path: legacyScriptPath)
                            }
                            .controlSize(.small)
                        }
                        Button(L10n.t("settings.migrateLegacy.choose")) {
                            pickLegacyScript()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .sheet(isPresented: $showImportSheet) {
            if let importData {
                ImportPreviewSheet(data: importData) { imported in
                    showImportSheet = false
                    if imported {
                        statusNotice = L10n.t("settings.import.done")
                    }
                }
                .environmentObject(model)
            }
        }
    }

    private var dangerCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 2) {
                sectionLabel("settings.section.danger")
                SettingRow(
                    title: L10n.t("settings.clearConfig"),
                    subtitle: L10n.t("settings.clearConfig.hint")
                ) {
                    IconBlock(symbol: "trash.fill", colors: [Theme.accentRed, Color(red: 0.70, green: 0.12, blue: 0.14)], size: 26)
                } trailing: {
                    Button(L10n.t("settings.clearConfig.button")) {
                        model.requestClearConfig()
                    }
                    .controlSize(.small)
                    .foregroundColor(Theme.accentRed)
                }
            }
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
            .padding(.bottom, 2)
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "moleway-config.json"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try model.exportConfigData(includePasswords: includeKeychainRefs)
                try data.write(to: url, options: .atomic)
                statusNotice = L10n.f("settings.export.done", url.path)
            } catch {
                model.presentAlert(AppAlert(
                    kind: .configError(error.localizedDescription),
                    actions: [AppAlertAction(actionID: "ok")]
                ))
            }
        }
    }

    private var legacyMigrationSubtitle: String {
        if let legacyScriptPath {
            return L10n.f("settings.migrateLegacy.detected", legacyScriptPath)
        }
        return L10n.t("settings.migrateLegacy.notDetected")
    }

    private func refreshLegacyMigrationDetection() {
        legacyScriptPath = model.detectLegacyTunnelMenuBarScript()
    }

    private func openLegacyPreview(path: String) {
        do {
            legacyPreview = try model.previewLegacyMigration(path: path)
            showLegacySheet = true
        } catch {
            model.presentAlert(AppAlert(
                kind: .generic(
                    title: L10n.t("settings.migrateLegacy.error.title"),
                    message: error.localizedDescription
                ),
                actions: [AppAlertAction(actionID: "ok")]
            ))
        }
    }

    private func pickLegacyScript() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            openLegacyPreview(path: url.path)
        }
    }

    private func pickImportFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try Data(contentsOf: url)
                importData = data
                showImportSheet = true
            } catch {
                model.presentAlert(AppAlert(
                    kind: .configError(error.localizedDescription),
                    actions: [AppAlertAction(actionID: "ok")]
                ))
            }
        }
    }
}

/// 导入配置预览弹窗（合并 / 覆盖，冲突/新增数量预览）。
struct ImportPreviewSheet: View {
    @EnvironmentObject var model: AppModel
    let data: Data
    let onFinished: (Bool) -> Void

    @ViewState private var mode: ImportMode = .merge
    @ViewState private var summary: ImportSummary?
    @ViewState private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("import.title"))
                .font(.system(size: 16, weight: .semibold))
            Text(L10n.t("import.subtitle"))
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            Picker("", selection: $mode) {
                Text(L10n.t("import.mode.merge")).tag(ImportMode.merge)
                Text(L10n.t("import.mode.replace")).tag(ImportMode.replace)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: mode) { _ in
                refreshSummary()
            }

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentRed)
            } else if let summary {
                Card(padding: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t(mode == .merge ? "import.summary.merge" : "import.summary.replace"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.secondaryText)
                        HStack(spacing: 18) {
                            summaryItem(L10n.t("import.addedServers"), summary.addedServers, color: Theme.accentGreen)
                            summaryItem(L10n.t("import.addedTunnels"), summary.addedTunnels, color: Theme.accentGreen)
                            summaryItem(L10n.t("import.replacedServers"), summary.replacedServers, color: Theme.accentYellow)
                            summaryItem(L10n.t("import.replacedTunnels"), summary.replacedTunnels, color: Theme.accentYellow)
                        }
                    }
                }
            }
            Spacer()
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) {
                    onFinished(false)
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.t("import.confirm")) {
                    performImport()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(summary == nil)
            }
        }
        .padding(20)
        .frame(width: 480, height: 300)
        .onAppear {
            refreshSummary()
        }
    }

    private func summaryItem(_ title: String, _ count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(count)")
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(color)
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(Theme.secondaryText)
        }
    }

    private func refreshSummary() {
        do {
            summary = try model.previewImport(data: data, mode: mode)
            errorText = nil
        } catch {
            summary = nil
            errorText = error.localizedDescription
        }
    }

    private func performImport() {
        do {
            _ = try model.importConfigData(data, mode: mode)
            onFinished(true)
        } catch {
            errorText = error.localizedDescription
        }
    }
}
