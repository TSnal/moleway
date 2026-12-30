import Foundation

/// 外观模式。
public enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark
}

/// 菜单栏图标样式。
public enum MenuBarIconStyle: String, Codable, CaseIterable, Sendable {
    case monochrome
    case colored
}

/// 退出行为（F-G6）。
public enum QuitBehavior: String, Codable, CaseIterable, Sendable {
    case stopAll
    case ask
    case keepRunning
}

/// 应用设置，存储在配置数据目录下的 settings.json（不使用 UserDefaults，便于测试注入）。
public struct AppSettings: Codable, Equatable, Sendable {
    public var appearance: AppearanceMode
    public var menuBarIconStyle: MenuBarIconStyle
    /// 开机自启状态（通过 SMAppService 应用，实际系统状态以系统设置为准）。
    public var launchAtLogin: Bool
    /// 启动时自动开启标记了「自动启动」的隧道。
    public var autoStartTunnelsOnLaunch: Bool
    /// 不在程序坞显示图标（仅菜单栏）。
    public var hideDockIcon: Bool
    public var quitBehavior: QuitBehavior
    public var autoReconnectEnabled: Bool
    /// 网络恢复或系统唤醒后立即重连（F-G8）。
    public var reconnectOnNetworkChange: Bool
    public var reconnectMaxDelay: TimeInterval
    /// nil 表示无限重试。
    public var maxReconnectAttempts: Int?
    public var sshPath: String
    public var defaultKeepAliveInterval: Int
    public var defaultKeepAliveCountMax: Int
    public var notifyPortBusy: Bool
    public var notifyDisconnect: Bool
    public var notifyReconnectSuccess: Bool
    public var notifyAuthFailed: Bool
    public var logRetentionDays: Int
    public var maxLogLines: Int
    public var maxEvents: Int
    public var didCompleteOnboarding: Bool
    public var hasConfirmedNonLocalBind: Bool
    /// 用户自定义的服务器分组（即使分组下暂无服务器也保留在分组树）。
    public var customGroups: [String]

    public init(hideDockIcon: Bool = false) {
        self.appearance = .system
        self.menuBarIconStyle = .colored
        self.launchAtLogin = false
        self.autoStartTunnelsOnLaunch = true
        self.hideDockIcon = hideDockIcon
        self.quitBehavior = .stopAll
        self.autoReconnectEnabled = true
        self.reconnectOnNetworkChange = true
        self.reconnectMaxDelay = 60
        self.maxReconnectAttempts = nil
        self.sshPath = "/usr/bin/ssh"
        self.defaultKeepAliveInterval = 30
        self.defaultKeepAliveCountMax = 3
        self.notifyPortBusy = true
        self.notifyDisconnect = true
        self.notifyReconnectSuccess = true
        self.notifyAuthFailed = true
        self.logRetentionDays = 7
        self.maxLogLines = 2000
        self.maxEvents = 500
        self.didCompleteOnboarding = false
        self.hasConfirmedNonLocalBind = false
        self.customGroups = []
    }

