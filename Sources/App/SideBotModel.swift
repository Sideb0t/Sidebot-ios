import Combine
import Foundation
import SwiftUI
import UIKit
import WidgetKit

/// What the embedded UI asked the host to pick. RootView shows the matching document picker.
enum PickerKind: String, Identifiable {
    case ipa
    case p12
    case pairing
    case apk
    case provision

    var id: String { rawValue }
}

/// A request to open the full-screen game browser at a page.
struct GameBrowserRequest: Identifiable {
    let id = UUID()
    let url: URL
}

/// What one «re-sign every app» run did: how many apps were signed, which failed and why, and whether there
/// was no certificate to sign with at all. Returned by `SideBotModel.refreshAll()` so the Telegram bot (and
/// any other caller) can report the real result instead of parsing the status line.
struct RefreshOutcome {
    var signed: Int
    var failures: [(String, String)]
    var noCertificate: Bool
    var total: Int { signed + failures.count }
}

/// UI state plus the actions the tabs, the deep links and Shortcuts all share.
@MainActor
final class SideBotModel: ObservableObject {
    static let shared = SideBotModel()

    enum GuestStatus: Equatable {
        case idle
        case starting(String)
        case running(String, Int32)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return L10n.t("Нічого не запущено", "Nothing is running")
            case .starting(let name): return L10n.t("Запускаю \(name)…", "Starting \(name)…", ru: "Запускаю \(name)…", de: "Ich beginne \(name)…")
            case .running(let name, let pid): return L10n.t("\(name) працює (pid \(pid))", "\(name) is running (pid \(pid))", ru: "\(name) работает (pid \(pid))", de: "\(name) funktioniert (pid \(pid))")
            case .failed(let message): return message
            }
        }
    }

    @Published var selectedTab: SideBotTab = .sidebot
    @Published var serverURL: String
    @Published var installed: [GuestApp] = []
    @Published var certificate: CertificateInfo?
    @Published var busy = false
    @Published var statusLine = ""
    @Published var errorMessage: String?
    @Published var launchedApp: GuestApp?
    @Published var launchedWithJIT = false
    @Published var guestStatus: GuestStatus = .idle
    /// A .p12 or pairing file handed to the app through the Share Sheet / onOpenURL, waiting in Settings.
    @Published var pendingP12URL: URL?
    @Published var pendingPairingName: String?
    /// Whether the web tab is on a live server or on the interface bundled in the app.
    @Published var serverMode = "offline"
    /// Last Loopback VPN answer, shown by the offline UI's Settings and Terminal.
    @Published var vpnStatus = "unknown"
    @Published var vpnDetail = ""
    /// The Linux / Docker viewer address (Games → Linux / Docker).
    @Published var idroidURL: String
    /// A file picker the web UI asked for; the root view presents it.
    @Published var picker: PickerKind?
    /// A panel over the four tabs (settings, Android, LocalDev, the server address).
    @Published var sheet: SideBotSheet?
    /// Password typed for the .p12 before its picker opened.
    @Published var pendingPassword: String?
    /// «Ігри в браузері»: the full-screen game browser, when it was asked for.
    @Published var gameBrowser: GameBrowserRequest?

    let keeper = BackgroundKeeper.shared
    /// The live web view, so panels and Shortcuts can act on the page that is on screen.
    weak var webController: WebController?
    private let library = GuestLibrary.shared
    private var keeperCancellable: AnyCancellable?

    private static let serverKey = "serverURL"
    private static let idroidKey = "idroidURL"
    private var started = false

    private init() {
        serverURL = UserDefaults.standard.string(forKey: Self.serverKey) ?? "http://127.0.0.1:8080"
        idroidURL = UserDefaults.standard.string(forKey: Self.idroidKey) ?? ""
        // Preparing the LiveContainer host only sets three globals; it touches no system service.
        SideBotLCRuntime.prepareHost(withURLScheme: "sidebot")
    }

    /// Everything that talks to iOS, run from `application(_:didFinishLaunchingWithOptions:)` and never from the
    /// `App` initialiser: on iOS 17–27 the notification centre, the audio session, the location manager, an
    /// `NWBrowser` and ActivityKit all misbehave — and a 1.0 build died — when they are touched before the app
    /// has finished launching. The local server comes up here too, still before the first `WKWebView` load.
    ///
    /// What stays on the launch path is only what is cheap and what the first frame or the first page load needs.
    /// Everything that walks the disk or dials the sideloader — the container's guests, the certificate's check, the
    /// files a sideloader pushed, the phone's own app list — moves off the main actor, so the first frame is drawn at
    /// once instead of after those calls return (#52539).
    func startAfterLaunch() {
        guard !started else { return }
        started = true
        // One language for both halves. The page keeps its choice in the backend's settings and the native tabs in
        // UserDefaults; a build that set one without the other left the page showing Russian while the tabs were
        // Ukrainian, and the page flipping back on every refresh. Adopting the page's stored choice first means the
        // two can no longer start out disagreeing.
        if let raw = WebSettings.value("lang") as? String,
           let saved = L10n.Language(rawValue: raw),
           L10n.stored != saved {
            L10n.setLanguage(saved)
        }
        BackgroundServices.register()
        RuntimePaths.prepareDirectories()
        // Creating the listeners touches no network and no disk: the web tab's first load and the MCP endpoint need
        // them to be up before it runs, so they stay synchronous.
        KernariumRuntime.shared.autoStart()
        CertificateStore.shared.load()
        keeper.restore()
        // LocalDev without a VPN is on from launch: mDNS browsing plus the device's own addresses.
        LocalNetworkDiscovery.shared.startBrowsing()
        RomStore.shared.activate(RomStore.shared.current)
        SideBotScheduler.shared.restore()
        // The optional Telegram bot comes back on its own when it was left on in Settings.
        TelegramBotEngine.shared.autoStart()
        // Views read `model.keeper.mode`; pass the keeper's changes through so they refresh.
        keeperCancellable = keeper.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        updateLiveActivity()
        // The Live Activity's «Оновити всі» button runs in this process: hand it the real refresh_all action.
        SideBotActivityActions.onRefreshAll = { [weak self] in
            guard let self else { return nil }
            await self.refreshAll()
            return self.statusLine
        }

        // The deferred half: each of these is a disk walk, a keychain read or a wait on the sideloader's socket, and
        // each answer comes back to the main actor on its own. `refreshInstalled` and `DeviceAppsStore.reload` do
        // their work on a background queue themselves.
        Task { @MainActor in
            self.autoPickupIncomingFiles()
        }
        Task { self.certificate = await CertificateStore.shared.validate() }
        refreshInstalled()
        DeviceAppsStore.shared.reload()
    }

    func attach(web controller: WebController) {
        webController = controller
    }

    // MARK: Incoming files (HouseArrest / sideloader)

    /// The sideloader pushes files into `Documents/` over HouseArrest after an install. A .p12 and its password
    /// are imported by CertificateStore on load; a pairing file is copied into `Documents/Pairing` here.
    func autoPickupIncomingFiles() {
        autoPickupPairingFiles()
        if CertificateStore.shared.autoImportFromDocuments() {
            certificate = CertificateStore.shared.info
            statusLine = L10n.t("Сертифікат підхоплено з Documents/cert.p12",
                                "Certificate picked up from Documents/cert.p12")
            updateLiveActivity()
        }
    }

    private func autoPickupPairingFiles() {
        let fm = FileManager.default
        let documents = RuntimePaths.documents
        let candidates = [
            documents.appendingPathComponent("ALTPairingFile.mobiledevicepairing"),
            documents.appendingPathComponent("ALTPairingFile.mobiledevicepairingrecord"),
        ]
        let destinationDirectory = documents.appendingPathComponent("Pairing", isDirectory: true)
        try? fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        for source in candidates where fm.fileExists(atPath: source.path) {
            let destination = destinationDirectory.appendingPathComponent(source.lastPathComponent)
            if fm.fileExists(atPath: destination.path) { continue }
            if (try? fm.copyItem(at: source, to: destination)) != nil {
                statusLine = L10n.t("Файл парування підхоплено: \(source.lastPathComponent)", "Pairing file picked up: \(source.lastPathComponent)", ru: "Файл спаривания подхвачен: \(source.lastPathComponent)", de: "Pairing-Datei abgeholt: \(source.lastPathComponent)")
            }
        }
    }

    /// Called when the app comes back to the foreground: a sideloader may have pushed files meanwhile.
    func didBecomeActive() {
        autoPickupIncomingFiles()
        refreshInstalled()
        Task { self.certificate = await CertificateStore.shared.validate() }
        TelegramBotEngine.shared.didBecomeActive()
    }

    // MARK: File pickers for the embedded UI

    func requestPicker(_ kind: PickerKind, p12Password: String? = nil) {
        pendingPassword = p12Password
        picker = kind
    }

    func handlePickedFile(_ url: URL) {
        guard let kind = picker else { return }
        picker = nil
        switch kind {
        case .ipa:
            Task {
                if let error = await install(fileURL: url) { errorMessage = error }
            }
        case .p12:
            let password = pendingPassword ?? ""
            pendingPassword = nil
            Task {
                if let error = await importCertificate(fileURL: url, password: password) {
                    errorMessage = error
                }
            }
        case .pairing:
            pendingPairingName = importPairing(fileURL: url)
        case .apk:
            Task { await AndroidStore.shared.importAPK(from: url) }
        case .provision:
            if let error = importProvisioningProfile(fileURL: url) {
                errorMessage = error
            }
        }
    }

    /// Stores a `.mobileprovision` the user picked as the app's own signature profile. It does not sign anything by
    /// itself — the guests are signed with the imported `.p12` — but it is the file that says how long the signature
    /// lasts (`ProvisioningProfile.embedded`, the scheduler and Settings all read it from here).
    func importProvisioningProfile(fileURL url: URL) -> String? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return L10n.t("Не вдалося прочитати профіль.", "Could not read the profile.")
        }
        guard let profile = ProvisioningProfile.parse(data) else {
            return L10n.t("Це не .mobileprovision: у файлі немає ExpirationDate.",
                          "This is not a .mobileprovision: the file has no ExpirationDate.")
        }
        let directory = RuntimePaths.documents.appendingPathComponent("Profiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("embedded.mobileprovision")
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            return error.localizedDescription
        }
        SideBotScheduler.shared.refresh()
        statusLine = L10n.t("Профіль «\(profile.name)» імпортовано · \(profile.daysRemaining) дн.",
                            "Profile “\(profile.name)” imported · \(profile.daysRemaining) d")
        updateLiveActivity()
        webController?.pushState()
        return nil
    }

    func cancelPicker() {
        picker = nil
        pendingPassword = nil
    }

    func setIDroidURL(_ value: String) {
        idroidURL = value.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(idroidURL, forKey: Self.idroidKey)
    }

    func setVPN(_ result: LoopbackVPN.ProbeResult) {
        switch result {
        case .up(let port):
            vpnStatus = "up"
            vpnDetail = "10.7.0.1:\(port)"
        case .down:
            vpnStatus = "down"
            vpnDetail = ""
        case .unknown:
            vpnStatus = "unknown"
            vpnDetail = ""
        }
    }

    // MARK: Basics

    /// Reads the container's guests again. `installedApps()` opens every guest's `Info.plist`, which is a disk walk:
    /// it runs on a background queue and the list is handed to the main actor when it is ready, so a screen that is
    /// being drawn is never held up by it.
    func refreshInstalled() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let apps = GuestLibrary.shared.installedApps()
            await MainActor.run {
                guard let self else { return }
                self.installed = apps
                GuestLibraryPublisher.shared.reload()
                self.updateLiveActivity()
            }
        }
    }

    func saveServerURL(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(trimmed, forKey: Self.serverKey)
        guard trimmed != serverURL else { return }
        serverURL = trimmed
        updateLiveActivity()
    }

    var certificateDays: Int { certificate?.daysRemaining ?? -1 }

    func updateLiveActivity() {
        let guest = guestStatus
        let detail: String
        switch guest {
        case .running(let name, _): detail = L10n.t("Контейнер: \(name)", "Container: \(name)", ru: "Контейнер: \(name)", de: "Behälter: \(name)")
        case .starting(let name): detail = L10n.t("Запуск: \(name)", "Starting: \(name)", ru: "Запуск: \(name)", de: "Start: \(name)")
        default: detail = "\(serverURL) · \(keeper.mode.title)"
        }
        let expiry = certificate?.expiresAt ?? ProvisioningProfile.embedded()?.expiresAt ?? ProfileExpiry.current()?.expiresAt
        LiveActivityManager.shared.update(status: L10n.t("SideBot працює", "SideBot is running"),
                                          detail: detail,
                                          certificateDays: certificateDays,
                                          expiresAt: expiry)
        SideBotSharedState.write(certificateDays: certificateDays,
                                 mode: keeper.mode,
                                 status: L10n.t("SideBot працює", "SideBot is running"),
                                 detail: detail,
                                 apps: installed.count,
                                 expiresAt: certificate?.expiresAt)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Certificate

    func importCertificate(p12Data: Data, password: String) async -> String? {
        do {
            let info = try CertificateStore.shared.importCertificate(p12Data: p12Data, password: password)
            certificate = info
            _ = await CertificateStore.shared.validate()
            certificate = CertificateStore.shared.info
            statusLine = L10n.t("Сертифікат імпортовано (team \(info.teamID ?? "—"))",
                                "Certificate imported (team \(info.teamID ?? "—"))")
            updateLiveActivity()
            // The embedded page shows the signing state too (the .ipa onboarding step and Settings).
            webController?.pushState()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func importCertificate(fileURL: URL, password: String) async -> String? {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: fileURL) else {
            return L10n.t("Не вдалося прочитати файл .p12.", "Could not read the .p12 file.")
        }
        return await importCertificate(p12Data: data, password: password)
    }

    func removeCertificate() {
        CertificateStore.shared.remove()
        certificate = nil
        updateLiveActivity()
        webController?.pushState()
    }

    func validateCertificate() async {
        certificate = await CertificateStore.shared.validate()
        updateLiveActivity()
    }

    /// Re-reads what is on this phone after a sign-in changed it (Apple's certificate in the Keychain, a profile)
    /// and tells the page.
    func refreshCertificateState() {
        certificate = CertificateStore.shared.info
        updateLiveActivity()
        webController?.pushState()
    }

    // MARK: Install

    func install(fileURL: URL) async -> String? {
        busy = true
        defer { busy = false }
        do {
            let app = try await library.install(ipaAt: fileURL) { [weak self] line in
                Task { @MainActor in self?.statusLine = line }
            }
            refreshInstalled()
            statusLine = L10n.t("Установлено: \(app.displayName)", "Installed: \(app.displayName)", ru: "Установлено: \(app.displayName)", de: "Gegründet: \(app.displayName)")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Downloads an .ipa (deep link / Shortcut / the page's Overview install) and installs it into the container.
    /// `update` carries the streaming download's text, percent, ETA seconds and MB/s while it runs.
    func install(remoteURL: URL, bundleHint: String? = nil, nameHint: String? = nil,
                 update: ((String, Int?, Double?, Double?) -> Void)? = nil) async -> String? {
        busy = true
        defer {
            busy = false
            LiveActivityManager.shared.clearInstall()
        }
        do {
            statusLine = L10n.t("Завантажую \(remoteURL.absoluteString)…", "Downloading \(remoteURL.absoluteString)…", ru: "Загружаю \(remoteURL.absoluteString)…", de: "\(remoteURL.absoluteString) wird geladen…")
            let display = (nameHint?.isEmpty == false ? nameHint! : remoteURL.lastPathComponent)
            LiveActivityManager.shared.updateInstall(name: display, pct: 0, eta: nil)
            let name = nameHint?.isEmpty == false ? nameHint! : (bundleHint ?? "download")
            let local = RuntimePaths.imports.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8)).ipa")
            try? FileManager.default.removeItem(at: local)
            let downloader = RemoteDownloader(label: display, destination: local) { line, pct, eta, speed in
                self.statusLine = line
                update?(line, pct, eta, speed)
            }
            try await downloader.start(from: remoteURL)
            let result = await install(fileURL: local)
            try? FileManager.default.removeItem(at: local)
            return result
        } catch {
            return error.localizedDescription
        }
    }

    func importCertificate(remoteURL: URL, password: String) async -> String? {
        do {
            statusLine = L10n.t("Завантажую сертифікат…", "Downloading the certificate…")
            let (temp, _) = try await URLSession.shared.download(from: remoteURL)
            let data = try Data(contentsOf: temp)
            return await importCertificate(p12Data: data, password: password)
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Remove

    func remove(_ app: GuestApp) {
        do {
            try library.remove(app)
            refreshInstalled()
            statusLine = L10n.t("Видалено: \(app.displayName)", "Removed: \(app.displayName)", ru: "Удалено: \(app.displayName)", de: "Gelöscht: \(app.displayName)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func remove(bundleID: String) {
        guard let app = installed.first(where: { $0.bundleID == bundleID }) else { return }
        remove(app)
    }

    // MARK: Launch

    func launch(_ app: GuestApp, jit: Bool, present: Bool = true) async {
        guard CertificateStore.shared.isConfigured else {
            errorMessage = GuestLibraryError.noCertificate.errorDescription
            return
        }
        guestStatus = .starting(app.displayName)
        updateLiveActivity()
        if jit {
            SideBotLCRuntime.setJITNeeded(true, forAppAtPath: app.appURL.path)
        }
        if let error = await library.sign(path: app.appURL.path, force: true) {
            guestStatus = .failed(error)
            GuestNoticeStore.shared.note(bundle: app.bundleID)
            errorMessage = error
            return
        }
        launchedWithJIT = jit
        GuestRuntimeState.shared.markRunning(bundle: app.bundleID, name: app.displayName)
        GuestNoticeStore.shared.clear(bundle: app.bundleID)
        if present { launchedApp = app }
    }

    func launch(argument: String, jit: Bool) async -> String? {
        guard let app = library.app(matching: argument) else {
            return L10n.t("Не знайшов додаток «\(argument)» у контейнері.", "No installed app matches “\(argument)”.", ru: "Не нашел приложение «\(argument)» в контейнере.", de: "Die Anwendung „\(argument)“ konnte im Container nicht gefunden werden.")
        }
        await launch(app, jit: jit)
        return nil
    }

    func guestStarted(pid: Int32) {
        if let app = launchedApp {
            guestStatus = .running(app.displayName, pid)
            BackgroundServices.notify(title: L10n.t("Контейнер", "Container"),
                                      body: L10n.t("\(app.displayName) запущено (pid \(pid))", "\(app.displayName) is running (pid \(pid))", ru: "\(app.displayName) запущен (pid \(pid))", de: "\(app.displayName) gestartet (pid \(pid))"))
        }
        updateLiveActivity()
    }

    func guestExited(error: String? = nil) {
        if let error {
            guestStatus = .failed(error)
            errorMessage = error
            if let app = launchedApp { GuestNoticeStore.shared.note(bundle: app.bundleID) }
        } else {
            guestStatus = .idle
        }
        launchedApp = nil
        GuestRuntimeState.shared.clear()
        updateLiveActivity()
    }

    // MARK: Refresh all

    @discardableResult
    func refreshAll() async -> RefreshOutcome {
        busy = true
        defer { busy = false }
        guard CertificateStore.shared.isConfigured else {
            errorMessage = GuestLibraryError.noCertificate.errorDescription
            return RefreshOutcome(signed: 0, failures: [], noCertificate: true)
        }
        statusLine = L10n.t("Перепідписую всі додатки…", "Re-signing every app…")
        LiveActivityManager.shared.updateInstall(name: L10n.t("Оновлення додатків", "Updating apps"), pct: 0, eta: nil)
        let result = await library.signAll { done, total in
            Task { @MainActor in
                self.statusLine = L10n.t("Підписано \(done) з \(total)…", "Signed \(done) of \(total)…", ru: "Подписан \(done) с \(total)…", de: "Unterzeichnet \(done) mit \(total)...")
                let pct = total > 0 ? Int(Double(done) * 100.0 / Double(total)) : 0
                LiveActivityManager.shared.updateInstall(name: L10n.t("Оновлення додатків", "Updating apps"), pct: pct, eta: nil)
            }
        }
        refreshInstalled()
        LiveActivityManager.shared.clearInstall()
        // The certificate days and expiry were just re-read by the signer: push them back into the activity.
        updateLiveActivity()
        if result.failures.isEmpty {
            statusLine = L10n.t("Оновлено \(result.signed) додатків.", "Refreshed \(result.signed) app(s).", ru: "Обновлены \(result.signed) приложений.", de: "\(result.signed) der Anhänge aktualisiert.")
        } else {
            statusLine = L10n.t("Оновлено \(result.signed), з помилками \(result.failures.count).", "Refreshed \(result.signed), \(result.failures.count) failed.", ru: "Обновлен \(result.signed), с ошибками \(result.failures.count).", de: "\(result.signed) aktualisiert, mit Fehlern in \(result.failures.count).")
            errorMessage = result.failures.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        }
        return RefreshOutcome(signed: result.signed, failures: result.failures, noCertificate: false)
    }

    // MARK: Keep-alive

    func setKeepAlive(_ mode: KeepAliveMode) {
        keeper.setMode(mode)
        BackgroundServices.notify(title: L10n.t("Фон", "Background"),
                                  body: L10n.t("Режим утримання: \(mode.title)", "Keep-alive mode: \(mode.title)", ru: "Режим содержания: \(mode.title)", de: "Wartungsmodus: \(mode.title)"))
        statusLine = L10n.t("Утримання фону: \(mode.title)", "Background keep-alive: \(mode.title)", ru: "Содержание фона: \(mode.title)", de: "Beibehaltung des Hintergrunds: \(mode.title)")
        updateLiveActivity()
    }

    // MARK: Deep links

    func handle(url: URL) {
        if url.isFileURL {
            acceptIncomingFile(url)
            return
        }
        guard let link = SideBotDeepLink.parse(url) else {
            errorMessage = L10n.t("Невідoма команда: \(url.absoluteString)", "Unknown command: \(url.absoluteString)", ru: "Неизвестная команда: \(url.absoluteString)", de: "Unbekannter Befehl: \(url.absoluteString)")
            return
        }
        Task { await self.perform(link) }
    }

    /// "Open in SideBot" from the Share Sheet / Files: .ipa installs, .p12 goes to Settings for its password,
    /// a pairing file is stored for the sideloader.
    func acceptIncomingFile(_ url: URL) {
        RuntimePaths.prepareDirectories()
        let name = url.lastPathComponent.lowercased()
        let local = RuntimePaths.imports.appendingPathComponent("incoming-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        try? FileManager.default.copyItem(at: url, to: local)
        let source = FileManager.default.fileExists(atPath: local.path) ? local : url

        if name.hasSuffix(".ipa") {
            selectedTab = .container
            Task {
                if let error = await self.install(fileURL: source) { self.errorMessage = error }
            }
        } else if name.hasSuffix(".p12") || name.hasSuffix(".pfx") {
            sheet = .settings
            pendingP12URL = source
        } else {
            sheet = .settings
            pendingPairingName = importPairing(fileURL: source)
        }
    }

    /// Stores a pairing record in `Documents/Pairing` as `ALTPairingFile.mobiledevicepairing`, the name the
    /// in-process sideloader prefers, so an import becomes the record it uses whatever the file was called
    /// (`rp_pairing_file.plist`, `ALTPairingFile.mobiledevicepairing`, …).
    @discardableResult
    func importPairing(fileURL: URL) -> String? {
        RuntimePaths.prepareDirectories()
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(SideloaderClient.recordName)
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: fileURL, to: destination)
            statusLine = L10n.t("Файл парування збережено: \(destination.lastPathComponent)", "Pairing file saved: \(destination.lastPathComponent)", ru: "Файл спаривания сохранен: \(destination.lastPathComponent)", de: "Pairing-Datei gespeichert: \(destination.lastPathComponent)")
            return destination.lastPathComponent
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// The pairing records in `Documents/Pairing`: the app's own self-paired file first, then an import. The
    /// scratch files a pairing run keeps beside them (`pair_host_alt_irk`) are not records and are left out —
    /// counting one once made the app think a record existed when it did not.
    var pairingFiles: [String] {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return SideloaderClient.orderedPairingNames(files)
    }

    func perform(_ link: SideBotDeepLink) async {
        switch link {
        case .install(let remote, let bundle, let name):
            selectedTab = .container
            if let error = await install(remoteURL: remote, bundleHint: bundle, nameHint: name) {
                errorMessage = error
            }
        case .launch(let guest, let jit):
            selectedTab = .container
            if let error = await launch(argument: guest, jit: jit) {
                errorMessage = error
            }
        case .refreshAll:
            await refreshAll()
        case .keepAlive(let mode):
            setKeepAlive(mode)
        case .importCertificate(let remote, let password):
            sheet = .settings
            if let error = await importCertificate(remoteURL: remote, password: password) {
                errorMessage = error
            }
        case .open(let tab):
            open(tab: tab)
        case .tailcat(let config):
            var value = config
            value.save()
            RemotePairingStore.shared.tailcat = value
            RemotePairingStore.shared.refreshFromDiscovery()
            statusLine = L10n.t("tailcat: налаштування збережено (релей \(value.relay))", "tailcat: settings saved (relay \(value.relay))", ru: "tailcat: настройка сохранена (релей \(value.relay))", de: "tailcat: Einstellung gespeichert (Relais \(value.relay))")
        case .rom(let key):
            selectedTab = .container
            ContainerState.shared.mode = .roms
            guard let key, !key.isEmpty else { return }
            if let profile = RomStore.shared.profiles.first(where: { $0.id == key || $0.name == key }) {
                RomStore.shared.activate(profile)
            }
        case .localRestart:
            KernariumRuntime.shared.restartLocal()
        case .mcp(let on):
            MCPServer.shared.enabled = on
        case .games(let url):
            gameBrowser = GameBrowserRequest(url: url ?? GameBrowserTarget.defaultURL)
        }
    }

    /// Deep links and the web bridge ask for a tab by name; the panels of the older layout open as panels.
    func open(tab: SideBotTab) {
        switch tab {
        case .sidebot, .container, .appStore, .autoclicker, .linux:
            selectedTab = tab
        case .android:
            sheet = .android
        case .settings:
            sheet = .settings
        }
    }
}
