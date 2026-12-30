import Foundation
import AppKit
import MolewayCore
import MolewayAppCore

/// 应用启动参数（配置文件目录/数据目录可注入到临时目录，测试与截图不触碰用户真实数据）。
struct RuntimeOptions {
    var configURL: URL
    var dataDirectory: URL
    var sshPathOverride: String?
    var askpassPathOverride: String?
    var renderScreenshotsDirectory: URL?
    var explicitConfigPath: Bool
    var explicitDataDirectory: Bool

    static func parse(
        arguments: [String] = Array(CommandLine.arguments.dropFirst()),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RuntimeOptions {
        var configPath: String?
        var dataDir: String?
        var sshPath: String?
        var askpassPath: String?
        var renderDir: String?

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--config":
                if index + 1 < arguments.count {
                    configPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--data-dir":
                if index + 1 < arguments.count {
                    dataDir = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--ssh":
                if index + 1 < arguments.count {
                    sshPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--askpass":
                if index + 1 < arguments.count {
                    askpassPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--render-screenshots":
                if index + 1 < arguments.count {
                    renderDir = arguments[index + 1]
                    index += 2
                    continue
                }
            default:
                break
            }
            index += 1
        }

        let explicitConfig = configPath ?? environment["MOLEWAY_CONFIG_PATH"]
        let explicitData = dataDir ?? environment["MOLEWAY_DATA_DIR"]
        let explicitSSH = sshPath ?? environment["MOLEWAY_SSH_PATH"]
        let explicitAskpass = askpassPath ?? environment["MOLEWAY_ASKPASS_PATH"]
        let renderURL = renderDir.map { expandedURL($0) }

        let resolvedDataDir: URL
        if let explicitData {
            resolvedDataDir = expandedURL(explicitData)
        } else if renderURL != nil {
            // 截图模式未指定数据目录时使用系统临时目录，绝不读写真实 Application Support。
            resolvedDataDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("moleway-render-\(UUID().uuidString)", isDirectory: true)
        } else {
            resolvedDataDir = ConfigStore.defaultConfigURL.deletingLastPathComponent()
        }

        let resolvedConfigURL: URL
        if let explicitConfig {
            resolvedConfigURL = expandedURL(explicitConfig)
        } else if renderURL != nil {
            resolvedConfigURL = resolvedDataDir.appendingPathComponent("config.json", isDirectory: false)
        } else {
            resolvedConfigURL = ConfigStore.defaultConfigURL
        }

        return RuntimeOptions(
            configURL: resolvedConfigURL,
            dataDirectory: resolvedDataDir,
            sshPathOverride: explicitSSH,
            askpassPathOverride: explicitAskpass,
            renderScreenshotsDirectory: renderURL,
            explicitConfigPath: explicitConfig != nil,
            explicitDataDirectory: explicitData != nil
        )
    }

    private static func expandedURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

/// 主窗口的所有入口共用这一个动作，包括关闭最后一个窗口后的重新创建。
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()
    var model: AppModel?
    var openScene: (() -> Void)?
    weak var mainWindow: NSWindow?
    private var pendingPresentation = false

    private init() {}

    func attach(_ window: NSWindow) {
        mainWindow = window
        if pendingPresentation { present(window) }
    }

    func openMainWindow(_ section: MainSection? = nil) {
        if let section { model?.selectedSection = section }
        pendingPresentation = true
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let window = mainWindow, window.isVisible || window.isMiniaturized {
            present(window)
        } else {
            openScene?()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingPresentation, let window = self.mainWindow else { return }
                self.present(window)
            }
        }
    }

    private func present(_ window: NSWindow) {
        pendingPresentation = false
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { window.orderFrontRegardless() }
        window.attachedSheet?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
