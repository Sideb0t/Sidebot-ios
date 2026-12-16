import ActivityKit
import Foundation

/// The Live Activity / Dynamic Island that shows SideBot's state (server, guest, certificate days), the countdown
/// to the 7-day signature's lift-off, lines written by the `live` command, and the step-by-step snake game.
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

    /// Starts (or updates) the activity. Call whenever the shown state changes. The snake board and a live line
    /// written earlier are kept: only the status, detail, day count and expiry are replaced here.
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
    /// Starts the activity when it is enabled but not up yet.
    func updateLive(text: String, pct: Int?) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        var state = currentState() ?? SideBotActivityAttributes.ContentState(
            status: L10n.t("SideBot працює", "SideBot is running"), detail: "", certificateDays: -1, updatedAt: Date())
        state.liveText = text.isEmpty ? nil : text
        if let pct { state.livePct = max(0, min(100, pct)) }
        state.updatedAt = Date()
        push(state)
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
