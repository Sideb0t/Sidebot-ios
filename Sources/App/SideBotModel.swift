import Combine
import Foundation
import SwiftUI
import UIKit
import WidgetKit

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
            case .starting(let name): return L10n.t("Запускаю \(name)…", "Starting \(name)…")
            case .running(let name, let pid): return L10n.t("\(name) працює (pid \(pid))", "\(name) is running (pid \(pid))")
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

    let keeper = BackgroundKeeper.shared
    private let library = GuestLibrary.shared
    private var keeperCancellable: AnyCancellable?

    private static let serverKey = "serverURL"

    private init() {
        serverURL = UserDefaults.standard.string(forKey: Self.serverKey) ?? "http://127.0.0.1:8080"
        SideBotLCRuntime.prepareHost(withURLScheme: "sidebot")
        RuntimePaths.prepareDirectories()
        CertificateStore.shared.load()
        refreshInstalled()
        keeper.restore()
        // Views read `model.keeper.mode`; pass the keeper's changes through so they refresh.
        keeperCancellable = keeper.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        Task { self.certificate = await CertificateStore.shared.validate() }
        updateLiveActivity()
    }

    // MARK: Basics

    func refreshInstalled() {
        installed = library.installedApps()
        updateLiveActivity()
    }

    func saveServerURL(_ value: String) {
        serverURL = value.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(serverURL, forKey: Self.serverKey)
        updateLiveActivity()
    }

    var certificateDays: Int { certificate?.daysRemaining ?? -1 }

    func updateLiveActivity() {
        let guest = guestStatus
        let detail: String
        switch guest {
        case .running(let name, _): detail = L10n.t("Контейнер: \(name)", "Container: \(name)")
        case .starting(let name): detail = L10n.t("Запуск: \(name)", "Starting: \(name)")
        default: detail = "\(serverURL) · \(keeper.mode.title)"
        }
        LiveActivityManager.shared.update(status: L10n.t("SideBot працює", "SideBot is running"),
                                          detail: detail,
                                          certificateDays: certificateDays)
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
    }

    func validateCertificate() async {
        certificate = await CertificateStore.shared.validate()
        updateLiveActivity()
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
            statusLine = L10n.t("Установлено: \(app.displayName)", "Installed: \(app.displayName)")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Downloads an .ipa (deep link / Shortcut) and installs it.
    func install(remoteURL: URL, bundleHint: String? = nil, nameHint: String? = nil) async -> String? {
        busy = true
        defer { busy = false }
        do {
            statusLine = L10n.t("Завантажую \(remoteURL.absoluteString)…", "Downloading \(remoteURL.absoluteString)…")
            let (temp, response) = try await URLSession.shared.download(from: remoteURL)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                return L10n.t("Сервер повернув код \(http.statusCode).", "The server returned \(http.statusCode).")
            }
            let name = nameHint?.isEmpty == false ? nameHint! : (bundleHint ?? "download")
            let local = RuntimePaths.imports.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8)).ipa")
            try? FileManager.default.removeItem(at: local)
            try FileManager.default.moveItem(at: temp, to: local)
            return await install(fileURL: local)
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
            statusLine = L10n.t("Видалено: \(app.displayName)", "Removed: \(app.displayName)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Launch

    func launch(_ app: GuestApp, jit: Bool) async {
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
            errorMessage = error
            return
        }
        launchedWithJIT = jit
        launchedApp = app
    }

    func launch(argument: String, jit: Bool) async -> String? {
        guard let app = library.app(matching: argument) else {
            return L10n.t("Не знайшов додаток «\(argument)» у контейнері.", "No installed app matches “\(argument)”.")
        }
        await launch(app, jit: jit)
        return nil
    }

    func guestStarted(pid: Int32) {
        if let app = launchedApp {
            guestStatus = .running(app.displayName, pid)
        }
        updateLiveActivity()
    }

    func guestExited(error: String? = nil) {
        if let error {
            guestStatus = .failed(error)
            errorMessage = error
        } else {
            guestStatus = .idle
        }
        launchedApp = nil
        updateLiveActivity()
    }

    // MARK: Refresh all

    func refreshAll() async {
        busy = true
        defer { busy = false }
        guard CertificateStore.shared.isConfigured else {
            errorMessage = GuestLibraryError.noCertificate.errorDescription
            return
        }
        statusLine = L10n.t("Перепідписую всі додатки…", "Re-signing every app…")
        let result = await library.signAll { done, total in
            Task { @MainActor in
                self.statusLine = L10n.t("Підписано \(done) з \(total)…", "Signed \(done) of \(total)…")
            }
        }
        refreshInstalled()
        if result.failures.isEmpty {
            statusLine = L10n.t("Оновлено \(result.signed) додатків.", "Refreshed \(result.signed) app(s).")
        } else {
            statusLine = L10n.t("Оновлено \(result.signed), з помилками \(result.failures.count).",
                                "Refreshed \(result.signed), \(result.failures.count) failed.")
            errorMessage = result.failures.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        }
    }

    // MARK: Keep-alive

    func setKeepAlive(_ mode: KeepAliveMode) {
        keeper.setMode(mode)
        statusLine = L10n.t("Утримання фону: \(mode.title)", "Background keep-alive: \(mode.title)")
        updateLiveActivity()
    }

    // MARK: Deep links

    func handle(url: URL) {
        if url.isFileURL {
            acceptIncomingFile(url)
            return
        }
        guard let link = SideBotDeepLink.parse(url) else {
            errorMessage = L10n.t("Невідoма команда: \(url.absoluteString)", "Unknown command: \(url.absoluteString)")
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
            selectedTab = .settings
            pendingP12URL = source
        } else {
            selectedTab = .settings
            pendingPairingName = importPairing(fileURL: source)
        }
    }

    /// Stores a pairing record in `Documents/Pairing`. This host's runtime does not consume it (SideStore's
    /// XPC/Idevice support is not vendored); it is kept for the SideBot sideloader flows.
    @discardableResult
    func importPairing(fileURL: URL) -> String? {
        RuntimePaths.prepareDirectories()
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(fileURL.lastPathComponent)
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: fileURL, to: destination)
            statusLine = L10n.t("Файл парування збережено: \(destination.lastPathComponent)",
                                "Pairing file saved: \(destination.lastPathComponent)")
            return destination.lastPathComponent
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    var pairingFiles: [String] {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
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
            selectedTab = .settings
            if let error = await importCertificate(remoteURL: remote, password: password) {
                errorMessage = error
            }
        case .open(let tab):
            selectedTab = tab
        }
    }
}
