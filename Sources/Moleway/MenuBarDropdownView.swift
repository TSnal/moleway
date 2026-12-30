import SwiftUI
import AppKit
import MolewayAppCore

/// 菜单栏下拉面板（F-M1 ~ F-M8）。
struct MenuBarDropdownView: View {
    @EnvironmentObject var model: AppModel
    var onOpenWindow: (MainSection?) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(L10n.t("app.name")) · \(L10n.f("menubar.summary", model.runningTunnelCount, model.totalTunnelCount))")
                .font(.system(size: 12))
                .foregroundColor(Theme.secondaryText)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            Divider()
            menuRow(title: L10n.t("menubar.startAll"), symbol: "play.fill") { model.startAll() }
            menuRow(title: L10n.t("menubar.stopAll"), symbol: "stop.fill") { model.stopAll() }
            Divider()
            footer
        }
        .frame(width: 300)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var footer: some View {
        VStack(spacing: 0) {
            menuRow(title: L10n.t("menubar.openMain"), symbol: "macwindow") {
                onOpenWindow(nil)
            }
            menuRow(title: L10n.t("menubar.openSettings"), symbol: "gearshape") {
                onOpenWindow(.general)
            }
            menuRow(title: L10n.t("menubar.quit"), symbol: "power") {
                NSApp.terminate(nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func menuRow(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12))
                Spacer()
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
