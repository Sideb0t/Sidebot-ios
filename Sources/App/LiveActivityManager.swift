import ActivityKit
import Foundation
import UIKit

/// The Live Activity / Dynamic Island that shows SideBot's state on the Lock Screen and in the Dynamic Island.
///
/// Two modes:
/// - **Installing / updating** — the app's name, a progress bar, the percentage and the ETA (`64% · ~42 с`);
/// - **Idle** — how many days the signing certificate has left (`6 дн.`) and an «Оновити всі» button that runs
///   `refresh_all` through `RefreshAllFromActivityIntent`.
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
        if let expiresAt { state.expiresAt = expiresAt }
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
        let expiry = ProfileExpiry.current()
        let shared = SideBotSharedState.read()
        let days = expiry?.days ?? shared.certificateDays
        return SideBotActivityAttributes.ContentState(
            status: L10n.t("SideBot працює", "SideBot is running"),
            detail: "",
            certificateDays: days,
            updatedAt: Date(),
            expiresAt: expiry?.expiresAt ?? shared.expiresAt)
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
