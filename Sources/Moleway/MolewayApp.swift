import SwiftUI
import AppKit
import MolewayAppCore

/// 主窗口与快捷键。菜单栏图标由 AppDelegate 管理。
struct MolewayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    init() {
        if let existing = AppRuntime.shared.model {
            _model = StateObject(wrappedValue: existing)
        } else {
            _model = StateObject(wrappedValue: AppModel())
        }
    }

    var body: some Scene {
        // 由 App 持有打开动作，避免窗口关闭后丢失视图环境。
        let _ = AppRuntime.shared.openScene = { [openWindow] in openWindow(id: "main") }
        Window(L10n.t("app.name"), id: "main") {
            MainWindowView()
                .environmentObject(model)
        }
        .defaultSize(width: 1120, height: 720)
        .windowStyle(.hiddenTitleBar)
        .commands {
            AppCommands(model: model)
        }
    }
}

/// 全局快捷键：⌘N 新建隧道、⌘, 设置、⌘F 搜索、⌘R 刷新状态、⌘Q 退出。
struct AppCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L10n.t("sidebar.newTunnel")) {
                AppRuntime.shared.openMainWindow(.overview)
                model.requestNewTunnel()
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        CommandGroup(replacing: .appSettings) {
            Button(L10n.t("menubar.openSettings")) {
                AppRuntime.shared.openMainWindow(.general)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu(L10n.t("menu.view")) {
            Button(L10n.t("menu.overview")) {
                AppRuntime.shared.openMainWindow(.overview)
            }
            .keyboardShortcut("1", modifiers: .command)
            Button(L10n.t("menu.servers")) {
                AppRuntime.shared.openMainWindow(.servers)
            }
            .keyboardShortcut("2", modifiers: .command)
            Button(L10n.t("menu.logs")) {
                AppRuntime.shared.openMainWindow(.logs)
            }
            .keyboardShortcut("3", modifiers: .command)
            Button(L10n.t("workspace.title")) {
                AppRuntime.shared.openMainWindow(.workspaces)
            }
            .keyboardShortcut("4", modifiers: .command)
            Divider()
            Button(L10n.t("menu.search")) {
                model.selectedSection = .overview
                AppRuntime.shared.openMainWindow(.overview)
                model.focusSearchToken &+= 1
            }
            .keyboardShortcut("f", modifiers: .command)
            Button(L10n.t("menu.refresh")) {
                model.refreshStatus()
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}
