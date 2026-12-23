import Darwin
import Foundation
import UIKit
import ZIPFoundation

/// The HTTPS manifest reflector. This build ships with the SideBot Cloudflare Worker (`scripts/ota-reflector-worker.js`)
/// on the project's own free `workers.dev` subdomain; it only turns the query parameters into the OTA plist.
enum OTAEndpoint {
    static let defaultReflector = "https://sidebot-ota.sidebot.workers.dev"

    /// What a fresh install shows: the stored reflector, or the built-in default while the user has never touched the
    /// setting. A cleared setting is stored as an empty string and turns the no-VPN install off, so the default does
    /// not quietly come back.
    static func reflectorSetting() -> String {
        guard WebSettings.value("ota_reflector") != nil else { return defaultReflector }
        return WebSettings.string("ota_reflector").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One signed `.ipa` prepared for the iOS system installer: the file lives in `Documents/OTA/<id>.ipa` and a
/// manifest describes where to fetch it. The local HTTP server serves both; `itms-services://` opens the manifest
/// in iOS's own installer, which downloads the `.ipa` over loopback and installs it — no pairing file, no VPN.
///
/// iOS only accepts an **HTTPS** manifest URL with a trusted certificate. A manifest on `127.0.0.1` is plain HTTP
/// (or an untrusted self-signed certificate), so the app asks a tiny HTTPS reflector to serve the same plist:
/// `https://<reflector>?ipa=http://127.0.0.1:8080/ota/<id>.ipa&bundle=...&name=...&version=...`. The IPA itself
/// stays on `http://127.0.0.1:8080/ota/<id>.ipa`, which iOS does allow (and it never leaves the phone). The
/// reflector script is `scripts/ota-reflector-worker.js`; its URL is set in Settings or by `ota_config`.
struct OTAItem: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var bundleID: String
    var version: String
    var build: String
    var createdAt: Date

    var ipaFileName: String { "\(id).ipa" }
    var iconFileName: String { "\(id).png" }
}

@MainActor
final class OTAStore: ObservableObject {
    static let shared = OTAStore()

    @Published private(set) var items: [OTAItem] = []
    private let fm = FileManager.default
    private var loaded = false

    private init() {}

    // MARK: Paths

    var root: URL {
        RuntimePaths.documents.appendingPathComponent("OTA", isDirectory: true)
    }

