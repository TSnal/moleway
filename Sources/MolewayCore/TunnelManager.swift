import Foundation

/// 隧道生命周期状态。
public enum TunnelState: Equatable, Sendable {
    case stopped
    case checking
    case connecting
    case running
    case reconnecting(attempt: Int, nextRetryDelay: TimeInterval)
    case portBusy(pid: Int32?, name: String?)
    case authFailed(String)
    case failed(String)

    /// 是否处于一个仍在推进/活动的状态。
    public var isActive: Bool {
        switch self {
        case .checking, .connecting, .running, .reconnecting:
            return true
        case .stopped, .portBusy, .authFailed, .failed:
            return false
        }
    }
}

/// 单条隧道的状态机：端口检测、启动 ssh、运行确认、断线指数退避重连。
public final class TunnelManager: @unchecked Sendable {
    public let tunnel: Tunnel
    public let server: Server
    public let jumpHosts: [Server]

    private let portChecker: any PortChecking
    private let runner: TunnelRunner
    private let startupTimeout: TimeInterval
    private let pollInterval: TimeInterval
    private let reconnectBaseDelay: TimeInterval
    private let reconnectMaxDelay: TimeInterval
    private let maxReconnectAttempts: Int?
    private let askpassConfiguration: AskpassConfiguration?
    private let runDirectory: URL?
    private let routes: LoopbackRouteCoordinator?
    private let onRouteChange: LoopbackRouteCoordinator.Handler?
    private var routePreparation: DispatchWorkItem?
    private var routeSubscription: UUID?

    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var _state: TunnelState = .stopped
    private var _failedIsRecoverable = false
    private var _currentProcessIdentifier: Int32?
    private var _handler: ((TunnelState) -> Void)?
    private var _logHandler: ((String) -> Void)?
    private var continuations: [UUID: AsyncStream<TunnelState>.Continuation] = [:]

    // 以下状态只在 queue 上读写。
    private var activeToken: UUID?
    private var pendingRetryToken: UUID?
    private var process: RunningSSHProcess?
    private var askpassServer: AskpassServer?
    private var retryWork: DispatchWorkItem?
    private var pollWork: DispatchWorkItem?
    private var reconnectAttempt = 0

    /// 创建状态机。
    /// - Parameters:
    ///   - tunnel: 目标隧道。
    ///   - server: 隧道所属服务器。
    ///   - jumpHosts: 已解析的 `-J` 跳板机链（最外层在前）。
    ///   - sshPath: ssh 可执行文件路径，可注入假 ssh 脚本用于测试。
    ///   - portChecker: 端口检测器。
    ///   - startupTimeout: 启动后等待本地端口进入 LISTEN 的超时。
    ///   - pollInterval: 轮询本地端口的间隔。
    ///   - reconnectBaseDelay: 指数退避初始间隔（默认 2s）。
    ///   - reconnectMaxDelay: 指数退避上限（默认 60s）。
    ///   - maxReconnectAttempts: 最大重连次数，nil 表示无限。
    ///   - askpassConfiguration: askpass 服务端配置；nil 时 ssh 不注入 askpass 环境（保持原有行为）。
    ///   - onStateChange: 状态变化回调。
    ///   - onLog: ssh stderr 日志回调。
    ///   - runDirectory: 进程记录目录（`<dataDir>/run`）；nil 时不写 pid 记录（保持原有测试行为）。
    public init(
        tunnel: Tunnel,
        server: Server,
        jumpHosts: [Server] = [],
        sshPath: String = "/usr/bin/ssh",
        portChecker: any PortChecking = PortChecker(),
        startupTimeout: TimeInterval = 10,
        pollInterval: TimeInterval = 0.1,
        reconnectBaseDelay: TimeInterval = 2,
        reconnectMaxDelay: TimeInterval = 60,
        maxReconnectAttempts: Int? = nil,
        askpassConfiguration: AskpassConfiguration? = nil,
        onStateChange: ((TunnelState) -> Void)? = nil,
        onLog: ((String) -> Void)? = nil,
        runDirectory: URL? = nil,
        routes: LoopbackRouteCoordinator? = nil,
        onRouteChange: LoopbackRouteCoordinator.Handler? = nil
    ) {
        self.tunnel = tunnel
        self.server = server
        self.jumpHosts = jumpHosts
        self.portChecker = portChecker
        self.runner = TunnelRunner(sshPath: sshPath)
        self.startupTimeout = startupTimeout
        self.pollInterval = pollInterval
        self.reconnectBaseDelay = reconnectBaseDelay
        self.reconnectMaxDelay = reconnectMaxDelay
        self.maxReconnectAttempts = maxReconnectAttempts
        self.askpassConfiguration = askpassConfiguration
        self.runDirectory = runDirectory
        self.routes = tunnel.manageLoopbackRoute ? (routes ?? LoopbackRouteCoordinator()) : nil
        self.onRouteChange = onRouteChange
        self._handler = onStateChange
        self._logHandler = onLog
        self.queue = DispatchQueue(label: "com.moleway.tunnel.\(tunnel.id)")
    }

