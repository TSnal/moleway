import Foundation

/// 只为显式启用的隧道维护路由。同一地址共享巡检，所有网络命令在后台串行执行。
public final class LoopbackRouteCoordinator: @unchecked Sendable {
    public struct Result: Sendable {
        public let status: LoopbackRouteStatus
        public let attemptedRepair: Bool
    }

    public typealias Handler = @Sendable (Result) -> Void
    private let helper: LoopbackRouteHelper
    private let interval: TimeInterval
    private let queue = DispatchQueue(label: "com.moleway.loopback", qos: .utility)
    // 仅在 queue 上访问。订阅使用每次连接的 token，防止旧连接取消新连接的巡检。
    private var observers: [String: [UUID: Handler]] = [:]
    private var timer: DispatchSourceTimer?
    private var retryAfter: [String: DispatchTime] = [:]

    public init(helper: LoopbackRouteHelper = LoopbackRouteHelper(), interval: TimeInterval = 3) {
        self.helper = helper
        self.interval = max(0.05, interval)
    }

    @discardableResult
    public func prepare(_ ip: String, allowPrompt: Bool, completion: @escaping Handler) -> DispatchWorkItem {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            completion(self.ensure(ip, allowPrompt: allowPrompt))
        }
        queue.async(execute: work)
        return work
    }

    public func watch(_ ip: String, token: UUID, onChange: @escaping Handler) {
        queue.async { [weak self] in
            guard let self else { return }
            self.observers[ip, default: [:]][token] = onChange
            guard self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.interval, repeating: self.interval)
            timer.setEventHandler { [weak self] in self?.poll() }
            self.timer = timer
            timer.resume()
        }
    }

    public func unwatch(_ ip: String, token: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            self.observers[ip]?[token] = nil
            if self.observers[ip]?.isEmpty == true {
                self.observers[ip] = nil
                self.retryAfter[ip] = nil
            }
            if self.observers.isEmpty {
                self.timer?.cancel()
                self.timer = nil
            }
        }
    }

    public func refresh() {
        queue.async { [weak self] in self?.poll() }
    }

    private func poll() {
        for (ip, callbacks) in observers {
            let result = ensure(ip, allowPrompt: false)
            for callback in callbacks.values { callback(result) }
        }
    }

    private func ensure(_ ip: String, allowPrompt: Bool) -> Result {
        let status = helper.managedStatus(for: ip)
        let unchanged = Result(status: status, attemptedRepair: false)
        guard status.needsRepair else {
            retryAfter[ip] = nil
            return unchanged
        }
        guard LoopbackRouteHelper.canManage(ip) else { return unchanged }
        if case .assignedElsewhere = status { return unchanged }
        if !allowPrompt, let deadline = retryAfter[ip], deadline > .now() { return unchanged }
        _ = helper.repair(ip: ip, allowPrompt: allowPrompt)
        // 命令返回成功也需核实系统实际选择的路由。
        let verified = helper.managedStatus(for: ip)
        if verified.needsRepair && observers[ip] != nil {
            retryAfter[ip] = .now() + 30
        } else {
            retryAfter[ip] = nil
        }
        return Result(status: verified, attemptedRepair: true)
    }
}
