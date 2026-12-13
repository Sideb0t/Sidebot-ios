import ActivityKit
import Foundation

/// Shared by the app (which starts/updates it) and the widget extension (which draws it).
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
    }

    /// Fixed for the life of the activity.
    var startedAt: Date
}
