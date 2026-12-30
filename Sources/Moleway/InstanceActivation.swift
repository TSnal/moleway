import AppKit
import MolewayCore

/// Finder 通常直接发送 reopen。另一个副本或直接执行二进制时，用锁持有者的 PID 定向唤回。
@MainActor
final class InstanceActivation: NSObject {
    private static let receiver = InstanceActivation()
    private static let center = DistributedNotificationCenter.default()
    private var acknowledged = false

    private static func requestName(_ pid: Int32, identity: String) -> Notification.Name {
        Notification.Name("\(identity).open.\(pid)")
    }

    static func listen() {
        for identity in [MolewayIdentity.current, MolewayIdentity.legacy] {
            center.addObserver(receiver, selector: #selector(receive(_:)),
                               name: requestName(getpid(), identity: identity),
                               object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    @objc private func receive(_ note: Notification) {
        guard let token = note.object as? String, UUID(uuidString: token) != nil else { return }
        AppRuntime.shared.openMainWindow()
        let legacy = note.name == Self.requestName(getpid(), identity: MolewayIdentity.legacy)
        let reply = Self.replyName(token, identity: legacy ? MolewayIdentity.legacy : MolewayIdentity.current)
        Self.center.postNotificationName(reply, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func replyName(_ token: String, identity: String) -> Notification.Name {
        Notification.Name("\(identity).opened.\(token)")
    }

    @objc private func acknowledge(_ note: Notification) {
        acknowledged = true
    }

    /// 短暂等候主实例确认，兼容同时双击启动的情况。旧版本不会应答，需给出明确的退出指引。
    static func requestWindow(pid: Int32) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        let token = UUID().uuidString
        let owner = NSRunningApplication(processIdentifier: pid)
        let isLegacy = owner?.bundleIdentifier == MolewayIdentity.legacy
        let identity = isLegacy ? MolewayIdentity.legacy : MolewayIdentity.current
        let reply = replyName(token, identity: identity)
        let waiter = InstanceActivation()
        center.addObserver(waiter, selector: #selector(acknowledge(_:)), name: reply,
                           object: nil, suspensionBehavior: .deliverImmediately)
        defer { center.removeObserver(waiter) }
        if let owner, isLegacy || owner.bundleIdentifier == Bundle.main.bundleIdentifier {
            owner.activate(options: [.activateIgnoringOtherApps])
        }
        for _ in 0..<8 {
            center.postNotificationName(requestName(pid, identity: identity), object: token,
                                        userInfo: nil, deliverImmediately: true)
            let deadline = Date().addingTimeInterval(0.25)
            while !waiter.acknowledged && Date() < deadline {
                RunLoop.main.run(mode: .default, before: deadline)
            }
            if waiter.acknowledged { return true }
        }
        return false
    }
}
