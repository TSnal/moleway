import AppKit

/// Finder 通常直接发送 reopen。另一个副本或直接执行二进制时，用锁持有者的 PID 定向唤回。
@MainActor
final class InstanceActivation: NSObject {
    private static let receiver = InstanceActivation()
    private static let center = DistributedNotificationCenter.default()
    private var acknowledged = false

    private static func requestName(_ pid: Int32) -> Notification.Name {
        Notification.Name("com.fushan.moleway.open.\(pid)")
    }

    static func listen() {
        center.addObserver(receiver, selector: #selector(receive(_:)), name: requestName(getpid()),
                           object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func receive(_ note: Notification) {
        guard let token = note.object as? String, UUID(uuidString: token) != nil else { return }
        AppRuntime.shared.openMainWindow()
        Self.center.postNotificationName(Self.replyName(token), object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func replyName(_ token: String) -> Notification.Name {
        Notification.Name("com.fushan.moleway.opened.\(token)")
    }

    @objc private func acknowledge(_ note: Notification) {
        acknowledged = true
    }

    /// 短暂等候主实例确认，兼容同时双击启动的情况。旧版本不会应答，需给出明确的退出指引。
    static func requestWindow(pid: Int32) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        let token = UUID().uuidString
        let reply = replyName(token)
        let waiter = InstanceActivation()
        center.addObserver(waiter, selector: #selector(acknowledge(_:)), name: reply,
                           object: nil, suspensionBehavior: .deliverImmediately)
        defer { center.removeObserver(waiter) }
        if let owner = NSRunningApplication(processIdentifier: pid),
           owner.bundleIdentifier == Bundle.main.bundleIdentifier {
            owner.activate(options: [.activateIgnoringOtherApps])
        }
        for _ in 0..<8 {
            center.postNotificationName(requestName(pid), object: token, userInfo: nil, deliverImmediately: true)
            let deadline = Date().addingTimeInterval(0.25)
            while !waiter.acknowledged && Date() < deadline {
                RunLoop.main.run(mode: .default, before: deadline)
            }
            if waiter.acknowledged { return true }
        }
        return false
    }
}
