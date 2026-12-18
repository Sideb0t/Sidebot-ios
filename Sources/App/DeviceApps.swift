import Combine
import Foundation
import UIKit

/// One app as it is installed on the iPhone itself (not inside SideBot's container).
struct DeviceApp: Identifiable, Codable, Hashable {
    var bundleID: String
    var name: String
    var version: String
    var build: String?
    var teamID: String?
    var expiresAt: Date?
    var installedAt: Date?
    /// `sideloader` for the cache the sideloader pushes over HouseArrest, `InstallationProxy` when a pairing
    /// client answered, `local` for an entry typed in by hand.
    var source: String

    var id: String { bundleID }

    var subtitle: String {
        var parts: [String] = []
        if !version.isEmpty { parts.append("v\(version)") }
        if let teamID, !teamID.isEmpty { parts.append(teamID) }
        return parts.joined(separator: " · ")
    }
}

/// The apps installed on the phone, kept apart from the container's guests: `SideBot → Мої додатки` lists what is
/// on the iPhone, while guest apps live only in the Контейнер tab.
///
/// Two sources feed it, in this order:
/// 1. **InstallationProxy** — the real device list, read through a pairing record. It needs a pairing client in
///    the build (`idevice` behind the in-app sideloader); `status` says whether one is linked, and the list is used
///    when it is.
/// 2. **The sideloader's cache** — `Documents/DeviceApps/apps.json`, which the SideBot sideloader pushes over
///    HouseArrest after each install together with the app's icon. This is what a build without a pairing client
///    shows, and it is labelled as such in Settings.
/// One read of the phone's app list, off the main actor: the pairing client's answer or the sideloader's cache.
struct DeviceAppsAnswer: Sendable {
    var apps: [DeviceApp]
    /// `proxy` when a pairing client answered, `cache` when the list came from the sideloader's file.
    var source: String
}

@MainActor
final class DeviceAppsStore: ObservableObject {
    static let shared = DeviceAppsStore()

    @Published private(set) var apps: [DeviceApp] = []
    @Published private(set) var sourceLabel: String = ""
    @Published private(set) var lastError: String?
    @Published private(set) var installationProxyStatus: String = ""

    private let fm = FileManager.default
    /// Which read the list on screen came from, so a slower read that lands later cannot replace a newer one.
    private var generation = 0
    /// Decoded icons by bundle id; see `icon(for:)`.
    private var iconCache: [String: UIImage] = [:]
    private var iconMisses: Set<String> = []

    private init() {
        installationProxyStatus = InstallationProxy.status
        reload()
    }

    var root: URL { RuntimePaths.documents.appendingPathComponent("DeviceApps", isDirectory: true) }
    var iconDirectory: URL { root.appendingPathComponent("Icons", isDirectory: true) }

    private var candidateFiles: [URL] {
        [root.appendingPathComponent("apps.json"),
         RuntimePaths.documents.appendingPathComponent("installed.json"),
         ]
    }

