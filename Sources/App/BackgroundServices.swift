import Foundation
import UserNotifications

/// Local notifications: the app registers with `UNUserNotificationCenter` at launch and posts a notification when a
/// background process reports in — a guest that started or stopped, the local bot coming up, a certificate close to
/// expiry. Guest apps inherit the app's notification permission, so their own alerts are presented by the same
/// registration.
enum BackgroundServices {
    /// Category of the Cellular Refresh triggers (`TurnOffData` / `TurnOnData`): shown as a banner even while
    /// SideBot is in the foreground, because the user's Shortcuts automation only fires when the
    /// notification is actually delivered.
    static let cellTriggerCategory = "sidebot.celltrigger"
    static let statusCategory = "sidebot.status"

    static func register() {
        let center = UNUserNotificationCenter.current()
        center.delegate = SideBotNotificationPresenter.shared
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let category = UNNotificationCategory(identifier: statusCategory,
                                                  actions: [],
                                                  intentIdentifiers: [],
                                                  options: [])
            let trigger = UNNotificationCategory(identifier: cellTriggerCategory,
                                                 actions: [],
                                                 intentIdentifiers: [],
                                                 options: [])
            center.setNotificationCategories([category, trigger])
        }
    }

    /// Posts a local notification. Silent by default: the background keep-alive does not buzz for routine changes.
    static func notify(title: String, body: String, sound: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = statusCategory
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}

/// Presents the Cellular Refresh trigger notifications as banners while SideBot is in the foreground (the
/// install runs with the app open, and iOS suppresses foreground notifications unless a delegate says
/// otherwise). Every other notification keeps the old silent behaviour.
final class SideBotNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SideBotNotificationPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        if content.categoryIdentifier == BackgroundServices.cellTriggerCategory
            || content.userInfo["sidebot.cell_trigger"] != nil {
            completionHandler([.banner, .list, .sound])
        } else {
            completionHandler([])
        }
    }
}