    deinit {
        cancelRouteWork()
        retryWork?.cancel()
        pollWork?.cancel()
        process?.terminate(wait: 0.5)
        updateProcessIdentifier(nil)
        removeProcessRecord()
        askpassServer?.stop()
    }

    // MARK: - 状态读取与发布

    /// 当前状态（线程安全）。
    public var state: TunnelState {
        stateLock.lock()
        let value = _state
        stateLock.unlock()
        return value
    }

    /// 正在运行的 ssh 子进程 PID（线程安全）；未运行时为 nil。
    public var currentProcessIdentifier: Int32? {
        stateLock.lock()
        let value = _currentProcessIdentifier
        stateLock.unlock()
        return value
    }

    private func updateProcessIdentifier(_ pid: Int32?) {
        stateLock.lock()
        _currentProcessIdentifier = pid
        stateLock.unlock()
    }

    /// 状态变化回调（线程安全）。
    public var onStateChange: ((TunnelState) -> Void)? {
        get {
            stateLock.lock()
            let value = _handler
            stateLock.unlock()
            return value
        }
        set {
            stateLock.lock()
            _handler = newValue
            stateLock.unlock()
        }
    }

    /// ssh stderr 实时日志回调（线程安全）。
    public var onLog: ((String) -> Void)? {
        get {
            stateLock.lock()
            let value = _logHandler
            stateLock.unlock()
            return value
        }
        set {
            stateLock.lock()
            _logHandler = newValue
            stateLock.unlock()
        }
    }

    private func emitLog(_ chunk: String) {
        onLog?(chunk)
    }

    /// 订阅状态流：立即产生当前状态，之后每次变化推送新状态。
    public func states(
        bufferingPolicy: AsyncStream<TunnelState>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<TunnelState> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            stateLock.lock()
            let current = _state
            continuations[id] = continuation
            continuation.yield(current)
            stateLock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.removeContinuation(id)
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        stateLock.lock()
        continuations.removeValue(forKey: id)
        stateLock.unlock()
    }

    private func setState(_ newState: TunnelState, failedIsRecoverable: Bool? = nil) {
        stateLock.lock()
        if let failedIsRecoverable {
            _failedIsRecoverable = failedIsRecoverable
        } else if case .failed = newState {
            // 调用方负责给出 failed 是否可恢复。
        } else {
            _failedIsRecoverable = false
        }
        if _state == newState {
            stateLock.unlock()
            return
        }
        _state = newState
        let callbacks = Array(continuations.values)
        let handler = _handler
        stateLock.unlock()

        for continuation in callbacks {
            continuation.yield(newState)
        }
        handler?(newState)
    }

    // MARK: - 对外控制