    /// Reads the list again. The read itself — the pairing client's answer, which dials the sideloader and can wait
    /// seconds for it, and the cache files — happens off the main actor: at launch this is one of the calls that used
    /// to hold the first frame back (#52539).
    func reload() {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: iconDirectory, withIntermediateDirectories: true)
        kickDiscoveryIfNeeded()
        generation += 1
        let wanted = generation
        let cacheFiles = candidateFiles
        Task.detached(priority: .userInitiated) {
            let answer = DeviceAppsStore.read(cacheFiles: cacheFiles)
            await MainActor.run { self.apply(answer, generation: wanted) }
        }
    }

    /// The list as one read of it came back: the pairing client's answer, or the cache, or nothing.
    nonisolated static func read(cacheFiles: [URL]) -> DeviceAppsAnswer {
        if let response = InstallationProxy.availableList() {
            return DeviceAppsAnswer(apps: response, source: "proxy")
        }
        var merged: [String: DeviceApp] = [:]
        for url in cacheFiles {
            guard let data = try? Data(contentsOf: url) else { continue }
            for app in DeviceAppsStore.decode(data) {
                merged[app.bundleID] = app
            }
        }
        let apps = merged.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return DeviceAppsAnswer(apps: apps, source: "cache")
    }

    private func apply(_ answer: DeviceAppsAnswer, generation: Int) {
        guard generation == self.generation else { return }
        forgetIcons()
        apps = answer.apps
        if answer.source == "proxy" {
            lastError = nil
            sourceLabel = L10n.t("InstallationProxy · \(answer.apps.count)", "InstallationProxy · \(answer.apps.count)", ru: "InstallationProxy · \(answer.apps.count)", de: "InstallationProxy · \(answer.apps.count)")
        } else {
            sourceLabel = answer.apps.isEmpty
                ? L10n.t("кеш sideloader порожній", "sideloader cache is empty")
                : L10n.t("кеш sideloader · \(answer.apps.count)", "sideloader cache · \(answer.apps.count)", ru: "кэш sideloader · \(answer.apps.count)", de: "Cache-Sideloader · \(answer.apps.count)")
        }
    }

    /// Browses the local link in the background when the endpoint list is stale, and reads the device list again
    /// once it changed. This is what makes the first sync find the RPPairing port without the user pressing
    /// anything twice: at launch nothing is discovered yet, so `reload()` answers from the cache and this runs.
    private func kickDiscoveryIfNeeded() {
        guard SideloaderClient.isReal, SideloaderEndpoints.needsRefresh else { return }
        Task { @MainActor in
            if await SideloaderEndpoints.refresh() { self.reload() }
        }
    }

    /// Reads an `apps.json` pushed by the sideloader (HouseArrest) or picked in Files.
    func ingest(url: URL) -> String? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return L10n.t("Не вдалося прочитати файл.", "Could not read the file.")
        }
        let decoded = DeviceAppsStore.decode(data)
        guard !decoded.isEmpty else {
            return L10n.t("У файлі немає списку додатків.", "The file carries no app list.")
        }
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: root.appendingPathComponent("apps.json"))
        reload()
        return nil
    }

    func save(_ list: [DeviceApp]) {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: root.appendingPathComponent("apps.json"))
        }
        apps = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sourceLabel = L10n.t("кеш sideloader · \(apps.count)", "sideloader cache · \(apps.count)", ru: "кэш sideloader · \(apps.count)", de: "Cache-Sideloader · \(apps.count)")
    }

    /// A locally stored icon the sideloader pushed beside the list.
    ///
    /// Decoded once per bundle id and kept: the Settings list asks for every row's icon on each redraw, and reading a
    /// PNG off disk there is what made scrolling that list stutter (#52559). `forgetIcons` drops them with the list.
    func icon(for bundleID: String) -> UIImage? {
        guard RuntimePaths.isSafeBundleID(bundleID) else { return nil }
        if let cached = iconCache[bundleID] { return cached }
        if iconMisses.contains(bundleID) { return nil }
        for ext in ["png", "jpg"] {
            let url = iconDirectory.appendingPathComponent("\(bundleID).\(ext)")
            if let image = UIImage(contentsOfFile: url.path) {
                iconCache[bundleID] = image
                return image
            }
        }
        iconMisses.insert(bundleID)
        return nil
    }

    /// Drops the decoded icons, so a new list reads its own.
    func forgetIcons() {
        iconCache.removeAll()
        iconMisses.removeAll()
    }

    func saveIcon(_ data: Data, for bundleID: String) {
        guard RuntimePaths.isSafeBundleID(bundleID) else { return }
        try? fm.createDirectory(at: iconDirectory, withIntermediateDirectories: true)
        try? data.write(to: iconDirectory.appendingPathComponent("\(bundleID).png"))
    }

    func first(where bundleID: String) -> DeviceApp? {
        apps.first { $0.bundleID == bundleID }
    }

    // MARK: Cache formats

    nonisolated static func decode(_ data: Data) -> [DeviceApp] {
        let object = try? JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]
        if let array = object as? [[String: Any]] {
            rows = array
        } else if let dictionary = object as? [String: Any],
                  let array = (dictionary["apps"] as? [[String: Any]]) ?? (dictionary["installed"] as? [[String: Any]]) {
            rows = array
        } else {
            return []
        }
        return rows.compactMap { row -> DeviceApp? in
            let bundle = (row["bundle"] as? String) ?? (row["b"] as? String) ?? (row["bundleID"] as? String)
                ?? (row["CFBundleIdentifier"] as? String) ?? ""
            guard !bundle.isEmpty else { return nil }
            let name = (row["name"] as? String) ?? (row["n"] as? String) ?? bundle
            let version = (row["version"] as? String) ?? (row["v"] as? String) ?? ""
            return DeviceApp(bundleID: bundle,
                             name: name,
                             version: version,
                             build: row["build"] as? String,
                             teamID: (row["team"] as? String) ?? (row["teamID"] as? String),
                             expiresAt: date(row["expires"] ?? row["e"]),
                             installedAt: date(row["installed"] ?? row["date"]),
                             source: "sideloader")
        }
    }

    nonisolated private static func date(_ value: Any?) -> Date? {
        if let string = value as? String {
            let iso = ISO8601DateFormatter()
            if let date = iso.date(from: string) { return date }
            let plain = DateFormatter()
            plain.dateFormat = "yyyy-MM-dd"
            return plain.date(from: string)
        }
        if let number = value as? Double, number > 0 {
            return Date(timeIntervalSince1970: number > 1_600_000_000 ? number : number)
        }
        if let number = value as? Int, number > 0 {
            return Date(timeIntervalSince1970: TimeInterval(number))
        }
        return nil
    }
}

