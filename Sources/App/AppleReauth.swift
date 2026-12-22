import Darwin
import Foundation

/// #126: Apple ID re-authentication + cellular install guidance (Minis #126 / BariStore 1.6.2 ideas).
///
/// An expired or revoked saved Apple ID session is recognised from the signing / refresh / provisioning
/// output with `appleReauthReason(for:)`, kept as a small flag in `Documents/apple_reauth.json` (never a
/// password or token) and shown by the page as an honest four-language card with a one-tap sign-in-again
/// action. A tunnel or install failure while the phone is on mobile data gets one short LocalDevVPN / Wi-Fi
/// hint, and people on Wi-Fi are never told about mobile data.

/// The persisted flag: which profile needs a fresh sign-in, why, and since when.
struct AppleReauthState {
    var needed: Bool = false
    var reason: String = ""
    var since: Int = 0
    var profile: String = ""

    var dictionary: [String: Any] {
        ["needed": needed, "reason": reason, "since": since, "profile": profile]
    }
}

/// `"credentials"` for Apple's -20101 / -20970 / -22406, `"login"` when Apple asks to sign in again,
/// `"expired"` for an expired / revoked session, a refused token, HTTP 401 or 1100, and `""` for anything
/// else. Network and device errors stay empty so a broken tunnel or a missing bundle never looks like a
/// signed-out Apple ID.
func appleReauthReason(for text: String) -> String {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return "" }
    if appleRegex(value, #"(?<![0-9])(?:-20101|-20970|-22406)(?![0-9])"#) { return "credentials" }
    if appleRegex(value, #"login required|log ?in again|not logged ?in|not authenticated|re-?login"#) { return "login" }
    if appleRegex(value, #"auth(?:entication)?[ _-]?expired|session[ _-]?expired|session has expired|saved sign-in|apple ended the saved sign-in|invalid session|session (?:has |was )?(?:ended|invalid|revoked)|revoked session|token (?:has )?expired|xcode token refused|apple rejected the email or password|http[ _-]?401(?![0-9])|incorrect password|bad password|wrong password|(?<![0-9.])-?1100(?![0-9.])"#) {
        return "expired"
    }
    return ""
}

/// Whether a failed install / refresh / tunnel step reads like a connectivity error the mobile-data hint
/// is there for (LocalDevVPN 10.7.0.1:49152, timeouts, refused connections, no live Anisette).
func cellConnectivityFailure(_ text: String) -> Bool {
    appleRegex(text, #"localdevvpn|10\.7\.0\.1|49152|connection refused|connection reset|no route to host|network is unreachable|host is down|device (?:does not|doesn't|did not) answer|no connection to the device|not connected|tunnel (?:is )?(?:closed|down|not)|timed? ?out|timeout|unreachable|broken pipe|unexpected eof|no live anisette"#)
}

enum AppleReauth {
    /// Where the flag lives: the app's own Documents, beside the Apple ID folder. The file holds only
    /// `{needed, reason, since, profile}` — no password, token or certificate.
    static var fileURL: URL {
        RuntimePaths.documents.appendingPathComponent("apple_reauth.json")
    }

    static func load() -> AppleReauthState {
        guard let data = try? Data(contentsOf: fileURL),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any],
              (object["needed"] as? Bool) == true else {
            return AppleReauthState()
        }
        let reason = String(((object["reason"] as? String) ?? "expired").prefix(16))
        let since = (object["since"] as? NSNumber)?.intValue ?? 0
        let profile = String(((object["profile"] as? String) ?? "").prefix(30))
        return AppleReauthState(needed: true, reason: reason, since: since, profile: profile)
    }

    @discardableResult
    static func store(_ state: AppleReauthState) -> Bool {
        let payload: [String: Any] = [
            "needed": state.needed,
            "reason": String(state.reason.prefix(16)),
            "since": state.since,
            "profile": String(state.profile.prefix(30)),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.sortedKeys]) else { return false }
        do {
            try FileManager.default.createDirectory(at: RuntimePaths.documents,
                                                    withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Marks that Apple ended the saved sign-in when `text` reads like it. A fresh profile-add
    /// (`sourceKind == "provision"`) is not marked: a mistyped password there is the form's own error.
    @discardableResult
    static func note(_ text: String, profile: String = "", sourceKind: String = "") -> String {
        let why = appleReauthReason(for: text)
        guard !why.isEmpty, sourceKind != "provision" else { return "" }
        let current = load()
        if current.needed { return why }
        let label = profile.isEmpty ? String((SideBotApple.savedEmail ?? "").prefix(30)) : String(profile.prefix(30))
        _ = store(AppleReauthState(needed: true, reason: why,
                                   since: Int(Date().timeIntervalSince1970), profile: label))
        return why
    }

    /// A fresh sign-in (or the person dismissing the card) clears the flag.
    @discardableResult
    static func clear() -> Bool {
        store(AppleReauthState(needed: false, reason: "", since: 0, profile: ""))
    }

    // MARK: Cellular network

    /// The phone's current link as far as this app can tell: `"cell"` when a `pdp_ip*` interface has an
    /// IPv4 address and no `en*` Wi-Fi (en0) address is up, `"wifi"` when Wi-Fi has one, `"unknown"`
    /// otherwise. Reading the interfaces (instead of assuming) is what keeps the hint off Wi-Fi.
    static func networkKind() -> String {
        var wifi = false
        var cell = false
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return "unknown" }
        defer { freeifaddrs(head) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = head
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            if let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_LOOPBACK == 0, flags & IFF_UP != 0 {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") { wifi = true }
                else if name.hasPrefix("pdp_ip") { cell = true }
            }
            pointer = current.pointee.ifa_next
        }
        if wifi { return "wifi" }
        if cell { return "cell" }
        return "unknown"
    }

    /// One compact four-language hint when an install / refresh / tunnel step fails while the phone is
    /// on mobile data (LTE/5G). Empty otherwise, so Wi-Fi users are never spammed with an irrelevant note.
    static func cellGuidance(for text: String, netKind: String? = nil) -> [String: String] {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return [:] }
        let kind = netKind ?? networkKind()
        guard kind == "cell" else { return [:] }
        let low = value.lowercased()
        let blocked = (low.contains("cellular refresh") || low.contains("мобільному інтернеті")
                       || low.contains("мобильном интернете") || low.contains("mobilen netz")
                       || low.contains("mobile data"))
            && ["вимкн", "выключ", "aus", "off", "switch"].contains { low.contains($0) }
        if blocked {
            return ["kind": "blocked", "text": L10n.t(
                "Cellular Refresh & Install вимкнено. Увімкни його в Налаштуваннях або перейди на Wi-Fi, щоб оновлювати й встановлювати додатки.",
                "Cellular Refresh & Install is off. Turn it on in Settings or switch to Wi-Fi to refresh and install apps.",
                ru: "Cellular Refresh & Install выключен. Включи его в Настройках или перейди на Wi-Fi, чтобы обновлять и устанавливать приложения.",
                de: "Cellular Refresh & Install ist aus. Schalte es in den Einstellungen ein oder wechsle zu WLAN, um Apps zu aktualisieren und zu installieren.")]
        }
        if cellConnectivityFailure(value) {
            return ["kind": "vpn", "text": L10n.t(
                "iPhone на мобільних даних (LTE/5G). Звʼязок іде через LocalDevVPN — перевір, що він увімкнений і підключений (10.7.0.1:49152), або перейди на Wi-Fi і повтори.",
                "The iPhone is on mobile data (LTE/5G). The link goes through LocalDevVPN — check that it is on and connected (10.7.0.1:49152), or switch to Wi-Fi and try again.",
                ru: "iPhone на мобильных данных (LTE/5G). Связь идёт через LocalDevVPN — проверь, что он включён и подключён (10.7.0.1:49152), или перейди на Wi-Fi и повтори.",
                de: "Das iPhone ist im Mobilfunk (LTE/5G). Die Verbindung läuft über LocalDevVPN — prüfe, dass es an und verbunden ist (10.7.0.1:49152), oder wechsle zu WLAN und versuche es erneut.")]
        }
        return [:]
    }
}

/// One case-insensitive regular-expression match, shared by the two classifiers above.
private func appleRegex(_ text: String, _ pattern: String) -> Bool {
    guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
        return false
    }
    let range = NSRange(text.startIndex ..< text.endIndex, in: text)
    return expression.firstMatch(in: text, range: range) != nil
}
