import ActivityKit
import Foundation
import UIKit

/// The Live Activity / Dynamic Island that shows SideBot's state (server, guest, certificate days), the countdown
/// to the 7-day signature's lift-off, lines written by the `live` command, and the step-by-step snake game.
/// Off by default; the Settings switch and `sidebot://keep-alive`/Shortcuts can start or stop it.
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private static let enabledKey = "liveActivityEnabled"
    private static let snakeAutoKey = "liveSnakeAuto"
    private var activity: Activity<SideBotActivityAttributes>?
    /// Steps the snake once a second while the activity is up (Settings → «Змійка сама»).
    private var autoTimer: Timer?

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.syncAutoStep()
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.syncAutoStep()
        }
    }

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    /// Whether the snake on the Lock Screen / in the Dynamic Island moves by itself.
    var snakeAutoEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.snakeAutoKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.snakeAutoKey)
            syncAutoStep()
        }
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
        syncAutoStep()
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
        syncAutoStep()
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

    // MARK: Snake, one step a second

    /// Starts or puts away the self-stepping timer. It runs while the activity is up and SideBot is either in the
    /// foreground or holding the background with «Фон ON» (IMG_3229, #51921–#51936); in the background without that
    /// keeper iOS throttles widget updates, so the timer stops instead of spending the activity's budget.
    func syncAutoStep() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let should = self.isEnabled && self.snakeAutoEnabled && self.hasActivity && self.isForegroundOrKept
            if should, self.autoTimer == nil {
                self.autoTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.autoStep()
                }
            } else if !should, self.autoTimer != nil {
                self.autoTimer?.invalidate()
                self.autoTimer = nil
            }
        }
    }

    private func autoStep() {
        guard isEnabled, snakeAutoEnabled, isForegroundOrKept, let state = currentState() else {
            syncAutoStep()
            return
        }
        // The snake keeps its heading and restarts at the wall, so the game plays itself without touching anything.
        push(SideBotSnake.step(state, direction: state.direction))
    }

    private var hasActivity: Bool {
        if #available(iOS 16.2, *) {
            return activity != nil || !Activity<SideBotActivityAttributes>.activities.isEmpty
        }
        return false
    }

    private var isForegroundOrKept: Bool {
        let read = { UIApplication.shared.applicationState != .background || BackgroundKeeper.shared.isEnabled }
        if Thread.isMainThread { return read() }
        var answer = false
        DispatchQueue.main.sync { answer = read() }
        return answer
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
        syncAutoStep()
    }

    func stop() {
        guard #available(iOS 16.2, *) else { return }
        let current = activity
        activity = nil
        autoTimer?.invalidate()
        autoTimer = nil
        Task {
            await current?.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Ends every SideBot activity (a previous run may have left one).
    func stopAll() {
        guard #available(iOS 16.2, *) else { return }
        activity = nil
        autoTimer?.invalidate()
        autoTimer = nil
        Task {
            for running in Activity<SideBotActivityAttributes>.activities {
                await running.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
