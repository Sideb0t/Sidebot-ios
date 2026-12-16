import Foundation
import UIKit

/// The screen side of the agent tools (`tool_tapd`, `tool_screenshot`, `tool_tap`, …).
///
/// Two things can answer. `SideBotAgent` (`AgentDylib`) listens on `127.0.0.1:8788` with `/screenshot`, `/tap`,
/// `/swipe`, `/button` — but it is a separate library, so it answers only when it has been loaded into a process.
/// Without it, SideBot can still photograph its own window (`windowScreenshot`) and launch its own guests; what it
/// cannot do — synthesize a touch into another app — is reported with the reason, not with “only on an external
/// server”.
enum LocalAgent {
    static let port: UInt16 = 8788

    private static var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    struct Reply {
        var ok: Bool
        var text: String
    }

    // MARK: Talking to SBAAgent

    static func status(timeout: TimeInterval = 1.0) async -> Reply {
        var request = URLRequest(url: base.appendingPathComponent("health"))
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return Reply(ok: false, text: L10n.t("SBAAgent відповів HTTP \(code) на 127.0.0.1:\(port).",
                                                    "SBAAgent answered HTTP \(code) on 127.0.0.1:\(port)."))
            }
            return Reply(ok: true, text: L10n.t("SBAAgent: 127.0.0.1:\(port) · живий",
                                               "SBAAgent: 127.0.0.1:\(port) · alive"))
        } catch {
            return Reply(ok: false, text: L10n.t("SBAAgent не запущено (127.0.0.1:\(port)).",
                                                "SBAAgent is not running (127.0.0.1:\(port))."))
        }
    }

    /// A PNG of the screen SBAAgent sees, or nil when it is not loaded.
    static func screenshot(timeout: TimeInterval = 20) async -> Data? {
        var components = URLComponents(url: base.appendingPathComponent("screenshot"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "format", value: "png"), URLQueryItem(name: "scale", value: "1")]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else { return nil }
            return data
        } catch {
            return nil
        }
    }

    static func post(_ path: String, _ payload: [String: Any], timeout: TimeInterval = 25) async -> Reply? {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let ok = http.statusCode == 200 && (object?["ok"] as? Bool ?? true)
            let text = (object?["text"] as? String) ?? (object?["error"] as? String) ?? ""
            return Reply(ok: ok, text: text.isEmpty ? (ok ? "ok" : "HTTP \(http.statusCode)") : text)
        } catch {
            return nil
        }
    }

    /// Percent of the screen (what the page sends) → the fraction SBAAgent reads.
    static func fraction(_ percent: Double) -> Double { max(0, min(1, percent / 100)) }

    // MARK: The app's own screen

    /// SideBot's own window as PNG. No private API: this is the app drawing itself, which is what an installed
    /// `.ipa` may do without a debugger.
    @MainActor
    static func windowScreenshot() -> Data? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        guard let window, window.bounds.width > 0 else { return nil }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        return image.pngData()
    }

    // MARK: The last screenshot, for `/agent-shot.png`

    private static let cacheLock = NSLock()
    private static var cachedShot: Data?
    private static var cachedAt: Date?

    static func cacheScreenshot(_ data: Data) {
        cacheLock.lock()
        cachedShot = data
        cachedAt = Date()
        cacheLock.unlock()
    }

    static func cachedScreenshot(maxAge: TimeInterval = 6) -> Data? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let data = cachedShot, let at = cachedAt, Date().timeIntervalSince(at) < maxAge else { return nil }
        return data
    }

    // MARK: Playing recorded steps

    private static let playLock = NSLock()
    private static var playLog: [String] = []
    private static var playRunning = false
    private static var playOK = true
    private static var playGeneration = 0

    static var isPlaying: Bool {
        playLock.lock()
        defer { playLock.unlock() }
        return playRunning
    }

    static var playText: String {
        playLock.lock()
        defer { playLock.unlock() }
        return playLog.suffix(12).joined(separator: "\n")
    }

    static var playAllOK: Bool {
        playLock.lock()
        defer { playLock.unlock() }
        return playOK
    }

    private static func note(_ line: String, ok: Bool) {
        playLock.lock()
        playLog.append(line)
        if playLog.count > 200 { playLog.removeFirst(playLog.count - 200) }
        if !ok { playOK = false }
        playLock.unlock()
    }

    /// Plays `steps` (`[{"x":42,"y":71,"delay":0.4}, {"text":"…"}]`) through SBAAgent, one after another.
    static func play(steps: [[String: Any]], interval: Double) {
        playLock.lock()
        playGeneration += 1
        let generation = playGeneration
        playLog = []
        playRunning = true
        playOK = true
        playLock.unlock()
        Task.detached(priority: .userInitiated) {
            for (index, step) in steps.enumerated() {
                let stillWanted: Bool = {
                    playLock.lock()
                    defer { playLock.unlock() }
                    return playGeneration == generation && playRunning
                }()
                if !stillWanted { return }
                var ok = false
                var what = ""
                if let text = step["text"] as? String, !text.isEmpty {
                    what = L10n.t("текст", "text") + " «" + text.prefix(24) + "»"
                    ok = await post("/type", ["text": text, "enter": true])?.ok ?? false
                } else if let x = double(step["x"]), let y = double(step["y"]) {
                    what = "tap \(Int(x))%, \(Int(y))%"
                    ok = await post("/tap", ["x": fraction(x), "y": fraction(y)])?.ok ?? false
                } else if let x1 = double(step["x1"]), let y1 = double(step["y1"]),
                          let x2 = double(step["x2"]), let y2 = double(step["y2"]) {
                    what = "swipe \(Int(x1))%,\(Int(y1))% → \(Int(x2))%,\(Int(y2))%"
                    let ms = double(step["ms"]) ?? 400
                    ok = await post("/swipe", ["x1": fraction(x1), "y1": fraction(y1),
                                               "x2": fraction(x2), "y2": fraction(y2),
                                               "duration": ms / 1000])?.ok ?? false
                } else if let name = step["button"] as? String {
                    what = "button \(name)"
                    ok = await post("/button", ["name": name])?.ok ?? false
                } else {
                    continue
                }
                note("\(ok ? "✅" : "❌") \(index + 1). \(what)", ok: ok)
                let wait = double(step["delay"]) ?? interval
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(min(10, wait) * 1_000_000_000)) }
            }
            playLock.lock()
            if playGeneration == generation {
                playRunning = false
                playLog.append(L10n.t("Готово: \(steps.count) крок(ів)", "Done: \(steps.count) step(s)"))
            }
            playLock.unlock()
        }
    }

    static func stopPlay() {
        playLock.lock()
        playRunning = false
        playGeneration += 1
        playLock.unlock()
    }

    static func double(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }
}
