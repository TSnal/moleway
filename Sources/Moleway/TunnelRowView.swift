import SwiftUI
import MolewayCore
import MolewayAppCore

/// 隧道列表行（隧道总览与服务器详情共用）。
struct TunnelRowView: View {
    @EnvironmentObject var model: AppModel
    let tunnel: Tunnel
    let serverName: String
    let now: Date
    var showServerName: Bool = true
    var allowDeletion: Bool = true
    var batchMode: Bool = false
    var isSelected: Bool = false
    var onToggleSelection: (() -> Void)? = nil

    var body: some View {
        let state = model.state(for: tunnel.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                if batchMode {
                    Button {
                        onToggleSelection?()
                    } label: {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15))
                            .foregroundColor(isSelected ? Theme.accentBlue : Theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.t(isSelected ? "overview.deselect" : "overview.select")))
                }

                Button {
                    model.toggleTunnel(id: tunnel.id)
                } label: {
                    StatusDot(state: state, size: 10)
                }
                .buttonStyle(.plain)
                .help(Text(state.isActive ? L10n.t("tunnel.stop") : L10n.t("tunnel.start")))
                .accessibilityLabel(Text(L10n.f("tunnel.toggle.accessibility", tunnel.name, TunnelStatePresentation.label(for: state))))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(tunnel.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        let favorite = model.favoriteTunnelIDs.contains(tunnel.id)
                        let action = L10n.t(favorite ? "favorites.remove" : "favorites.add")
                        Button {
                            model.toggleFavorite(id: tunnel.id)
                        } label: {
                            Image(systemName: favorite ? "star.fill" : "star")
                                .font(.system(size: 12))
                                .foregroundColor(favorite ? Theme.accentYellow : Theme.secondaryText.opacity(0.65))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Text(action))
                        .accessibilityLabel(Text("\(action) · \(tunnel.name)"))
                        if showServerName {
                            Text(serverName)
                                .font(.system(size: 10))
                                .foregroundColor(Theme.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(Theme.secondaryText.opacity(0.12))
                                )
                        }
                    }
                    Text(verbatim: "\(tunnel.bindAddress):\(tunnel.localPort) → \(tunnel.remoteHost):\(tunnel.remotePort)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: TunnelStatePresentation.symbol(for: state))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(TunnelStatePresentation.color(for: state))
                        Text(shortStateText(state))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(TunnelStatePresentation.color(for: state))
                            .lineLimit(1)
                    }
                    if case .running = state, let duration = model.runtimeDuration(for: tunnel.id, now: now) {
                        Text(RuntimeFormatter.formatClock(duration))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.secondaryText)
                    }
                }

                actionButtons(state: state)
            }

            if shouldShowReason(state),
               let reason = TunnelStatePresentation.failureReason(for: state) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accentRed)
                        .lineLimit(2)
                    if let suggestion = TunnelStatePresentation.failureSuggestion(for: state) {
                        Text(suggestion)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                            .lineLimit(2)
                    }
                }
                .padding(.leading, batchMode ? 44 : 20)
            }

            if case .running = state {
                let routeStatus = model.routeStatus(for: tunnel)
                if routeStatus.needsRepair {
                    RouteWarningBanner(status: routeStatus) {
                        Task { await model.repairRoute(for: tunnel.id) }
                    }
                    .padding(.leading, batchMode ? 44 : 20)
                }
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Theme.accentBlue.opacity(0.08) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func shouldShowReason(_ state: TunnelState) -> Bool {
        switch state {
        case .failed, .portBusy, .authFailed:
            return true
        default:
            return false
        }
    }

    private func shortStateText(_ state: TunnelState) -> String {
        switch state {
        case .running: return L10n.t("state.running")
        case .stopped: return L10n.t("state.stopped")
        case .checking: return L10n.t("state.checking")
        case .connecting: return L10n.t("state.connecting")
        case .reconnecting: return L10n.t("state.reconnectingShort")
        case .portBusy: return L10n.t("state.portBusyShort")
        case .authFailed: return L10n.t("state.authFailedShort")
        case .failed: return L10n.t("state.failedShort")
        }
    }

    @ViewBuilder
    private func actionButtons(state: TunnelState) -> some View {
        HStack(spacing: 4) {
            Button {
                model.toggleTunnel(id: tunnel.id)
            } label: {
                Image(systemName: state.isActive ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .foregroundColor(state.isActive ? Theme.accentRed : Theme.accentGreen)
                    .background(Circle().fill((state.isActive ? Theme.accentRed : Theme.accentGreen).opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help(Text(state.isActive ? L10n.t("tunnel.stop") : L10n.t("tunnel.start")))
            .accessibilityLabel(Text(L10n.f("tunnel.toggle.accessibility", tunnel.name, TunnelStatePresentation.label(for: state))))

            if tunnel.openAction.kind != .none {
                iconButton("arrow.up.forward.square", help: L10n.t("menubar.openAction")) {
                    OpenActionHandler.perform(tunnel.openAction)
                }
            }
            iconButton("pencil", help: L10n.t("common.edit")) {
                model.requestEditTunnel(tunnelID: tunnel.id)
            }
            iconButton("doc.on.doc", help: L10n.t("tunnel.copyAddress")) {
                OpenActionHandler.copyToPasteboard("\(tunnel.bindAddress):\(tunnel.localPort)")
            }
            iconButton("text.alignleft", help: L10n.t("tunnel.viewLogs")) {
                model.selectedLogTunnelID = tunnel.id
                model.selectedSection = .logs
            }
            if allowDeletion {
                iconButton("trash", help: L10n.t("common.delete")) {
                    model.requestDeleteTunnel(tunnelID: tunnel.id)
                }
            }
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .frame(width: 22, height: 22)
                .foregroundColor(Theme.secondaryText)
                .background(Circle().fill(Theme.secondaryText.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }
}
