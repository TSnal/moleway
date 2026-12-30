import AppKit
import Combine
import SwiftUI
import MolewayCore
import MolewayAppCore

/// 应用代理：程序坞显示策略、菜单栏状态图标（左键打开主窗口 / 右键快捷菜单）与退出行为（F-G6 / D-6）。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var wakeObserver: NSObjectProtocol?
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = AppRuntime.shared.model else { return }
        applyActivationPolicy(hideDock: model.settings.hideDockIcon)
        installWakeObserver(model: model)
        installStatusItem(model: model)

        // 隐藏程序坞图标不应隐藏窗口。手动启动时即使没有菜单栏空间也能找到应用。
        InstanceActivation.listen()
        DispatchQueue.main.async { AppRuntime.shared.openMainWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let model = AppRuntime.shared.model {
            applyActivationPolicy(hideDock: model.settings.hideDockIcon)
        }
        // 等待系统完成对菜单栏应用的激活策略切换，再把窗口带到最前。
        DispatchQueue.main.async { AppRuntime.shared.openMainWindow() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = AppRuntime.shared.model else {
            return .terminateNow
        }
        switch model.settings.quitBehavior {
        case .stopAll:
            model.stopAllAndWait(timeout: 2.5)
            return .terminateNow
        case .keepRunning:
            model.persistActivity()
            return .terminateNow
        case .ask:
            guard model.hasActiveTunnels else {
                model.persistActivity()
                return .terminateNow
            }
            let alert = NSAlert()
            alert.messageText = L10n.t("quit.ask.title")
            alert.informativeText = L10n.t("quit.ask.message")
            alert.alertStyle = .warning
            alert.addButton(withTitle: L10n.t("quit.ask.stopAndQuit"))
            alert.addButton(withTitle: L10n.t("quit.ask.keepAndQuit"))
            alert.addButton(withTitle: L10n.t("common.cancel"))
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                model.stopAllAndWait(timeout: 2.5)
                return .terminateNow
            case .alertSecondButtonReturn:
                model.persistActivity()
                return .terminateNow
            default:
                return .terminateCancel
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancellables.removeAll()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        AppRuntime.shared.model?.stopReconnectMonitoring()
        AppRuntime.shared.model?.persistActivity()
    }

    // MARK: - 菜单栏状态图标（左键打开主窗口，右键快捷菜单）

    @MainActor
    private func installStatusItem(model: AppModel) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = item
        updateStatusItemIcon(model: model)

        model.$tunnelStates
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model else { return }
                self.updateStatusItemIcon(model: model)
            }
            .store(in: &cancellables)

        model.$settings
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model else { return }
                self.updateStatusItemIcon(model: model)
            }
            .store(in: &cancellables)

        model.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model else { return }
                self.updateStatusItemIcon(model: model)
            }
            .store(in: &cancellables)
    }

    @MainActor
    private func updateStatusItemIcon(model: AppModel) {
        guard let button = statusItem?.button else { return }
        let state = MenuBarIconState.resolve(model: model)
        button.image = MenuBarIconFactory.image(for: state, style: model.settings.menuBarIconStyle)
        button.toolTip = L10n.f("menubar.summary", model.runningTunnelCount, model.totalTunnelCount)
    }

    @MainActor
    @objc private func statusItemClicked(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showQuickMenu()
            return
        }
        AppRuntime.shared.openMainWindow()
    }

    @MainActor
    private func showQuickMenu() {
        guard let item = statusItem, let model = AppRuntime.shared.model else { return }
        let menu = NSMenu()

        let summary = NSMenuItem(
            title: "\(L10n.t("app.name")) · \(L10n.f("menubar.summary", model.runningTunnelCount, model.totalTunnelCount))",
            action: nil,
            keyEquivalent: ""
        )
        summary.isEnabled = false
        menu.addItem(summary)
        menu.addItem(.separator())

        let startAll = NSMenuItem(title: L10n.t("menubar.startAll"), action: #selector(startAllFromMenu), keyEquivalent: "")
        startAll.target = self
        menu.addItem(startAll)

        let stopAll = NSMenuItem(title: L10n.t("menubar.stopAll"), action: #selector(stopAllFromMenu), keyEquivalent: "")
        stopAll.target = self
        menu.addItem(stopAll)

        menu.addItem(.separator())

        let openMain = NSMenuItem(title: L10n.t("menubar.openMain"), action: #selector(openMainFromMenu), keyEquivalent: "")
        openMain.target = self
        menu.addItem(openMain)

        let openSettings = NSMenuItem(title: L10n.t("menubar.openSettings"), action: #selector(openSettingsFromMenu), keyEquivalent: "")
        openSettings.target = self
        menu.addItem(openSettings)

        let quitItem = NSMenuItem(title: L10n.t("menubar.quit"), action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @MainActor @objc private func startAllFromMenu() {
        AppRuntime.shared.model?.startAll()
    }

    @MainActor @objc private func stopAllFromMenu() {
        AppRuntime.shared.model?.stopAll()
    }

    @MainActor @objc private func openMainFromMenu() {
        AppRuntime.shared.openMainWindow()
    }

    @MainActor @objc private func openSettingsFromMenu() {
        AppRuntime.shared.openMainWindow(.general)
    }

    @MainActor @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    private func installWakeObserver(model: AppModel) {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak model] _ in
            Task { @MainActor [weak model] in
                model?.handleReconnectTrigger(.wake)
            }
        }
    }

    private func applyActivationPolicy(hideDock: Bool) {
        let desired: NSApplication.ActivationPolicy = hideDock ? .accessory : .regular
        if NSApp.activationPolicy() != desired { NSApp.setActivationPolicy(desired) }
    }
}
