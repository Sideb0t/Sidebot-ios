import Foundation
import UIKit
import UserNotifications

/// The provisioning profile the app itself was signed with, read straight out of the bundle.
///
/// This is what makes the lock-screen widget and the 7-day reminder work without an App Group: the profile is a
/// file inside `SideBot.app`, so both the app and its widget extension can read `ExpirationDate` themselves.
struct ProvisioningProfile {
    var name: String
    var teamID: String
    var uuid: String
    var expiresAt: Date
    var entitlements: [String: Any]

    var daysRemaining: Int {
        Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0
    }

    /// Searches the app bundle (and then the shared documents folder) for a profile.
    static func embedded(in bundle: Bundle = .main) -> ProvisioningProfile? {
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url), let profile = parse(data) {
            return profile
        }
        for candidate in candidateFiles() {
            if let data = try? Data(contentsOf: candidate), let profile = parse(data) {
                return profile
            }
        }
        return nil
    }

    static func candidateFiles() -> [URL] {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return [documents.appendingPathComponent("embedded.mobileprovision"),
                documents.appendingPathComponent("Profiles/embedded.mobileprovision")]
    }

    /// A `.mobileprovision` is a CMS envelope whose payload is an XML plist; the plist is cut out and parsed.
    static func parse(_ data: Data) -> ProvisioningProfile? {
        var plistData: Data?
        if let start = data.range(of: Data("<?xml".utf8)),
           let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.count) {
            plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        } else if data.starts(with: Data("<?xml".utf8)) || data.starts(with: Data("bplist".utf8)) {
            plistData = data
        }
        guard let plistData,
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else { return nil }
        guard let expires = plist["ExpirationDate"] as? Date else { return nil }
        return ProvisioningProfile(name: (plist["Name"] as? String) ?? "SideBot",
                                   teamID: (plist["TeamIdentifier"] as? [String])?.first ?? "",
                                   uuid: (plist["UUID"] as? String) ?? "",
                                   expiresAt: expires,
                                   entitlements: (plist["Entitlements"] as? [String: Any]) ?? [:])
    }

    /// "7д 04:12" — the widget's seven-day line.
    var shortRemaining: String {
        let seconds = max(0, expiresAt.timeIntervalSinceNow)
        let days = Int(seconds / 86_400)
        let hours = Int(seconds.truncatingRemainder(dividingBy: 86_400) / 3600)
        return "\(days)\(L10n.t("д", "d")) \(String(format: "%02d", hours)):\(String(format: "%02d", Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)))"
    }
}

/// The reminder before a 7-day signature runs out: local notifications at seven, three and one day before the
/// profile expires, plus one on the day. Everything is scheduled from the profile in the bundle, so it keeps
/// working after a reinstall signed with the same certificate.
@MainActor
final class SideBotScheduler: ObservableObject {
    static let shared = SideBotScheduler()

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.key)
            refresh()
        }
    }
    @Published private(set) var scheduled: [Date] = []
    @Published private(set) var profile: ProvisioningProfile?

    private static let key = "sidebot.reminder.enabled"
    private let center = UNUserNotificationCenter.current()
    private let identifierPrefix = "sidebot.expiry."

    private init() {
        enabled = UserDefaults.standard.object(forKey: Self.key) as? Bool ?? true
    }

    var expiryText: String {
        guard let profile else { return L10n.t("Профіль не знайдено в бандлі", "No profile in the bundle") }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "\(formatter.string(from: profile.expiresAt)) · \(profile.shortRemaining)"
    }

    /// Called at launch: re-reads the profile and re-schedules.
    func restore() {
        profile = ProvisioningProfile.embedded()
        refresh()
    }

    func refresh() {
        profile = ProvisioningProfile.embedded() ?? profile
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        guard enabled, let profile else {
            scheduled = []
            return
        }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        let offsets = [-7, -3, -1, 0]
        var dates: [Date] = []
        for offset in offsets {
            guard let fire = Calendar.current.date(byAdding: .day, value: offset, to: profile.expiresAt),
                  fire > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = L10n.t("SideBot: підпис", "SideBot: signature")
            content.body = offset == 0
                ? L10n.t("Сьогодні спливає підпис SideBot. Перепідпишіть його, щоб контейнер працював.",
                         "SideBot's signature expires today. Re-sign it to keep the container running.")
                : L10n.t("До кінця підпису \(abs(offset)) дн. Оновіть SideBot заздалегідь.", "\(abs(offset)) day(s) left on the signature. Refresh SideBot ahead of time.", ru: "К концу подписи \(abs(offset)) дн. Обновите SideBot заранее.", de: "Bis zum Ende der Unterschrift \(abs(offset)) d. Aktualisieren Sie SideBot im Voraus.")
            content.sound = .default
            content.userInfo = ["route": "sidebot://settings"]
            let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            let request = UNNotificationRequest(identifier: identifierPrefix + "\(offset)", content: content, trigger: trigger)
            center.add(request)
            dates.append(fire)
        }
        scheduled = dates
    }

    private var identifiers: [String] {
        [-7, -3, -1, 0].map { identifierPrefix + "\($0)" }
    }
}
