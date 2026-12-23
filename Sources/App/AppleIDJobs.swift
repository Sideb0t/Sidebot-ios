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
        startSignIn(kind: "provision", label: label, appleID: appleID, password: password,
                    anisetteURL: anisetteURL, udid: udid, reauth: false)
    }

    /// #126: one-tap sign-in again after the saved Apple ID session expired or was revoked (BariStore
    /// 1.6.2 idea). Uses the password kept in the Keychain when there is one; otherwise answers
    /// `need_password: true` so the page asks only for the password. A rejected password keeps the flag
    /// and the card; a successful sign-in clears it.
    static func reauthenticate(label: String = "", password: String = "", udid: String = "") -> [String: Any] {
        let appleID = (SideBotApple.savedEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appleID.isEmpty, appleID.contains("@") else {
            return ["ok": false, "need_password": true,
                    "text": L10n.t("Профіль не знайдено — додай Apple ID у Профілях.",
                                   "Profile not found — add the Apple ID in Profiles.",
                                   ru: "Профиль не найден — добавь Apple ID в Профилях.",
                                   de: "Profil nicht gefunden — füge die Apple-ID unter Profile hinzu.")]
        }
        var secret = password
        if secret.isEmpty, let stored = SideBotApple.savedPassword, !stored.isEmpty { secret = stored }
        if secret.isEmpty {
            return ["ok": false, "need_password": true,
                    "text": L10n.t("Сесія Apple ID прострочена. Введи пароль Apple ID, щоб увійти знову.",
                                   "The Apple ID session expired. Enter the Apple ID password to sign in again.",
                                   ru: "Сессия Apple ID истекла. Введи пароль Apple ID, чтобы войти снова.",
                                   de: "Die Apple-ID-Sitzung ist abgelaufen. Gib das Apple-ID-Passwort ein, um dich erneut anzumelden.")]
        }
        let savedUDID = WebSettings.string("udid")
        return startSignIn(kind: "reauth", label: label, appleID: appleID, password: secret,
                           anisetteURL: SideBotApple.effectiveAnisetteURL,
                           udid: udid.isEmpty ? savedUDID : udid, reauth: true)
    }

    /// The shared sign-in job: `provision` for the Apple ID form and `reauth` for #126.
    private static func startSignIn(kind: String, label: String, appleID: String, password: String,
                                    anisetteURL: String, udid: String, reauth: Bool) -> [String: Any] {
        let appleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard appleID.contains("@"), !password.isEmpty else {
            return ["ok": false, "text": L10n.t("Вкажіть Apple ID і пароль.", "Enter the Apple ID and its password.")]
        }
        let rawServer = anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let server: String
        if rawServer.isEmpty {
            server = SideBotApple.effectiveAnisetteURL
        } else if let valid = SideBotApple.normalizeAnisetteURL(rawServer) {
            server = valid
            WebSettings.set("anisette", valid)
        } else {
            return ["ok": false,
                    "text": L10n.t("Anisette-сервер має бути https://… або http://127.0.0.1:6969.",
                                   "The Anisette server must be https://… or http://127.0.0.1:6969.",
                                   ru: "Anisette-сервер должен быть https://… или http://127.0.0.1:6969.",
                                   de: "Der Anisette-Server muss https://… oder http://127.0.0.1:6969 sein.")]
        }
        if !udid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { WebSettings.set("udid", udid) }
        let jobLabel = reauth
            ? "Apple ID: \(label.isEmpty ? appleID : label)"
            : L10n.t("Вхід в Apple ID…", "Signing in to the Apple ID…")
        let started = reauth
            ? L10n.t("Входжу в Apple ID…", "Signing in to Apple ID…",
                     ru: "Вхожу в Apple ID…", de: "Melde mich bei der Apple-ID an…")
            : L10n.t("Вхід в Apple ID…", "Signing in to the Apple ID…")
        let job = MiniappJobs.shared.start(kind: kind, label: jobLabel) { id, report in
            let watcher = watch(id)
            // #127: try the picked server first, then the next candidate in the Mac-ADI-first order
            // whenever Apple rejects the host's machine provisioning with 401.
            let outcome = await signInWithFailover(appleID: appleID, password: password, server: server) { line in
                report(line, 10)
            }
            watcher.cancel()
            MiniappJobs.shared.setNeed(id, "")
            switch outcome.result {
            case .failure(let failure):
                if reauth, appleReauthReason(for: failure.message) == "credentials" {
                    // A wrong password keeps the reauth flag and asks for the password again (never
                    // loops on the saved one); the text is honest in all four languages.
                    return (false, L10n.t("Apple не прийняв пароль Apple ID. Перевір пароль і спробуй ще раз.",
                                          "Apple did not accept the Apple ID password. Check it and try again.",
                                          ru: "Apple не принял пароль Apple ID. Проверь пароль и попробуй ещё раз.",
                                          de: "Apple hat das Apple-ID-Passwort nicht akzeptiert. Prüfe es und versuche es erneut."))
                }
                return (false, failure.message)
            case .success(let account):
                SideBotApple.clearFailure(url: outcome.server)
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
                // #126: any successful sign-in — the form, one-tap reauth or an automatic renewal —
                // means Apple accepts the saved sign-in again.
                AppleReauth.clear()
                if reauth {
                    return (true, L10n.t("✅ Сесію Apple ID відновлено — можна підписувати й оновлювати додатки.",
                                         "✅ Apple ID session restored — signing and refreshing apps works again.",
                                         ru: "✅ Сессия Apple ID восстановлена — можно подписывать и обновлять приложения.",
                                         de: "✅ Apple-ID-Sitzung wiederhergestellt — Apps können wieder signiert und aktualisiert werden."))
                }
                return (true, L10n.t("✅ Apple ID \(account.appleID) · \(account.team)",
                                     "✅ Apple ID \(account.appleID) · \(account.team)"))
            }
        }
        return ["ok": true, "job": job, "status": "started", "text": started]
    }

    /// Signs an `.ipa` with the account's own App ID and profile, then installs it on this iPhone. Two routes:
    /// the iOS system installer over `itms-services` (no pairing file and no VPN; when an HTTPS reflector is set)
    /// and the in-process sideloader as the fallback. Everything Apple asks for (a 2FA code when the session has
    /// expired, a certificate to revoke) is asked on the job while the sign-in runs.
    static func installIPA(_ ipa: URL, memory: Bool, report progress: @escaping (String) -> Void) async -> Result<String, JobFailure> {
        let signed: SideBotApple.Signed
        switch await signedBundle(appPath: ipa.path, memory: memory, progress: progress) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let value):
            signed = value
        }
        if OTAStore.shared.hasReflector {
            progress(L10n.t("Пакую .ipa для системного інсталятора…", "Packaging the .ipa for the system installer…"))
            do {
                let item = try await OTAStore.shared.prepare(signedAppDir: signed.appDir) { line in progress(line) }
                if let url = OTAStore.shared.itmsURL(for: item), await OTAStore.shared.open(url) {
                    return .success(L10n.t("Системний інсталятор iOS відкрито для \(signed.name) — підтвердьте встановлення на екрані.",
                                           "iOS's system installer is open for \(signed.name) — confirm the install on screen."))
                }
                progress(L10n.t("Системний інсталятор не відкрився — переходжу до sideloader.",
                               "The system installer did not open — falling back to the sideloader."))
            } catch {
                progress(L10n.t("Не вдалося спакувати .ipa: \(error.localizedDescription)",
                               "Could not package the .ipa: \(error.localizedDescription)"))
            }
        }
        progress(L10n.t("Встановлюю на iPhone…", "Installing on the iPhone…"))
        let result = await PhoneInstaller.installSignedApp(appDir: signed.appDir, progress: progress)
        switch result {
        case .success(let text):
            SideBotModel.shared.refreshInstalled()
            return .success(text.isEmpty ? "\(signed.name) — \(signed.bundleID)" : text)
        case .failure(let failure):
            var message = failure.message
            if !OTAStore.shared.hasReflector {
                message += "\n" + L10n.t("Системне OTA-встановлення без парування потребує HTTPS-рефлектора (Налаштування → «Встановлення без VPN»), типово https://sidebot-ota.sidebot.workers.dev.",
                                         "System OTA installation without a pairing needs an HTTPS reflector (Settings → “No-VPN install”), the default is https://sidebot-ota.sidebot.workers.dev.")
            }
            return .failure(JobFailure(message: message))
        }
    }

    /// Signs an `.ipa` or an `.app` with the Apple ID and packages it for the system installer (itms-services).
    /// Used by the page's `ota_install` action; the caller opens the returned item's `itms` URL.
    static func signForOTA(appPath: String, memory: Bool, report progress: @escaping (String) -> Void) async -> Result<OTAItem, JobFailure> {
        switch await signedBundle(appPath: appPath, memory: memory, progress: progress) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let signed):
            progress(L10n.t("Пакую .ipa для системного інсталятора…", "Packaging the .ipa for the system installer…"))
            do {
                let item = try await OTAStore.shared.prepare(signedAppDir: signed.appDir) { line in progress(line) }
                return .success(item)
            } catch {
                return .failure(JobFailure(message: error.localizedDescription))
            }
        }
    }

    /// The signing half: a live Apple session, the device the profile has to cover, Apple's App ID and profile, the
    /// certificate into the Keychain and the profile kept for container re-signs.
    private static func signedBundle(appPath: String, memory: Bool,
                                     progress: @escaping (String) -> Void) async -> Result<SideBotApple.Signed, JobFailure> {
        return await withAppleSession(progress) { _ in
            progress(L10n.t("Підписую через Apple ID…", "Signing with the Apple ID…"))
            let udid = await deviceUDID()
            var signed: SideBotApple.Signed
            switch await blocking({ SideBotApple.sign(appPath: appPath, udid: udid.udid,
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
            return .success(signed)
        }
    }

    /// Signs in with the saved account when the session has expired, so a signing call has a live session. Apple's
    /// password comes from the Keychain; a 2FA code is asked on the running job.
    private static func withAppleSession<T>(_ progress: @escaping (String) -> Void,
                                            _ body: (SideBotApple.Account) async -> Result<T, JobFailure>) async -> Result<T, JobFailure> {
        var account = SideBotApple.state()
        if !account.signedIn {
            guard let email = SideBotApple.savedEmail, !email.isEmpty,
                  let password = SideBotApple.savedPassword else {
                return .failure(JobFailure(message: L10n.t("Спочатку увійдіть в Apple ID: без нього .ipa не підписати.",
                                                           "Sign in to the Apple ID first: nothing can be signed without it.")))
            }
            progress(L10n.t("Сесія Apple спливла — входжу знову…", "The Apple session expired — signing in again…"))
            // #127: the same Mac-ADI-first failover when Apple rejects a host's provisioning with 401.
            let outcome = await signInWithFailover(appleID: email, password: password,
                                                   server: SideBotApple.effectiveAnisetteURL) { line in
                progress(line)
            }
            switch outcome.result {
            case .failure(let failure):
                return .failure(JobFailure(message: failure.message))
            case .success(let fresh):
                account = fresh
                if let p12 = fresh.p12 {
                    _ = await SideBotApple.adoptCertificate(p12, password: fresh.p12Password ?? "")
                }
                // #126: Apple accepts the saved sign-in again after an automatic renewal too.
                AppleReauth.clear()
            }
        }
        return await body(account)
    }

    /// #127: signs in with the picked server and, when Apple rejects its machine provisioning with `401`
    /// (30-minute cooldown) or refuses the new sign-in identity with `-29004` (5-minute cooldown, the
    /// refused disposable identity already discarded by `SideBotApple.signIn`), tries the next candidate in
    /// the Mac-ADI-first order (up to 5 hosts). The server that worked becomes the active Anisette choice.
    @MainActor
    private static func signInWithFailover(appleID: String, password: String, server: String,
                                           report: (String) -> Void) async -> (server: String, result: Result<SideBotApple.Account, SideBotApple.Failure>) {
        var attemptServer = server
        var tried: [String] = []
        var result: Result<SideBotApple.Account, SideBotApple.Failure> =
            .failure(SideBotApple.Failure(message: "Apple ID sign-in failed"))
        for attempt in 0 ..< 5 {
            let key = SideBotApple.normalizeAnisetteKey(attemptServer)
            if !tried.contains(key) { tried.append(key) }
            if attempt == 0 {
                report(L10n.t("Звертаюсь до Apple через \(host(attemptServer))…",
                              "Asking Apple through \(host(attemptServer))…",
                              ru: "Обращаюсь к Apple через \(host(attemptServer))…",
                              de: "Frage Apple über \(host(attemptServer)) an…"))
            }
            result = await blocking { SideBotApple.signIn(appleID: appleID, password: password,
                                                         anisetteURL: attemptServer) }
            guard case .failure(let failure) = result else { break }
            let rejected401 = SideBotApple.isProvision401(failure.message)
            let refused29004 = SideBotApple.isAnisette29004(failure.message)
            guard rejected401 || refused29004 else { break }
            if refused29004 {
                // SideBotApple.signIn already gave the host its 5-minute cooldown and discarded the
                // refused identity, so the next server provisions a fresh one.
                SideBotDiagLog.log("anisette: \(host(attemptServer)) refused the sign-in identity (-29004); trying the next server")
                report(L10n.t("Apple відхилила нову ідентифікацію через \(host(attemptServer)) (-29004) — пробую наступний сервер…",
                              "Apple refused the new sign-in identity through \(host(attemptServer)) (-29004) — trying the next server…",
                              ru: "Apple отклонила новую идентификацию через \(host(attemptServer)) (-29004) — пробую следующий сервер…",
                              de: "Apple hat die neue Anmeldeidentität über \(host(attemptServer)) abgelehnt (-29004) — versuche den nächsten Server…"))
            } else {
                SideBotApple.noteFailure(url: attemptServer, reason: "401")
                report(L10n.t("Сервер \(host(attemptServer)) відхилено Apple (401) — пробую наступний…",
                              "Apple rejected \(host(attemptServer)) (401) — trying the next server…",
                              ru: "Сервер \(host(attemptServer)) отклонён Apple (401) — пробую следующий…",
                              de: "\(host(attemptServer)) wurde von Apple abgelehnt (401) — versuche den nächsten Server…"))
            }
            guard let next = SideBotApple.nextAnisetteCandidate(after: tried), next != attemptServer else { break }
            attemptServer = next
        }
        if case .success = result {
            SideBotApple.clearFailure(url: attemptServer)
            if SideBotApple.normalizeAnisetteKey(attemptServer) != SideBotApple.normalizeAnisetteKey(server) {
                WebSettings.set("anisette", attemptServer)
                NotificationCenter.default.post(name: .sideBotAnisetteChanged, object: nil)
            }
        }
        return (attemptServer, result)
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
        url.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
