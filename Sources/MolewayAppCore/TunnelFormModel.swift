import Foundation
import Combine
import MolewayCore

/// 添加/编辑隧道的表单模型：承载字段与 300ms 防抖的实时端口检测。
@MainActor
public final class TunnelFormModel: ObservableObject {
    public let originalTunnel: Tunnel?
    public let editingTunnelID: String?
    public let debounceNanoseconds: UInt64
    /// 编辑运行中隧道时，该隧道当前 ssh 子进程的 PID；用于把自身占用识别为 `ownRunning`。
    public var ownRunningPID: Int32?
    private let checker: any PortChecking

    public var availableServers: [Server]
    public var existingTunnels: [Tunnel]

    @Published public var name: String
    @Published public var serverId: String
    @Published public var bindAddress: String {
        didSet {
            if oldValue != bindAddress {
                manageLoopbackRoute = false
                schedulePortCheck()
            }
        }
    }
    @Published public var manageLoopbackRoute: Bool {
        didSet {
            if oldValue != manageLoopbackRoute { schedulePortCheck() }
        }
    }
    @Published public var localPortText: String {
        didSet {
            if oldValue != localPortText { schedulePortCheck() }
        }
    }
    @Published public var remoteHost: String
    @Published public var remotePortText: String
    @Published public var autoStart: Bool
    @Published public var autoReconnect: Bool
    @Published public var openActionKind: OpenActionKind
    @Published public var openActionValue: String
    @Published public var note: String
    @Published public var forceSaveWhileBusy: Bool = false
    @Published public var portStatus: PortFieldStatus = .idle
    @Published public var interfaces: [InterfaceAddress]

    private var checkTask: Task<Void, Never>?
    private var generation = 0

    public init(
        tunnel: Tunnel? = nil,
        servers: [Server],
        existingTunnels: [Tunnel],
        checker: any PortChecking = PortChecker(),
        defaultServerId: String? = nil,
        defaultBindAddress: String = "127.0.0.1",
        debounceNanoseconds: UInt64 = 300_000_000,
        ownRunningPID: Int32? = nil
    ) {
        self.originalTunnel = tunnel
        self.editingTunnelID = tunnel?.id
        self.debounceNanoseconds = debounceNanoseconds
        self.ownRunningPID = ownRunningPID
        self.checker = checker
        self.availableServers = servers
        self.existingTunnels = existingTunnels
        self.interfaces = PortChecker.enumerateInterfaces()
        self.manageLoopbackRoute = tunnel?.manageLoopbackRoute ?? false

        if let tunnel {
            self.name = tunnel.name
            self.serverId = tunnel.serverId
            self.bindAddress = tunnel.bindAddress
            self.localPortText = String(tunnel.localPort)
            self.remoteHost = tunnel.remoteHost
            self.remotePortText = String(tunnel.remotePort)
            self.autoStart = tunnel.autoStart
            self.autoReconnect = tunnel.autoReconnect
            self.openActionKind = tunnel.openAction.kind
            self.openActionValue = tunnel.openAction.value
            self.note = tunnel.note
        } else {
            self.name = ""
            self.serverId = defaultServerId ?? servers.first?.id ?? ""
            self.bindAddress = defaultBindAddress
            self.localPortText = ""
            self.remoteHost = "127.0.0.1"
            self.remotePortText = "3306"
            self.autoStart = false
            self.autoReconnect = true
            self.openActionKind = .none
            self.openActionValue = ""
            self.note = ""
        }
        // 初始加载时立即做一次端口检测（不等待防抖）。
        if TunnelFormValidator.parsePort(localPortText) != nil {
            portStatus = .checking
            schedulePortCheck()
        }
    }

    deinit {
        checkTask?.cancel()
    }

    public var bindOptions: [BindAddressOption] {
        BindAddressHelper.options(interfaces: interfaces)
    }

    public var isEditing: Bool {
        originalTunnel != nil
    }

    public var canManageLoopbackRoute: Bool {
        LoopbackRouteHelper.canManage(bindAddress) &&
            !interfaces.contains { $0.address == bindAddress && $0.interfaceName != "lo0" } &&
            !availableServers.contains { $0.id == serverId && $0.host == bindAddress }
    }

    public var isNonLocalBinding: Bool {
        BindAddressHelper.isNonLocal(bindAddress)
    }

    public var parsedLocalPort: Int? {
        TunnelFormValidator.parsePort(localPortText)
    }

    public var parsedRemotePort: Int? {
        TunnelFormValidator.parsePort(remotePortText)
    }

    /// 刷新网卡列表（F-T4）。
    public func refreshInterfaces() {
        interfaces = PortChecker.enumerateInterfaces()
    }

    /// 基础字段校验错误键（由 UI 本地化）。
    public var validationErrorKeys: [String] {
        TunnelFormValidator.baseValidationErrors(
            name: name,
            serverId: serverId,
            availableServers: availableServers,
            remoteHost: remoteHost,
            remotePortText: remotePortText
        )
    }

