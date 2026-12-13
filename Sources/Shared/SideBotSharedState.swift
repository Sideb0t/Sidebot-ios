import Foundation

/// State the widget shows. Written by the app, read by the widget extension.
///
/// The clean way to share it is an App Group, but an App Group is only issuable with a paid developer account and a
/// free sideloading certificate cannot carry the entitlement. So the app writes the values twice: into the group
/// suite when it exists, and into the standard defaults of its own container. The widget reads the group suite first;
/// when there is no group it shows "—" instead of inventing a number. The Live Activity (ActivityKit) needs no
/// entitlement and always shows the live values.
enum SideBotSharedState {
    static let groupIdentifier = "group.com.sidebot.ios"

    enum Key {
        static let certificateDays = "sb.certificateDays"
        static let keepAliveMode = "sb.keepAliveMode"
        static let status = "sb.status"
        static let detail = "sb.detail"
        static let updatedAt = "sb.updatedAt"
        static let expiresAt = "sb.expiresAt"
        static let apps = "sb.appCount"
    }

    static var defaults: UserDefaults {
        UserDefaults(suiteName: groupIdentifier) ?? .standard
    }

    static func write(certificateDays: Int, mode: KeepAliveMode, status: String, detail: String, apps: Int,
                      expiresAt: Date? = nil) {
        for store in [UserDefaults(suiteName: groupIdentifier), .standard] {
            guard let store else { continue }
            store.set(certificateDays, forKey: Key.certificateDays)
            store.set(mode.rawValue, forKey: Key.keepAliveMode)
            store.set(status, forKey: Key.status)
            store.set(detail, forKey: Key.detail)
            store.set(apps, forKey: Key.apps)
            store.set(Date(), forKey: Key.updatedAt)
            if let expiresAt { store.set(expiresAt, forKey: Key.expiresAt) }
        }
    }

    /// Values for the widget. `certificateDays` is -1 when nothing has been shared.
    struct Snapshot {
        var certificateDays: Int
        var mode: String
        var status: String
        var detail: String
        var appCount: Int
        var updatedAt: Date?
        var expiresAt: Date?

        var modeTitle: String {
            (KeepAliveMode(rawValue: mode) ?? .off).title
        }

        static var empty: Snapshot {
            Snapshot(certificateDays: -1, mode: KeepAliveMode.off.rawValue,
                     status: "SideBot", detail: "", appCount: 0, updatedAt: nil, expiresAt: nil)
        }

        /// The HH:mm shown under the days: the certificate's expiry time when known, else the last refresh.
        var clock: String? {
            guard let date = expiresAt ?? updatedAt else { return nil }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            return formatter.string(from: date)
        }
    }

    static func read() -> Snapshot {
        let group = UserDefaults(suiteName: groupIdentifier)
        guard let store = group, store.object(forKey: Key.updatedAt) != nil else {
            // Nothing shared yet (no App Group, or the app has not run): say so instead of guessing.
            return .empty
        }
        return Snapshot(certificateDays: store.integer(forKey: Key.certificateDays),
                        mode: store.string(forKey: Key.keepAliveMode) ?? KeepAliveMode.off.rawValue,
                        status: store.string(forKey: Key.status) ?? "SideBot",
                        detail: store.string(forKey: Key.detail) ?? "",
                        appCount: store.integer(forKey: Key.apps),
                        updatedAt: store.object(forKey: Key.updatedAt) as? Date,
                        expiresAt: store.object(forKey: Key.expiresAt) as? Date)
    }
}
