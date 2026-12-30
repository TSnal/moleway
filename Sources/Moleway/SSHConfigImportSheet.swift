import SwiftUI
import AppKit
import MolewayCore
import MolewayAppCore

/// F-S5：从 ~/.ssh/config 导入主机（预览勾选、重复提示、全选/全不选）。
struct SSHConfigImportSheet: View {
    @EnvironmentObject var model: AppModel
    let defaultGroup: String
    let onImported: ([Server]) -> Void
    let onCancel: () -> Void

    @ViewState private var items: [SSHConfigImportItem] = []
    @ViewState private var selectedIDs: Set<String> = []
    @ViewState private var loadError: String?
    @ViewState private var loaded = false

    private var selectedHosts: [SSHConfigHost] {
        items.filter { selectedIDs.contains($0.id) }.map(\.host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 640, height: 540)
        .background(Theme.pageBackground)
        .onAppear { loadIfNeeded() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            IconBlock(symbol: "doc.text", colors: [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)], size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("sshConfig.import.title"))
                    .font(.system(size: 16, weight: .semibold))
                Text(L10n.t("sshConfig.import.subtitle"))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.secondaryText)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var content: some View {
        if let loadError {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 26))
                    .foregroundColor(Theme.accentYellow)
                Text(loadError)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 26))
                    .foregroundColor(Theme.secondaryText)
                Text(L10n.t("sshConfig.import.empty"))
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondaryText)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        itemRow(item)
                    }
                }
                .padding(16)
            }
        }
    }

    private func itemRow(_ item: SSHConfigImportItem) -> some View {
        let binding = Binding<Bool>(
            get: { selectedIDs.contains(item.id) },
            set: { isOn in
                if isOn {
                    selectedIDs.insert(item.id)
                } else {
                    selectedIDs.remove(item.id)
                }
            }
        )
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: binding)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .accessibilityLabel(Text(item.host.alias))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(item.host.alias)
                        .font(.system(size: 12, weight: .semibold))
                    Text(verbatim: "\(item.host.user)@\(item.host.hostName):\(item.host.port)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.secondaryText)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 10) {
                    if let keyPath = item.host.identityFile, !keyPath.isEmpty {
                        Label(L10n.f("sshConfig.import.auth.key", keyPath), systemImage: "key.fill")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    } else {
                        Label(L10n.t("sshConfig.import.auth.agent"), systemImage: "key.horizontal.fill")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                    if let jump = item.host.jumpHostAlias, !jump.isEmpty {
                        Label(L10n.f("sshConfig.import.jump", jump), systemImage: "arrow.triangle.branch")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                if let duplicate = item.duplicateServerName {
                    Label(L10n.f("sshConfig.import.duplicate", duplicate), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.accentYellow)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.separator.opacity(0.35), lineWidth: 1)
        )
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(L10n.t("sshConfig.import.selectAll")) {
                selectedIDs = Set(items.map(\.id))
            }
            .controlSize(.small)
            .disabled(items.isEmpty)
            Button(L10n.t("sshConfig.import.selectNone")) {
                selectedIDs.removeAll()
            }
            .controlSize(.small)
            .disabled(items.isEmpty)
            Text(L10n.f("sshConfig.import.count", selectedIDs.count, items.count))
                .font(.system(size: 11))
                .foregroundColor(Theme.secondaryText)
            Spacer()
            Button(L10n.t("common.cancel"), action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(L10n.t("sshConfig.import.confirm")) {
                let hosts = selectedHosts
                guard !hosts.isEmpty else { return }
                let servers = model.importSSHConfigHosts(hosts, group: defaultGroup)
                onImported(servers)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        do {
            let loadedItems = try model.previewSSHConfig()
            items = loadedItems
            selectedIDs = Set(loadedItems.filter { !$0.isDuplicate }.map(\.id))
            loadError = nil
        } catch {
            loadError = L10n.f("sshConfig.import.loadFailed", error.localizedDescription)
        }
    }
}
