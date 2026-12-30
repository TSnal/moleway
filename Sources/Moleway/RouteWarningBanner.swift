import SwiftUI
import MolewayCore

/// 回环路由异常提示条（黄色）+「修复路由」小按钮。
struct RouteWarningBanner: View {
    let status: LoopbackRouteStatus
    let onRepair: () -> Void

    var body: some View {
        if status.needsRepair {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentYellow)
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color(red: 0.66, green: 0.44, blue: 0.02))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button(L10n.t("route.repair")) {
                    onRepair()
                }
                .disabled(isAssignedElsewhere)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text(L10n.t("route.repair")))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.accentYellow.opacity(0.14))
            )
        }
    }

    private var isAssignedElsewhere: Bool {
        if case .assignedElsewhere = status { return true }
        return false
    }

    private var message: String {
        switch status {
        case let .hijackedByTUN(interfaceName, _):
            return L10n.f("route.warning.hijacked", interfaceName)
        case .missingHostRoute:
            return L10n.t("route.warning.missingHostRoute")
        case let .assignedElsewhere(interface):
            return L10n.f("route.warning.assigned", interface)
        case .missingAlias:
            return L10n.t("route.warning.missingAlias")
        case .ok:
            return ""
        }
    }
}
