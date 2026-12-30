import SwiftUI
import AppKit
import MolewayCore

/// 视觉主题：颜色、图标块、卡片、毛玻璃与窗口配置。
enum Theme {
    static let accentBlue = Color(red: 0.20, green: 0.47, blue: 0.98)
    static let accentPurple = Color(red: 0.58, green: 0.35, blue: 0.95)
    static let accentOrange = Color(red: 0.98, green: 0.56, blue: 0.16)
    static let accentGreen = Color(red: 0.18, green: 0.72, blue: 0.40)
    static let accentTeal = Color(red: 0.10, green: 0.68, blue: 0.72)
    static let accentRed = Color(red: 0.90, green: 0.26, blue: 0.26)
    static let accentYellow = Color(red: 0.95, green: 0.68, blue: 0.10)
    static let accentGray = Color(nsColor: .systemGray)

    static let sidebarWidth: CGFloat = 216

    static var cardBackground: Color {
        Color(nsColor: .controlBackgroundColor)
    }

    static var pageBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    static var secondaryText: Color {
        Color(nsColor: .secondaryLabelColor)
    }

    static var separator: Color {
        Color(nsColor: .separatorColor)
    }
}

/// 彩色圆角图标块（SF Symbols + 渐变）。
struct IconBlock: View {
    let symbol: String
    let colors: [Color]
    var size: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundColor(.white)
            )
            .accessibilityHidden(true)
    }
}

/// 白色圆角卡片容器。
struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Theme.separator.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 6, x: 0, y: 2)
    }
}

/// 卡片内的一行：图标块 + 标题/说明 + 右侧控件。
struct SettingRow<Leading: View, Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leading()
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.vertical, 8)
    }
}

struct RowDivider: View {
    var body: some View {
        Divider().opacity(0.6)
    }
}

/// NSVisualEffectView 毛玻璃封装。
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

/// 访问宿主 NSWindow 并配置无标题栏分隔的外观。
struct WindowConfigurator: NSViewRepresentable {
    var configure: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                configure(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                configure(window)
            }
        }
    }
}

/// 状态圆点（同时辅以文字/图标，满足无障碍不只靠颜色）。
struct StatusDot: View {
    let state: TunnelState
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(TunnelStatePresentation.color(for: state))
            .frame(width: size, height: size)
            .overlay(
                Circle().stroke(Color.black.opacity(0.12), lineWidth: 0.5)
            )
            .accessibilityLabel(Text(TunnelStatePresentation.label(for: state)))
    }
}
