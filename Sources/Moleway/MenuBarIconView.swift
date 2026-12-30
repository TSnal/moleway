import SwiftUI
import AppKit
import MolewayAppCore

/// 菜单栏图标三态：全停(灰) / 有运行(绿) / 有失败(红点)。
enum MenuBarIconState: Equatable {
    case stopped
    case running
    case failed

    @MainActor
    static func resolve(model: AppModel) -> MenuBarIconState {
        if model.failedTunnelCount > 0 {
            return .failed
        }
        if model.runningTunnelCount > 0 || model.connectingTunnelCount > 0 {
            return .running
        }
        return .stopped
    }

    var color: NSColor {
        switch self {
        case .stopped:
            return .secondaryLabelColor
        case .running:
            return NSColor(red: 0.16, green: 0.68, blue: 0.36, alpha: 1)
        case .failed:
            return NSColor(red: 0.88, green: 0.22, blue: 0.22, alpha: 1)
        }
    }
}

/// 生成菜单栏 NSImage（彩色状态 / 单色状态样式）。
enum MenuBarIconFactory {
    private static let appIcon: NSImage? = {
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp?.applicationIconImage
    }()

    static func image(for state: MenuBarIconState, style: MenuBarIconStyle) -> NSImage {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        if style == .colored, let icon = appIcon {
            // 彩色状态：绘制圆角 Moleway Logo + 右下角状态点。
            let iconRect = NSRect(x: 1, y: 2, width: 16, height: 16)
            NSGraphicsContext.saveGraphicsState()
            let clip = NSBezierPath(roundedRect: iconRect, xRadius: 3.6, yRadius: 3.6)
            clip.addClip()
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()

            drawStatusDot(for: state)
            image.isTemplate = false
            return image
        }

        // 单色模式：绘制单色隧道拱门 + 鼹鼠轮廓矢量图标（template 自动适配浅色/深色菜单栏）。
        drawMonochromeTunnelMole(state: state)
        image.isTemplate = (style == .monochrome)
        if style == .colored {
            drawStatusDot(for: state)
        }
        return image
    }

    private static func drawStatusDot(for state: MenuBarIconState) {
        let dotSize: CGFloat = 7
        let dotRect = NSRect(x: 12, y: 1, width: dotSize, height: dotSize)
        state.color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        NSColor.windowBackgroundColor.withAlphaComponent(0.95).setStroke()
        let strokePath = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.5, dy: 0.5))
        strokePath.lineWidth = 1.1
        strokePath.stroke()
    }

    private static func drawMonochromeTunnelMole(state: MenuBarIconState) {
        NSColor.labelColor.setStroke()
        NSColor.labelColor.setFill()

        // 外层隧道拱门
        let arch = NSBezierPath()
        arch.move(to: NSPoint(x: 3.5, y: 3.5))
        arch.line(to: NSPoint(x: 3.5, y: 10.5))
        arch.appendArc(withCenter: NSPoint(x: 10, y: 10.5), radius: 6.5, startAngle: 180, endAngle: 0, clockwise: true)
        arch.line(to: NSPoint(x: 16.5, y: 3.5))
        arch.lineWidth = 1.8
        arch.lineCapStyle = .round
        arch.lineJoinStyle = .round
        if state == .stopped {
            let pattern: [CGFloat] = [2.2, 1.8]
            arch.setLineDash(pattern, count: 2, phase: 0)
        }
        arch.stroke()

        // 地面线
        let ground = NSBezierPath()
        ground.move(to: NSPoint(x: 2.0, y: 3.5))
        ground.line(to: NSPoint(x: 18.0, y: 3.5))
        ground.lineWidth = 1.5
        ground.lineCapStyle = .round
        ground.stroke()

        // 探头的鼹鼠剪影（半圆头 + 两只小耳朵）
        let head = NSBezierPath()
        head.appendArc(withCenter: NSPoint(x: 10, y: 3.8), radius: 4.1, startAngle: 0, endAngle: 180, clockwise: false)
        head.close()
        head.fill()

        NSBezierPath(ovalIn: NSRect(x: 6.1, y: 6.7, width: 2.2, height: 2.2)).fill()
        NSBezierPath(ovalIn: NSRect(x: 11.7, y: 6.7, width: 2.2, height: 2.2)).fill()

        if state == .failed {
            // 右上角小感叹点提示失败
            NSBezierPath(ovalIn: NSRect(x: 15.2, y: 14.5, width: 3.2, height: 3.2)).fill()
        }
    }
}

/// 菜单栏图标视图（MenuBarExtra label）。
struct MenuBarIconView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let state = MenuBarIconState.resolve(model: model)
        Image(nsImage: MenuBarIconFactory.image(for: state, style: model.settings.menuBarIconStyle))
            .accessibilityLabel(Text(L10n.t("app.name")))
            .help(Text(L10n.f("menubar.summary", model.runningTunnelCount, model.totalTunnelCount)))
    }
}
