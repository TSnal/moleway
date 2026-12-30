import Foundation
import Darwin
import Combine
import MolewayCore

/// 主窗口导航分区。
public enum MainSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case workspaces
    case servers
    case logs
    case general
    case about

    public var id: String { rawValue }
}

/// 打开隧道编辑弹窗的请求。
public struct TunnelEditorRequest: Identifiable, Equatable {
    public let id = UUID()
    public let tunnelID: String?
    public let serverID: String?

    public init(tunnelID: String? = nil, serverID: String? = nil) {
        self.tunnelID = tunnelID
        self.serverID = serverID
    }
}

/// 系统通知种类（由 App 层投递到 UserNotifications）。
public enum AppNotificationKind: String, Sendable {
    case portBusy
    case disconnect
    case reconnectSuccess
    case authFailed
}

/// 待投递的系统通知。
public struct AppNotification: Sendable {
    public let kind: AppNotificationKind
    public let tunnelName: String
    public let detail: String

    public init(kind: AppNotificationKind, tunnelName: String, detail: String = "") {
        self.kind = kind
        self.tunnelName = tunnelName
        self.detail = detail
    }
}

/// 导入模式。
public enum ImportMode: String, Hashable, Sendable {
    case merge
    case replace
}

/// 导入结果/冲突预览统计。
public struct ImportSummary: Equatable, Sendable {
    public var addedServers: Int
    public var addedTunnels: Int
    public var replacedServers: Int
    public var replacedTunnels: Int

    public init(addedServers: Int = 0, addedTunnels: Int = 0, replacedServers: Int = 0, replacedTunnels: Int = 0) {
        self.addedServers = addedServers
        self.addedTunnels = addedTunnels
        self.replacedServers = replacedServers
        self.replacedTunnels = replacedTunnels
    }
}

/// 应用主模型：持有配置、设置、每条隧道的 TunnelManager、状态发布、事件与日志、弹窗逻辑。
@MainActor
public final class AppModel: ObservableObject {
    public let configStore: ConfigStore
    public let dataDirectory: URL
    public let settingsStore: SettingsStore
    public let activityStore: ActivityFileStore
    public let keychain: KeychainStoring
    public let portChecker: PortChecker
    public let sshPathOverride: String?
    public let askpassPathOverride: String?
    public let askpassSocketDirectory: URL?
    public let singleInstanceLock: SingleInstanceLock?
    /// 回环路由检测与修复助手（可注入命令执行器用于测试）。
    public let loopbackRouteHelper: LoopbackRouteHelper
    private let routes: LoopbackRouteCoordinator
    /// 是否成功获得单实例锁（未启用单实例锁时为 true）。
    public let singleInstanceFailure: SingleInstanceLock.Failure?
    public var didAcquireSingleInstanceLock: Bool { singleInstanceFailure == nil }
    /// 进程记录目录（`<dataDir>/run`），与 OrphanProcessReaper 共用。
    public let runDirectory: URL
    private let orphanReaper: OrphanProcessReaper
    private let reconnectTriggerMonitor: ReconnectTriggerMonitoring?
    private let reconnectBaseDelay: TimeInterval
    private var startedReconnectMonitor = false

    public var alertPresenter: ((AppAlert) -> Void)?
    public var notificationHandler: ((AppNotification) -> Void)?
    /// D-3 主机指纹确认回调（由 App 层用原生弹窗实现；测试可注入）。
    public var hostKeyPromptHandler: ((HostKeyPromptRequest, @escaping @Sendable (Bool) -> Void) -> Void)?
    /// D-4 凭据输入回调（由 App 层用原生弹窗实现；测试可注入）。
    public var credentialPromptHandler: ((CredentialPromptRequest, @escaping @Sendable (CredentialPromptResult) -> Void) -> Void)?

    @Published public private(set) var config: Config
    @Published public private(set) var settings: AppSettings
    @Published public private(set) var tunnelStates: [String: TunnelState] = [:]
    @Published public private(set) var tunnelStartedAt: [String: Date] = [:]
    /// 运行中隧道的回环路由检测缓存（tunnelID -> 状态）。
    @Published public private(set) var routeStatuses: [String: LoopbackRouteStatus] = [:]
    @Published public private(set) var favoriteTunnelIDs: Set<String> = []
    private let favoritesURL: URL
    @Published public private(set) var events: [AppEvent] = []
    @Published public private(set) var tunnelLogs: [String: String] = [:]
    @Published public private(set) var testResults: [String: ServerTestResult] = [:]
    @Published public private(set) var testingServerIDs: Set<String> = []
    @Published public private(set) var lastError: String?
    @Published public private(set) var alerts: [AppAlert] = []
    @Published public var selectedSection: MainSection = .overview
    @Published public var tunnelEditorRequest: TunnelEditorRequest?
    @Published public var showOnboarding: Bool = false
    @Published public var selectedLogTunnelID: String?
    /// 快捷键 ⌘F 触发搜索框聚焦。
    @Published public var focusSearchToken: Int = 0
    /// 快捷键 ⌘R 刷新界面状态。
    @Published public var refreshCounter: Int = 0

    private var managers: [String: TunnelManager] = [:]
    private var managerSignatures: [String: String] = [:]
    private var alertedPortBusy: Set<String> = []
    private var alertedBindMissing: Set<String> = []
    private var alertedHostKeyChanged: Set<String> = []
    private var activitySaveTask: Task<Void, Never>?

    // MARK: - 初始化