    func ipaURL(for item: OTAItem) -> URL { root.appendingPathComponent(item.ipaFileName) }
    func iconURL(for item: OTAItem) -> URL { root.appendingPathComponent(item.iconFileName) }
    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private func ensureRoot() {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func reload() {
        ensureRoot()
        let data = (try? Data(contentsOf: indexURL)) ?? Data()
        items = (try? JSONDecoder().decode([OTAItem].self, from: data)) ?? []
        loaded = true
    }

    private func loadIfNeeded() {
        if !loaded { reload() }
    }

    private func save() {
        ensureRoot()
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    func item(id: String) -> OTAItem? {
        loadIfNeeded()
        return items.first { $0.id == id }
    }

    // MARK: Reflector

    /// The HTTPS reflector base URL (Settings / `ota_config`), e.g. `https://sidebot-ota.sidebot.workers.dev`.
    var reflector: String { OTAEndpoint.reflectorSetting() }

    var hasReflector: Bool {
        let value = reflector.lowercased()
        return value.hasPrefix("https://") && value.count > "https://".count
    }

    /// The local IPA URL iOS's installer downloads from (loopback only).
    func localIPAURLString(for item: OTAItem) -> String {
        "http://127.0.0.1:\(LocalBotServer.defaultPort)/ota/\(item.id).ipa"
    }

    /// The plain-HTTP manifest the app's own server answers (useful to inspect or to proxy through the reflector).
    func localManifestURLString(for item: OTAItem) -> String {
        "http://127.0.0.1:\(LocalBotServer.defaultPort)/ota/\(item.id)/manifest.plist"
    }

    /// The HTTPS manifest URL. A template may use `{ipa}`, `{bundle}`, `{name}`, `{version}`; otherwise the values
    /// are appended as query parameters, which is what `scripts/ota-reflector-worker.js` reads.
    func manifestURLString(for item: OTAItem) -> String? {
        let base = reflector
        guard hasReflector else { return nil }
        let values: [String: String] = [
            "ipa": localIPAURLString(for: item),
            "bundle": item.bundleID,
            "name": item.title,
            "version": item.version,
        ]
        if base.contains("{") {
            var out = base
            for (key, value) in values {
                out = out.replacingOccurrences(of: "{\(key)}", with: Self.encode(value))
            }
            return out
        }
        let query = values.keys.sorted().map { "\($0)=\(Self.encode(values[$0] ?? ""))" }.joined(separator: "&")
        var trimmed = base
        while trimmed.hasSuffix("&") || trimmed.hasSuffix("?") { trimmed.removeLast() }
        return trimmed + (trimmed.contains("?") ? "&" : "?") + query
    }

    /// `itms-services://?action=download-manifest&url=<manifest>` for iOS's installer. `nil` when no HTTPS
    /// reflector is set: iOS 7.1+ refuses a non-HTTPS manifest URL, so an HTTP link would only show an error.
    func itmsURL(for item: OTAItem) -> URL? {
        guard let manifest = manifestURLString(for: item) else { return nil }
        return Self.itmsURL(manifest: manifest)
    }

    static func itmsURL(manifest: String) -> URL? {
        let encoded = encode(manifest)
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    /// The manifest the local server returns (and the reflector returns the same XML).
    func manifestXML(for item: OTAItem, ipaURLString: String, iconURLString: String? = nil) -> Data? {
        var assets: [[String: Any]] = [
            ["kind": "software-package", "url": ipaURLString],
        ]
        if let iconURLString, fm.fileExists(atPath: iconURL(for: item).path) {
            assets.append(["kind": "display-image", "needs-shine": false, "url": iconURLString])
            assets.append(["kind": "full-size-image", "needs-shine": false, "url": iconURLString])
        }
        let metadata: [String: Any] = [
            "bundle-identifier": item.bundleID,
            "bundle-version": item.version,
            "kind": "software",
            "title": item.title,
        ]
        let plist: [String: Any] = ["items": [["assets": assets, "metadata": metadata]]]
        return try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    func manifestXML(for item: OTAItem, host: String) -> Data? {
        let ipa = "http://\(host)/ota/\(item.id).ipa"
        let hasIcon = fm.fileExists(atPath: iconURL(for: item).path)
        return manifestXML(for: item, ipaURLString: ipa, iconURLString: hasIcon ? "http://\(host)/ota/\(item.id).png" : nil)
    }

    // MARK: Prepare

    /// Packages an already-signed `.app` bundle into `Documents/OTA/<id>.ipa` and records its manifest data.
    /// Returns only after the archive is fully written.
    func prepare(signedAppDir: String, title: String? = nil,
                 progress: @escaping (String) -> Void) async throws -> OTAItem {
        loadIfNeeded()
        ensureRoot()
        let appURL = URL(fileURLWithPath: signedAppDir, isDirectory: true)
        guard fm.fileExists(atPath: appURL.path), appURL.pathExtension.lowercased() == "app" else {
            throw OTAError.notAnApp
        }
        let info = (NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")) as? [String: Any]) ?? [:]
        let bundleID = (info["CFBundleIdentifier"] as? String) ?? appURL.deletingPathExtension().lastPathComponent
        let version = (info["CFBundleShortVersionString"] as? String) ?? "1.0"
        let build = (info["CFBundleVersion"] as? String) ?? "1"
        let name = title
            ?? (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
        let item = OTAItem(id: id, title: name, bundleID: bundleID, version: version, build: build, createdAt: Date())

        let iconData = Self.iconData(in: appURL)
        let destination = ipaURL(for: item)
        let staging = root.appendingPathComponent(".stage-\(id)", isDirectory: true)
        let payload = staging.appendingPathComponent("Payload", isDirectory: true)
        let appName = appURL.lastPathComponent
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        let stagedApp = payload.appendingPathComponent(appName, isDirectory: true)

        progress(L10n.t("Готую .ipa для системного інсталятора…", "Preparing the .ipa for the system installer…"))
        try Self.cloneOrCopy(from: appURL, to: stagedApp)

        let stagedIPA = staging.appendingPathComponent(item.ipaFileName)
        let payloadURL = payload
        let stagedIPAURL = stagedIPA
        progress(L10n.t("Пакую \(name) у .ipa…", "Packaging \(name) into an .ipa…"))
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        // The archive root has to be `Payload/<name>.app`; zip the Payload folder keeping its name.
                        // Stored, not deflated: iOS's installer downloads this from 127.0.0.1 over loopback, where
                        // the bytes arrive far faster than the phone can compress 200 MB — the deflate pass was
                        // the whole wait, and it bought nothing on a link that never leaves the device.
                        try FileManager.default.zipItem(at: payloadURL, to: stagedIPAURL, shouldKeepParent: true,
                                                        compressionMethod: .none)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: stagedIPA, to: destination)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        try? fm.removeItem(at: staging)

        if let iconData {
            try? iconData.write(to: iconURL(for: item), options: .atomic)
        }
        // A newer package replaces the older one for the same bundle: one on-disk .ipa per app.
        for old in items where old.bundleID == bundleID && old.id != item.id {
            removeFiles(for: old)
        }
        items.removeAll { $0.bundleID == bundleID || $0.id == item.id }
        items.insert(item, at: 0)
        save()
        let bytes = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        SideBotDiagLog.log("ota: prepared id=\(item.id) bundle=\(bundleID) version=\(version) bytes=\(bytes)")
        progress(L10n.t("Готово: \(name) · \(bundleID)", "Done: \(name) · \(bundleID)"))
        return item
    }

    private func removeFiles(for item: OTAItem) {
        try? fm.removeItem(at: ipaURL(for: item))
        try? fm.removeItem(at: iconURL(for: item))
    }

    /// Deletes an item's `.ipa` and its icon.
    func remove(_ item: OTAItem) {
        loadIfNeeded()
        removeFiles(for: item)
        items.removeAll { $0.id == item.id }
        save()
    }

    func removeAll() {
        loadIfNeeded()
        for item in items { removeFiles(for: item) }
        items = []
        save()
    }

    /// Opens the `itms-services://` link in iOS's installer. Returns whether the system accepted to open it;
    /// whether the user then confirms the install is outside the app's control. On success the app also holds a
    /// background task: iOS's installer fetches `http://127.0.0.1:8080/ota/<id>.ipa` from this same process after
    /// SideBot leaves the screen, and a suspended app would drop the connection.
    func open(_ url: URL) async -> Bool {
        let opened = await withCheckedContinuation { continuation in
            UIApplication.shared.open(url, options: [:]) { ok in
                continuation.resume(returning: ok)
            }
        }
        if opened { holdForInstaller() }
        return opened
    }

    @MainActor private var installerHold: (() -> Void)?
    @MainActor private var installerHoldGen = 0

    /// Background allowance for the system installer's download (90 s, or until the next install replaces it).
    /// Nested with `BackgroundRun.hold` in `serveFile`, so the stream itself keeps the app alive too.
    @MainActor
    func holdForInstaller(seconds: TimeInterval = 90) {
        installerHold?()
        installerHoldGen += 1
        let gen = installerHoldGen
        let release = BackgroundRun.hold("sidebot.ota.wait")
        installerHold = release
        SideBotDiagLog.log("ota: background hold for the system installer (\(Int(seconds)) s)")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if installerHoldGen == gen, let current = installerHold {
                current()
                installerHold = nil
                SideBotDiagLog.log("ota: background hold ended")
            }
        }
    }

    /// The JSON row the page's `/ota` listing returns.
    func row(for item: OTAItem) -> [String: Any] {
        var row: [String: Any] = [
            "id": item.id,
            "title": item.title,
            "bundle": item.bundleID,
            "version": item.version,
            "build": item.build,
            "ipa_url": localIPAURLString(for: item),
            "manifest_url": localManifestURLString(for: item),
            "size": ((try? ipaURL(for: item).resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0,
        ]
        if let itms = manifestURLString(for: item) {
            row["https_manifest_url"] = itms
            let itmsURL = Self.itmsURL(manifest: itms)?.absoluteString ?? ""
            row["itms_url"] = itmsURL
        }
        return row
    }

    // MARK: Helpers

    private static func encode(_ value: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func cloneOrCopy(from source: URL, to destination: URL) throws {
        let cloned = source.path.withCString { src in
            destination.path.withCString { dst in
                clonefile(src, dst, 0)
            }
        }
        if cloned == 0 { return }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    /// The app's primary icon as PNG, the same lookup `GuestApp.icon` uses.
    private static func iconData(in appURL: URL) -> Data? {
        guard let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let icons = info["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String]
        else { return nil }
        var names = files.reversed().flatMap { ["\($0)@3x", "\($0)@2x", $0] }
        if let iconName = primary["CFBundleIconName"] as? String {
            names.insert(contentsOf: ["\(iconName)@3x", "\(iconName)@2x", iconName], at: 0)
        }
        for name in names {
            let url = appURL.appendingPathComponent(name.hasSuffix(".png") ? name : name + ".png")
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
        }
        return nil
    }
}

enum OTAError: LocalizedError {
    case notAnApp

    var errorDescription: String? {
        switch self {
        case .notAnApp:
            return L10n.t("Підписаний бандл .app не знайдено.", "The signed .app bundle was not found.")
        }
    }
}
