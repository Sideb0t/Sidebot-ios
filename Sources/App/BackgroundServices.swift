import Foundation
import UserNotifications

/// Local notifications: the app registers with `UNUserNotificationCenter` at launch and posts a notification when a
/// background process reports in — a guest that started or stopped, the local bot coming up, a certificate close to
/// expiry. Guest apps inherit the app's notification permission, so their own alerts are presented by the same
/// registration.
enum BackgroundServices {
    static func register() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let category = UNNotificationCategory(identifier: "sidebot.status",
                                                  actions: [],
                                                  intentIdentifiers: [],
                                                  options: [])
            center.setNotificationCategories([category])
        }
    }

    /// Posts a local notification. Silent by default: the background keep-alive does not buzz for routine changes.
    static func notify(title: String, body: String, sound: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = "sidebot.status"
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
