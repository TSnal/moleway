import SwiftUI
import AppKit
import MolewayAppCore

/// 毛玻璃侧边栏：彩色圆角图标块导航项 + 底部「＋ 新建隧道」主按钮。
struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部 App 图标 + 名称（给红黄绿窗口按钮留出空间）。
            HStack(spacing: 10) {
                AppGlyph(size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.t("app.name"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(L10n.t("app.tagline"))
                        .font(.system(size: 10))
                        .foregroundColor(Theme.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 44)
            .padding(.horizontal, 14)
            .padding(.bottom, 18)

            VStack(spacing: 3) {
                ForEach(MainSection.allCases) { section in
                    sidebarItem(section)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 12)

            Button {
                model.requestNewTunnel()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                    Text(L10n.t("sidebar.newTunnel"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .foregroundColor(.white)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Theme.accentBlue, Theme.accentPurple],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
            .help(Text(L10n.t("sidebar.newTunnel.help")))
            .accessibilityLabel(Text(L10n.t("sidebar.newTunnel")))
        }
        .frame(width: Theme.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(
            ZStack {
                LinearGradient(
                    colors: [
                        Color(nsColor: .windowBackgroundColor).opacity(0.75),
                        Color(nsColor: .underPageBackgroundColor).opacity(0.82)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                VisualEffectView(material: .sidebar, blendingMode: .behindWindow)
            }
            .ignoresSafeArea()
        )
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Theme.separator.opacity(0.35))
                .frame(width: 1)
        }
    }

    private func sidebarItem(_ section: MainSection) -> some View {
        let selected = model.selectedSection == section
        return Button {
            model.selectedSection = section
        } label: {
            HStack(spacing: 10) {
                IconBlock(
                    symbol: section.symbol,
                    colors: section.colors,
                    size: 26
                )
                Text(L10n.t(section.titleKey))
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? Theme.accentBlue : Color.primary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Theme.accentBlue.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.t(section.titleKey)))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// App 图标：优先加载打包的 Moleway Logo（AppIcon.png），缺失时回退到系统图标或渐变色块。
struct AppGlyph: View {
    var size: CGFloat = 64

    private static let bundledIcon: NSImage? = {
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp?.applicationIconImage
    }()

    var body: some View {
        Group {
            if let image = Self.bundledIcon {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .shadow(color: Color.black.opacity(0.14), radius: size * 0.08, x: 0, y: size * 0.04)
            } else {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Theme.accentBlue, Theme.accentPurple, Theme.accentTeal],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: "network")
                            .font(.system(size: size * 0.44, weight: .semibold))
                            .foregroundColor(.white)
                    )
                    .shadow(color: Theme.accentBlue.opacity(0.25), radius: size * 0.12, x: 0, y: size * 0.05)
            }
        }
        .accessibilityHidden(true)
    }
}

extension MainSection {
    var titleKey: String {
        switch self {
        case .overview: return "nav.overview"
        case .workspaces: return "workspace.title"
        case .servers: return "nav.servers"
        case .logs: return "nav.logs"
        case .general: return "nav.general"
        case .about: return "nav.about"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "rectangle.3.group.fill"
        case .workspaces: return "square.stack.3d.up.fill"
        case .servers: return "server.rack"
        case .logs: return "bell.badge.fill"
        case .general: return "gearshape.fill"
        case .about: return "info.circle.fill"
        }
    }

    var colors: [Color] {
        switch self {
        case .overview: return [Theme.accentBlue, Color(red: 0.16, green: 0.36, blue: 0.90)]
        case .workspaces: return [Theme.accentTeal, Theme.accentBlue]
        case .servers: return [Theme.accentPurple, Color(red: 0.45, green: 0.24, blue: 0.84)]
        case .logs: return [Theme.accentOrange, Color(red: 0.93, green: 0.40, blue: 0.10)]
        case .general: return [Theme.accentGreen, Color(red: 0.10, green: 0.58, blue: 0.30)]
        case .about: return [Theme.accentTeal, Color(red: 0.06, green: 0.52, blue: 0.60)]
        }
    }
}
