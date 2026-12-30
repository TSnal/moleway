import SwiftUI
import Combine
import AppKit
import MolewayAppCore

/// 主窗口：自绘毛玻璃侧边栏 + 内容区，承载各个页面与隧道编辑弹窗。
struct MainWindowView: View {
    @EnvironmentObject var model: AppModel
    @ViewState private var now = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
            ZStack {
                Theme.pageBackground.ignoresSafeArea()
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .background(
            WindowConfigurator { window in
                window.title = L10n.t("app.name")
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.isMovableByWindowBackground = false
                window.backgroundColor = .clear
                window.minSize = NSSize(width: 980, height: 640)
                AppRuntime.shared.attach(window)
            }
        )
        .preferredColorScheme(colorScheme(for: model.settings.appearance))
        .sheet(item: $model.tunnelEditorRequest) { request in
            TunnelEditorSheet(request: request)
                .environmentObject(model)
        }
        .sheet(isPresented: $model.showOnboarding) {
            OnboardingView()
                .environmentObject(model)
                .interactiveDismissDisabled(true)
        }
        .onReceive(timer) { date in
            now = date
        }
        .onChange(of: model.refreshCounter) { _ in
            now = Date()
        }
        .onAppear {
            model.persistActivity()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.selectedSection {
        case .overview:
            TunnelOverviewView(now: now)
        case .workspaces:
            WorkspacesView(now: now)
        case .servers:
            ServersView()
        case .logs:
            LogsView()
        case .general:
            GeneralSettingsView()
        case .about:
            AboutView()
        }
    }

    private func colorScheme(for appearance: AppearanceMode) -> ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// 页面大标题 + 灰色小节标题的通用页头。
struct PageHeader: View {
    let title: String
    var subtitle: String? = nil
    var trailing: AnyView? = nil

    init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = nil
    }

    init<Trailing: View>(title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = AnyView(trailing())
    }

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 24, weight: .bold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.secondaryText)
                }
            }
            Spacer()
            if let trailing {
                trailing
            }
        }
    }
}
