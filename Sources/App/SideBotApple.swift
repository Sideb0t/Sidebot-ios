import Foundation
import Security

/// The Apple ID half of SideBot.ipa: the C surface of the `apple` module inside `libsideloader_ios.a`
/// (`vendor/sideloader/include/sideloader_ios.h`).
///
/// It is the same vendored `isideload` crate the shell sideloader uses: a GrandSlam sign-in with its second factor
/// through an Anisette server, the developer team's App IDs, certificates and provisioning profiles, and signing
/// with them — so an `.ipa` is signed with an App ID and profile Apple issued for this account instead of a
/// certificate somebody had to export from a Mac first.
///
/// The sign-in is kept in `Documents/AppleID/` (Apple's developer token and the account's signing key), and the
/// account's email and password in the Keychain, so a later install signs without asking for a code again. What
/// Apple waits for — the 2FA code, the way to send it, a certificate to revoke — arrives through
/// `pending()`/`answer(_:)` while the call that needs it runs on its own thread.
enum SideBotApple {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Pending {
        var need: String
        var text: String
        var options: [(value: String, label: String)]
    }

    struct Account {
        var appleID: String
        var team: String
        var teamID: String
        var signedIn: Bool
        var expired: Bool
        var expires: Date?
        /// The certificate Apple holds for this account's key, as a `.p12`, when the call that read the account
        /// also exported it.
        var p12: Data?
        var p12Password: String?
    }

    struct AppIDRow: Identifiable {
        var id: String
        var bundle: String
        var name: String
        var expires: Date?
        var memory: Bool
    }

    struct CertificateRow: Identifiable {
        var id: String
        var serial: String
        var name: String
        var machine: String
        var expires: Date?
    }

    /// The four Mac-ADI servers Apple accepts today (Minis #127 / rootshell #120, 22.12.2026): Apple compares
    /// the CoreADI platform with `X-Mme-Client-Info`, and the Android-ADI hosts get `401` on
    /// `finishMachineProvisioning` or `-80045` on the SRP init. These four always rank first, in this order.
    static let macADIServers: [(name: String, url: String)] = [
        ("iloader", "https://ani.iloader.app"),
        ("mac-ani", "https://mac-ani.jkcoxson.com"),
        ("sidestore-new", "https://new.ani.sidestore.io"),
        ("stikstore", "https://ani3.stikstore.app"),
    ]
    static let macADIURLs: [String] = macADIServers.map { $0.url }

    /// The last-resort reserve: always ranked after every other server, even when it pings fast.
    static let reserveServers: [(name: String, url: String)] = [
        ("pythonplayer123", "https://ani3server.fly.dev"),
    ]
    static let reserveURLs: [String] = reserveServers.map { $0.url }

    /// The live Anisette servers with the short names the Settings check shows — the same list and order as
    /// Minis (`ANISETTE_PRESETS`, #118/#124/#127): the four Mac-ADI hosts first (iloader, mac-ani,
    /// sidestore-new, stikstore), the other hosts after them and `ani3server.fly.dev` always last.
    static let anisettePresets: [(name: String, url: String)] = [
        ("iloader", "https://ani.iloader.app"),
        ("mac-ani", "https://mac-ani.jkcoxson.com"),
        ("sidestore-new", "https://new.ani.sidestore.io"),
        ("stikstore", "https://ani3.stikstore.app"),
        ("stikstore2", "https://ani2.stikstore.app"),
        ("ani", "https://ani.jkcoxson.com"),
        ("sidestore", "https://ani.sidestore.io"),
        ("sidestore-xyz", "https://ani.846969.xyz"),
        ("nythepegasus", "https://ani.npeg.us"),
        ("westudio", "https://anisette.wedotstud.io"),
        ("stex", "https://ani.xu30.top"),
        ("idh", "https://ani.idevicehacked.com"),
        ("jayden", "https://ani.jaydenha.uk"),
        ("crystall1ne", "https://anisette.crystall1ne.dev"),
        ("ethxn", "https://omni.ethxn.xyz"),
        ("uwucloud", "https://ani.uwucloud.fun"),
        ("pythonplayer123", "https://ani3server.fly.dev"),
    ]

    static let servers: [String] = anisettePresets.map { $0.url }

