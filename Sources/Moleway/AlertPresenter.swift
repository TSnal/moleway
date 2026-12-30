import AppKit
import MolewayCore
import MolewayAppCore

/// 用原生 NSAlert 展示系统级弹窗（D-1/D-2/D-3/D-4/D-5/D-6/D-7 等）。
@MainActor
enum NativeAlertPresenter {
    static func present(_ alert: AppAlert) {
        let nsAlert = NSAlert()
        let content = content(for: alert.kind)
        nsAlert.messageText = content.title
        nsAlert.informativeText = content.message
        nsAlert.alertStyle = content.style

        let actions = alert.actions.isEmpty
            ? [AppAlertAction(actionID: "ok")]
            : alert.actions
        for (index, action) in actions.enumerated() {
            let button = nsAlert.addButton(withTitle: buttonTitle(for: action))
            if index == 0 {
                button.keyEquivalent = "\r"
            }
            if action.style == .cancel && index == 1 {
                button.keyEquivalent = "\u{1b}"
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = nsAlert.runModal()
        let offset = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if offset >= 0 && offset < actions.count {
            actions[offset].handler?()
        }
    }

    // MARK: - D-3 主机指纹确认 / D-4 凭据输入

    /// D-3：首次连接主机指纹确认弹窗。可在任意线程调用，结果通过 completion 回调。
    nonisolated static func presentHostKeyPrompt(
        _ request: HostKeyPromptRequest,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        Task { @MainActor in
            let approved = runHostKeyAlert(request)
            completion(approved)
        }
    }

    /// D-4：密码/口令/验证码输入弹窗。可在任意线程调用，结果通过 completion 回调。
    nonisolated static func presentCredentialPrompt(
        _ request: CredentialPromptRequest,
        completion: @escaping @Sendable (CredentialPromptResult) -> Void
    ) {
        Task { @MainActor in
            let result = runCredentialAlert(request)
            completion(result)
        }
    }

    @MainActor
    private static func runHostKeyAlert(_ request: HostKeyPromptRequest) -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n.t("alert.hostKey.title")
        let fingerprintText = request.fingerprint.isEmpty ? request.prompt : request.fingerprint
        alert.informativeText = L10n.f("alert.hostKey.message", request.host, fingerprintText)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.t("alert.hostKey.trust"))
        alert.addButton(withTitle: L10n.t("alert.button.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        return response == .alertFirstButtonReturn
    }

    @MainActor
    private static func runCredentialAlert(_ request: CredentialPromptRequest) -> CredentialPromptResult {
        let alert = NSAlert()
        alert.messageText = request.isRetry
            ? L10n.t("alert.credential.retryTitle")
            : L10n.t("alert.credential.title")
        var message = L10n.f(
            "alert.credential.message",
            request.serverName,
            "\(request.user)@\(request.host)",
            request.prompt
        )
        if request.isRetry {
            message += "\n\n" + L10n.t("alert.credential.retryHint")
        }
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: L10n.t("alert.button.ok"))
        alert.addButton(withTitle: L10n.t("alert.button.cancel"))

        let accessory = CredentialAlertAccessory(request: request)
        alert.accessoryView = accessory.view
        alert.window.initialFirstResponder = accessory.activeField
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let text = accessory.secretText
            let store = accessory.storeCheckbox?.state == .on
            return CredentialPromptResult(
                approved: true,
                response: text,
                storeInKeychain: store && request.allowsKeychainStorage && !text.isEmpty
            )
        }
        return .rejected
    }

    private static func buttonTitle(for action: AppAlertAction) -> String {
        switch action.actionID {
        case "ok":
            return L10n.t("alert.button.ok")
        case "confirm":
            return L10n.t("alert.button.understand")
        case "cancel":
            return L10n.t("alert.button.cancel")
        case "delete":
            return L10n.t("alert.button.delete")
        case "clear":
            return L10n.t("alert.button.clearAll")
        case "restartNow":
            return L10n.t("alert.button.restartNow")
        case "later":
            return L10n.t("alert.button.later")
        case "replace":
            return L10n.t("import.mode.replace")
        case "merge":
            return L10n.t("import.mode.merge")
        default:
            return L10n.t("alert.button.ok")
        }
    }

