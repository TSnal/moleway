import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MolewayCore
import MolewayAppCore

/// 页面三：通知与日志（事件时间线 + ssh stderr 实时面板）。
struct LogsView: View {
    @EnvironmentObject var model: AppModel

    @ViewState private var tunnelFilter: String = "all"
    @ViewState private var levelFilter: String = "all"
    @ViewState private var copiedNotice = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: L10n.t("logs.title"), subtitle: L10n.t("logs.subtitle"))
                timelineCard
                stderrCard
            }
            .padding(.horizontal, 24)
            .padding(.top, 42)
            .padding(.bottom, 24)
        }
    }

    // MARK: - 事件时间线（F-L1）

    private var timelineCard: some View {
        let filtered = filteredEvents
        return Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.t("logs.timeline"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    Spacer()
                    Picker("", selection: $tunnelFilter) {
                        Text(L10n.t("logs.filter.allTunnels")).tag("all")
                        ForEach(model.config.tunnels) { tunnel in
                            Text(tunnel.name).tag(tunnel.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .accessibilityLabel(Text(L10n.t("logs.filter.tunnel")))
                    Picker("", selection: $levelFilter) {
                        Text(L10n.t("logs.filter.allLevels")).tag("all")
                        Text(L10n.t("logs.level.info")).tag(EventLevel.info.rawValue)
                        Text(L10n.t("logs.level.success")).tag(EventLevel.success.rawValue)
                        Text(L10n.t("logs.level.warning")).tag(EventLevel.warning.rawValue)
                        Text(L10n.t("logs.level.error")).tag(EventLevel.error.rawValue)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    .accessibilityLabel(Text(L10n.t("logs.filter.level")))
                    Button(L10n.t("logs.clearEvents")) {
                        model.clearEvents()
                    }
                    .controlSize(.small)
                }
                Text(L10n.f("logs.retention", model.settings.logRetentionDays, model.settings.maxEvents))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)

                if filtered.isEmpty {
                    Text(L10n.t("logs.timeline.empty"))
                        .font(.system(size: 12))
                        .foregroundColor(Theme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 30)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(filtered.reversed().enumerated()), id: \.element.id) { index, event in
                                eventRow(event)
                                if index < filtered.count - 1 {
                                    Divider().opacity(0.45)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 230)
                }
            }
        }
    }

    private var filteredEvents: [AppEvent] {
        model.events.filter { event in
            if tunnelFilter != "all", event.tunnelID != tunnelFilter {
                return false
            }
            if levelFilter != "all", event.level.rawValue != levelFilter {
                return false
            }
            return true
        }
    }

    private func eventRow(_ event: AppEvent) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon(for: event.level))
                .font(.system(size: 11))
                .foregroundColor(color(for: event.level))
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.timeFormatter.string(from: event.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.secondaryText)
                    if let name = event.tunnelName, !name.isEmpty {
                        Text(name)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.accentBlue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Theme.accentBlue.opacity(0.10)))
                    }
                }
                Text(message(for: event))
                    .font(.system(size: 11))
                    .foregroundColor(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
    }

    private func icon(for level: EventLevel) -> String {
        switch level {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    private func color(for level: EventLevel) -> Color {
        switch level {
        case .info: return Theme.accentBlue
        case .success: return Theme.accentGreen
        case .warning: return Theme.accentYellow
        case .error: return Theme.accentRed
        }
    }

    private func message(for event: AppEvent) -> String {
        switch event.kind {
        case .appStarted:
            return L10n.t("logs.event.appStarted")
        case .started:
            return L10n.f("logs.event.started", event.detail)
        case .running:
            return L10n.f("logs.event.running", event.detail)
        case .stopped:
            return L10n.t("logs.event.stopped")
        case .reconnecting:
            let parts = event.detail.split(separator: "|")
            let attempt = Int(parts.first ?? "") ?? 0
            let delay = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            return L10n.f("logs.event.reconnecting", attempt, delay)
        case .portBusy:
            if event.detail.isEmpty {
                return L10n.t("logs.event.portBusyNoProcess")
            }
            return L10n.f("logs.event.portBusy", event.detail)
        case .authFailed:
            return L10n.f("logs.event.authFailed", event.detail)
        case .disconnected:
            return L10n.t("logs.event.disconnected")
        case .failed:
            return L10n.f("logs.event.failed", event.detail)
        case .testSucceeded:
            let parts = event.detail.split(separator: "|", maxSplits: 1).map(String.init)
            let server = parts.first ?? ""
            let latency = parts.count > 1 ? parts[1] : ""
            return L10n.f("logs.event.testSucceeded", server, latency)
        case .testFailed:
            let parts = event.detail.split(separator: "|", maxSplits: 1).map(String.init)
            let server = parts.first ?? ""
            let reason = parts.count > 1 ? parts[1] : ""
            return L10n.f("logs.event.testFailed", server, reason)
        case .configChanged:
            return L10n.f("logs.event.configChanged", event.detail)
        case .importedConfig:
            return L10n.t("logs.event.importedConfig")
        case .exportedConfig:
            return L10n.t("logs.event.exportedConfig")
        case .orphanReaped:
            let parts = event.detail.split(separator: ",").map { Int($0) ?? 0 }
            let terminated = parts.count > 0 ? parts[0] : 0
            let killed = parts.count > 1 ? parts[1] : 0
            let stale = parts.count > 2 ? parts[2] : 0
            return L10n.f("logs.event.orphanReaped", terminated, killed, stale)
        case .networkReconnect:
            let parts = event.detail.split(separator: "|", maxSplits: 1).map(String.init)
            let count = Int(parts.first ?? "") ?? 0
            let reason = parts.count > 1 ? parts[1] : ""
            if reason == ReconnectTriggerReason.wake.rawValue {
                return L10n.f("logs.event.wakeReconnect", count)
            }
            return L10n.f("logs.event.networkReconnect", count)
        case .legacyMigrated:
            let parts = event.detail.split(separator: ",").map { Int($0) ?? 0 }
            let servers = parts.count > 0 ? parts[0] : 0
            let tunnels = parts.count > 1 ? parts[1] : 0
            return L10n.f("logs.event.legacyMigrated", servers, tunnels)
        case .routeRepaired:
            return L10n.f("logs.event.routeRepaired", event.detail)
        case .routeRepairFailed:
            return L10n.f("logs.event.routeRepairFailed", event.detail)
        }
    }

    // MARK: - ssh 输出面板（F-L2 / F-L4）

    private var stderrCard: some View {
        let selectedID = model.selectedLogTunnelID ?? model.config.tunnels.first?.id
        let selectedTunnel = selectedID.flatMap { model.tunnel(withID: $0) }
        let logText = selectedID.flatMap { model.tunnelLogs[$0] } ?? ""
        return Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(L10n.t("logs.stderr.title"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.secondaryText)
                    Picker("", selection: Binding(
                        get: { selectedID ?? "" },
                        set: { model.selectedLogTunnelID = $0.isEmpty ? nil : $0 }
                    )) {
                        if model.config.tunnels.isEmpty {
                            Text(L10n.t("logs.stderr.noTunnel")).tag("")
                        }
                        ForEach(model.config.tunnels) { tunnel in
                            Text(tunnel.name).tag(tunnel.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    .accessibilityLabel(Text(L10n.t("logs.stderr.selectTunnel")))
                    if let selectedTunnel {
                        StatusDot(state: model.state(for: selectedTunnel.id), size: 9)
                        Text(TunnelStatePresentation.label(for: model.state(for: selectedTunnel.id)))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        OpenActionHandler.copyToPasteboard(logText)
                        copiedNotice = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            await MainActor.run { copiedNotice = false }
                        }
                    } label: {
                        Label(copiedNotice ? L10n.t("common.copied") : L10n.t("common.copy"), systemImage: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .disabled(logText.isEmpty)
                    Button {
                        if let selectedID {
                            model.clearLog(tunnelID: selectedID)
                        }
                    } label: {
                        Label(L10n.t("logs.stderr.clear"), systemImage: "trash")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .disabled(logText.isEmpty)
                    Button {
                        exportLog(selectedTunnel: selectedTunnel, text: logText)
                    } label: {
                        Label(L10n.t("logs.stderr.export"), systemImage: "square.and.arrow.up")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .disabled(logText.isEmpty)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if logText.isEmpty {
                                Text(L10n.t("logs.stderr.empty"))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(Color(red: 0.65, green: 0.70, blue: 0.76))
                                    .padding(12)
                            } else {
                                Text(logText)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(Color(red: 0.86, green: 0.90, blue: 0.94))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            Color.clear.frame(height: 1).id("logBottom")
                        }
                    }
                    .frame(minHeight: 200, maxHeight: 260)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(red: 0.09, green: 0.11, blue: 0.14))
                    )
                    .onChange(of: logText) { _ in
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
                Text(L10n.t("logs.stderr.redactionHint"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.secondaryText)
            }
        }
    }

    private func exportLog(selectedTunnel: Tunnel?, text: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let baseName = selectedTunnel?.name ?? "tunnel"
        panel.nameFieldStringValue = "\(baseName)-ssh.log"
        if panel.runModal() == .OK, let url = panel.url {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
