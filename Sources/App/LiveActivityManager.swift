import ActivityKit
import Foundation
import UIKit

/// The Live Activity / Dynamic Island that shows SideBot's state on the Lock Screen and in the Dynamic Island.
///
/// Three modes:
/// - **Installing / updating** — the app's name, a progress bar, the percentage and the ETA (`64% · ~42 с`);
/// - **Pairing** — the six-digit code of a Wi-Fi self-pairing run (`XXX XXX`), cleared when the run ends;
/// - **Idle** — how many days the signing certificate has left (`6 дн.`), an honest expired/missing warning, and an
///   «Оновити всі» button that runs `refresh_all` through `RefreshAllFromActivityIntent`.
///
/// Off by default; the Settings switch and `sidebot://keep-alive`/Shortcuts can start or stop it.
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private static let enabledKey = "liveActivityEnabled"
    private var activity: Activity<SideBotActivityAttributes>?

    private init() {}

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    var isSupported: Bool {
        if #available(iOS 16.2, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        return false
    }

    /// Starts (or updates) the activity with the idle state (server, guest, certificate days). The install fields
    /// of a running install are kept: this call happens when the rest of the app's state changes.
    func update(status: String, detail: String, certificateDays: Int, expiresAt: Date? = nil) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        var state = currentState() ?? SideBotActivityAttributes.ContentState(
            status: status, detail: detail, certificateDays: certificateDays, updatedAt: Date())
        state.status = status
        state.detail = detail
        state.certificateDays = certificateDays
        state.expiresAt = expiresAt
        if !PairingHost.shared.running { state.pairingCode = nil }
        state.updatedAt = Date()
        push(state)
    }

    /// Shows the six-digit code of a Wi-Fi self-pairing run (`PairingHost`) as `XXX XXX` on the Lock Screen and in
    /// the Dynamic Island. Called on every pairing poll while the code is known, so it is a no-op when the activity
    /// already shows the same digits. The install fields and the certificate days stay as they were.
    func updatePairingCode(_ code: String) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        let digits = code.filter { $0.isNumber }
        guard !digits.isEmpty else { clearPairingCode(); return }
        var state = currentState() ?? defaultState()
        if activity != nil, state.pairingCode == digits { return }
        state.pairingCode = digits
        state.updatedAt = Date()
        push(state)
    }

    /// Back from the pairing code to the certificate state, when the pairing run finished, failed or was stopped.
    func clearPairingCode() {
        guard #available(iOS 16.2, *) else { return }
        guard var state = currentState(), state.pairingCode != nil else { return }
        state.pairingCode = nil
        state.updatedAt = Date()
        push(state)
    }

    /// `live "Text" [pct]` / `POST /live`: writes a line (and optional percentage) into the activity and shows it.
    func updateLive(text: String, pct: Int?) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        var state = currentState() ?? defaultState()
        state.liveText = text.isEmpty ? nil : text
        if let pct { state.livePct = max(0, min(100, pct)) }
        if !PairingHost.shared.running { state.pairingCode = nil }
        state.updatedAt = Date()
        push(state)
    }

    /// Install/update progress mode: the app's name, the percentage and the ETA in seconds.
    func updateInstall(name: String, pct: Int, eta: Int?) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        var state = currentState() ?? defaultState()
        state.installName = name
        state.installPct = max(0, min(100, pct))
        if let eta { state.installEta = max(0, eta) } else if pct >= 100 { state.installEta = 0 }
        if !PairingHost.shared.running { state.pairingCode = nil }
        state.updatedAt = Date()
        push(state)
    }

    /// Back to the idle mode (certificate days + «Оновити всі»).
    func clearInstall() {
        guard #available(iOS 16.2, *) else { return }
        guard var state = currentState() else { return }
        guard state.installName != nil || state.installPct != nil || state.installEta != nil else { return }
        state.installName = nil
        state.installPct = nil
        state.installEta = nil
        state.updatedAt = Date()
        push(state)
    }

    private func defaultState() -> SideBotActivityAttributes.ContentState {
        // The profile the app itself was signed with (bundle, then Documents/Profiles) says how long the 7-day
        // signature lasts; the shared snapshot is the last resort when the widget reads its own container.
        let provision = ProvisioningProfile.embedded()
        let expiry = ProfileExpiry.current()
        let shared = SideBotSharedState.read()
        let days = provision?.daysRemaining ?? expiry?.days ?? shared.certificateDays
        return SideBotActivityAttributes.ContentState(
            status: L10n.t("SideBot працює", "SideBot is running"),
            detail: "",
            certificateDays: days,
            updatedAt: Date(),
            expiresAt: provision?.expiresAt ?? expiry?.expiresAt ?? shared.expiresAt)
    }

    private func currentState() -> SideBotActivityAttributes.ContentState? {
        if #available(iOS 16.2, *) {
            if let activity { return activity.content.state }
            if let existing = Activity<SideBotActivityAttributes>.activities.first {
                activity = existing
                return existing.content.state
            }
        }
        return nil
    }

    private func push(_ state: SideBotActivityAttributes.ContentState) {
        guard #available(iOS 16.2, *) else { return }
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(900))
        if let activity {
            Task { await activity.update(content) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(attributes: SideBotActivityAttributes(startedAt: Date()),
                                            content: content,
                                            pushType: nil)
        } catch {
            activity = nil
        }
    }

    func stop() {
        guard #available(iOS 16.2, *) else { return }
        let current = activity
        activity = nil
        Task {
            await current?.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Ends every SideBot activity (a previous run may have left one).
    func stopAll() {
        guard #available(iOS 16.2, *) else { return }
        activity = nil
        Task {
            for running in Activity<SideBotActivityAttributes>.activities {
                await running.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
