import Foundation
import UserNotifications
import ServiceManagement
import MolewayAppCore

/// 系统通知封装（UserNotifications）；未打包/未授权时安全跳过。
final class NotificationService: @unchecked Sendable {
    static let shared = NotificationService()

    private init() {}

    private var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    func authorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        guard isAvailable else {
            completion(.denied)
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                completion(settings.authorizationStatus)
            }
        }
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        guard isAvailable else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                completion(granted)
            }
        }
    }

    func post(_ notification: AppNotification) {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                return
            }
            let content = UNMutableNotificationContent()
            switch notification.kind {
            case .portBusy:
                content.title = L10n.t("notification.portBusy.title")
                content.body = L10n.f("notification.portBusy.body", notification.tunnelName, notification.detail)
            case .disconnect:
                content.title = L10n.t("notification.disconnect.title")
                content.body = L10n.f("notification.disconnect.body", notification.tunnelName)
            case .reconnectSuccess:
                content.title = L10n.t("notification.reconnect.title")
                content.body = L10n.f("notification.reconnect.body", notification.tunnelName)
            case .authFailed:
                content.title = L10n.t("notification.authFailed.title")
                content.body = L10n.f("notification.authFailed.body", notification.tunnelName, notification.detail)
            }
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            center.add(request)
        }
    }
}

/// 开机自启（SMAppService）封装。
enum LaunchAtLoginService {
    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }
}