    public init(
        configStore: ConfigStore = ConfigStore(),
        dataDirectory: URL? = nil,
        keychain: KeychainStoring = KeychainService(),
        portChecker: PortChecker = PortChecker(),
        sshPath: String? = nil,
        settingsDefaultHideDockIcon: Bool = false,
        alertPresenter: ((AppAlert) -> Void)? = nil,
        notificationHandler: ((AppNotification) -> Void)? = nil,
        singleInstanceLockEnabled: Bool = true,
        autoStartOnLaunch: Bool = true,
        askpassPath: String? = nil,
        askpassSocketDirectory: URL? = nil,
        hostKeyPromptHandler: ((HostKeyPromptRequest, @escaping @Sendable (Bool) -> Void) -> Void)? = nil,
        credentialPromptHandler: ((CredentialPromptRequest, @escaping @Sendable (CredentialPromptResult) -> Void) -> Void)? = nil,
        reconnectBaseDelay: TimeInterval = 2,
        reconnectTriggerMonitor: ReconnectTriggerMonitoring? = nil,
        runDirectory: URL? = nil,
        orphanReaper: OrphanProcessReaper? = nil,
        loopbackRouteHelper: LoopbackRouteHelper = LoopbackRouteHelper()
    ) {
        self.configStore = configStore
        let resolvedDirectory = dataDirectory ?? configStore.fileURL.deletingLastPathComponent()
        self.dataDirectory = resolvedDirectory
        self.favoritesURL = resolvedDirectory.appendingPathComponent("favorites.json")
        self.settingsStore = SettingsStore(
            directory: resolvedDirectory,
            defaultSettings: AppSettings(hideDockIcon: settingsDefaultHideDockIcon)
        )
        self.activityStore = ActivityFileStore(directory: resolvedDirectory)
        self.keychain = keychain
        self.portChecker = portChecker
        self.sshPathOverride = sshPath
        self.askpassPathOverride = askpassPath
        self.askpassSocketDirectory = askpassSocketDirectory
        let resolvedRunDirectory = runDirectory
            ?? orphanReaper?.runDirectory
            ?? resolvedDirectory.appendingPathComponent("run", isDirectory: true)
        self.runDirectory = resolvedRunDirectory
        self.orphanReaper = orphanReaper ?? OrphanProcessReaper(runDirectory: resolvedRunDirectory)
        self.loopbackRouteHelper = loopbackRouteHelper
        self.routes = LoopbackRouteCoordinator(helper: loopbackRouteHelper)
        self.reconnectBaseDelay = max(0, reconnectBaseDelay)
        self.reconnectTriggerMonitor = reconnectTriggerMonitor
        self.alertPresenter = alertPresenter
        self.notificationHandler = notificationHandler
        self.hostKeyPromptHandler = hostKeyPromptHandler
        self.credentialPromptHandler = credentialPromptHandler

        var loadedConfig = Config()
        var loadError: String?
        do {
            loadedConfig = try configStore.load()
        } catch {
            loadError = error.localizedDescription
        }
        self.config = loadedConfig
        if loadError == nil, FileManager.default.fileExists(atPath: favoritesURL.path) {
            do {
                let saved = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: favoritesURL))
                favoriteTunnelIDs = saved.intersection(loadedConfig.tunnels.map(\.id))
            } catch {
                loadError = "favorites.json — \(error.localizedDescription)"
            }
        }

        let loadedSettings = settingsStore.load()
        self.settings = loadedSettings

        let snapshot = activityStore.load()
        self.events = EventBuffer.trim(
            events: snapshot.events,
            maxEvents: loadedSettings.maxEvents,
            retentionDays: loadedSettings.logRetentionDays
        )
        self.tunnelLogs = snapshot.logs

        if singleInstanceLockEnabled {
            let lockURL = resolvedDirectory.appendingPathComponent("moleway.lock", isDirectory: false)
            do {
                self.singleInstanceLock = try SingleInstanceLock(acquiring: lockURL.path)
                self.singleInstanceFailure = nil
            } catch {
                self.singleInstanceLock = nil
                self.singleInstanceFailure = error as? SingleInstanceLock.Failure ?? .unavailable(error.localizedDescription)
            }
        } else {
            self.singleInstanceLock = nil
            self.singleInstanceFailure = nil
        }

        var initialStates: [String: TunnelState] = [:]
        for tunnel in loadedConfig.tunnels {
            initialStates[tunnel.id] = .stopped
        }
        self.tunnelStates = initialStates
        self.showOnboarding = !loadedSettings.didCompleteOnboarding

        if didAcquireSingleInstanceLock, let loadError {
            self.lastError = loadError
            presentAlert(AppAlert(
                kind: .configError(loadError),
                actions: [AppAlertAction(actionID: "ok")]
            ))
        }

        if didAcquireSingleInstanceLock {
            let reapResults = self.orphanReaper.scanAndReap()
            createManagersForAllTunnels()
            if autoStartOnLaunch && loadedSettings.autoStartTunnelsOnLaunch {
                startAutoStartTunnels()
            }
            appendEvent(level: .info, kind: .appStarted, detail: "")
            if !reapResults.isEmpty {
                let terminated = reapResults.filter { $0.outcome == .terminated }.count
                let killed = reapResults.filter { $0.outcome == .killed }.count
                let stale = reapResults.filter { $0.outcome == .staleRecordRemoved }.count
                appendEvent(
                    level: .info,
                    kind: .orphanReaped,
                    detail: "\(terminated),\(killed),\(stale)"
                )
            }
            startReconnectMonitoringIfNeeded()
        }
    }

    deinit {
        activitySaveTask?.cancel()
        reconnectTriggerMonitor?.stop()
    }

    // MARK: - 基础查询

    public var resolvedSSHPath: String {
        let overridePath = sshPathOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !overridePath.isEmpty { return overridePath }
        let configured = settings.sshPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? "/usr/bin/ssh" : configured
    }

    public func tunnel(withID id: String) -> Tunnel? {
        config.tunnel(withID: id)
    }

    public func server(withID id: String) -> Server? {
        config.server(withID: id)
    }

    public func server(forTunnel tunnel: Tunnel) -> Server? {
        config.server(withID: tunnel.serverId)
    }

    public func state(for tunnelID: String) -> TunnelState {
        tunnelStates[tunnelID] ?? .stopped
    }

    public func manager(forTunnelID id: String) -> TunnelManager? {
        managers[id]
    }

    /// 返回指定隧道正在运行的 ssh 子进程 PID；未运行时为 nil。
    public func processIdentifier(for tunnelID: String) -> Int32? {
        managers[tunnelID]?.currentProcessIdentifier
    }

    /// 运行中隧道的回环路由状态；尚未缓存时即时检测。
    public func routeStatus(for tunnel: Tunnel) -> LoopbackRouteStatus {
        if let cached = routeStatuses[tunnel.id] {
            return cached
        }
        if tunnel.manageLoopbackRoute { return .ok } // 启动前已校验，后续由巡检回调更新。
        return loopbackRouteHelper.status(for: tunnel.bindAddress)
    }

    /// 检测任意绑定地址的回环路由状态（用于编辑表单中的自定义地址）。
    public func routeStatus(forAddress address: String) -> LoopbackRouteStatus {
        loopbackRouteHelper.status(for: address)
    }

    /// 刷新单条隧道的回环路由状态缓存。
    public func refreshRouteStatus(forTunnelID tunnelID: String) {
        guard let tunnel = config.tunnel(withID: tunnelID),
              case .running = state(for: tunnelID) else {
            if routeStatuses[tunnelID] != nil {
                routeStatuses.removeValue(forKey: tunnelID)
            }
            return
        }
        if tunnel.manageLoopbackRoute { routes.refresh(); return }
        let status = loopbackRouteHelper.status(for: tunnel.bindAddress)
        if routeStatuses[tunnelID] != status {
            routeStatuses[tunnelID] = status
        }
    }

    /// 刷新全部运行中隧道的回环路由状态缓存。
    public func refreshRouteStatuses() {
        routes.refresh()
        for tunnel in config.tunnels where !tunnel.manageLoopbackRoute {
            refreshRouteStatus(forTunnelID: tunnel.id)
        }
    }

    /// 一键修复指定隧道的回环别名与 `/32` 路由，完成后刷新状态并记录事件。
    /// - Parameter tunnelID: 目标隧道 id。
    /// - Returns: 是否修复成功。
    @discardableResult
    public func repairRoute(for tunnelID: String) async -> Bool {
        guard let tunnel = config.tunnel(withID: tunnelID) else { return false }
        let address = tunnel.bindAddress
        let helper = loopbackRouteHelper
        let outcome: (Bool, LoopbackRouteStatus)
        if tunnel.manageLoopbackRoute {
            outcome = await withCheckedContinuation { continuation in
                routes.prepare(address, allowPrompt: true) { result in
                    continuation.resume(returning: (!result.status.needsRepair, result.status))
                }
            }
        } else {
            outcome = await Task.detached(priority: .userInitiated) {
                let success = helper.repair(ip: address)
                let status = helper.status(for: address)
                return (success && !status.needsRepair, status)
            }.value
        }
        guard config.tunnel(withID: tunnelID) == tunnel else { return false }
        routeStatuses[tunnelID] = outcome.1
        appendEvent(
            tunnelID: tunnelID,
            tunnelName: tunnel.name,
            level: outcome.0 ? .success : .error,
            kind: outcome.0 ? .routeRepaired : .routeRepairFailed,
            detail: address
        )
        return outcome.0
    }

    /// 批量修复所有受影响运行中隧道的路由（仅弹一次管理员授权）。
    @discardableResult
    public func repairAllHijackedRoutes() async -> Int {
        let affected = config.tunnels.filter { tunnel in
            guard case .running = state(for: tunnel.id) else { return false }
            return routeStatus(for: tunnel).needsRepair
        }
        let ips = affected.map(\.bindAddress)
        guard !ips.isEmpty else { return 0 }

        let helper = loopbackRouteHelper
        let (outcomes, refreshed) = await Task.detached(priority: .userInitiated) {
            let res = helper.repairAll(ips: ips)
            var updated: [String: LoopbackRouteStatus] = [:]
            for t in affected {
                updated[t.id] = helper.status(for: t.bindAddress)
            }
            return (res, updated)
        }.value

        var fixedCount = 0
        for t in affected {
            if let status = refreshed[t.id] {
                routeStatuses[t.id] = status
            }
            if outcomes[t.bindAddress] == true {
                fixedCount += 1
            }
        }
        appendEvent(
            tunnelID: nil,
            tunnelName: nil,
            level: fixedCount > 0 ? .success : .error,
            kind: fixedCount > 0 ? .routeRepaired : .routeRepairFailed,
            detail: fixedCount > 0 ? "\(fixedCount) 条隧道路由已批量修复" : "批量修复路由失败或已取消"
        )
        return fixedCount
    }

    /// 修复尚未保存的绑定地址的回环别名与 `/32` 路由（编辑表单使用）。
    /// - Parameter address: 待修复的 IPv4 地址。
    /// - Returns: 是否修复成功。
    @discardableResult
    public func repairRoute(forAddress address: String) async -> Bool {
        let helper = loopbackRouteHelper
        let success = await Task.detached(priority: .userInitiated) {
            helper.repair(ip: address)
        }.value
        appendEvent(
            level: success ? .success : .error,
            kind: success ? .routeRepaired : .routeRepairFailed,
            detail: address
        )
        return success
    }

    public func runtimeDuration(for tunnelID: String, now: Date = Date()) -> TimeInterval? {
        guard case .running = state(for: tunnelID), let start = tunnelStartedAt[tunnelID] else {
            return nil
        }
        return max(0, now.timeIntervalSince(start))
    }

    public var totalTunnelCount: Int { config.tunnels.count }

    public var runningTunnelCount: Int {
        tunnelStates.values.filter { if case .running = $0 { return true } else { return false } }.count
    }

    public var connectingTunnelCount: Int {
        tunnelStates.values.filter {
            switch $0 {
            case .checking, .connecting, .reconnecting:
                return true
            default:
                return false
            }
        }.count
    }

    public var stoppedTunnelCount: Int {
        tunnelStates.values.filter { if case .stopped = $0 { return true } else { return false } }.count
    }

    public var failedTunnelCount: Int {
        tunnelStates.values.filter {
            switch $0 {
            case .portBusy, .authFailed, .failed:
                return true
            default:
                return false
            }
        }.count
    }

    public var reconnectingTunnelCount: Int {
        tunnelStates.values.filter { if case .reconnecting = $0 { return true } else { return false } }.count
    }

    public var hasActiveTunnels: Bool {
        if tunnelStates.values.contains(where: { $0.isActive }) { return true }
        return managers.values.contains { $0.state.isActive }
    }

    /// 按顺序排列的服务器分组（包含用户新建的空分组）。
    public var serverGroups: [(group: String, servers: [Server])] {
        var order: [String] = []
        var bucket: [String: [Server]] = [:]
        for rawGroup in settings.customGroups {
            let key = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, bucket[key] == nil else { continue }
            order.append(key)
            bucket[key] = []
        }
        for server in config.servers {
            let key = server.group.trimmingCharacters(in: .whitespacesAndNewlines)
            if bucket[key] == nil {
                order.append(key)
                bucket[key] = []
            }
            bucket[key]?.append(server)
        }
        return order.map { ($0, bucket[$0] ?? []) }
    }

    /// 新建分组（F-S2）。
    public func addGroup(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !settings.customGroups.contains(trimmed),
              !config.servers.contains(where: { $0.group == trimmed }) else { return }
        updateSettings { $0.customGroups.append(trimmed) }
    }

    /// 拖拽调整服务器分组与排序（F-S2）。
    /// - Parameters:
    ///   - id: 被拖拽的服务器 id。
    ///   - group: 目标分组名（空字符串表示未分组）。
    ///   - beforeID: 放到该服务器之前；nil 表示放到目标分组末尾。
    public func moveServer(id: String, toGroup group: String, before beforeID: String?) {
        guard let index = config.servers.firstIndex(where: { $0.id == id }) else { return }
        var server = config.servers.remove(at: index)
        let trimmedGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        server.group = trimmedGroup
        if let beforeID, beforeID != id,
           let targetIndex = config.servers.firstIndex(where: { $0.id == beforeID }) {
            config.servers.insert(server, at: targetIndex)
        } else if let lastIndex = config.servers.lastIndex(where: { $0.group == trimmedGroup }) {
            config.servers.insert(server, at: lastIndex + 1)
        } else {
            config.servers.append(server)
        }
        saveConfig()
        appendEvent(level: .info, kind: .configChanged, detail: "moveServer:\(server.name)")
    }

    /// 复制服务器（F-S4）：仅复制连接信息，不复制隧道避免端口冲突。
    @discardableResult
    public func duplicateServer(id: String, copySuffix: String = "copy") -> Server? {
        guard let original = config.server(withID: id) else { return nil }
        var copy = original
        copy.id = UUID().uuidString
        copy.name = "\(original.name) \(copySuffix)"
        addServer(copy)
        return copy
    }

    public func tunnels(forServerID serverID: String) -> [Tunnel] {
        config.tunnels.filter { $0.serverId == serverID }
    }

    // MARK: - 设置

    public func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        guard copy != settings else { return }
        let previous = settings
        settings = copy
        do {
            try settingsStore.save(copy)
        } catch {
            lastError = "保存设置失败: \(error.localizedDescription)"
        }
        if copy.maxLogLines != previous.maxLogLines {
            trimExistingLogs()
        }
        if copy.maxEvents != previous.maxEvents || copy.logRetentionDays != previous.logRetentionDays {
            events = EventBuffer.trim(
                events: events,
                maxEvents: copy.maxEvents,
                retentionDays: copy.logRetentionDays
            )
        }
        scheduleActivitySave()
    }

    // MARK: - 网络恢复/唤醒立即重连（F-G8）

    /// 处理网络恢复或系统唤醒事件：对所有符合条件的隧道立即触发一次重连尝试。
    /// 设置关闭时忽略事件。
    public func handleReconnectTrigger(_ reason: ReconnectTriggerReason) {
        routes.refresh()
        guard settings.reconnectOnNetworkChange else { return }
        var triggered = 0
        for tunnel in config.tunnels {
            guard let manager = managers[tunnel.id] else { continue }
            if manager.reconnectNow() {
                triggered += 1
            }
        }
        appendEvent(
            level: .info,
            kind: .networkReconnect,
            detail: "\(triggered)|\(reason.rawValue)"
        )
    }

    /// 停止重连触发器监听。
    public func stopReconnectMonitoring() {
        reconnectTriggerMonitor?.stop()
        startedReconnectMonitor = false
    }

    private func startReconnectMonitoringIfNeeded() {
        guard !startedReconnectMonitor, let monitor = reconnectTriggerMonitor else { return }
        startedReconnectMonitor = true
        monitor.start { [weak self] reason in
            Task { @MainActor [weak self] in
                self?.handleReconnectTrigger(reason)
            }
        }
    }

    public func completeOnboarding() {
        showOnboarding = false
        updateSettings { $0.didCompleteOnboarding = true }
    }

    public func showOnboardingAgain() {
        showOnboarding = true
    }

    // MARK: - 弹窗

    public func presentAlert(_ alert: AppAlert) {
        alerts.append(alert)
        if alerts.count > 50 {
            alerts.removeFirst(alerts.count - 50)
        }
        alertPresenter?(alert)
    }

    public func requestNonLocalBindConfirmation(
        address: String,
        onCancel: @escaping @MainActor () -> Void
    ) {
        guard !settings.hasConfirmedNonLocalBind else { return }
        let alert = AppAlert(kind: .nonLocalBind(address: address), actions: [
            AppAlertAction(actionID: "confirm", handler: { [weak self] in
                self?.updateSettings { $0.hasConfirmedNonLocalBind = true }
            }),
            AppAlertAction(actionID: "cancel", style: .cancel, handler: onCancel)
        ])
        presentAlert(alert)
    }

    public func requestTunnelRestart(tunnelID: String) {
        guard let tunnel = config.tunnel(withID: tunnelID) else { return }
        let alert = AppAlert(kind: .tunnelRestart(tunnelID: tunnelID, tunnelName: tunnel.name), actions: [
            AppAlertAction(actionID: "restartNow", handler: { [weak self] in
                self?.restartTunnel(id: tunnelID)
            }),
            AppAlertAction(actionID: "later", style: .cancel, handler: nil)
        ])
        presentAlert(alert)
    }

    public func requestDeleteTunnel(tunnelID: String) {
        guard let tunnel = config.tunnel(withID: tunnelID) else { return }
        let alert = AppAlert(kind: .deleteTunnel(tunnelID: tunnelID, tunnelName: tunnel.name), actions: [
            AppAlertAction(actionID: "delete", style: .destructive, handler: { [weak self] in
                self?.deleteTunnel(id: tunnelID)
            }),
            AppAlertAction(actionID: "cancel", style: .cancel, handler: nil)
        ])
        presentAlert(alert)
    }

    public func requestDeleteServer(serverID: String) {
        guard let server = config.server(withID: serverID) else { return }
        let tunnelNames = tunnels(forServerID: serverID).map(\.name)
        let alert = AppAlert(
            kind: .deleteServer(serverID: serverID, serverName: server.name, tunnelNames: tunnelNames),
            actions: [
                AppAlertAction(actionID: "delete", style: .destructive, handler: { [weak self] in
                    self?.deleteServer(id: serverID)
                }),
                AppAlertAction(actionID: "cancel", style: .cancel, handler: nil)
            ]
        )
        presentAlert(alert)
    }

    public func requestClearConfig() {
        let alert = AppAlert(kind: .clearConfigConfirm, actions: [
            AppAlertAction(actionID: "clear", style: .destructive, handler: { [weak self] in
                self?.clearAllConfig()
            }),
            AppAlertAction(actionID: "cancel", style: .cancel, handler: nil)
        ])
        presentAlert(alert)
    }

    public func requestNewTunnel() {
        tunnelEditorRequest = TunnelEditorRequest(tunnelID: nil, serverID: nil)
    }

    /// 刷新状态展示（⌘R）：触发界面重算并刷新时长显示。
    public func refreshStatus() {
        routes.refresh()
        refreshCounter &+= 1
    }

    public func requestEditTunnel(tunnelID: String) {
        tunnelEditorRequest = TunnelEditorRequest(tunnelID: tunnelID, serverID: nil)
    }

    // MARK: - 单条隧道控制

    public func startTunnel(id: String, allowRoutePrompt: Bool = true) {
        guard let tunnel = config.tunnel(withID: id) else { return }
        guard let server = config.server(withID: tunnel.serverId) else {
            tunnelStates[id] = .failed("所属服务器不存在")
            appendEvent(tunnelID: id, tunnelName: tunnel.name, level: .error, kind: .failed, detail: "所属服务器不存在")
            return
        }
        _ = server

        if let existing = managers[id], existing.state.isActive {
            return
        }
        let signature = currentManagerSignature(for: tunnel)
        if let existing = managers[id], managerSignatures[id] != signature {
            // 设置（ssh 路径/重连参数）变化后，先停止空闲 manager 再重建，避免旧参数生效。
            existing.onStateChange = nil
            existing.onLog = nil
            managers.removeValue(forKey: id)
            managerSignatures.removeValue(forKey: id)
            existing.stop { [weak self] in
                Task { @MainActor [weak self] in
                    self?.startTunnel(id: id, allowRoutePrompt: allowRoutePrompt)
                }
            }
            return
        }
        if managers[id] == nil {
            guard let manager = makeManager(for: tunnel) else {
                tunnelStates[id] = .failed("所属服务器不存在")
                return
            }
            managers[id] = manager
            managerSignatures[id] = signature
        }
        managers[id]?.start(allowRoutePrompt: allowRoutePrompt)
    }

    public func stopTunnel(id: String) {
        managers[id]?.stop()
    }

    public func toggleTunnel(id: String) {
        let current = state(for: id)
        if current.isActive {
            stopTunnel(id: id)
        } else {
            startTunnel(id: id)
        }
    }

    public func restartTunnel(id: String) {
        guard let manager = managers[id] else {
            startTunnel(id: id)
            return
        }
        manager.stop { [weak self] in
            Task { @MainActor [weak self] in
                self?.startTunnel(id: id)
            }
        }
    }

    // 常用名单是本机偏好。切换星标不调用 updateTunnel，避免重启已有连接。
    public var favoriteTunnels: [Tunnel] {
        config.tunnels.filter { favoriteTunnelIDs.contains($0.id) }
    }

    public var canStartFavorites: Bool {
        favoriteTunnels.contains { !state(for: $0.id).isActive }
    }

    public func startFavorites() {
        for tunnel in favoriteTunnels where !state(for: tunnel.id).isActive {
            startTunnel(id: tunnel.id)
        }
    }

    public func toggleFavorite(id: String) {
        setFavorites(favoriteTunnelIDs.symmetricDifference([id]))
    }

    public func addRunningToFavorites() {
        let running = config.tunnels.filter { state(for: $0.id) == .running }
        setFavorites(favoriteTunnelIDs.union(running.map(\.id)))
    }

    private func setFavorites(_ ids: Set<String>) {
        let valid = ids.intersection(config.tunnels.map(\.id))
        guard valid != favoriteTunnelIDs else { return }
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(valid.sorted()).write(to: favoritesURL, options: .atomic)
            favoriteTunnelIDs = valid
        } catch {
            presentAlert(AppAlert(
                kind: .configError("favorites.json — \(error.localizedDescription)"),
                actions: [AppAlertAction(actionID: "ok")]
            ))
        }
    }

    public func startAll() {
        for tunnel in config.tunnels {
            startTunnel(id: tunnel.id)
        }
    }

    public func stopAll() {
        for manager in managers.values {
            manager.stop()
        }
    }

    public func restartAll() {
        let snapshot = Array(managers.values)
        if snapshot.isEmpty {
            startAll()
            return
        }
        let group = DispatchGroup()
        for manager in snapshot {
            group.enter()
            manager.stop {
                group.leave()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = group.wait(timeout: .now() + 4)
            Task { @MainActor [weak self] in
                self?.startAll()
            }
        }
    }

    /// 退出时同步等待所有 tunnel 停止（最多等待 timeout 秒）。
    public func stopAllAndWait(timeout: TimeInterval = 2.5) {
        let snapshot = Array(managers.values)
        if snapshot.isEmpty {
            tunnelStates = tunnelStates.mapValues { _ in TunnelState.stopped }
            tunnelStartedAt.removeAll()
            persistActivity()
            return
        }
        let group = DispatchGroup()
        for manager in snapshot {
            group.enter()
            manager.stop {
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + timeout)
        for id in tunnelStates.keys {
            tunnelStates[id] = .stopped
        }
        tunnelStartedAt.removeAll()
        persistActivity()
    }

    // MARK: - 工作空间与启动项

    public var startupSelection: StartupSelection { StartupSelection(config: config) }

    public func tunnels(in workspace: TunnelWorkspace) -> [Tunnel] {
        config.tunnels.filter { workspace.tunnelIDs.contains($0.id) }
    }

    public func hasWorkspaceNameConflict(_ workspace: TunnelWorkspace) -> Bool {
        let name = workspace.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return config.workspaces.contains {
            $0.id != workspace.id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
    }

    @discardableResult
    public func saveWorkspace(_ workspace: TunnelWorkspace) -> Bool {
        var item = workspace
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.tunnelIDs.formIntersection(config.tunnels.map(\.id))
        guard !item.name.isEmpty, !item.tunnelIDs.isEmpty, !hasWorkspaceNameConflict(item) else { return false }
        var next = config
        if let index = next.workspaces.firstIndex(where: { $0.id == item.id }) {
            next.workspaces[index] = item
        } else {
            next.workspaces.append(item)
        }
        return saveConfig(next)
    }

    public func deleteWorkspace(id: String) {
        var next = config
        next.workspaces.removeAll { $0.id == id }
        _ = saveConfig(next)
    }

    public func startWorkspace(id: String) {
        guard let workspace = config.workspaces.first(where: { $0.id == id }) else { return }
        for tunnel in tunnels(in: workspace) where !state(for: tunnel.id).isActive {
            startTunnel(id: tunnel.id)
        }
    }

    public func stopWorkspace(id: String) {
        guard let workspace = config.workspaces.first(where: { $0.id == id }) else { return }
        for tunnel in tunnels(in: workspace) { stopTunnel(id: tunnel.id) }
    }

    public func restartWorkspace(id: String) {
        guard let workspace = config.workspaces.first(where: { $0.id == id }) else { return }
        for tunnel in tunnels(in: workspace) { restartTunnel(id: tunnel.id) }
    }

    // 只写启动标记，不调用 updateTunnel，避免改下次启动项时中断当前连接。
    @discardableResult
    public func saveStartupSelection(_ selection: StartupSelection) -> Bool {
        var next = config
        for i in next.workspaces.indices {
            next.workspaces[i].autoStart = selection.workspaceIDs.contains(next.workspaces[i].id)
        }
        for i in next.tunnels.indices {
            next.tunnels[i].autoStart = selection.tunnelIDs.contains(next.tunnels[i].id)
        }
        return saveConfig(next)
    }

    private func startAutoStartTunnels() {
        for tunnel in startupSelection.resolvedTunnels(in: config) {
            startTunnel(id: tunnel.id, allowRoutePrompt: false)
        }
    }

    // MARK: - 服务器 CRUD

    @discardableResult
    public func addServer(_ server: Server) -> Bool {
        config.servers.append(server)
        saveConfig()
        appendEvent(level: .info, kind: .configChanged, detail: "server:\(server.name)")
        return true
    }

    public func updateServer(_ server: Server) {
        guard let index = config.servers.firstIndex(where: { $0.id == server.id }) else { return }
        config.servers[index] = server
        saveConfig()
        appendEvent(level: .info, kind: .configChanged, detail: "server:\(server.name)")

        // 该服务器下所有隧道的 manager 需要按新服务器信息重建。
        let affected = tunnels(forServerID: server.id)
        for tunnel in affected {
            let wasActive = state(for: tunnel.id).isActive
            guard let old = managers.removeValue(forKey: tunnel.id) else {
                if let manager = makeManager(for: tunnel) {
                    managers[tunnel.id] = manager
                    managerSignatures[tunnel.id] = currentManagerSignature(for: tunnel)
                }
                continue
            }
            old.onStateChange = nil
            old.onLog = nil
            managerSignatures.removeValue(forKey: tunnel.id)
            if let manager = makeManager(for: tunnel) {
                managers[tunnel.id] = manager
                managerSignatures[tunnel.id] = currentManagerSignature(for: tunnel)
            } else {
                tunnelStates[tunnel.id] = .failed("所属服务器不存在")
            }
            old.stop { [weak self] in
                guard wasActive else { return }
                Task { @MainActor [weak self] in
                    self?.startTunnel(id: tunnel.id)
                }
            }
            if !wasActive {
                tunnelStates[tunnel.id] = .stopped
                tunnelStartedAt.removeValue(forKey: tunnel.id)
            }
        }
    }

    public func deleteServer(id: String) {
        guard let server = config.server(withID: id) else { return }
        let affected = tunnels(forServerID: id)
        for tunnel in affected {
            if let manager = managers.removeValue(forKey: tunnel.id) {
                manager.onStateChange = nil
                manager.onLog = nil
                manager.stop()
            }
            managerSignatures.removeValue(forKey: tunnel.id)
            tunnelStates.removeValue(forKey: tunnel.id)
            tunnelStartedAt.removeValue(forKey: tunnel.id)
            tunnelLogs.removeValue(forKey: tunnel.id)
            alertedPortBusy.remove(tunnel.id)
            alertedBindMissing.remove(tunnel.id)
            alertedHostKeyChanged.remove(tunnel.id)
            routeStatuses.removeValue(forKey: tunnel.id)
        }
        config.tunnels.removeAll { $0.serverId == id }
        config.servers.removeAll { $0.id == id }
        if let ref = server.auth.keychainRef, !ref.isEmpty {
            try? keychain.deletePassword(for: ref)
        }
        if server.auth.type == .key {
            let legacyRef = "keypassphrase-\(server.id)"
            if legacyRef != server.auth.keychainRef {
                try? keychain.deletePassword(for: legacyRef)
            }
        }
        saveConfig()
        if selectedLogTunnelID != nil && tunnelLogs[selectedLogTunnelID ?? ""] == nil {
            selectedLogTunnelID = config.tunnels.first?.id
        }
        appendEvent(level: .info, kind: .configChanged, detail: "deleteServer:\(server.name)")
        scheduleActivitySave()
    }

    // MARK: - 隧道 CRUD

    @discardableResult
    public func addTunnel(_ tunnel: Tunnel) -> Bool {
        config.tunnels.append(tunnel)
        saveConfig()
        tunnelStates[tunnel.id] = .stopped
        if let manager = makeManager(for: tunnel) {
            managers[tunnel.id] = manager
            managerSignatures[tunnel.id] = currentManagerSignature(for: tunnel)
        } else {
            tunnelStates[tunnel.id] = .failed("所属服务器不存在")
        }
        if selectedLogTunnelID == nil {
            selectedLogTunnelID = tunnel.id
        }
        appendEvent(tunnelID: tunnel.id, tunnelName: tunnel.name, level: .info, kind: .configChanged, detail: "tunnel:\(tunnel.name)")
        return true
    }

    /// 更新隧道；返回是否需要提示用户「重启生效」（编辑运行中隧道）。
    @discardableResult
    public func updateTunnel(_ tunnel: Tunnel, restartIfRunning: Bool = false) -> Bool {
        guard let index = config.tunnels.firstIndex(where: { $0.id == tunnel.id }) else {
            return false
        }
        var startupOnly = config.tunnels[index]
        startupOnly.autoStart = tunnel.autoStart
        if startupOnly == tunnel {
            var next = config
            next.tunnels[index] = tunnel
            _ = saveConfig(next)
            return false
        }
        let wasActive = state(for: tunnel.id).isActive || (managers[tunnel.id]?.state.isActive ?? false)
        config.tunnels[index] = tunnel
        saveConfig()

        let oldManager = managers.removeValue(forKey: tunnel.id)
        managerSignatures.removeValue(forKey: tunnel.id)
        oldManager?.onStateChange = nil
        oldManager?.onLog = nil
        if let manager = makeManager(for: tunnel) {
            managers[tunnel.id] = manager
            managerSignatures[tunnel.id] = currentManagerSignature(for: tunnel)
        } else {
            tunnelStates[tunnel.id] = .failed("所属服务器不存在")
        }
        if wasActive {
            oldManager?.stop { [weak self] in
                guard restartIfRunning else { return }
                Task { @MainActor [weak self] in
                    self?.startTunnel(id: tunnel.id)
                }
            }
            if !restartIfRunning {
                tunnelStates[tunnel.id] = .stopped
                tunnelStartedAt.removeValue(forKey: tunnel.id)
            }
        } else {
            oldManager?.stop()
            tunnelStates[tunnel.id] = .stopped
            tunnelStartedAt.removeValue(forKey: tunnel.id)
        }
        appendEvent(tunnelID: tunnel.id, tunnelName: tunnel.name, level: .info, kind: .configChanged, detail: "tunnel:\(tunnel.name)")
        return wasActive
    }

    public func deleteTunnel(id: String) {
        guard let tunnel = config.tunnel(withID: id) else { return }
        if let manager = managers.removeValue(forKey: tunnel.id) {
            manager.onStateChange = nil
            manager.onLog = nil
            manager.stop()
        }
        managerSignatures.removeValue(forKey: tunnel.id)
        tunnelStates.removeValue(forKey: tunnel.id)
        tunnelStartedAt.removeValue(forKey: tunnel.id)
        tunnelLogs.removeValue(forKey: tunnel.id)
        alertedPortBusy.remove(tunnel.id)
        alertedBindMissing.remove(tunnel.id)
        alertedHostKeyChanged.remove(tunnel.id)
        routeStatuses.removeValue(forKey: tunnel.id)
        config.tunnels.removeAll { $0.id == id }
        saveConfig()
        if selectedLogTunnelID == id {
            selectedLogTunnelID = config.tunnels.first?.id
        }
        appendEvent(level: .info, kind: .configChanged, detail: "deleteTunnel:\(tunnel.name)")
        scheduleActivitySave()
    }

    // MARK: - 服务器测试连接

    @discardableResult
    public func testServer(id: String) async -> ServerTestResult? {
        guard let server = config.server(withID: id) else { return nil }
        return await testServer(server, inlineSecret: nil, persistResult: true)
    }

    /// 测试指定服务器配置（可用于未保存的草稿表单，支持传入尚未存入钥匙串的临时密码/口令）。
    public func testServer(
        _ server: Server,
        inlineSecret: String? = nil,
        persistResult: Bool = false
    ) async -> ServerTestResult {
        let id = server.id
        testingServerIDs.insert(id)
        defer { testingServerIDs.remove(id) }

        let jumpHosts: [Server]
        do {
            jumpHosts = try SSHArguments.jumpHosts(for: server, in: config)
        } catch {
            let result = ServerTestResult(
                success: false,
                latency: 0,
                failureKind: .jumpHostError,
                detail: error.localizedDescription
            )
            if persistResult { testResults[id] = result }
            appendEvent(
                tunnelID: nil,
                tunnelName: nil,
                level: .error,
                kind: .testFailed,
                detail: "server:\(server.name)|\(error.localizedDescription)"
            )
            return result
        }

        let effectiveServer: Server
        let effectiveKeychain: any KeychainStoring
        if let inlineSecret, !inlineSecret.isEmpty {
            let tempRef = server.auth.keychainRef ?? "draft-secret-\(server.id)"
            var copy = server
            copy.auth.keychainRef = tempRef
            effectiveServer = copy
            effectiveKeychain = EphemeralSecretKeychainOverlay(
                base: keychain,
                overrideRef: tempRef,
                secret: inlineSecret
            )
        } else {
            effectiveServer = server
            effectiveKeychain = keychain
        }

        var askpassServer: AskpassServer?
        var environment: [String: String]?
        do {
            let askpass = try AskpassServer(
                server: effectiveServer,
                configuration: makeAskpassConfiguration(keychainOverride: effectiveKeychain)
            )
            askpassServer = askpass
            environment = askpass.environment
        } catch {
            let result = ServerTestResult(
                success: false,
                latency: 0,
                failureKind: .sshFailure,
                detail: error.localizedDescription
            )
            if persistResult { testResults[id] = result }
            appendEvent(
                tunnelID: nil,
                tunnelName: nil,
                level: .error,
                kind: .testFailed,
                detail: "server:\(server.name)|\(error.localizedDescription)"
            )
            return result
        }
        defer { askpassServer?.stop() }

        let tester = ServerConnectionTester(sshPath: resolvedSSHPath)
        let result = await tester.test(server: effectiveServer, jumpHosts: jumpHosts, environment: environment)
        if persistResult { testResults[id] = result }
        if result.success {
            let latencyText = String(format: "%.0fms", result.latency * 1000)
            appendEvent(
                tunnelID: nil,
                tunnelName: nil,
                level: .success,
                kind: .testSucceeded,
                detail: "server:\(server.name)|\(latencyText)"
            )
        } else {
            appendEvent(
                tunnelID: nil,
                tunnelName: nil,
                level: .error,
                kind: .testFailed,
                detail: "server:\(server.name)|\(result.detail)"
            )
            if result.failureKind == .hostKeyFailed {
                presentAlert(AppAlert(
                    kind: .hostKeyChanged(serverName: server.name, host: server.host, detail: result.detail),
                    actions: [AppAlertAction(actionID: "ok")]
                ))
            }
        }
        return result
    }

    private func makeAskpassConfiguration(keychainOverride: (any KeychainStoring)? = nil) -> AskpassConfiguration {
        AskpassConfiguration(
            keychain: keychainOverride ?? keychain,
            askpassPath: askpassPathOverride,
            socketDirectory: askpassSocketDirectory,
            credentialPrompt: { [weak self] request, completion in
                Task { @MainActor [weak self] in
                    guard let self, let handler = self.credentialPromptHandler else {
                        completion(CredentialPromptResult.rejected)
                        return
                    }
                    handler(request, completion)
                }
            },
            hostKeyPrompt: { [weak self] request, completion in
                Task { @MainActor [weak self] in
                    guard let self, let handler = self.hostKeyPromptHandler else {
                        completion(false)
                        return
                    }
                    handler(request, completion)
                }
            },
            onAuthUpdated: { [weak self] serverID, auth in
                Task { @MainActor [weak self] in
                    self?.applyStoredCredentialAuth(serverID: serverID, auth: auth)
                }
            }
        )
    }

    private func applyStoredCredentialAuth(serverID: String, auth: AuthConfig) {
        guard let index = config.servers.firstIndex(where: { $0.id == serverID }) else { return }
        guard config.servers[index].auth != auth else { return }
        config.servers[index].auth = auth
        saveConfig()
        appendEvent(
            level: .info,
            kind: .configChanged,
            detail: "keychain:\(config.servers[index].name)"
        )
        scheduleActivitySave()
    }

    // MARK: - 导入导出 / 清空

    public func exportConfigData(includePasswords: Bool = false) throws -> Data {
        var copy = config
        if !includePasswords {
            // 密码本身不落盘，keychainRef 也不导出，避免泄露钥匙串引用。
            for index in copy.servers.indices {
                copy.servers[index].auth.keychainRef = nil
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(copy)
        data.append(0x0A)
        appendEvent(level: .info, kind: .exportedConfig, detail: includePasswords ? "withRefs" : "default")
        return data
    }

    public func previewImport(data: Data, mode: ImportMode) throws -> ImportSummary {
        let imported = try decodeImportedConfig(data)
        var summary = ImportSummary()
        if mode == .replace {
            summary.addedServers = imported.servers.count
            summary.addedTunnels = imported.tunnels.count
            return summary
        }
        let serverIDs = Set(config.servers.map(\.id))
        let tunnelIDs = Set(config.tunnels.map(\.id))
        for server in imported.servers {
            if serverIDs.contains(server.id) {
                summary.replacedServers += 1
            } else {
                summary.addedServers += 1
            }
        }
        for tunnel in imported.tunnels {
            if tunnelIDs.contains(tunnel.id) {
                summary.replacedTunnels += 1
            } else {
                summary.addedTunnels += 1
            }
        }
        return summary
    }

    @discardableResult
    public func importConfigData(_ data: Data, mode: ImportMode) throws -> ImportSummary {
        let imported = try decodeImportedConfig(data)
        let summary = try previewImport(data: data, mode: mode)

        // 导入会替换/合并配置，先停止并清理全部现有 manager。
        stopAndDetachAllManagers()
        tunnelStates.removeAll()
        tunnelStartedAt.removeAll()
        tunnelLogs.removeAll()
        alertedPortBusy.removeAll()
        alertedBindMissing.removeAll()
        alertedHostKeyChanged.removeAll()
        routeStatuses.removeAll()

        switch mode {
        case .replace:
            config = imported
        case .merge:
            for item in imported.workspaces {
                if let i = config.workspaces.firstIndex(where: { $0.id == item.id }) {
                    config.workspaces[i] = item
                } else {
                    config.workspaces.append(item)
                }
            }
            for server in imported.servers {
                if let index = config.servers.firstIndex(where: { $0.id == server.id }) {
                    config.servers[index] = server
                } else {
                    config.servers.append(server)
                }
            }
            for tunnel in imported.tunnels {
                if let index = config.tunnels.firstIndex(where: { $0.id == tunnel.id }) {
                    config.tunnels[index] = tunnel
                } else {
                    config.tunnels.append(tunnel)
                }
            }
        }
        saveConfig()

        for tunnel in config.tunnels {
            tunnelStates[tunnel.id] = .stopped
        }
        createManagersForAllTunnels()
        selectedLogTunnelID = config.tunnels.first?.id
        appendEvent(level: .success, kind: .importedConfig, detail: "\(summary.addedServers),\(summary.addedTunnels),\(summary.replacedServers),\(summary.replacedTunnels)")
        scheduleActivitySave()
        return summary
    }

    // MARK: - 旧版 TunnelMenuBar 迁移(F-G16)

    /// 自动检测常见默认路径下的 `tunnel_alias.sh`。
    public func detectLegacyTunnelMenuBarScript() -> String? {
        LegacyTunnelMigrator.detectDefaultScriptPath()
    }

    /// 读取指定 `tunnel_alias.sh` 并生成与当前配置合并的预览（只读、不修改配置）。
    public func previewLegacyMigration(
        path: String,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) throws -> LegacyMigrationPreview {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        return try LegacyTunnelMigrator.previewFile(at: url, existing: config, group: group)
    }

    /// 解析脚本文本并生成与当前配置合并的预览（测试/预览用）。
    public func previewLegacyMigration(
        scriptText: String,
        group: String = LegacyTunnelMigrator.defaultGroup
    ) -> LegacyMigrationPreview {
        LegacyTunnelMigrator.preview(scriptText: scriptText, existing: config, group: group)
    }

    /// 应用迁移预览：仅追加新增服务器与隧道，不覆盖现有配置项。
    @discardableResult
    public func importLegacyMigration(_ preview: LegacyMigrationPreview) -> Bool {
        var addedServers = 0
        var addedTunnels = 0
        for server in preview.serverAdditions
        where !config.servers.contains(where: { $0.id == server.id }) {
            config.servers.append(server)
            addedServers += 1
        }
        for tunnel in preview.tunnelAdditions
        where !config.tunnels.contains(where: { $0.id == tunnel.id }) {
            guard config.server(withID: tunnel.serverId) != nil else { continue }
            config.tunnels.append(tunnel)
            tunnelStates[tunnel.id] = .stopped
            if let manager = makeManager(for: tunnel) {
                managers[tunnel.id] = manager
                managerSignatures[tunnel.id] = currentManagerSignature(for: tunnel)
            }
            if selectedLogTunnelID == nil {
                selectedLogTunnelID = tunnel.id
            }
            addedTunnels += 1
        }
        guard addedServers > 0 || addedTunnels > 0 else { return false }
        saveConfig()
        appendEvent(
            level: .success,
            kind: .legacyMigrated,
            detail: "\(addedServers),\(addedTunnels)"
        )
        scheduleActivitySave()
        return true
    }

    // MARK: - SSH config 导入(F-S5)

    /// 读取并解析 SSH config，计算与现有服务器的重复提示。
    public func previewSSHConfig(path: String = SSHConfigImporter.defaultConfigPath) throws -> [SSHConfigImportItem] {
        let hosts = try SSHConfigImporter().load(path: path)
        return hosts.enumerated().map { index, host in
            let duplicate = config.servers.first { existing in
                existing.name.caseInsensitiveCompare(host.alias) == .orderedSame
                    || (existing.host.caseInsensitiveCompare(host.hostName) == .orderedSame
                        && existing.port == host.port
                        && existing.user.caseInsensitiveCompare(host.user) == .orderedSame)
            }?.name
            return SSHConfigImportItem(id: "\(index)-\(host.alias)", host: host, duplicateServerName: duplicate)
        }
    }

    /// 导入选中的 SSH config 主机；自动关联 ProxyJump 引用到本次导入/已有服务器。
    @discardableResult
    public func importSSHConfigHosts(_ hosts: [SSHConfigHost], group: String = "") -> [Server] {
        guard !hosts.isEmpty else { return [] }
        var aliasToID: [String: String] = [:]
        for server in config.servers {
            aliasToID[server.name.lowercased()] = server.id
        }
        var created: [Server] = []
        for host in hosts {
            created.append(makeServer(from: host, group: group))
        }
        for (server, host) in zip(created, hosts) {
            aliasToID[host.alias.lowercased()] = server.id
        }
        for index in created.indices {
            if let jumpAlias = hosts[index].jumpHostAlias,
               let jumpID = aliasToID[jumpAlias.lowercased()],
               jumpID != created[index].id {
                created[index].jumpHostId = jumpID
            }
        }
        for server in created {
            addServer(server)
        }
        return created
    }

    private func makeServer(from host: SSHConfigHost, group: String) -> Server {
        let auth: AuthConfig
        if let keyPath = host.identityFile, !keyPath.isEmpty {
            auth = AuthConfig(type: .key, keyPath: keyPath, keychainRef: nil)
        } else {
            auth = AuthConfig(type: .agent)
        }
        let options = ServerOptions(
            serverAliveInterval: host.serverAliveInterval ?? 30,
            serverAliveCountMax: 3,
            compression: host.compression ?? false
        )
        return Server(
            name: host.alias,
            group: group,
            host: host.hostName,
            port: host.port,
            user: host.user,
            auth: auth,
            jumpHostId: nil,
            options: options
        )
    }

    public func clearAllConfig() {
        stopAndDetachAllManagers()
        config = Config()
        saveConfig()
        tunnelStates.removeAll()
        tunnelStartedAt.removeAll()
        tunnelLogs.removeAll()
        events.removeAll()
        testResults.removeAll()
        alertedPortBusy.removeAll()
        alertedBindMissing.removeAll()
        alertedHostKeyChanged.removeAll()
        routeStatuses.removeAll()
        selectedLogTunnelID = nil
        persistActivity()
    }

    private func decodeImportedConfig(_ data: Data) throws -> Config {
        var decoded = try JSONDecoder().decode(Config.self, from: data)
        // 外部文件不能授权本机网络变更。合并时只保留本机已批准的同一隧道和地址。
        for index in decoded.tunnels.indices {
            let tunnel = decoded.tunnels[index]
            let existing = config.tunnel(withID: tunnel.id)
            decoded.tunnels[index].manageLoopbackRoute = existing?.manageLoopbackRoute == true &&
                existing?.bindAddress == tunnel.bindAddress
        }
        // 导入工作空间不额外授权自动启动。只有成员未变的本地启动项保留标记。
        for i in decoded.workspaces.indices {
            let item = decoded.workspaces[i]
            decoded.workspaces[i].autoStart = config.workspaces.contains {
                $0.id == item.id && $0.tunnelIDs == item.tunnelIDs && $0.autoStart
            }
        }
        if decoded.version > Config.currentVersion {
            throw ConfigStoreError.unsupportedVersion(found: decoded.version, supported: Config.currentVersion)
        }
        return decoded
    }

    private func stopAndDetachAllManagers() {
        let existing = managers
        managers.removeAll()
        managerSignatures.removeAll()
        for manager in existing.values {
            manager.onStateChange = nil
            manager.onLog = nil
            manager.stop()
        }
    }

    // MARK: - 诊断信息

    public func sshVersionText() -> String {
        let path = resolvedSSHPath
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return "not found: \(path)"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-V"]
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        _ = fcntl(stdoutPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stdoutPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        let stderrPipe = Pipe()
        _ = fcntl(stderrPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            return "failed: \(error.localizedDescription)"
        }
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            process.terminate()
            return "timeout: \(path)"
        }
        let out = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let err = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let text = (String(decoding: out, as: UTF8.self) + String(decoding: err, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? path : text
    }

    public func diagnosticsText(includeSSHVersion: Bool = true) -> String {
        var lines: [String] = []
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        lines.append("Moleway \(version) (\(build))")
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("ssh: \(resolvedSSHPath)")
        if includeSSHVersion {
            lines.append("ssh version: \(sshVersionText())")
        }
        lines.append("config: \(configStore.fileURL.path)")
        lines.append("servers: \(config.servers.count), tunnels: \(config.tunnels.count)")
        for server in config.servers {
            // 只输出连接概要，不包含任何密码/密钥引用。
            lines.append("- server \(server.name) | \(server.user)@\(server.host):\(server.port) | auth=\(server.auth.type.rawValue) | group=\(server.group)")
        }
        for tunnel in config.tunnels {
            let stateText = String(describing: state(for: tunnel.id))
            lines.append("- tunnel \(tunnel.name) | \(tunnel.bindAddress):\(tunnel.localPort) -> \(tunnel.remoteHost):\(tunnel.remotePort) | \(stateText)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 内部：manager 生命周期

    private func currentManagerSignature(for tunnel: Tunnel? = nil) -> String {
        let attempts = settings.maxReconnectAttempts.map(String.init) ?? "inf"
        let server = tunnel.flatMap { config.server(withID: $0.serverId) }
        let authSignature: String
        if let server {
            authSignature = "\(server.auth.type.rawValue):\(server.auth.keyPath ?? ""):\(server.auth.keychainRef ?? "")"
        } else {
            authSignature = ""
        }
        let jumpSignature = server?.jumpHostId ?? ""
        return "\(resolvedSSHPath)|\(settings.autoReconnectEnabled)|\(settings.reconnectMaxDelay)|\(attempts)|\(authSignature)|\(jumpSignature)"
    }

    private func makeManager(for tunnel: Tunnel) -> TunnelManager? {
        guard let server = config.server(withID: tunnel.serverId) else { return nil }
        let jumpHosts = (try? SSHArguments.jumpHosts(for: server, in: config)) ?? []
        var effectiveTunnel = tunnel
        if !settings.autoReconnectEnabled {
            effectiveTunnel.autoReconnect = false
        }
        let manager = TunnelManager(
            tunnel: effectiveTunnel,
            server: server,
            jumpHosts: jumpHosts,
            sshPath: resolvedSSHPath,
            portChecker: portChecker,
            reconnectBaseDelay: reconnectBaseDelay,
            reconnectMaxDelay: max(1, settings.reconnectMaxDelay),
            maxReconnectAttempts: settings.maxReconnectAttempts,
            askpassConfiguration: makeAskpassConfiguration(),
            onStateChange: { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleStateChange(tunnelID: tunnel.id, state: state)
                }
            },
            onLog: { [weak self] chunk in
                Task { @MainActor [weak self] in
                    self?.appendLog(tunnelID: tunnel.id, chunk: chunk)
                }
            },
            runDirectory: runDirectory,
            routes: routes,
            onRouteChange: { [weak self] result in
                Task { @MainActor [weak self] in
                    self?.handleRouteResult(result, for: tunnel)
                }
            }
        )
        return manager
    }

    private func handleRouteResult(_ result: LoopbackRouteCoordinator.Result, for tunnel: Tunnel) {
        guard config.tunnel(withID: tunnel.id) == tunnel else { return }
        let changed = routeStatuses[tunnel.id] != result.status
        if changed, managers[tunnel.id]?.state.isActive == true {
            routeStatuses[tunnel.id] = result.status
        }
        guard result.attemptedRepair, changed || !result.status.needsRepair else { return }
        appendEvent(
            tunnelID: tunnel.id, tunnelName: tunnel.name,
            level: result.status.needsRepair ? .error : .success,
            kind: result.status.needsRepair ? .routeRepairFailed : .routeRepaired,
            detail: tunnel.bindAddress
        )
    }

    private func createManagersForAllTunnels() {
        for tunnel in config.tunnels {
            let signature = currentManagerSignature(for: tunnel)
            guard managers[tunnel.id] == nil else { continue }
            if let manager = makeManager(for: tunnel) {
                managers[tunnel.id] = manager
                managerSignatures[tunnel.id] = signature
            } else {
                tunnelStates[tunnel.id] = .failed("所属服务器不存在")
            }
        }
    }

    // MARK: - 内部：状态/事件/日志

    private func handleStateChange(tunnelID: String, state: TunnelState) {
        let previous = tunnelStates[tunnelID] ?? .stopped
        guard previous != state else { return }
        tunnelStates[tunnelID] = state
        let tunnel = config.tunnel(withID: tunnelID)
        let displayName = tunnel?.name ?? tunnelID
        let bindAddress = tunnel?.bindAddress ?? ""
        let port = tunnel?.localPort ?? 0

        switch state {
        case .running:
            if previous != .running {
                tunnelStartedAt[tunnelID] = Date()
            }
            if case .reconnecting = previous, settings.notifyReconnectSuccess {
                notificationHandler?(AppNotification(
                    kind: .reconnectSuccess,
                    tunnelName: displayName,
                    detail: "\(bindAddress):\(port)"
                ))
            }
        case .stopped, .portBusy, .failed, .authFailed:
            tunnelStartedAt.removeValue(forKey: tunnelID)
        default:
            break
        }

        switch state {
        case let .portBusy(pid, name):
            if !alertedPortBusy.contains(tunnelID) {
                alertedPortBusy.insert(tunnelID)
                presentAlert(AppAlert(
                    kind: .portBusy(
                        tunnelID: tunnelID,
                        tunnelName: displayName,
                        address: bindAddress,
                        port: port,
                        pid: pid,
                        processName: name
                    ),
                    actions: [AppAlertAction(actionID: "ok")]
                ))
                if settings.notifyPortBusy {
                    let processText = Self.processDescription(pid: pid, name: name)
                    notificationHandler?(AppNotification(kind: .portBusy, tunnelName: displayName, detail: processText))
                }
            }
            appendEvent(
                tunnelID: tunnelID,
                tunnelName: displayName,
                level: .error,
                kind: .portBusy,
                detail: Self.processDescription(pid: pid, name: name)
            )
        case let .failed(reason):
            let isBindMissing = reason.contains("不在本机网卡上") || reason.contains("地址不在本机网卡上")
            if isBindMissing && !alertedBindMissing.contains(tunnelID) {
                alertedBindMissing.insert(tunnelID)
                presentAlert(AppAlert(
                    kind: .bindAddressMissing(tunnelID: tunnelID, tunnelName: displayName, address: bindAddress),
                    actions: [AppAlertAction(actionID: "ok")]
                ))
            } else if !isBindMissing {
                alertedBindMissing.remove(tunnelID)
            }
            let lowerReason = reason.lowercased()
            let isHostKeyChanged = reason.contains("主机密钥校验失败")
                || lowerReason.contains("remote host identification has changed")
                || lowerReason.contains("host key verification failed")
            if isHostKeyChanged {
                if !alertedHostKeyChanged.contains(tunnelID) {
                    alertedHostKeyChanged.insert(tunnelID)
                    let affectedServer = tunnel.flatMap { config.server(withID: $0.serverId) }
                    presentAlert(AppAlert(
                        kind: .hostKeyChanged(
                            serverName: affectedServer?.name ?? displayName,
                            host: affectedServer?.host ?? "",
                            detail: reason
                        ),
                        actions: [AppAlertAction(actionID: "ok")]
                    ))
                }
            } else {
                alertedHostKeyChanged.remove(tunnelID)
            }
            appendEvent(tunnelID: tunnelID, tunnelName: displayName, level: .error, kind: .failed, detail: reason)
        case let .authFailed(detail):
            if settings.notifyAuthFailed {
                notificationHandler?(AppNotification(kind: .authFailed, tunnelName: displayName, detail: detail))
            }
            appendEvent(tunnelID: tunnelID, tunnelName: displayName, level: .error, kind: .authFailed, detail: detail)
        case let .reconnecting(attempt, delay):
            var previousWasReconnecting = false
            if case .reconnecting = previous { previousWasReconnecting = true }
            if !previousWasReconnecting, settings.notifyDisconnect {
                notificationHandler?(AppNotification(kind: .disconnect, tunnelName: displayName, detail: ""))
            }
            appendEvent(
                tunnelID: tunnelID,
                tunnelName: displayName,
                level: .warning,
                kind: .reconnecting,
                detail: "\(attempt)|\(Int(delay.rounded()))"
            )
        case .checking:
            appendEvent(tunnelID: tunnelID, tunnelName: displayName, level: .info, kind: .started, detail: "\(bindAddress):\(port)")
        case .running:
            appendEvent(tunnelID: tunnelID, tunnelName: displayName, level: .success, kind: .running, detail: "\(bindAddress):\(port)")
        case .stopped:
            if previous != .stopped {
                appendEvent(tunnelID: tunnelID, tunnelName: displayName, level: .info, kind: .stopped, detail: "\(bindAddress):\(port)")
            }
        case .connecting:
            break
        }

        if case .portBusy = state {
            // 保持去重标记，直到状态变化（如端口释放后重新启动）。
        } else {
            alertedPortBusy.remove(tunnelID)
        }
        if case .failed = state {
            // 主机密钥变更去重标记随 failed 状态保留。
        } else {
            alertedHostKeyChanged.remove(tunnelID)
        }
        if case .running = state {
            if tunnel?.manageLoopbackRoute != true { refreshRouteStatus(forTunnelID: tunnelID) }
        } else if routeStatuses[tunnelID] != nil {
            routeStatuses.removeValue(forKey: tunnelID)
        }
        scheduleActivitySave()
    }

    nonisolated public static func processDescription(pid: Int32?, name: String?) -> String {
        let processName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !processName.isEmpty, let pid {
            return "\(processName) (PID \(pid))"
        }
        if let pid {
            return "PID \(pid)"
        }
        if !processName.isEmpty {
            return processName
        }
        return ""
    }

    private func appendEvent(
        tunnelID: String? = nil,
        tunnelName: String? = nil,
        level: EventLevel,
        kind: EventKind,
        detail: String
    ) {
        let event = AppEvent(
            tunnelID: tunnelID,
            tunnelName: tunnelName,
            level: level,
            kind: kind,
            detail: detail
        )
        events.append(event)
        events = EventBuffer.trim(
            events: events,
            maxEvents: settings.maxEvents,
            retentionDays: settings.logRetentionDays
        )
        scheduleActivitySave()
    }

    private func appendLog(tunnelID: String, chunk: String) {
        let existing = tunnelLogs[tunnelID] ?? ""
        tunnelLogs[tunnelID] = LogSanitizer.appendChunk(chunk, to: existing, maxLines: settings.maxLogLines)
        scheduleActivitySave()
    }

    public func clearLog(tunnelID: String) {
        tunnelLogs[tunnelID] = ""
        scheduleActivitySave()
    }

    public func clearAllLogs() {
        tunnelLogs.removeAll()
        scheduleActivitySave()
    }

    public func clearEvents() {
        events.removeAll()
        scheduleActivitySave()
    }

    private func trimExistingLogs() {
        var updated: [String: String] = [:]
        for (id, text) in tunnelLogs {
            updated[id] = LogSanitizer.appendChunk("", to: text, maxLines: settings.maxLogLines)
        }
        tunnelLogs = updated
    }

    private func scheduleActivitySave() {
        activitySaveTask?.cancel()
        activitySaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if Task.isCancelled { return }
            self?.persistActivity()
        }
    }

    public func persistActivity() {
        activitySaveTask?.cancel()
        activitySaveTask = nil
        let snapshot = ActivitySnapshot(events: events, logs: tunnelLogs)
        try? activityStore.save(snapshot)
    }

    @discardableResult
    private func saveConfig(_ edited: Config? = nil) -> Bool {
        var next = edited ?? config
        next.pruneWorkspaceMembers()
        do {
            try configStore.save(next)
            if config != next { config = next }
            setFavorites(favoriteTunnelIDs)
            lastError = nil
            return true
        } catch {
            lastError = "保存配置失败: \(error.localizedDescription)"
            presentAlert(AppAlert(
                kind: .configError(error.localizedDescription),
                actions: [AppAlertAction(actionID: "ok")]
            ))
            return false
        }
    }

    // MARK: - 截图/测试辅助

    /// 供离屏截图渲染器注入展示用状态（不启动真实 ssh）。
    public func applyPreviewState(
        states: [String: TunnelState],
        favorites: Set<String>? = nil,
        startedAt: [String: Date] = [:],
        events: [AppEvent]? = nil,
        logs: [String: String]? = nil
    ) {
        tunnelStates = states
        if let favorites { favoriteTunnelIDs = favorites }
        tunnelStartedAt = startedAt
        if let events {
            self.events = events
        }
        if let logs {
            self.tunnelLogs = logs
        }
    }
}

/// 临时覆盖单个钥匙串引用的读取，用于未保存表单的「测试连接」，不污染真实钥匙串。
private final class EphemeralSecretKeychainOverlay: KeychainStoring, @unchecked Sendable {
    private let base: any KeychainStoring
    private let overrideRef: String
    private let secret: String

    init(base: any KeychainStoring, overrideRef: String, secret: String) {
        self.base = base
        self.overrideRef = overrideRef
        self.secret = secret
    }

    func setPassword(_ password: String, for reference: String) throws {
        try base.setPassword(password, for: reference)
    }

    func password(for reference: String) throws -> String? {
        if reference == overrideRef {
            return secret
        }
        return try base.password(for: reference)
    }

    func deletePassword(for reference: String) throws {
        try base.deletePassword(for: reference)
    }
}
