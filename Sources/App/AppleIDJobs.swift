import Foundation

/// The jobs behind the Apple ID screens: signing in (with its 2FA code, its choice of how the code arrives and, on
/// a full account, which certificate to revoke), and signing an `.ipa` with the App ID and profile Apple issues.
///
/// A job here publishes what Apple is waiting for through `MiniappJobs.setNeed`, which is what the page's
/// `/miniapp-api/status` poll shows as `need_2fa` / `need_choice` / `need_revoke`; the answer comes back through
/// `/miniapp-api/2fa`, `/miniapp-api/2fa-choice` or `/miniapp-api/revoke` and reaches the waiting Rust call. The page
/// already speaks exactly that, so the onboarding step and the profiles screen work unchanged.
@MainActor
enum AppleIDJobs {
    /// Why a signing or install job stopped. `Result` needs an `Error`, and the text is all that matters here.
    struct JobFailure: Error {
        let message: String
    }

    /// Signs in and keeps the account: the email and password in the Keychain, Apple's token and the account's
    /// signing key in `Documents/AppleID`, and the certificate Apple holds for that key in the app's Keychain, where
    /// ZSign uses it for container guests and re-signs.
    static func signIn(label: String, appleID: String, password: String, anisetteURL: String, udid: String) -> [String: Any] {
        let appleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard appleID.contains("@"), !password.isEmpty else {
            return ["ok": false, "text": L10n.t("Вкажіть Apple ID і пароль.", "Enter the Apple ID and its password.")]
        }
        let server = anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !server.isEmpty { WebSettings.set("anisette", server) }
        if !udid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { WebSettings.set("udid", udid) }
        let job = MiniappJobs.shared.start(kind: "provision",
                                           label: L10n.t("Вхід в Apple ID…", "Signing in to the Apple ID…")) { id, report in
            report(L10n.t("Звертаюсь до Apple через \(host(server))…", "Asking Apple through \(host(server))…"), 10)
            let watcher = watch(id)
            let result = await blocking { SideBotApple.signIn(appleID: appleID, password: password,
                                                             anisetteURL: server) }
            watcher.cancel()
            MiniappJobs.shared.setNeed(id, "")
            switch result {
            case .failure(let failure):
                return (false, failure.message)
            case .success(let account):
                SideBotApple.save(appleID: account.appleID, password: password)
                report(L10n.t("Вхід схвалено: \(account.team)", "Signed in: \(account.team)"), 70)
                if let p12 = account.p12 {
                    if let error = await SideBotApple.adoptCertificate(p12, password: account.p12Password ?? "") {
                        report(L10n.t("Сертифікат Apple отримано, але ZSign його не прочитав: \(error)",
                                      "Apple's certificate arrived, but ZSign could not read it: \(error)"), 85)
                    } else {
                        report(L10n.t("Сертифікат Apple у Keychain (team \(account.teamID))",
                                      "Apple's certificate is in the Keychain (team \(account.teamID))"), 90)
                    }
                }
                SideBotModel.shared.refreshCertificateState()
                return (true, L10n.t("✅ Apple ID \(account.appleID) · \(account.team)",
                                     "✅ Apple ID \(account.appleID) · \(account.team)"))
            }
        }
        return ["ok": true, "job": job, "status": "started",
                "text": L10n.t("Вхід в Apple ID…", "Signing in to the Apple ID…")]
    }

    /// Signs an `.ipa` with the account's own App ID and profile, then installs the signed bundle on this iPhone
    /// through the in-process sideloader. Everything Apple asks for (a 2FA code when the session has expired, a
    /// certificate to revoke) is asked on the job.
    static func installIPA(_ ipa: URL, memory: Bool, report progress: @escaping (String) -> Void) async -> Result<String, JobFailure> {
        await withAppleSession(progress) { _ in
            progress(L10n.t("Підписую через Apple ID…", "Signing with the Apple ID…"))
            let udid = await deviceUDID()
            var signed: SideBotApple.Signed
            switch await blocking({ SideBotApple.sign(appPath: ipa.path, udid: udid.udid,
                                                      deviceName: udid.name, memory: memory) }) {
            case .failure(let failure):
                return .failure(JobFailure(message: failure.message))
            case .success(let value):
                signed = value
            }
            progress(L10n.t("Підписано \(signed.name) як \(signed.bundleID)", "Signed \(signed.name) as \(signed.bundleID)"))
            if let p12 = signed.p12 {
                _ = await SideBotApple.adoptCertificate(p12, password: signed.p12Password)
                SideBotModel.shared.refreshCertificateState()
            }
            keepProfile(from: signed.appDir)
            progress(L10n.t("Встановлюю на iPhone…", "Installing on the iPhone…"))
            let result = await blocking { SideloaderClient.installFirst(appDir: signed.appDir) }
            switch result {
            case .success(let text):
                SideBotModel.shared.refreshInstalled()
                return .success(text.isEmpty ? "\(signed.name) — \(signed.bundleID)" : text)
            case .failure(let failure):
                return .failure(JobFailure(message: failure.message))
            }
        }
    }

