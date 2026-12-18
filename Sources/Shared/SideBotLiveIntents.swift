import ActivityKit
import AppIntents
import Foundation

/// The app-side action the Live Activity's «Оновити всі» button runs. The intent lives in Shared (the widget
/// extension compiles it too), while `SideBotModel` lives only in the app, so the app installs this hook at launch.
enum SideBotActivityActions {
    static var onRefreshAll: (@MainActor () async -> String?)?
}

/// «Оновити» on the Live Activity: re-reads the signature profile inside the bundle, refreshes the days-left and the
/// countdown to lift-off, and redraws every SideBot activity. LiveActivityIntent runs in the app's process.
@available(iOS 17.0, *)
struct RefreshSignatureIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Оновити підпис"
    static var description = IntentDescription("Оновлює дні до кінця підпису й таймер у Live Activity.")
    static var openAppWhenRun: Bool = false

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let info = ProfileExpiry.current()
        let days = info?.days ?? SideBotSharedState.read().certificateDays
        let expiry = info?.expiresAt ?? SideBotSharedState.read().expiresAt
        let activities = Activity<SideBotActivityAttributes>.activities
        for activity in activities {
            var state = activity.content.state
            state.certificateDays = days
            state.expiresAt = expiry
            state.updatedAt = Date()
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(900)))
        }
        let text: String
        if let info {
            text = L10n.t("Підпис оновлено · залишилось \(info.days) дн.", "Signature refreshed · \(info.days) d left")
        } else if days >= 0 {
            text = L10n.t("Залишилось \(days) дн.", "\(days) d left")
        } else {
            text = L10n.t("Профіль підпису не знайдено в бандлі.", "No signing profile in the bundle.")
        }
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

/// «Оновити всі» on the Live Activity / Dynamic Island when nothing is installing: runs `refresh_all` (the same
/// work as the `sidebot://refresh-all` deep link and the Shortcuts action) and redraws the activity with the new
/// certificate days.
@available(iOS 17.0, *)
struct RefreshAllFromActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Оновити всі"
    static var description = IntentDescription("Перепідписує встановлені додатки й оновлює дні сертифіката.")
    static var openAppWhenRun: Bool = false

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        var text: String?
        if let action = SideBotActivityActions.onRefreshAll {
            text = await action()
        }
        // If the app had not installed the hook yet (a freshly started process), give it one short moment.
        if text == nil {
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if let action = SideBotActivityActions.onRefreshAll {
                    text = await action()
                    break
                }
            }
        }
        let info = ProfileExpiry.current()
        let days = info?.days ?? SideBotSharedState.read().certificateDays
        let expiry = info?.expiresAt ?? SideBotSharedState.read().expiresAt
        for activity in Activity<SideBotActivityAttributes>.activities {
            var state = activity.content.state
            state.certificateDays = days
            state.expiresAt = expiry
            state.installName = nil
            state.installPct = nil
            state.installEta = nil
            state.updatedAt = Date()
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(900)))
        }
        let reply = text ?? (days >= 0
            ? L10n.t("Залишилось \(days) дн.", "\(days) d left")
            : L10n.t("Відкрийте SideBot, щоб оновити всі додатки.", "Open SideBot to refresh every app."))
        return .result(dialog: IntentDialog(stringLiteral: reply))
    }
}
