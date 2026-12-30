import Foundation
import AppKit
import MolewayCore
import MolewayAppCore

let runtimeOptions = RuntimeOptions.parse()

if let renderDirectory = runtimeOptions.renderScreenshotsDirectory {
    // 离屏截图模式：不读取真实用户配置，渲染完成后退出。
    Task { @MainActor in
        await ScreenshotRenderer.runAsync(outputDirectory: renderDirectory, options: runtimeOptions)
        exit(0)
    }
    RunLoop.main.run()
}

MainActor.assumeIsolated {
    let infoHideDock = (Bundle.main.object(forInfoDictionaryKey: "LSUIElement") as? Bool) ?? false
    let model = AppModel(
        configStore: ConfigStore(fileURL: runtimeOptions.configURL),
        dataDirectory: runtimeOptions.dataDirectory,
        keychain: KeychainService(),
        portChecker: PortChecker(),
        sshPath: runtimeOptions.sshPathOverride,
        settingsDefaultHideDockIcon: infoHideDock,
        alertPresenter: { alert in
            NativeAlertPresenter.present(alert)
        },
        notificationHandler: { notification in
            NotificationService.shared.post(notification)
        },
        singleInstanceLockEnabled: true,
        autoStartOnLaunch: true,
        askpassPath: runtimeOptions.askpassPathOverride,
        hostKeyPromptHandler: { request, completion in
            NativeAlertPresenter.presentHostKeyPrompt(request, completion: completion)
        },
        credentialPromptHandler: { request, completion in
            NativeAlertPresenter.presentCredentialPrompt(request, completion: completion)
        },
        reconnectTriggerMonitor: ReconnectTriggerMonitor()
    )

    if let failure = model.singleInstanceFailure {
        let app = NSApplication.shared
        let alert = NSAlert()
        switch failure {
        case let .inUse(pid):
            if let pid, InstanceActivation.requestWindow(pid: pid) { exit(0) }
            alert.messageText = L10n.t("app.alreadyRunning.title")
            alert.informativeText = L10n.t("app.alreadyRunning.message")
        case let .unavailable(reason):
            alert.messageText = L10n.t("app.lockFailed.title")
            alert.informativeText = L10n.f("app.lockFailed.message", model.dataDirectory.path, reason)
        }
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        alert.addButton(withTitle: L10n.t("alert.button.ok"))
        alert.runModal()
        exit(1)
    }

    AppRuntime.shared.model = model
    MolewayApp.main()
}
