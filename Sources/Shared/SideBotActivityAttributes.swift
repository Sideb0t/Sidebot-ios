import ActivityKit
import Foundation

/// Shared by the app (which starts/updates it) and the widget extension (which draws it).
///
/// Two modes: while an install or an update runs the activity shows the app's name, a progress bar, the percentage
/// and the ETA; otherwise it shows the days left on the signing certificate and an «Оновити всі» button.
struct SideBotActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Short state line, e.g. "SideBot працює" / "Контейнер: Spotify".
        var status: String
        /// Second line: server address, running guest, keep-alive mode.
        var detail: String
        /// Days left on the signing certificate (-1 when unknown).
        var certificateDays: Int
        /// When this state was written.
        var updatedAt: Date

        /// The moment the 7-day signature lifts off: the Lock Screen counts down to it.
        var expiresAt: Date?
        /// Text and percentage written by the terminal's `live` command or `POST /live`.
        var liveText: String?
        var livePct: Int?

        /// Install / update progress mode (nil when nothing is being installed).
        var installName: String?
        var installPct: Int?
        /// Seconds left for the current step, when it is known.
        var installEta: Int?

        init(status: String, detail: String, certificateDays: Int, updatedAt: Date,
             expiresAt: Date? = nil, liveText: String? = nil, livePct: Int? = nil,
             installName: String? = nil, installPct: Int? = nil, installEta: Int? = nil) {
            self.status = status
            self.detail = detail
            self.certificateDays = certificateDays
            self.updatedAt = updatedAt
            self.expiresAt = expiresAt
            self.liveText = liveText
            self.livePct = livePct
            self.installName = installName
            self.installPct = installPct
            self.installEta = installEta
        }

        /// Days to the signature lift-off counted from now (nil when the expiry is unknown).
        var daysToExpiry: Int? {
            guard let expiresAt else { return nil }
            return max(0, Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0)
        }

        /// Whether the activity is in install/update progress mode.
        var isInstalling: Bool {
            if let installName, !installName.isEmpty { return true }
            return false
        }
    }

    /// Fixed for the life of the activity.
    var startedAt: Date
}
