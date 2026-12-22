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

    /// The live Anisette servers with the short names the Settings check shows — the same list and order as
    /// Minis (`ANISETTE_PRESETS`, #118/#124): the broken hosts are gone and the fly.dev reserve stays last.
    static let anisettePresets: [(name: String, url: String)] = [
        ("sidestore-new", "https://new.ani.sidestore.io"),
        ("mac-ani", "https://mac-ani.jkcoxson.com"),
        ("iloader", "https://ani.iloader.app"),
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
    /// poll `pending()` meanwhile.
    static func signIn(appleID: String, password: String, anisetteURL: String) -> Result<Account, Failure> {
        let (code, text) = invoke { out, len in
            sidebot_apple_sign_in(appleID, password, anisetteURL, storagePath, out, len)
        }
        guard code == 0, let json = object(text) else {
            return .failure(Failure(message: text.isEmpty ? "Apple ID sign-in failed" : text))
        }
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
