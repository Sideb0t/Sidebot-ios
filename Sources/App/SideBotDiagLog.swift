import Foundation

/// A small in-memory journal of what the parts of SideBot that do not draw on the Linux console are doing:
/// pairing (`PairingHost`), the sideloader client, background jobs (`MiniappJobs`) and the local server's errors.
/// `GET /miniapp-botlog` serves it after the Linux console lines, so the page's `bot.log` button and
/// «Копіювати лог» (copy log) carry a real pairing / sideloader diagnostic away from the phone.
///
/// Written from whichever thread does the work, so every access goes through one lock; the ring keeps the last
/// 200 lines and never grows.
enum SideBotDiagLog {
    private static let lock = NSLock()
    private static let capacity = 200
    private static var ring: [String] = []

    /// Appends one line stamped with the local time. Newlines inside `message` are folded into a separator so a
    /// multi-line error stays one entry.
    static func log(_ message: String) {
        let folded = message.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ⏎ ")
        guard !folded.isEmpty else { return }
        let line = "[\(stamp())] \(folded)"
        lock.lock()
        defer { lock.unlock() }
        ring.append(line)
        if ring.count > capacity { ring.removeFirst(ring.count - capacity) }
    }

    /// A copy of the lines currently held, oldest first.
    static var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ring
    }

    /// The last `limit` lines as one text block.
    static func text(limit: Int = 200) -> String {
        lines.suffix(max(0, limit)).joined(separator: "\n")
    }

    private static func stamp() -> String {
        var now = time(nil)
        var parts = tm()
        localtime_r(&now, &parts)
        var buffer = [CChar](repeating: 0, count: 24)
        var out = ""
        buffer.withUnsafeMutableBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            if strftime(base, pointer.count, "%Y-%m-%d %H:%M:%S", &parts) > 0 {
                out = String(cString: base)
            }
        }
        return out
    }
}