/// The InstallationProxy side of the device list.
///
/// Reading the phone's installed apps needs the `installation_proxy` service of a paired device, which needs a
/// pairing client (the `idevice` crate behind the in-app sideloader, or an equivalent). `status` reports exactly
/// whether one is linked, and `availableList()` returns nil instead of guessing. When a client is linked, its
/// list is decoded with the same `DeviceApp` shape the cache uses.
enum InstallationProxy {
    /// Frameworks a pairing client would be embedded as.
    private static let candidates = ["SideBotPairing", "IDeviceKit"]

    private static var linkedHandle: UnsafeMutableRawPointer?

    static var isLinked: Bool {
        if linkedHandle != nil { return true }
        for name in candidates {
            if let handle = dlopen("\(name).framework/\(name)", RTLD_LAZY | RTLD_NOLOAD) {
                linkedHandle = handle
                return true
            }
        }
        return false
    }

    static var status: String {
        if SideloaderClient.isReal {
            return L10n.t("sideloader у застосунку (через LocalDevVPN)", "in-app sideloader (via LocalDevVPN)",
                          ru: "sideloader в приложении (через LocalDevVPN)", de: "sideloader in der App (über LocalDevVPN)")
        }
        if isLinked {
            return L10n.t("клієнт парування підключено", "pairing client is linked")
        }
        return L10n.t("InstallationProxy недоступний: у збірці немає клієнта парування (sideloader / idevice)",
                      "InstallationProxy unavailable: this build carries no pairing client (sideloader / idevice)")
    }

    static var hasPairingRecord: Bool {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.contains { $0.hasSuffix(".mobiledevicepairing") || $0.hasSuffix(".mobiledevicepairingrecord") }
    }

    /// The real list, when a pairing client is linked. The in-app sideloader is asked first (it needs no VPN), then
    /// the dlopen'd client's C entry point is looked up by name so the app still builds and runs without it.
    ///
    /// Called from a background read (`DeviceAppsStore.read`), never from the launch path: an address that is stale
    /// makes `SideloaderClient.listApps` wait for the timeout, and several of those in a row on the main thread are
    /// what made the first frame late.
    nonisolated static func availableList() -> [DeviceApp]? {
        // Only addresses that are known to answer are dialled: pairing + tunnel + provisioning takes seconds
        // each, and this runs on the main thread, so nothing is tried just in case. With nothing discovered yet
        // the answer is the cache, and discovery calls back (see DeviceAppsStore.kickDiscoveryIfNeeded).
        if SideloaderClient.isReal, let pairing = SideloaderClient.pairingFile, SideloaderEndpoints.hasLiveEndpoint {
            for endpoint in SideloaderClient.defaultEndpoints {
                if let apps = SideloaderClient.listApps(endpoint: endpoint, pairing: pairing) { return apps }
            }
        }
        guard isLinked, hasPairingRecord else { return nil }
        typealias ListFunction = @convention(c) () -> UnsafeMutablePointer<CChar>?
        guard let handle = linkedHandle, let symbol = dlsym(handle, "sb_device_apps_json") else { return nil }
        let function = unsafeBitCast(symbol, to: ListFunction.self)
        guard let pointer = function() else { return nil }
        defer { free(pointer) }
        let json = String(cString: pointer)
        guard let data = json.data(using: .utf8) else { return nil }
        return DeviceAppsStore.decode(data)
    }
}
