import Foundation

/// 警告弹窗的语义类型，文案由 App 层本地化后用原生 NSAlert 展示。
public enum AppAlertKind: Equatable, Sendable {
    case portBusy(
        tunnelID: String,
        tunnelName: String,
        address: String,
        port: Int,
        pid: Int32?,
        processName: String?
    )
    case bindAddressMissing(tunnelID: String, tunnelName: String, address: String)
    case nonLocalBind(address: String)
    case tunnelRestart(tunnelID: String, tunnelName: String)
    case deleteTunnel(tunnelID: String, tunnelName: String)
    case deleteServer(serverID: String, serverName: String, tunnelNames: [String])
    case clearConfigConfirm
    case configError(String)
    case sshUnavailable(String)
    case hostKeyChanged(serverName: String, host: String, detail: String)
    case importConfirm(addedServers: Int, addedTunnels: Int, replacedServers: Int, replacedTunnels: Int)
    case generic(title: String, message: String)
}

/// 按钮样式。
public enum AlertButtonStyle: Sendable {
    case normal
    case cancel
    case destructive
}

/// 弹窗按钮；actionID 用于 App 层映射本地化标题（如 ok/cancel/confirm/restartNow/later/delete/replace/merge）。
public struct AppAlertAction {
    public let actionID: String
    public let style: AlertButtonStyle
    public let handler: (@MainActor () -> Void)?

    public init(actionID: String, style: AlertButtonStyle = .normal, handler: (@MainActor () -> Void)? = nil) {
        self.actionID = actionID
        self.style = style
        self.handler = handler
    }
}

/// 需要展示的系统弹窗。
public struct AppAlert: Identifiable {
    public let id = UUID()
    public let kind: AppAlertKind
    public let actions: [AppAlertAction]

    public init(kind: AppAlertKind, actions: [AppAlertAction]) {
        self.kind = kind
        self.actions = actions
    }
}