    private static func content(for kind: AppAlertKind) -> (title: String, message: String, style: NSAlert.Style) {
        switch kind {
        case let .portBusy(_, tunnelName, address, port, pid, processName):
            let processText: String
            let described = AppModel.processDescription(pid: pid, name: processName)
            if described.isEmpty {
                processText = L10n.t("alert.unknownProcess")
            } else {
                processText = described
            }
            let message = L10n.f(
                "alert.portBusy.message",
                "\(address):\(port)",
                processText,
                tunnelName
            )
            return (L10n.t("alert.portBusy.title"), message, .warning)

        case let .bindAddressMissing(_, _, address):
            return (
                L10n.t("alert.bindMissing.title"),
                L10n.f("alert.bindMissing.message", address),
                .warning
            )

        case let .nonLocalBind(address):
            return (
                L10n.t("alert.nonLocal.title"),
                L10n.f("alert.nonLocal.message", address),
                .warning
            )

        case let .tunnelRestart(_, tunnelName):
            return (
                L10n.t("alert.restart.title"),
                L10n.f("alert.restart.message", tunnelName),
                .informational
            )

        case let .deleteTunnel(_, tunnelName):
            return (
                L10n.t("alert.deleteTunnel.title"),
                L10n.f("alert.deleteTunnel.message", tunnelName),
                .warning
            )

        case let .deleteServer(_, serverName, tunnelNames):
            let list = tunnelNames.isEmpty ? L10n.t("alert.deleteServer.noTunnels") : tunnelNames.joined(separator: "、")
            return (
                L10n.t("alert.deleteServer.title"),
                L10n.f("alert.deleteServer.message", serverName, tunnelNames.count, list),
                .warning
            )

        case .clearConfigConfirm:
            return (
                L10n.t("alert.clear.title"),
                L10n.t("alert.clear.message"),
                .critical
            )

        case let .configError(detail):
            return (
                L10n.t("alert.configError.title"),
                detail,
                .critical
            )

        case let .sshUnavailable(path):
            return (
                L10n.t("alert.sshUnavailable.title"),
                L10n.f("alert.sshUnavailable.message", path),
                .warning
            )

        case let .hostKeyChanged(serverName, host, detail):
            return (
                L10n.t("alert.hostKeyChanged.title"),
                L10n.f("alert.hostKeyChanged.message", serverName, host, detail),
                .critical
            )

        case let .importConfirm(addedServers, addedTunnels, replacedServers, replacedTunnels):
            return (
                L10n.t("alert.import.title"),
                L10n.f("alert.import.message", addedServers, addedTunnels, replacedServers, replacedTunnels),
                .informational
            )

        case let .generic(title, message):
            return (title, message, .informational)
        }
    }
}

/// D-4 NSAlert 内嵌输入控件：安全输入框 + 可选明文切换 + 存入钥匙串勾选。
@MainActor
private final class CredentialAlertAccessory: NSObject {
    let view: NSView
    let secureField = NSSecureTextField()
    let plainField = NSTextField()
    let storeCheckbox: NSButton?
    let showCheckbox: NSButton?
    private let allowsPlainToggle: Bool

    init(request: CredentialPromptRequest) {
        allowsPlainToggle = request.authType == .keyboardInteractive
        let height: CGFloat = allowsPlainToggle ? 82 : 58
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: height))
        let fieldFrame = NSRect(x: 0, y: height - 30, width: 380, height: 24)
        secureField.frame = fieldFrame
        secureField.placeholderString = request.authType == .keyboardInteractive
            ? L10n.t("alert.credential.placeholderOTP")
            : L10n.t("alert.credential.placeholder")
        plainField.frame = fieldFrame
        plainField.placeholderString = secureField.placeholderString
        plainField.isHidden = true
        container.addSubview(secureField)
        container.addSubview(plainField)

        if request.allowsKeychainStorage {
            let checkbox = NSButton(checkboxWithTitle: L10n.t("alert.credential.storeKeychain"), target: nil, action: nil)
            checkbox.frame = NSRect(x: 0, y: 2, width: 200, height: 22)
            checkbox.state = .on
            container.addSubview(checkbox)
            storeCheckbox = checkbox
        } else {
            storeCheckbox = nil
        }

        if allowsPlainToggle {
            let checkbox = NSButton(checkboxWithTitle: L10n.t("alert.credential.showPlain"), target: nil, action: nil)
            checkbox.frame = NSRect(x: 190, y: 2, width: 190, height: 22)
            checkbox.state = .off
            container.addSubview(checkbox)
            showCheckbox = checkbox
        } else {
            showCheckbox = nil
        }

        self.view = container
        super.init()
        showCheckbox?.target = self
        showCheckbox?.action = #selector(togglePlain(_:))
    }

    var activeField: NSTextField {
        if showCheckbox?.state == .on {
            return plainField
        }
        return secureField
    }

    var secretText: String {
        if showCheckbox?.state == .on {
            return plainField.stringValue
        }
        return secureField.stringValue
    }

    @objc private func togglePlain(_ sender: NSButton) {
        if sender.state == .on {
            plainField.stringValue = secureField.stringValue
            secureField.isHidden = true
            plainField.isHidden = false
            view.window?.makeFirstResponder(plainField)
        } else {
            secureField.stringValue = plainField.stringValue
            plainField.isHidden = true
            secureField.isHidden = false
            view.window?.makeFirstResponder(secureField)
        }
    }
}