    /// 手动启动隧道。若已处于活动状态则忽略。
    public func start(allowRoutePrompt: Bool = true) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.state.isActive {
                return
            }
            self.beginManualStart(allowRoutePrompt: allowRoutePrompt)
        }
    }

    /// 停止隧道，终止 ssh 进程并取消重连。任何状态下都回到 stopped。
    /// - Parameter completion: 停止完成后的回调（在隧道队列上执行）。
    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.activeToken = nil
            self.cancelRouteWork()
            self.pendingRetryToken = nil
            self.retryWork?.cancel()
            self.retryWork = nil
            self.pollWork?.cancel()
            self.pollWork = nil
            self.reconnectAttempt = 0

            let currentProcess = self.process
            self.process = nil
            currentProcess?.terminate(wait: 2.0)
            self.updateProcessIdentifier(nil)
            self.removeProcessRecord()
            self.askpassServer?.stop()
            self.askpassServer = nil
            self.setState(.stopped)
            completion?()
        }
    }

    /// 立即触发一次重连尝试（用于网络恢复/系统唤醒）。
    ///
    /// 仅当当前处于 `.reconnecting` 或可恢复的 `.failed`（且 `tunnel.autoReconnect == true`）时生效；
    /// `.portBusy`、`.authFailed`、主机密钥变更与找不到 ssh 等不可恢复失败不会触发。
    /// - Returns: 是否满足触发条件并已安排立即重连。
    @discardableResult
    public func reconnectNow() -> Bool {
        stateLock.lock()
        let current = _state
        let failedRecoverable = _failedIsRecoverable
        stateLock.unlock()

        let eligible: Bool
        switch current {
        case .reconnecting:
            eligible = tunnel.autoReconnect
        case .failed:
            eligible = tunnel.autoReconnect && failedRecoverable
        default:
            eligible = false
        }
        guard eligible else { return false }

        queue.async { [weak self] in
            self?.performImmediateReconnect()
        }
        return true
    }

    /// 第 attempt 次重连（从 1 开始）的等待时长：base * 2^(attempt-1)，封顶 maxDelay。
    public static func retryDelay(
        attempt: Int,
        base: TimeInterval = 2,
        maxDelay: TimeInterval = 60
    ) -> TimeInterval {
        let exponent = max(0, attempt - 1)
        let raw = base * pow(2, Double(exponent))
        return min(raw, maxDelay)
    }

    // MARK: - 状态机内部流程（均在 queue 上执行）

    private func beginManualStart(allowRoutePrompt: Bool) {
        retryWork?.cancel()
        retryWork = nil
        pendingRetryToken = nil
        pollWork?.cancel()
        pollWork = nil
        if let existing = process {
            process = nil
            existing.terminate(wait: 1.0)
            updateProcessIdentifier(nil)
            removeProcessRecord()
        }
        reconnectAttempt = 0

        let token = UUID()
        activeToken = token
        setState(.checking)
        prepareBinding(token: token, allowPrompt: allowRoutePrompt, retry: false)
    }

    private func cancelRouteWork() {
        routePreparation?.cancel()
        routePreparation = nil
        if let token = routeSubscription {
            routes?.unwatch(tunnel.bindAddress, token: token)
            routeSubscription = nil
        }
    }

    private func prepareBinding(token: UUID, allowPrompt: Bool, retry: Bool) {
        guard let routes else {
            performPortCheck(token: token)
            return
        }
        let ip = tunnel.bindAddress
        guard LoopbackRouteHelper.canManage(ip), tunnel.type == .local,
              (1...65535).contains(tunnel.localPort),
              !([server] + jumpHosts).contains(where: { $0.host == ip }) else {
            activeToken = nil
            setState(.failed("无法为该绑定地址自动配置 lo0，请检查地址及 SSH 主机。"), failedIsRecoverable: false)
            return
        }
        if retry { setState(.checking) }
        routePreparation = routes.prepare(ip, allowPrompt: allowPrompt) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.activeToken == token else { return }
                self.routePreparation = nil
                self.onRouteChange?(result)
                if case let .assignedElsewhere(interface) = result.status {
                    self.activeToken = nil
                    self.setState(.failed("\(ip) 已由 \(interface) 使用，已暂停 lo0 配置。"), failedIsRecoverable: false)
                } else if result.status.needsRepair {
                    self.activeToken = nil
                    let reason = "无法配置 \(ip) 的 lo0 别名或主机路由，请手动启动并允许管理员授权。"
                    if retry {
                        self.scheduleReconnect(lastError: .connectionFailed(reason))
                    } else {
                        self.setState(.failed(reason), failedIsRecoverable: false)
                    }
                } else {
                    self.performPortCheck(token: token)
                }
            }
        }
    }

    private func performPortCheck(token: UUID) {
        guard activeToken == token else { return }
        let result = portChecker.check(address: tunnel.bindAddress, port: tunnel.localPort)
        guard activeToken == token else { return }

        switch result {
        case .available:
            startConnecting(token: token)
        case let .inUse(pid, name):
            finishTerminal(.portBusy(pid: pid, name: name), token: token)
        case .privileged:
            finishTerminal(
                .failed("本地端口 \(tunnel.localPort) 为特权端口(<1024)，需要管理员权限"),
                token: token
            )
        case .addressUnavailable:
            finishTerminal(.failed("绑定地址无效: 地址不在本机网卡上: \(tunnel.bindAddress)"), token: token)
        case let .invalidAddress(message):
            finishTerminal(.failed("绑定地址无效: \(message)"), token: token)
        }
    }

    private func startConnecting(token: UUID) {
        guard activeToken == token else {
            return
        }
        setState(.connecting)

        let arguments: [String]
        do {
            arguments = try SSHArguments.build(
                tunnel: tunnel,
                server: server,
                jumpHosts: jumpHosts
            )
        } catch {
            activeToken = nil
            setState(.failed(error.localizedDescription), failedIsRecoverable: tunnel.autoReconnect)
            return
        }

        var environment: [String: String]?
        if let askpassConfiguration {
            do {
                let askpass = try AskpassServer(server: server, configuration: askpassConfiguration)
                askpassServer?.stop()
                askpassServer = askpass
                environment = askpass.environment
            } catch {
                activeToken = nil
                setState(.failed("无法创建 askpass 通道: \(error.localizedDescription)"), failedIsRecoverable: tunnel.autoReconnect)
                return
            }
        }

        do {
            let running = try runner.start(
                arguments: arguments,
                environment: environment,
                onStderrChunk: { [weak self] chunk in
                    self?.emitLog(chunk)
                },
                onStderr: nil,
                onExit: { [weak self] status, error in
                    guard let self else { return }
                    self.queue.async {
                        self.handleProcessExit(token: token, status: status, error: error)
                    }
                }
            )
            guard activeToken == token else {
                running.terminate(wait: 1.0)
                askpassServer?.stop()
                askpassServer = nil
                return
            }
            process = running
            updateProcessIdentifier(running.processIdentifier)
            writeProcessRecord(for: running)
            schedulePortPoll(token: token, deadline: Date().addingTimeInterval(startupTimeout))
        } catch let error as SSHError {
            handleAttemptFailure(error: error, allowReconnect: shouldReconnect(for: error))
        } catch {
            handleAttemptFailure(
                error: .launchFailed(error.localizedDescription),
                allowReconnect: false
            )
        }
    }

    private func schedulePortPoll(token: UUID, deadline: Date) {
        let work = DispatchWorkItem { [weak self] in
            self?.pollLocalPort(token: token, deadline: deadline)
        }
        pollWork = work
        queue.asyncAfter(deadline: .now() + pollInterval, execute: work)
    }

    private func pollLocalPort(token: UUID, deadline: Date) {
        guard activeToken == token, let running = process else { return }

        if !running.isRunning {
            // 等 exit 回调统一处理分类与重连。
            return
        }

        if portChecker.isListening(address: tunnel.bindAddress, port: tunnel.localPort, timeout: 0.2) {
            pollWork = nil
            reconnectAttempt = 0
            setState(.running)
            if let routes {
                routeSubscription = token
                routes.watch(tunnel.bindAddress, token: token) { [weak self] result in
                    guard let self else { return }
                    self.queue.async {
                        guard self.activeToken == token, self.state == .running else { return }
                        self.onRouteChange?(result)
                    }
                }
            }
            return
        }

        if Date() >= deadline {
            activeToken = nil
            pollWork?.cancel()
            pollWork = nil
            let timedOutProcess = process
            process = nil
            timedOutProcess?.terminate(wait: 1.0)
            updateProcessIdentifier(nil)
            removeProcessRecord()
            stopAskpassServer()
            handleAttemptFailure(
                error: .timeout("等待本地端口 \(tunnel.bindAddress):\(tunnel.localPort) 进入 LISTEN 超时"),
                allowReconnect: tunnel.autoReconnect
            )
            return
        }

        schedulePortPoll(token: token, deadline: deadline)
    }

    private func handleProcessExit(token: UUID, status: Int32, error: SSHError?) {
        guard activeToken == token else {
            return
        }
        activeToken = nil
        cancelRouteWork()
        pollWork?.cancel()
        pollWork = nil
        process = nil
        updateProcessIdentifier(nil)
        removeProcessRecord()
        stopAskpassServer()

        let failure = error ?? .unknown("ssh 进程退出(状态码 \(status))")
        handleAttemptFailure(error: failure, allowReconnect: shouldReconnect(for: failure))
    }

    private func shouldReconnect(for error: SSHError) -> Bool {
        guard tunnel.autoReconnect else { return false }
        switch error {
        case .portBusy, .authFailed, .hostKeyFailed, .executableNotFound:
            return false
        case .timeout, .connectionFailed, .launchFailed, .unknown:
            return true
        }
    }

    /// 处理一次尝试失败：先清理进程/轮询，再决定进入终态或安排指数退避重连。
    private func handleAttemptFailure(error: SSHError, allowReconnect: Bool) {
        activeToken = nil
        pollWork?.cancel()
        pollWork = nil
        if let running = process {
            process = nil
            running.terminate(wait: 1.0)
            updateProcessIdentifier(nil)
            removeProcessRecord()
        }
        stopAskpassServer()

        switch error {
        case .portBusy:
            // ssh 报本地端口占用时再尝试补全占用者信息（展示用）。
            let occupant = portChecker.lookupOccupant(port: tunnel.localPort)
            setState(.portBusy(pid: occupant?.pid, name: occupant?.name))
            return
        case let .authFailed(detail):
            setState(.authFailed(detail))
            return
        case .hostKeyFailed, .executableNotFound:
            setState(.failed(error.userMessage), failedIsRecoverable: false)
            return
        default:
            break
        }

        if allowReconnect {
            scheduleReconnect(lastError: error)
        } else {
            setState(.failed(error.userMessage), failedIsRecoverable: tunnel.autoReconnect)
        }
    }

    private func scheduleReconnect(lastError: SSHError) {
        if let maxAttempts = maxReconnectAttempts, reconnectAttempt >= maxAttempts {
            setState(
                .failed("重连 \(maxAttempts) 次失败: \(lastError.userMessage)"),
                failedIsRecoverable: tunnel.autoReconnect
            )
            return
        }

        reconnectAttempt += 1
        let delay = Self.retryDelay(
            attempt: reconnectAttempt,
            base: reconnectBaseDelay,
            maxDelay: reconnectMaxDelay
        )
        setState(.reconnecting(attempt: reconnectAttempt, nextRetryDelay: delay))

        let retryToken = UUID()
        pendingRetryToken = retryToken
        let work = DispatchWorkItem { [weak self] in
            self?.fireRetry(token: retryToken)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fireRetry(token: UUID) {
        guard pendingRetryToken == token else { return }
        pendingRetryToken = nil
        retryWork = nil

        let attemptToken = UUID()
        activeToken = attemptToken
        // 使用新 token，避免上一次异步路由准备的结果启动过期连接。
        prepareBinding(token: attemptToken, allowPrompt: false, retry: true)
    }

    private func finishTerminal(_ terminalState: TunnelState, token: UUID) {
        guard activeToken == token else { return }
        activeToken = nil
        pollWork?.cancel()
        pollWork = nil
        if let running = process {
            process = nil
            running.terminate(wait: 1.0)
            updateProcessIdentifier(nil)
            removeProcessRecord()
        }
        stopAskpassServer()
        if case .failed = terminalState {
            setState(terminalState, failedIsRecoverable: tunnel.autoReconnect)
        } else {
            setState(terminalState)
        }
    }

    private func performImmediateReconnect() {
        switch state {
        case .reconnecting:
            guard tunnel.autoReconnect, let token = pendingRetryToken else { return }
            retryWork?.cancel()
            retryWork = nil
            fireRetry(token: token)
        case .failed:
            stateLock.lock()
            let recoverable = _failedIsRecoverable
            stateLock.unlock()
            guard tunnel.autoReconnect, recoverable else { return }
            retryWork?.cancel()
            retryWork = nil
            pendingRetryToken = nil
            pollWork?.cancel()
            pollWork = nil
            if let existing = process {
                process = nil
                existing.terminate(wait: 1.0)
                updateProcessIdentifier(nil)
                removeProcessRecord()
            }
            reconnectAttempt = 0
            let attemptToken = UUID()
            activeToken = attemptToken
            prepareBinding(token: attemptToken, allowPrompt: false, retry: true)
        default:
            break
        }
    }

    private func writeProcessRecord(for running: RunningSSHProcess) {
        guard let runDirectory else { return }
        let record = OrphanProcessRecord(
            pid: running.processIdentifier,
            executablePath: runner.sshPath,
            bindAddress: tunnel.bindAddress,
            localPort: tunnel.localPort,
            tunnelID: tunnel.id
        )
        try? OrphanProcessReaper.writeRecord(record, runDirectory: runDirectory, tunnelID: tunnel.id)
    }

    private func removeProcessRecord() {
        guard let runDirectory else { return }
        OrphanProcessReaper.removeRecord(runDirectory: runDirectory, tunnelID: tunnel.id)
    }

    private func stopAskpassServer() {
        askpassServer?.stop()
        askpassServer = nil
    }
}
