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
                    continuation.resume(returning: Result<Void, Failure>.success(()))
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
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<String, Failure>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = SideloaderClient.installFirst(appDir: appDir)
                switch result {
                case .success(let text):
                    continuation.resume(returning: .success(text))
                case .failure(let failure):
                    continuation.resume(returning: .failure(Failure(message: failure.message)))
                }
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