    /// 是否允许保存：基础字段合法、端口检测通过（被占用/特权端口需勾选「仍然保存」）。
    public var canSave: Bool {
        guard validationErrorKeys.isEmpty, parsedLocalPort != nil else { return false }
        guard !manageLoopbackRoute || canManageLoopbackRoute else { return false }
        return portStatus.allowsSaving(forceSave: forceSaveWhileBusy)
    }

    public var showForceSaveOption: Bool {
        portStatus.isOverridable
    }

    public var connectionAddressText: String {
        let raw = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let host: String
        switch raw {
        case "0.0.0.0", "":
            host = "127.0.0.1"
        case "::":
            host = "[::1]"
        default:
            host = raw.contains(":") ? "[\(raw)]" : raw
        }
        let port = parsedLocalPort.map(String.init) ?? localPortText
        return "\(host):\(port)"
    }

    // MARK: - 实时端口检测（300ms 防抖）

    public func schedulePortCheck() {
        checkTask?.cancel()
        generation += 1
        let currentGeneration = generation

        let trimmedPort = localPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPort.isEmpty else {
            portStatus = .idle
            return
        }
        guard let port = TunnelFormValidator.parsePort(trimmedPort) else {
            portStatus = .invalid("端口需为 1-65535 的整数")
            return
        }

        portStatus = .checking
        let address = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let tunnels = existingTunnels
        let excludingID = editingTunnelID
        let checker = self.checker
        let ownRunningPID = self.ownRunningPID
        let manage = manageLoopbackRoute && canManageLoopbackRoute
        let delay = debounceNanoseconds

        checkTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            if Task.isCancelled { return }
            let status = await Task.detached(priority: .userInitiated) {
                TunnelFormValidator.checkPort(
                    address: address,
                    port: port,
                    existingTunnels: tunnels,
                    excludingID: excludingID,
                    checker: checker,
                    ownRunningPID: ownRunningPID,
                    manageLoopbackRoute: manage
                )
            }.value
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.generation == currentGeneration else { return }
                // 若字段又变化过，generation 已变化，丢弃过期结果。
                self.portStatus = status
            }
        }
    }

    /// 立即重新检测（保存前防竞态校验 F-T5，也用于测试/截图等待结果）。
    @discardableResult
    public func validateImmediately() async -> PortFieldStatus {
        checkTask?.cancel()
        generation += 1
        let currentGeneration = generation

        let trimmedPort = localPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPort.isEmpty else {
            portStatus = .idle
            return .idle
        }
        guard let port = TunnelFormValidator.parsePort(trimmedPort) else {
            portStatus = .invalid("端口需为 1-65535 的整数")
            return portStatus
        }

        portStatus = .checking
        let address = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let tunnels = existingTunnels
        let excludingID = editingTunnelID
        let checker = self.checker
        let ownRunningPID = self.ownRunningPID
        let manage = manageLoopbackRoute && canManageLoopbackRoute
        let status = await Task.detached(priority: .userInitiated) {
            TunnelFormValidator.checkPort(
                address: address,
                port: port,
                existingTunnels: tunnels,
                excludingID: excludingID,
                checker: checker,
                ownRunningPID: ownRunningPID,
                manageLoopbackRoute: manage
            )
        }.value
        if generation == currentGeneration {
            portStatus = status
        }
        return status
    }

    /// 建议可用端口并立即检测（F-T2）。
    @discardableResult
    public func suggestAvailablePortAndCheck() async -> Int? {
        let address = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = parsedLocalPort
        let tunnels = existingTunnels
        let excludingID = editingTunnelID
        let checker = self.checker
        let suggestion = await Task.detached(priority: .userInitiated) {
            TunnelFormValidator.suggestAvailablePort(
                near: current,
                address: address,
                existingTunnels: tunnels,
                excludingID: excludingID,
                checker: checker
            )
        }.value
        if let suggestion {
            localPortText = String(suggestion)
            forceSaveWhileBusy = false
            await validateImmediately()
        }
        return suggestion
    }

    // MARK: - 生成模型

    /// 生成待保存的 Tunnel；字段不合法时返回 nil。
    public func makeTunnel() -> Tunnel? {
        guard let localPort = parsedLocalPort, let remotePort = parsedRemotePort else {
            return nil
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let trimmedRemoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRemoteHost.isEmpty else { return nil }
        let trimmedBind = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBind.isEmpty else { return nil }
        let base = originalTunnel
        let id = base?.id ?? UUID().uuidString
        return Tunnel(
            id: id,
            serverId: serverId,
            name: trimmedName,
            type: base?.type ?? .local,
            bindAddress: trimmedBind,
            localPort: localPort,
            remoteHost: trimmedRemoteHost,
            remotePort: remotePort,
            autoStart: autoStart,
            autoReconnect: autoReconnect,
            manageLoopbackRoute: manageLoopbackRoute && canManageLoopbackRoute,
            openAction: OpenAction(
                kind: openActionKind,
                value: openActionKind == .none ? "" : openActionValue.trimmingCharacters(in: .whitespacesAndNewlines)
            ),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
