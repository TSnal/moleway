import SwiftUI
import MolewayCore
import MolewayAppCore

/// 隧道状态的展示规范（颜色、图标、文案、失败原因与建议）。
enum TunnelStatePresentation {
    static func color(for state: TunnelState) -> Color {
        switch state {
        case .stopped:
            return Theme.accentGray
        case .checking:
            return Theme.accentGray
        case .connecting:
            return Theme.accentYellow
        case .running:
            return Theme.accentGreen
        case .reconnecting:
            return Theme.accentYellow
        case .portBusy, .authFailed, .failed:
            return Theme.accentRed
        }
    }

    static func symbol(for state: TunnelState) -> String {
        switch state {
        case .stopped:
            return "circle"
        case .checking:
            return "magnifyingglass"
        case .connecting:
            return "arrow.triangle.2.circlepath"
        case .running:
            return "checkmark.circle.fill"
        case .reconnecting:
            return "arrow.clockwise"
        case .portBusy:
            return "exclamationmark.circle.fill"
        case .authFailed:
            return "lock.fill"
        case .failed:
            return "xmark.circle.fill"
        }
    }

    static func processDescription(pid: Int32?, name: String?) -> String {
        AppModel.processDescription(pid: pid, name: name)
    }

    static func label(for state: TunnelState) -> String {
        switch state {
        case .stopped:
            return L10n.t("state.stopped")
        case .checking:
            return L10n.t("state.checking")
        case .connecting:
            return L10n.t("state.connecting")
        case .running:
            return L10n.t("state.running")
        case let .reconnecting(attempt, delay):
            return L10n.f("state.reconnecting", attempt, Int(delay.rounded()))
        case let .portBusy(pid, name):
            let processText = processDescription(pid: pid, name: name)
            if processText.isEmpty {
                return L10n.t("state.portBusyNoProcess")
            }
            return L10n.f("state.portBusy", processText)
        case let .authFailed(detail):
            return L10n.f("state.authFailed", detail)
        case let .failed(reason):
            return L10n.f("state.failed", reason)
        }
    }

    /// 失败/异常行展示的原因（F-O7 / F-M3）。
    static func failureReason(for state: TunnelState) -> String? {
        switch state {
        case let .portBusy(pid, name):
            let processText = processDescription(pid: pid, name: name)
            if processText.isEmpty {
                return L10n.t("state.portBusyNoProcess")
            }
            return L10n.f("state.portBusy", processText)
        case let .authFailed(detail):
            return detail
        case let .failed(reason):
            return reason
        case let .reconnecting(attempt, delay):
            return L10n.f("state.reconnecting", attempt, Int(delay.rounded()))
        default:
            return nil
        }
    }

    /// 失败行的建议（F-O7）。
    static func failureSuggestion(for state: TunnelState) -> String? {
        switch state {
        case .portBusy:
            return L10n.t("suggestion.portBusy")
        case .authFailed:
            return L10n.t("suggestion.authFailed")
        case let .failed(reason):
            return suggestion(forReason: reason)
        default:
            return nil
        }
    }

    static func suggestion(forReason reason: String) -> String {
        let lower = reason.lowercased()
        if lower.contains("不在本机网卡上") || lower.contains("地址不在本机") {
            return L10n.t("suggestion.bindAddress")
        }
        if lower.contains("特权端口") {
            return L10n.t("suggestion.privileged")
        }
        if lower.contains("认证") || lower.contains("permission denied") || lower.contains("authentication") {
            return L10n.t("suggestion.authFailed")
        }
        if lower.contains("超时") || lower.contains("timed out") || lower.contains("timeout") {
            return L10n.t("suggestion.timeout")
        }
        if lower.contains("端口") && (lower.contains("占用") || lower.contains("already in use")) {
            return L10n.t("suggestion.portBusy")
        }
        if lower.contains("connection refused") || lower.contains("could not resolve") || lower.contains("no route") || lower.contains("unreachable") {
            return L10n.t("suggestion.network")
        }
        if lower.contains("主机密钥") || lower.contains("host key") || lower.contains("identification has changed") {
            return L10n.t("suggestion.hostKey")
        }
        return L10n.t("suggestion.default")
    }

    static func level(for state: TunnelState) -> EventLevel {
        switch state {
        case .running:
            return .success
        case .stopped:
            return .info
        case .checking, .connecting:
            return .info
        case .reconnecting:
            return .warning
        case .portBusy, .authFailed, .failed:
            return .error
        }
    }
}

/// 时长格式化。
enum RuntimeFormatter {
    private static let formatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter
    }()

    static func format(_ interval: TimeInterval) -> String {
        formatter.string(from: max(0, interval)) ?? "0s"
    }

    static func formatClock(_ interval: TimeInterval) -> String {
        let total = Int(max(0, interval))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
