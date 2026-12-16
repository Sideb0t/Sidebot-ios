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

        /// The moment the 7-day signature lifts off: the Lock Screen counts down to it.
        var expiresAt: Date?
        /// Text and percentage written by the terminal's `live` command or `POST /live`.
        var liveText: String?
        var livePct: Int?

        /// Step-by-step snake: cells on an 8×8 grid, `row * 8 + col`, tail first and head last.
        var snake: [Int]
        var apple: Int
        var score: Int
        /// 0 up, 1 right, 2 down, 3 left (for the last move's on-screen hint).
        var direction: Int
        var gameOver: Bool

        static let grid = 8
        static let defaultSnake = [26, 27, 28]
        static let defaultApple = 12

        init(status: String, detail: String, certificateDays: Int, updatedAt: Date,
             expiresAt: Date? = nil, liveText: String? = nil, livePct: Int? = nil,
             snake: [Int] = ContentState.defaultSnake, apple: Int = ContentState.defaultApple,
             score: Int = 0, direction: Int = 1, gameOver: Bool = false) {
            self.status = status
            self.detail = detail
            self.certificateDays = certificateDays
            self.updatedAt = updatedAt
            self.expiresAt = expiresAt
            self.liveText = liveText
            self.livePct = livePct
            self.snake = snake
            self.apple = apple
            self.score = score
            self.direction = direction
            self.gameOver = gameOver
        }

        /// Days to the signature lift-off counted from now (nil when the expiry is unknown).
        var daysToExpiry: Int? {
            guard let expiresAt else { return nil }
            return max(0, Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0)
        }
    }

    /// Fixed for the life of the activity.
    var startedAt: Date
}

/// The snake rules, kept in Shared so the AppIntent buttons of the Live Activity update the same board the widget
/// draws. A step never asks for an answer: the wall or its own tail restarts the game.
enum SideBotSnake {
    static func step(_ state: SideBotActivityAttributes.ContentState, direction: Int) -> SideBotActivityAttributes.ContentState {
        let grid = SideBotActivityAttributes.ContentState.grid
        var next = state
        next.direction = direction
        next.updatedAt = Date()
        var snake = state.snake
        guard let head = snake.last else {
            next.snake = SideBotActivityAttributes.ContentState.defaultSnake
            next.apple = SideBotActivityAttributes.ContentState.defaultApple
            next.score = 0
            next.gameOver = false
            return next
        }
        let row = head / grid
        let col = head % grid
        let delta: Int
        switch direction {
        case 0: delta = -grid   // up
        case 1: delta = 1       // right
        case 2: delta = grid    // down
        default: delta = -1     // left
        }
        let nextRow: Int
        let nextCol: Int
        switch direction {
        case 0: nextRow = row - 1; nextCol = col
        case 1: nextRow = row; nextCol = col + 1
        case 2: nextRow = row + 1; nextCol = col
        default: nextRow = row; nextCol = col - 1
        }
        if nextRow < 0 || nextRow >= grid || nextCol < 0 || nextCol >= grid {
            next.snake = SideBotActivityAttributes.ContentState.defaultSnake
            next.apple = SideBotActivityAttributes.ContentState.defaultApple
            next.score = 0
            next.gameOver = false
            return next
        }
        let newHead = nextRow * grid + nextCol
        // The tail moves away on a normal step, so running into it is not a collision.
        let body = snake.dropLast()
        if body.contains(newHead) {
            next.snake = SideBotActivityAttributes.ContentState.defaultSnake
            next.apple = SideBotActivityAttributes.ContentState.defaultApple
            next.score = 0
            next.gameOver = false
            return next
        }
        if newHead == state.apple {
            snake.append(newHead)
            next.score = state.score + 1
            next.snake = snake
            var candidate = Int.random(in: 0..<(grid * grid))
            var attempts = 0
            while snake.contains(candidate) && attempts < 128 {
                candidate = Int.random(in: 0..<(grid * grid))
                attempts += 1
            }
            next.apple = snake.contains(candidate) ? 0 : candidate
        } else {
            if !snake.isEmpty { snake.removeFirst() }
            snake.append(newHead)
            next.snake = snake
        }
        next.gameOver = false
        return next
    }
}
