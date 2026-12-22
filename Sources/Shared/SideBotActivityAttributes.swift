import ActivityKit
import Foundation

/// Shared by the app (which starts/updates it) and the widget extension (which draws it).
///
/// Three modes: while an install or an update runs the activity shows the app's name, a progress bar, the percentage
/// and the ETA; while this iPhone pairs with itself it shows the six-digit pairing code (`XXX XXX`); otherwise it
/// shows the days left on the signing certificate (or an honest expired/missing warning) and an «Оновити всі» button.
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

        /// Six digits of a Wi-Fi self-pairing run (Settings › … › Pair with SideBot), digits only; nil when no
        /// pairing is showing. Drawn formatted as `XXX XXX`.
        var pairingCode: String?

        init(status: String, detail: String, certificateDays: Int, updatedAt: Date,
             expiresAt: Date? = nil, liveText: String? = nil, livePct: Int? = nil,
             installName: String? = nil, installPct: Int? = nil, installEta: Int? = nil,
             pairingCode: String? = nil) {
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
            self.pairingCode = pairingCode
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

        /// Whether the activity is showing a pairing code.
        var isPairing: Bool {
            if let pairingCode, !pairingCode.isEmpty { return true }
            return false
        }

        /// The digits as the person types them: `123456` → `123 456`; anything else comes back unchanged.
        var formattedPairingCode: String {
            let digits = (pairingCode ?? "").filter { $0.isNumber }
            guard digits.count == 6 else { return pairingCode ?? "" }
            return "\(digits.prefix(3)) \(digits.dropFirst(3))"
        }

        /// The signature's expiry date has already passed.
        var isSignatureExpired: Bool {
            guard let expiresAt else { return false }
            return expiresAt <= Date()
        }

        /// Neither a certificate nor an expiry date is known: the activity says so instead of inventing days.
        var isSignatureMissing: Bool {
            if isSignatureExpired { return false }
            return certificateDays < 0 && expiresAt == nil
        }

        /// Days left: the stored count, or the expiry date counted from now when only the date came through.
        var effectiveCertificateDays: Int? {
            if certificateDays >= 0 { return certificateDays }
            guard let expiresAt, !isSignatureExpired else { return nil }
            return max(0, Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0)
        }
    }

    /// Fixed for the life of the activity.
    var startedAt: Date
}