    /// Where Apple's developer token and the account's signing key live: the app's own Documents, never a shared
    /// place.
    static var storagePath: String {
        RuntimePaths.prepareDirectories()
        let url = RuntimePaths.documents.appendingPathComponent("AppleID", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    // MARK: Buffer calls

    private static func invoke(_ size: Int = 1 << 20,
                               _ body: (UnsafeMutablePointer<CChar>, Int32) -> Int32) -> (Int32, String) {
        var buffer = [CChar](repeating: 0, count: size)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            body(pointer.baseAddress!, Int32(pointer.count))
        }
        return (code, String(cString: buffer))
    }

    private static func object(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func date(_ seconds: Any?) -> Date? {
        let value = (seconds as? NSNumber)?.doubleValue ?? 0
        return value > 1_000_000 ? Date(timeIntervalSince1970: value) : nil
    }

    // MARK: The question Apple is waiting on

    /// What a running call is waiting for, or `nil` when it needs nothing from the person in front of the app.
    static func pending() -> Pending? {
        let (_, text) = invoke(1 << 16) { out, len in sidebot_apple_pending(out, len) }
        guard let json = object(text), let need = json["need"] as? String, !need.isEmpty else { return nil }
        let options = (json["options"] as? [[String: Any]] ?? []).compactMap { row -> (String, String)? in
            guard let value = row["value"] as? String else { return nil }
            return (value, (row["label"] as? String) ?? value)
        }
        return Pending(need: need, text: (json["text"] as? String) ?? "", options: options)
    }

    /// Hands the answer to the waiting call: `code:<digits>`, `sms:<id>`, `voice:<id>`, `devices`, `resend`,
    /// `abort`, `revoke:<serial>`.
    @discardableResult
    static func answer(_ value: String) -> Bool {
        let (code, _) = invoke(1 << 14) { out, len in sidebot_apple_answer(value, out, len) }
        return code == 0
    }

    // MARK: The account

    static func state() -> Account {
        let email = savedEmail ?? ""
        let (_, text) = invoke(1 << 16) { out, len in sidebot_apple_state(email, storagePath, out, len) }
        guard let json = object(text) else {
            return Account(appleID: email, team: "", teamID: "", signedIn: false, expired: false,
                           expires: nil, p12: nil, p12Password: nil)
        }
        return Account(appleID: (json["apple_id"] as? String) ?? email,
                       team: (json["team"] as? String) ?? "",
                       teamID: (json["team_id"] as? String) ?? "",
                       signedIn: (json["signed_in"] as? Bool) ?? false,
                       expired: (json["expired"] as? Bool) ?? false,
                       expires: date(json["expires"]),
                       p12: nil,
                       p12Password: nil)
    }

    static var isSignedIn: Bool { state().signedIn }

    /// Signs in through `anisetteURL`. Blocks — it can wait for a 2FA code — so call it off the main thread and
    /// poll `pending()` meanwhile. A `401` on Apple's machine provisioning puts this host in a 30-minute
    /// cooldown (`anisette_fail_until.json`); Apple's `-29004` refusal of the new sign-in identity puts it in
    /// a 5-minute cooldown and discards the disposable Anisette identity so the next attempt makes a fresh one;
    /// a successful sign-in clears the host's cooldown.
    static func signIn(appleID: String, password: String, anisetteURL: String) -> Result<Account, Failure> {
        let (code, text) = invoke { out, len in
            sidebot_apple_sign_in(appleID, password, anisetteURL, storagePath, out, len)
        }
        guard code == 0, let json = object(text) else {
            let message = text.isEmpty ? "Apple ID sign-in failed" : text
            if isProvision401(message) {
                noteFailure(url: anisetteURL, reason: "401")
            } else if isAnisette29004(message) {
                handle29004(url: anisetteURL)
            }
            return .failure(Failure(message: message))
        }
        clearFailure(url: anisetteURL)
        let p12 = (json["p12"] as? String).flatMap { Data(base64Encoded: $0) }
        return .success(Account(appleID: (json["apple_id"] as? String) ?? appleID,
                                team: (json["team"] as? String) ?? "",
                                teamID: (json["team_id"] as? String) ?? "",
                                signedIn: true,
                                expired: false,
                                expires: date(json["expires"]),
                                p12: p12,
                                p12Password: (json["p12_password"] as? String) ?? ""))
    }

    /// Forgets Apple's token and the account's signing key (the certificate in the Keychain stays usable).
    @discardableResult
    static func signOut() -> String {
        let (_, text) = invoke(1 << 14) { out, len in sidebot_apple_sign_out(savedEmail ?? "", storagePath, out, len) }
        Keychain.delete(account: Keychain.passwordAccount)
        let email = savedEmail
        Keychain.delete(account: Keychain.emailAccount)
        UserDefaults.standard.removeObject(forKey: "sidebot.apple.email")
        return text.isEmpty ? (email == nil ? "no Apple ID saved" : "Apple ID signed out") : text
    }

    // MARK: The portal

    static func appIDs() -> Result<(team: String, items: [AppIDRow]), Failure> {
        let (code, text) = invoke { out, len in sidebot_apple_app_ids(savedEmail ?? "", storagePath, out, len) }
        guard code == 0, let json = object(text) else {
            return .failure(Failure(message: text))
        }
        let rows = (json["items"] as? [[String: Any]] ?? []).compactMap { row -> AppIDRow? in
            guard let bundle = row["bundle"] as? String else { return nil }
            return AppIDRow(id: (row["id"] as? String) ?? bundle,
                            bundle: bundle,
                            name: (row["name"] as? String) ?? bundle,
                            expires: date(row["expires"]),
                            memory: (row["mem"] as? Bool) ?? false)
        }
        return .success(((json["team"] as? String) ?? "", rows))
    }

    static func certificates() -> Result<[CertificateRow], Failure> {
        let (code, text) = invoke { out, len in sidebot_apple_certificates(savedEmail ?? "", storagePath, out, len) }
        guard code == 0, let json = object(text) else {
            return .failure(Failure(message: text))
        }
        let rows = (json["items"] as? [[String: Any]] ?? []).compactMap { row -> CertificateRow? in
            let serial = (row["serial"] as? String) ?? ""
            guard !serial.isEmpty else { return nil }
            return CertificateRow(id: serial,
                                  serial: serial,
                                  name: (row["name"] as? String) ?? "certificate",
                                  machine: (row["machine"] as? String) ?? "",
                                  expires: date(row["expires"]))
        }
        return .success(rows)
    }

    @discardableResult
    static func revoke(serial: String) -> Result<String, Failure> {
        let (code, text) = invoke(1 << 16) { out, len in
            sidebot_apple_revoke(savedEmail ?? "", storagePath, serial, out, len)
        }
        return code == 0 ? .success(text) : .failure(Failure(message: text))
    }

    /// Signs an `.ipa` or an unpacked `.app` with the account's own App ID and profile. Blocks: it registers the
    /// device, asks Apple for the profile, and may ask which certificate to revoke.
    static func sign(appPath: String, udid: String, deviceName: String, memory: Bool) -> Result<Signed, Failure> {
        let (code, text) = invoke { out, len in
            sidebot_apple_sign(savedEmail ?? "", storagePath, appPath, udid, deviceName, memory ? 1 : 0, out, len)
        }
        guard code == 0, let json = object(text) else {
            return .failure(Failure(message: text.isEmpty ? "signing failed" : text))
        }
        guard let dir = json["app_dir"] as? String, !dir.isEmpty else {
            return .failure(Failure(message: text))
        }
        return .success(Signed(bundleID: (json["bundle"] as? String) ?? "",
                               name: (json["name"] as? String) ?? "",
                               version: (json["version"] as? String) ?? "",
                               appDir: dir,
                               team: (json["team"] as? String) ?? "",
                               p12: (json["p12"] as? String).flatMap { Data(base64Encoded: $0) },
                               p12Password: (json["p12_password"] as? String) ?? ""))
    }

    struct Signed {
        var bundleID: String
        var name: String
        var version: String
        var appDir: String
        var team: String
        var p12: Data?
        var p12Password: String
    }

    // MARK: The saved credentials

    static var savedEmail: String? { UserDefaults.standard.string(forKey: "sidebot.apple.email") }

    static var savedPassword: String? {
        Keychain.read(account: Keychain.passwordAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The Anisette server the next sign-in uses: the one picked on the page, else the first that answers best in
    /// practice. The built-in local Anisette (`http://127.0.0.1:6969`) is a valid choice too.
    static var anisetteURL: String {
        let stored = WebSettings.string("anisette").trimmingCharacters(in: .whitespacesAndNewlines)
        if stored.isEmpty { return servers[0] }
        return normalizeAnisetteURL(stored) ?? stored
    }

    /// The URL rule for an Anisette server (kept in `SideloaderClient` beside the other client-side guards).
    static func normalizeAnisetteURL(_ raw: String) -> String? {
        SideloaderClient.normalizeAnisetteURL(raw)
    }

    // MARK: Anisette 401 cooldown and failover order (#127)

    /// 30 minutes (`1800` s) — the same cooldown as Minis #127 / rootshell #120 after Apple's `401` on
    /// machine provisioning.
    static let anisetteFailureTTL: TimeInterval = 1800

    /// 5 minutes (`300` s) — the shorter cooldown after Apple's `-29004` refusal of a new sign-in identity:
    /// Apple refuses only about half of the new identities, so the same host works again with the fresh one.
    static let anisette29004FailureTTL: TimeInterval = 300

    private struct AnisetteFailure {
        var until: Int
        var reason: String
        var at: Int

        var dict: [String: Any] {
            ["until": until, "reason": reason, "at": at]
        }
    }

    private static let aniFailLock = NSLock()
    private static var aniFailCache: [String: AnisetteFailure]?

    static var anisetteFailFileURL: URL {
        RuntimePaths.documents.appendingPathComponent("anisette_fail_until.json")
    }

    /// Normalises a server URL the way the cooldown keys do: trimmed, without trailing slashes.
    static func normalizeAnisetteKey(_ url: String) -> String {
        var value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func isMacADI(_ url: String) -> Bool {
        macADIURLs.contains(normalizeAnisetteKey(url))
    }

    static func isReserveAnisette(_ url: String) -> Bool {
        reserveURLs.contains(normalizeAnisetteKey(url))
    }

    /// `true` when `text` reads like Apple rejecting the Anisette host's machine provisioning: HTTP 401 /
    /// Unauthorized together with finishMachineProvisioning, GrandSlam or provisioning (Minis #127).
    static func isProvision401(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        let low = value.lowercased()
        let has401 = low.range(of: "(?<![0-9])401(?![0-9])", options: .regularExpression) != nil
        guard has401 || low.contains("unauthorized") else { return false }
        return low.contains("finishmachineprovisioning")
            || low.contains("grandslam")
            || low.contains("provisioning")
    }

    /// `true` when `text` carries Apple's `-29004` refusal of a sign-in identity (`Auth error -29004: …`).
    /// Since 2026-12-22 Apple refuses about half of all new Anisette identities at sign-in (BariStore 1.6.7),
    /// and a refused identity fails again every time it is reused, so it has to be dropped for a fresh one.
    static func isAnisette29004(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        return value.range(of: "(?<![0-9])-29004(?![0-9])", options: .regularExpression) != nil
    }

    /// `-29004` refused a new sign-in identity through `url`: the host gets a short 5-minute cooldown and
    /// the refused disposable Anisette identity is discarded so the next attempt provisions a fresh one
    /// (Apple refuses only about half of the new identities, so the same host works again with a new one).
    /// Logs one line to `SideBotDiagLog`: host and code only, never a credential.
    static func handle29004(url: String) {
        noteFailure(url: url, reason: "-29004", ttl: anisette29004FailureTTL)
        let dropped = discardRefusedIdentity(url: url)
        let host = URL(string: url)?.host ?? url
        SideBotDiagLog.log("anisette: Apple refused the sign-in identity (-29004) through \(host); "
            + "\(dropped ? "discarded the disposable identity" : "no stored identity to discard"), "
            + "host cooldown \(Int(anisette29004FailureTTL))s")
    }

    /// Caller must hold `aniFailLock`.
    private static func aniFailLoadLocked() -> [String: AnisetteFailure] {
        if let cache = aniFailCache { return cache }
        var rows: [String: AnisetteFailure] = [:]
        if let data = try? Data(contentsOf: anisetteFailFileURL),
           let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (key, value) in raw {
                guard let row = value as? [String: Any],
                      let until = (row["until"] as? NSNumber)?.intValue else { continue }
                let reason = String(((row["reason"] as? String) ?? "").prefix(24))
                let at = (row["at"] as? NSNumber)?.intValue ?? 0
                rows[normalizeAnisetteKey(key)] = AnisetteFailure(until: until, reason: reason, at: at)
            }
        }
        aniFailCache = rows
        return rows
    }

    /// Caller must hold `aniFailLock`.
    private static func aniFailSaveLocked(_ rows: [String: AnisetteFailure]) {
        aniFailCache = rows
        var payload: [String: Any] = [:]
        for (key, row) in rows { payload[key] = row.dict }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: RuntimePaths.documents, withIntermediateDirectories: true)
        try? data.write(to: anisetteFailFileURL, options: .atomic)
    }

    /// Remembers that `url` failed Apple's machine provisioning (`401`) for `ttl` seconds (30 min by default).
    /// The file holds only the URL, a short reason and the two timestamps — no password, token or key.
    @discardableResult
    static func noteFailure(url: String, reason: String = "401",
                            ttl: TimeInterval = SideBotApple.anisetteFailureTTL) -> Bool {
        let key = normalizeAnisetteKey(url)
        guard !key.isEmpty else { return false }
        let now = Int(Date().timeIntervalSince1970)
        let row = AnisetteFailure(until: now + max(1, Int(ttl)), reason: String(reason.prefix(24)), at: now)
        aniFailLock.lock()
        var rows = aniFailLoadLocked()
        rows[key] = row
        aniFailSaveLocked(rows)
        aniFailLock.unlock()
        return true
    }

    /// Clears one server's cooldown: a successful sign-in, or the person picking that server again.
    @discardableResult
    static func clearFailure(url: String) -> Bool {
        let key = normalizeAnisetteKey(url)
        guard !key.isEmpty else { return false }
        aniFailLock.lock()
        var rows = aniFailLoadLocked()
        let removed = rows.removeValue(forKey: key) != nil
        if removed { aniFailSaveLocked(rows) }
        aniFailLock.unlock()
        return removed
    }

    /// Clears every server's cooldown (the reset-Anisette-state equivalent).
    @discardableResult
    static func clearAllFailures() -> Bool {
        aniFailLock.lock()
        aniFailSaveLocked([:])
        aniFailLock.unlock()
        return true
    }

    // MARK: The disposable Anisette identity (-29004)

    /// The vendored isideload keeps its Anisette identities in `Documents/AppleID` beside the account:
    /// `anisette_state` / `anisette_state_<n>` (a plist with the identifier and the ADI blob) and
    /// `anisette_slots.json`, which maps each server URL to the identity it took. An identity Apple refused
    /// with `-29004` is disposable — the next attempt provisions a new one — so only that identity file and
    /// its entries in the slots map are removed. Nothing else in the folder is touched: not `session.json`
    /// (Apple's developer token), not `<email>/key` (the signing key), and never the Keychain, a pairing
    /// file or a `.p12` certificate.
    static func isAnisetteIdentityKey(_ key: String) -> Bool {
        if key == "anisette_state" { return true }
        let prefix = "anisette_state_"
        guard key.hasPrefix(prefix) else { return false }
        let rest = key.dropFirst(prefix.count)
        return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Drops the Anisette identity that `url` was refused with (`-29004`): deletes its `anisette_state*`
    /// file and removes it from `anisette_slots.json` (every server mapped to it, `used` and
    /// `provisioned_as`), so the next sign-in provisions a fresh identity. Returns `true` when an identity
    /// was actually removed. Reads and writes no credential: no password, token or key.
    @discardableResult
    static func discardRefusedIdentity(url: String) -> Bool {
        let folder = URL(fileURLWithPath: storagePath, isDirectory: true)
        let slotsURL = folder.appendingPathComponent("anisette_slots.json")
        let server = normalizeAnisetteKey(url)
        guard !server.isEmpty,
              let data = try? Data(contentsOf: slotsURL),
              var slots = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        let servers = (slots["servers"] as? [String: String]) ?? [:]
        guard let key = servers[server], isAnisetteIdentityKey(key) else { return false }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(key))
        slots["servers"] = servers.filter { $0.value != key }
        if var used = slots["used"] as? [String: Any] {
            used.removeValue(forKey: key)
            slots["used"] = used
        }
        if var provisioned = slots["provisioned_as"] as? [String: Any] {
            provisioned.removeValue(forKey: key)
            slots["provisioned_as"] = provisioned
        }
        if let out = try? JSONSerialization.data(withJSONObject: slots, options: [.sortedKeys]) {
            try? out.write(to: slotsURL, options: .atomic)
        }
        return true
    }

    static func isCooledDown(url: String, now: Date = Date()) -> Bool {
        let key = normalizeAnisetteKey(url)
        guard !key.isEmpty else { return false }
        let current = Int(now.timeIntervalSince1970)
        aniFailLock.lock()
        let row = aniFailLoadLocked()[key]
        aniFailLock.unlock()
        guard let row = row else { return false }
        return row.until > current
    }

    /// Active cooldowns as `{url: secondsLeft}`; expired rows are pruned from the file on the way.
    static func cooldownSnapshot(now: Date = Date()) -> [String: Int] {
        let current = Int(now.timeIntervalSince1970)
        aniFailLock.lock()
        let loaded = aniFailLoadLocked()
        let active = loaded.filter { $0.value.until > current }
        if active.count != loaded.count { aniFailSaveLocked(active) }
        aniFailLock.unlock()
        var out: [String: Int] = [:]
        for (key, row) in active { out[key] = row.until - current }
        return out
    }

    /// The failover order: healthy Mac-ADI four first in their fixed order (iloader, mac-ani, sidestore-new,
    /// stikstore) regardless of ping, then the other presets, hosts in 401-cooldown after the healthy ones,
    /// and `ani3server.fly.dev` always last.
    static func anisetteCandidates(now: Date = Date()) -> [(name: String, url: String)] {
        let cooled = Set(cooldownSnapshot(now: now).keys)
        let mac = macADIURLs
        let reserve = Set(reserveURLs)
        var healthyMac: [(name: String, url: String)] = []
        var rest: [(name: String, url: String)] = []
        var cool: [(name: String, url: String)] = []
        var tail: [(name: String, url: String)] = []
        for preset in anisettePresets {
            let key = normalizeAnisetteKey(preset.url)
            if reserve.contains(key) { tail.append(preset) }
            else if cooled.contains(key) { cool.append(preset) }
            else if mac.contains(key) { healthyMac.append(preset) }
            else { rest.append(preset) }
        }
        healthyMac.sort {
            (mac.firstIndex(of: normalizeAnisetteKey($0.url)) ?? Int.max)
                < (mac.firstIndex(of: normalizeAnisetteKey($1.url)) ?? Int.max)
        }
        return healthyMac + rest + cool + tail
    }

    /// The server the next sign-in should try: the picked one while it is not in 401-cooldown, otherwise
    /// the first candidate that is not cooled down.
    static var effectiveAnisetteURL: String {
        let chosen = anisetteURL
        if !isCooledDown(url: chosen) { return chosen }
        if let next = anisetteCandidates().first(where: { !isCooledDown(url: $0.url) }) { return next.url }
        return chosen
    }

    /// The next server to try after a 401 from one of `tried` (nil when every candidate was tried or cooled).
    static func nextAnisetteCandidate(after tried: [String]) -> String? {
        let seen = Set(tried.map { normalizeAnisetteKey($0) })
        for candidate in anisetteCandidates() {
            let key = normalizeAnisetteKey(candidate.url)
            if !seen.contains(key) && !isCooledDown(url: key) { return candidate.url }
        }
        return nil
    }

    static func save(appleID: String, password: String) {
        UserDefaults.standard.set(appleID, forKey: "sidebot.apple.email")
        Keychain.write(Data(appleID.utf8), account: Keychain.emailAccount)
        Keychain.write(Data(password.utf8), account: Keychain.passwordAccount)
    }

    /// The certificate Apple issued, handed to the app's own signer (ZSign) so container guests and re-signs use
    /// the same identity as the phone installs.
    @MainActor
    static func adoptCertificate(_ p12: Data, password: String) async -> String? {
        await SideBotModel.shared.importCertificate(p12Data: p12, password: password)
    }

    /// A short line for the page and the settings screen: the account, or why there is none.
    static var statusLine: String {
        let account = state()
        guard account.signedIn else {
            if let email = savedEmail, !email.isEmpty {
                return L10n.t("Apple ID \(email): сесія спливла, потрібен вхід", "Apple ID \(email): session expired, sign in again")
            }
            return L10n.t("Apple ID не підключено", "No Apple ID connected")
        }
        let team = account.team.isEmpty ? account.teamID : account.team
        return L10n.t("Apple ID \(account.appleID) · \(team)", "Apple ID \(account.appleID) · \(team)")
    }

    // MARK: Keychain

    private enum Keychain {
        static let service = "com.sidebot.ios.apple"
        static let emailAccount = "appleid.email"
        static let passwordAccount = "appleid.password"

        static func write(_ data: Data, account: String) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(attributes as CFDictionary, nil)
        }

        static func read(account: String) -> Data? {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
            return item as? Data
        }

        static func delete(account: String) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }
}
