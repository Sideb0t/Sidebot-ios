import ActivityKit
import Foundation

/// The Live Activity / Dynamic Island that shows SideBot's state (server, guest, certificate days).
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

    /// Starts (or updates) the activity. Call whenever the shown state changes.
    func update(status: String, detail: String, certificateDays: Int) {
        guard isEnabled else { return }
        guard #available(iOS 16.2, *) else { return }
        let state = SideBotActivityAttributes.ContentState(status: status,
                                                           detail: detail,
                                                           certificateDays: certificateDays,
                                                           updatedAt: Date())
        if let activity {
            Task { await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(900))) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(attributes: SideBotActivityAttributes(startedAt: Date()),
                                            content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(900)),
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
