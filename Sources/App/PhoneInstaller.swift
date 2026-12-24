import Foundation
import ZIPFoundation

/// Signs an app with the imported certificate through ZSign and installs it on this iPhone through the in-process
/// sideloader (`SideloaderClient` → pair-verify → RemotePairing → AFC → installation_proxy), without a VPN.
///
/// This is the "Встановити на iPhone" path of the container and the phone destination of the SideBot page. A guest
/// already in the container is signed in place (its bundle is the .app); a downloaded .ipa is unpacked, its .app is
/// signed, then the same install call is made.
enum PhoneInstaller {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var isAvailable: Bool {
        SideloaderClient.isReal
    }

    static var noCertificate: Failure {
        Failure(message: GuestLibraryError.noCertificate.errorDescription ?? "No certificate imported")
    }

    static var noSideloader: Failure {
        Failure(message: L10n.t("У цій збірці немає sideloader для встановлення на iPhone.",
                                "This build has no sideloader to install onto the iPhone."))
    }

    static var noPairing: Failure {
        Failure(message: L10n.t("Немає файлу парування (Documents/Pairing). Додайте файл парування в Налаштуваннях.",
                                "No pairing file (Documents/Pairing). Add one in Settings."))
    }

    /// ZSign with the certificate from CertificateStore. Returns only after the signer's completion handler ran.
    static func sign(appDir: String) async -> Result<Void, Failure> {
        guard CertificateStore.shared.isConfigured else { return .failure(noCertificate) }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, Failure>, Never>) in
            SideBotLCRuntime.signAppBundle(atPath: appDir) { success, message in
                if success {
                    continuation.resume(returning: Result<Void, Failure>.success(Void()))
                } else {
                    continuation.resume(returning: Result<Void, Failure>.failure(Failure(message: message ?? "ZSign failed")))
                }
            }
        }
    }

    /// Signs an unpacked .app and uploads it to the phone's installation_proxy.
    static func installToPhone(appDir: String, progress: ((String) -> Void)? = nil) async -> Result<String, Failure> {
        guard SideloaderClient.isReal else { return .failure(noSideloader) }
        guard CertificateStore.shared.isConfigured else { return .failure(noCertificate) }
        guard SideloaderClient.pairingFile != nil else { return .failure(noPairing) }
        // The signature and the upload are minutes on a big bundle, and the person leaves the app for the progress
        // bar in the app switcher. Without this allowance iOS suspends the process mid-upload.
        let releaseBackground = BackgroundRun.hold()
        defer { releaseBackground() }
        progress?(L10n.t("Підписую ZSign…", "Signing with ZSign…"))
        switch await sign(appDir: appDir) {
        case .failure(let failure):
            return .failure(failure)
        case .success:
            break
        }
        progress?(L10n.t("Встановлюю на iPhone…", "Installing on the iPhone…"))
        return await installSignedApp(appDir: appDir, progress: progress)
    }

    // MARK: Lost-answer verification

    /// What a signed `.app` says it should be listed as on the iPhone. Read before installing, so a lost answer
    /// can be matched against the app the device should now report.
    struct InstallTarget: Equatable {
        let bundleID: String
        let version: String
        let build: String

        init?(appDir: String) {
            let infoURL = URL(fileURLWithPath: appDir).appendingPathComponent("Info.plist")
            guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
                  let bundleID = (info["CFBundleIdentifier"] as? String)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else { return nil }
            self.bundleID = bundleID
            version = ((info["CFBundleShortVersionString"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            build = ((info["CFBundleVersion"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// How long to wait before each look at the phone's app list after an install lost its answer: a big app
    /// still unpacking and verifying needs a few more seconds to show up.
    static let lostAnswerDelays: [UInt64] = [2, 4, 6]

    /// Whether an install failure may only have lost its answer — the connection dropped, timed out or closed
    /// while iOS was still unpacking/verifying the bundle — rather than installd refusing it.
    ///
    /// The sideloader's C surface hands Swift one line: the advice. Explicit refusals keep their own wording
    /// (profile, app limit, storage, signature), while a dropped installation_proxy connection comes back as
    /// the generic "installd refused the app." — so that line is checked against the device's app list too.
    static func mayHaveLostAnswer(_ message: String) -> Bool {
        let lower = message.lowercased()
        let explicitRefusals = [
            "0xe8008015", "provisioning", "maximum number of installed apps",
            "maximum number of apps for free development", "app limit",
            "insufficient storage", "not enough storage", "storage full", "disk full",
            "signature", "amfi", "code signing", "bundle identifier",
        ]
        if explicitRefusals.contains(where: { lower.contains($0) }) { return false }
        if lower.contains("installd refused the app") { return true }
        let transportMarkers = [
            "broke off", "timed out", "timeout", "connection reset", "connection closed", "closed",
            "broken pipe", "eof", "unexpected end of file", "socket", "not connected",
            "no established connection", "tunnel", "installation_proxy", "couldn't open afc",
            "failed while", "rsd", "connection",
        ]
        return transportMarkers.contains(where: { lower.contains($0) })
    }

    /// Installs an already signed `.app` through the in-app sideloader, wrapped in the Cellular Refresh
    /// notification handshake (`TurnOffData` → pause → install → `TurnOnData`). The handshake only runs when
    /// the «Cellular Refresh & Install» switch is on, and it starts here — after signing is finished — so the
    /// Apple ID sign-in never loses its internet connection.
    static func installSignedApp(appDir: String, progress: ((String) -> Void)? = nil) async -> Result<String, Failure> {
        await CellularRefresh.withCellularToggle(progress: progress) {
            await installSignedAppCore(appDir: appDir, progress: progress)
        }
    }

    /// Installs an already signed `.app` through the in-app sideloader. When the install loses its answer, looks
    /// at the phone's app list up to three times and counts the install as done when the bundle is there with
    /// the signed version/build (or as a version different from the pre-install snapshot); otherwise the
    /// original failure is returned unchanged.
    static func installSignedAppCore(appDir: String, progress: ((String) -> Void)? = nil) async -> Result<String, Failure> {
        let target = InstallTarget(appDir: appDir)
        var previous: DeviceApp?
        if let target {
            // Only a list that came from the device itself is trusted as the pre-install snapshot; the sideloader
            // cache can be older than what is installed and would turn any refusal into a false change.
            previous = await MainActor.run { () -> DeviceApp? in
                let store = DeviceAppsStore.shared
                guard store.sourceLabel.hasPrefix("InstallationProxy") else { return nil }
                return store.first(where: target.bundleID)
            }
        }
        let result: Result<String, SideloaderFailure> = await offMain {
            SideloaderClient.installFirst(appDir: appDir)
        }
        switch result {
        case .success(let text):
            return .success(text)
        case .failure(let failure):
            guard let target, mayHaveLostAnswer(failure.message) else {
                return .failure(Failure(message: failure.message))
            }
            SideBotDiagLog.log("install \(target.bundleID): lost answer: \(SideloaderClient.oneLine(failure.message))")
            progress?(L10n.t("Зв'язок з iPhone обірвався — перевіряю, чи додаток усе ж встановився…",
                             "The connection to the iPhone dropped — checking whether the app installed anyway…",
                             ru: "Связь с iPhone оборвалась — проверяю, установилось ли приложение всё же…",
                             de: "Die Verbindung zum iPhone brach ab — prüfe, ob die App trotzdem installiert wurde…"))
            if let found = await verifyArrived(target: target, previous: previous) {
                return .success(verifiedMessage(target: target, found: found))
            }
            SideBotDiagLog.log("install \(target.bundleID): not listed after lost answer — returning the original error")
            return .failure(Failure(message: failure.message))
        }
    }

    /// Looks at the phone's installed apps after the waits in `lostAnswerDelays` until the target bundle is
    /// listed as installed. Off the main thread: the list is read through the sideloader.
    static func verifyArrived(target: InstallTarget, previous: DeviceApp?) async -> DeviceApp? {
        guard SideloaderClient.isReal, SideloaderClient.pairingFile != nil else { return nil }
        for (index, delay) in lostAnswerDelays.enumerated() {
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let apps = await offMain({ listDeviceApps() }) else {
                SideBotDiagLog.log("install verify \(target.bundleID): attempt \(index + 1)/\(lostAnswerDelays.count): app list unavailable")
                continue
            }
            if let found = arrivedDetail(apps, target: target, previous: previous) {
                let listed = found.version.isEmpty ? "—" : found.version
                SideBotDiagLog.log("install verify \(target.bundleID): arrived — listed v\(listed), attempt \(index + 1)/\(lostAnswerDelays.count)")
                await MainActor.run { DeviceAppsStore.shared.reload() }
                return found
            }
            if let listed = apps.first(where: { $0.bundleID == target.bundleID }) {
                let listedVersion = listed.version.isEmpty ? "—" : listed.version
                SideBotDiagLog.log("install verify \(target.bundleID): attempt \(index + 1)/\(lostAnswerDelays.count): listed v\(listedVersion), expected v\(target.version) (\(target.build))")
            } else {
                SideBotDiagLog.log("install verify \(target.bundleID): attempt \(index + 1)/\(lostAnswerDelays.count): not listed")
            }
        }
        return nil
    }

    /// The device's app list through the in-app sideloader, trying the endpoints the way `installFirst` does.
    /// Blocking: called off the main thread.
    static func listDeviceApps() -> [DeviceApp]? {
        guard SideloaderClient.isReal, let pairing = SideloaderClient.pairingFile else { return nil }
        for endpoint in SideloaderClient.defaultEndpoints {
            if let apps = SideloaderClient.listApps(endpoint: endpoint, pairing: pairing) { return apps }
        }
        return nil
    }

    /// Whether the device's list proves the bundle that went up is installed: the listed version equals the
    /// signed bundle's short version or build number (the sideloader lists `bundleVersion`), or the app shows a
    /// version different from the list read before the install.
    static func arrivedDetail(_ apps: [DeviceApp], target: InstallTarget, previous: DeviceApp?) -> DeviceApp? {
        guard let found = apps.first(where: { $0.bundleID == target.bundleID }) else { return nil }
        let listed = found.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = [target.version, target.build].filter { !$0.isEmpty }
        if expected.contains(listed) {
            let listedBuild = (found.build ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !listedBuild.isEmpty, !target.build.isEmpty, listedBuild != target.build { return nil }
            return found
        }
        if let previous {
            let before = previous.version.trimmingCharacters(in: .whitespacesAndNewlines)
            if before != listed { return found }
        }
        return nil
    }

    /// The line a verified install returns: the app name, bundle and the version the device lists.
    private static func verifiedMessage(target: InstallTarget, found: DeviceApp) -> String {
        let version = found.version.isEmpty ? target.version : found.version
        let versionText = version.isEmpty ? "" : ", v\(version)"
        let name = found.name.isEmpty ? target.bundleID : found.name
        return L10n.t("Встановлено на iPhone: \(name) (\(target.bundleID)\(versionText)) — підтверджено списком додатків на пристрої.",
                      "Installed on the iPhone: \(name) (\(target.bundleID)\(versionText)) — confirmed by the device's app list.",
                      ru: "Установлено на iPhone: \(name) (\(target.bundleID)\(versionText)) — подтверждено списком приложений на устройстве.",
                      de: "Auf dem iPhone installiert: \(name) (\(target.bundleID)\(versionText)) — durch die App-Liste des Geräts bestätigt.")
    }

    /// Runs a blocking call off the main thread.
    private static func offMain<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: body())
            }
        }
    }

    /// Installs a guest that already lives in the container: its .app bundle is signed in place and installed.
    static func installToPhone(_ app: GuestApp, progress: ((String) -> Void)? = nil) async -> Result<String, Failure> {
        await installToPhone(appDir: app.appURL.path, progress: progress)
    }

    /// Downloads an .ipa, unpacks its Payload/*.app, signs it and installs it on the phone. `update` carries the
    /// streaming download's progress (text, percent, ETA seconds, MB/s) for the job and the Live Activity.
    static func installIPA(remoteURL: URL, progress: ((String) -> Void)? = nil,
                           update: ((String, Int?, Double?, Double?) -> Void)? = nil) async -> Result<String, Failure> {
        guard SideloaderClient.isReal else { return .failure(noSideloader) }
        guard CertificateStore.shared.isConfigured else { return .failure(noCertificate) }
        // The download alone is hundreds of megabytes on a big app; the allowance is shared with the steps inside.
        let releaseBackground = BackgroundRun.hold()
        defer { releaseBackground() }
        let fm = FileManager.default
        RuntimePaths.prepareDirectories()
        let work = RuntimePaths.imports.appendingPathComponent("phone-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
        defer { try? fm.removeItem(at: work) }

        let ipaLabel = remoteURL.lastPathComponent
        let startLine = L10n.t("Завантажую \(ipaLabel)…", "Downloading \(ipaLabel)…")
        if let update { update(startLine, 0, nil, nil) } else { progress?(startLine) }
        let ipa = work.appendingPathComponent("app.ipa")
        do {
            let downloader = RemoteDownloader(label: ipaLabel, destination: ipa) { text, pct, eta, speed in
                if let update {
                    // The download is about 70% of the whole install; signing and installing take the rest.
                    update(text, Int(Double(pct) * 0.7), eta, speed)
                } else {
                    progress?(text)
                }
            }
            try await downloader.start(from: remoteURL)
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
        let phaseProgress: (String) -> Void = { line in
            if let update { update(line, 80, nil, nil) } else { progress?(line) }
        }
        return await installUnpacked(ipa: ipa, work: work, progress: phaseProgress)
    }

    /// Same as `installIPA`, from a file the user picked or uploaded.
    static func installIPA(fileURL: URL, progress: ((String) -> Void)? = nil) async -> Result<String, Failure> {
        guard SideloaderClient.isReal else { return .failure(noSideloader) }
        guard CertificateStore.shared.isConfigured else { return .failure(noCertificate) }
        let releaseBackground = BackgroundRun.hold()
        defer { releaseBackground() }
        let fm = FileManager.default
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        RuntimePaths.prepareDirectories()
        let work = RuntimePaths.imports.appendingPathComponent("phone-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
        defer { try? fm.removeItem(at: work) }
        let ipa = work.appendingPathComponent("app.ipa")
        do {
            try fm.copyItem(at: fileURL, to: ipa)
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
        return await installUnpacked(ipa: ipa, work: work, progress: progress)
    }

    private static func installUnpacked(ipa: URL, work: URL,
                                        progress: ((String) -> Void)?) async -> Result<String, Failure> {
        // With an Apple ID connected the .ipa is signed by Apple's own App ID and profile (the same path the shell
        // sideloader takes), so the install matches the account instead of a certificate exported from somewhere.
        if SideBotApple.savedEmail != nil {
            let memory = (WebSettings.dictionary("sign_opts")["increased_memory"] as? Bool) ?? false
            let result = await AppleIDJobs.installIPA(ipa, memory: memory) { line in
                progress?(line)
            }
            switch result {
            case .success(let text):
                return .success(text)
            case .failure(let failure):
                // A live Apple session that refused is the answer; without one, the certificate path below can
                // still sign, and its error is the one worth showing when both fail.
                if SideBotApple.isSignedIn {
                    return .failure(Failure(message: failure.message))
                }
                progress?(failure.message)
            }
        }
        // No Apple ID (or an Apple session that refused above): the certificate path installs through the
        // sideloader, which needs the pairing file.
        guard SideloaderClient.pairingFile != nil else {
            return .failure(Failure(message: noPairing.message + "\n" + L10n.t(
                "Без парування .ipa ставиться системним інсталятором через Apple ID — увійдіть в Apple ID і задайте HTTPS-рефлектор у Налаштуваннях («Встановлення без VPN»).",
                "Without a pairing the .ipa is installed by the system installer through the Apple ID — sign in to the Apple ID and set the HTTPS reflector in Settings (“No-VPN install”).")))
        }
        let fm = FileManager.default
        let unpack = work.appendingPathComponent("unpack", isDirectory: true)
        progress?(L10n.t("Розпаковую .ipa…", "Unpacking the .ipa…"))
        do {
            try fm.createDirectory(at: unpack, withIntermediateDirectories: true)
            try fm.unzipItem(at: ipa, to: unpack)
        } catch {
            return .failure(Failure(message: L10n.t("Файл не схожий на .ipa: усередині немає Payload.",
                                                     "This file does not look like an .ipa: no Payload inside.")))
        }
        let payload = unpack.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard let app = apps.first else {
            return .failure(Failure(message: L10n.t("У Payload немає жодного .app.", "No .app inside Payload.")))
        }
        return await installToPhone(appDir: app.path, progress: progress)
    }
}
