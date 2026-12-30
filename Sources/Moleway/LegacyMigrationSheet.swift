import SwiftUI
import MolewayCore
import MolewayAppCore

/// 旧版 TunnelMenuBar 迁移预览确认弹窗：展示新增项、跳过冲突与警告，确认后只追加不覆盖。
struct LegacyMigrationPreviewSheet: View {
    @EnvironmentObject var model: AppModel
    let preview: LegacyMigrationPreview
    let onFinished: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("legacyImport.title"))
                .font(.system(size: 16, weight: .semibold))
            Text(L10n.t("legacyImport.subtitle"))
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)

            Card(padding: 12) {
                HStack(spacing: 18) {
                    summaryItem(L10n.t("legacyImport.newServers"), preview.serverAdditions.count, color: Theme.accentGreen)
                    summaryItem(L10n.t("legacyImport.newTunnels"), preview.tunnelAdditions.count, color: Theme.accentGreen)
                    summaryItem(L10n.t("legacyImport.skippedServers"), preview.skippedServers.count, color: Theme.accentYellow)
                    summaryItem(L10n.t("legacyImport.skippedTunnels"), preview.skippedTunnels.count, color: Theme.accentYellow)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !preview.serverAdditions.isEmpty {
                        sectionTitle(L10n.t("legacyImport.servers"))
                        ForEach(preview.serverAdditions) { server in
                            Text(verbatim: "\(server.name) · \(server.user)@\(server.host):\(server.port)")
                                .font(.system(size: 11))
                        }
                    }
                    if !preview.tunnelAdditions.isEmpty {
                        sectionTitle(L10n.t("legacyImport.tunnels"))
                        ForEach(preview.tunnelAdditions) { tunnel in
                            Text(verbatim: "\(tunnel.name) · \(serverName(for: tunnel)) · \(tunnel.bindAddress):\(tunnel.localPort) → \(tunnel.remoteHost):\(tunnel.remotePort)")
                                .font(.system(size: 11))
                        }
                    }
                    if !preview.skippedServers.isEmpty || !preview.skippedTunnels.isEmpty {
                        sectionTitle(L10n.t("legacyImport.conflicts"))
                        ForEach(Array(preview.skippedServers.enumerated()), id: \.offset) { _, item in
                            Label(item, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.accentYellow)
                        }
                        ForEach(Array(preview.skippedTunnels.enumerated()), id: \.offset) { _, item in
                            Label(item, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.accentYellow)
                        }
                    }
                    if !preview.warnings.isEmpty {
                        sectionTitle(L10n.t("legacyImport.warnings"))
                        ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, item in
                            Label(item, systemImage: "info.circle")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.secondaryText)
                        }
                    }
                    if preview.totalNewCount == 0 {
                        Text(L10n.t("legacyImport.empty"))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) {
                    onFinished(false)
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.t("legacyImport.confirm")) {
                    let imported = model.importLegacyMigration(preview)
                    onFinished(imported)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(preview.totalNewCount == 0)
            }
        }
        .padding(20)
        .frame(width: 560, height: 460)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
            .padding(.top, 2)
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

    private func serverName(for tunnel: Tunnel) -> String {
        if let server = preview.serverAdditions.first(where: { $0.id == tunnel.serverId }) {
            return server.name
        }
        if let server = model.config.server(withID: tunnel.serverId) {
            return server.name
        }
        return tunnel.serverId
    }
}
