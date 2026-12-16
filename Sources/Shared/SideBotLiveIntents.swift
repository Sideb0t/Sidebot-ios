import ActivityKit
import AppIntents
import Foundation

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

/// The four directions of the snake game, as an AppEnum for the intent parameter.
enum SnakeDirection: String, AppEnum {
    case up
    case right
    case down
    case left

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Напрямок"
    static var caseDisplayRepresentations: [SnakeDirection: DisplayRepresentation] = [
        .up: DisplayRepresentation(title: "Вгору"),
        .right: DisplayRepresentation(title: "Праворуч"),
        .down: DisplayRepresentation(title: "Вниз"),
        .left: DisplayRepresentation(title: "Ліворуч"),
    ]

    var code: Int {
        switch self {
        case .up: return 0
        case .right: return 1
        case .down: return 2
        case .left: return 3
        }
    }
}

/// One step of the snake in the Live Activity: the head moves one cell and eats the bitten apple.
@available(iOS 17.0, *)
struct SnakeMoveIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Крок змійки"
    static var description = IntentDescription("Рухає змійку в Live Activity до надкушеного яблука.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Напрямок")
    var direction: SnakeDirection

    init() {}

    init(direction: SnakeDirection) {
        self.direction = direction
    }

    func perform() async throws -> some IntentResult {
        for activity in Activity<SideBotActivityAttributes>.activities {
            let state = activity.content.state
            let moved = SideBotSnake.step(state, direction: direction.code)
            await activity.update(ActivityContent(state: moved, staleDate: Date().addingTimeInterval(900)))
        }
        return .result()
    }
}