    /// Signs in with the saved account when the session has expired, so a signing call has a live session. Apple's
    /// password comes from the Keychain; a 2FA code is asked on the running job.
    private static func withAppleSession(_ progress: @escaping (String) -> Void,
                                         _ body: (SideBotApple.Account) async -> Result<String, JobFailure>) async -> Result<String, JobFailure> {
        var account = SideBotApple.state()
        if !account.signedIn {
            guard let email = SideBotApple.savedEmail, !email.isEmpty,
                  let password = SideBotApple.savedPassword else {
                return .failure(JobFailure(message: L10n.t("Спочатку увійдіть в Apple ID: без нього .ipa не підписати.",
                                                           "Sign in to the Apple ID first: nothing can be signed without it.")))
            }
            progress(L10n.t("Сесія Apple спливла — входжу знову…", "The Apple session expired — signing in again…"))
            let result = await blocking { SideBotApple.signIn(appleID: email, password: password,
                                                             anisetteURL: SideBotApple.anisetteURL) }
            switch result {
            case .failure(let failure):
                return .failure(JobFailure(message: failure.message))
            case .success(let fresh):
                account = fresh
                if let p12 = fresh.p12 {
                    _ = await SideBotApple.adoptCertificate(p12, password: fresh.p12Password ?? "")
                }
            }
        }
        return await body(account)
    }

    /// The device the profile has to cover: the UDID saved on the page, else the iPhone found over the pairing file.
    private static func deviceUDID() async -> (udid: String, name: String) {
        let saved = WebSettings.string("udid").trimmingCharacters(in: .whitespacesAndNewlines)
        if !saved.isEmpty { return (saved, "iPhone") }
        if let pairing = SideloaderClient.pairingFile {
            let found = await blocking { SideloaderClient.checkFirst(pairing: pairing) }
            if case .success(let answer) = found {
                WebSettings.set("udid", answer.identity.udid)
                return (answer.identity.udid, answer.identity.name)
            }
        }
        return ("", "iPhone")
    }

    /// The profile Apple issued stays in `Documents/embedded.mobileprovision`, where the app's own signer finds it:
    /// a container guest then re-signs with the same team the phone installs carry.
    private static func keepProfile(from appDir: String) {
        let embedded = URL(fileURLWithPath: appDir).appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: embedded) else { return }
        try? data.write(to: RuntimePaths.documents.appendingPathComponent("embedded.mobileprovision"), options: .atomic)
    }

    /// The poller that carries Apple's question to the job. Stopped when the call returns.
    private static func watch(_ id: String) -> Task<Void, Never> {
        Task { @MainActor in
            var shown = ""
            while !Task.isCancelled {
                if let pending = SideBotApple.pending() {
                    let options = pending.options.map { ["value": $0.value, "label": $0.label] }
                    let signature = pending.need + pending.text
                    if signature != shown {
                        shown = signature
                        MiniappJobs.shared.setNeed(id, webStatus(pending.need), text: pending.text, options: options)
                    }
                } else if !shown.isEmpty {
                    shown = ""
                    MiniappJobs.shared.setNeed(id, "")
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }
    }

    /// What the page is told a job is waiting for.
    ///
    /// The Rust side publishes `need` as `2fa`, `choice` and `need_revoke` (`vendor/sideloader/crate/src/apple.rs`),
    /// while `sidebot.html` looks for `need_2fa`, `need_choice` and `need_revoke` and draws the code field or the
    /// choice buttons only for those. Passing the raw value through meant the page showed Apple's sentence with no
    /// field to type the code into (IMG_3241): one spelling is fixed here, where the page and the runtime meet, and
    /// both the job screen and the onboarding step get the status they check for.
    static func webStatus(_ need: String) -> String {
        switch need {
        case "2fa": return "need_2fa"
        case "choice": return "need_choice"
        case "revoke": return "need_revoke"
        default: return need
        }
    }

    /// A blocking Rust call, off the main thread. The Rust side blocks on Apple's answer, so it must not be the
    /// thread SwiftUI draws on.
    static func blocking<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: body())
            }
        }
    }

    private static func host(_ url: String) -> String {
        url.replacingOccurrences(of: "https://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
