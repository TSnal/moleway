import Foundation
import Network

/// 立即重连的触发来源。
public enum ReconnectTriggerReason: String, Equatable, Sendable {
    /// 网络从不可用恢复为可用。
    case networkRecovery
    /// 系统睡眠唤醒。
    case wake
}

/// 重连触发器接口，便于测试注入桩。
public protocol ReconnectTriggerMonitoring: AnyObject, Sendable {
    /// 开始监听；回调可能在后台队列触发。
    func start(onTrigger: @escaping @Sendable (ReconnectTriggerReason) -> Void)
    /// 停止监听并释放系统资源。
    func stop()
}

/// 默认实现：使用 `Network.NWPathMonitor` 监听网络恢复为 `.satisfied` 的边沿并触发回调。
/// 初始状态（第一次回调）不会触发，只有从不可用变为可用时才触发。
public final class ReconnectTriggerMonitor: ReconnectTriggerMonitoring, @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var callback: (@Sendable (ReconnectTriggerReason) -> Void)?
    private var lastSatisfied: Bool?
    private var started = false

    /// 创建网络路径监听器。
    /// - Parameter queue: NWPathMonitor 回调队列。
    public init(queue: DispatchQueue = DispatchQueue(label: "com.moleway.reconnect-monitor")) {
        self.monitor = NWPathMonitor()
        self.queue = queue
    }

    deinit {
        monitor.cancel()
    }

    public func start(onTrigger: @escaping @Sendable (ReconnectTriggerReason) -> Void) {
        lock.lock()
        callback = onTrigger
        if started {
            lock.unlock()
            return
        }
        started = true
        lastSatisfied = nil
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            self?.processPathUpdate(satisfied: path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let shouldCancel = started
        started = false
        callback = nil
        lastSatisfied = nil
        lock.unlock()
        if shouldCancel {
            monitor.cancel()
        }
    }

    /// 仅设置回调用于边沿逻辑单元测试，不启动真实 NWPathMonitor。
    func startWithoutPathMonitorForTesting(
        onTrigger: @escaping @Sendable (ReconnectTriggerReason) -> Void
    ) {
        lock.lock()
        callback = onTrigger
        started = true
        lastSatisfied = nil
        lock.unlock()
    }

    /// 处理一次网络状态快照；供 NWPathMonitor 回调与单元测试验证边沿逻辑。
    func processPathUpdate(satisfied: Bool) {
        lock.lock()
        let previous = lastSatisfied
        lastSatisfied = satisfied
        let currentCallback = callback
        lock.unlock()

        if previous == false && satisfied {
            currentCallback?(.networkRecovery)
        }
    }
}