    private enum CodingKeys: String, CodingKey {
        case appearance, menuBarIconStyle, launchAtLogin, autoStartTunnelsOnLaunch
        case hideDockIcon, quitBehavior, autoReconnectEnabled, reconnectOnNetworkChange, reconnectMaxDelay
        case maxReconnectAttempts, sshPath, defaultKeepAliveInterval, defaultKeepAliveCountMax
        case notifyPortBusy, notifyDisconnect, notifyReconnectSuccess, notifyAuthFailed
        case logRetentionDays, maxLogLines, maxEvents, didCompleteOnboarding, hasConfirmedNonLocalBind
        case customGroups
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        self.appearance = try container.decodeIfPresent(AppearanceMode.self, forKey: .appearance) ?? defaults.appearance
        self.menuBarIconStyle = try container.decodeIfPresent(MenuBarIconStyle.self, forKey: .menuBarIconStyle) ?? defaults.menuBarIconStyle
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        self.autoStartTunnelsOnLaunch = try container.decodeIfPresent(Bool.self, forKey: .autoStartTunnelsOnLaunch) ?? defaults.autoStartTunnelsOnLaunch
        self.hideDockIcon = try container.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? defaults.hideDockIcon
        self.quitBehavior = try container.decodeIfPresent(QuitBehavior.self, forKey: .quitBehavior) ?? defaults.quitBehavior
        self.autoReconnectEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoReconnectEnabled) ?? defaults.autoReconnectEnabled
        self.reconnectOnNetworkChange = try container.decodeIfPresent(Bool.self, forKey: .reconnectOnNetworkChange) ?? defaults.reconnectOnNetworkChange
        self.reconnectMaxDelay = try container.decodeIfPresent(TimeInterval.self, forKey: .reconnectMaxDelay) ?? defaults.reconnectMaxDelay
        if container.contains(.maxReconnectAttempts) {
            self.maxReconnectAttempts = try container.decodeIfPresent(Int.self, forKey: .maxReconnectAttempts)
        } else {
            self.maxReconnectAttempts = defaults.maxReconnectAttempts
        }
        self.sshPath = try container.decodeIfPresent(String.self, forKey: .sshPath) ?? defaults.sshPath
        self.defaultKeepAliveInterval = try container.decodeIfPresent(Int.self, forKey: .defaultKeepAliveInterval) ?? defaults.defaultKeepAliveInterval
        self.defaultKeepAliveCountMax = try container.decodeIfPresent(Int.self, forKey: .defaultKeepAliveCountMax) ?? defaults.defaultKeepAliveCountMax
        self.notifyPortBusy = try container.decodeIfPresent(Bool.self, forKey: .notifyPortBusy) ?? defaults.notifyPortBusy
        self.notifyDisconnect = try container.decodeIfPresent(Bool.self, forKey: .notifyDisconnect) ?? defaults.notifyDisconnect
        self.notifyReconnectSuccess = try container.decodeIfPresent(Bool.self, forKey: .notifyReconnectSuccess) ?? defaults.notifyReconnectSuccess
        self.notifyAuthFailed = try container.decodeIfPresent(Bool.self, forKey: .notifyAuthFailed) ?? defaults.notifyAuthFailed
        self.logRetentionDays = try container.decodeIfPresent(Int.self, forKey: .logRetentionDays) ?? defaults.logRetentionDays
        self.maxLogLines = try container.decodeIfPresent(Int.self, forKey: .maxLogLines) ?? defaults.maxLogLines
        self.maxEvents = try container.decodeIfPresent(Int.self, forKey: .maxEvents) ?? defaults.maxEvents
        self.didCompleteOnboarding = try container.decodeIfPresent(Bool.self, forKey: .didCompleteOnboarding) ?? defaults.didCompleteOnboarding
        self.hasConfirmedNonLocalBind = try container.decodeIfPresent(Bool.self, forKey: .hasConfirmedNonLocalBind) ?? defaults.hasConfirmedNonLocalBind
        self.customGroups = try container.decodeIfPresent([String].self, forKey: .customGroups) ?? defaults.customGroups
    }
}

/// settings.json 读写；缺失或损坏时回退到默认设置。
public struct SettingsStore: Sendable {
    public let fileURL: URL
    public let defaultSettings: AppSettings

    public init(directory: URL, defaultSettings: AppSettings = AppSettings()) {
        self.fileURL = directory.appendingPathComponent("settings.json", isDirectory: false)
        self.defaultSettings = defaultSettings
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    public func load() -> AppSettings {
        guard let data = try? Data(contentsOf: fileURL) else {
            return defaultSettings
        }
        guard let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return defaultSettings
        }
        return decoded
    }

    public func save(_ settings: AppSettings) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(settings)
        data.append(0x0A)
        let tempURL = directory.appendingPathComponent(".settings.tmp-\(UUID().uuidString)")
        try data.write(to: tempURL, options: [])
        do {
            if rename(tempURL.path, fileURL.path) != 0 {
                let code = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
