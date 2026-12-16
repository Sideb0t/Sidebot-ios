import Combine
import Foundation
import UIKit
import ZIPFoundation

/// A place on the map a ROM profile pins for its apps. `nil` is the neutral default: no spoofed location at all.
struct RomLocation: Codable, Hashable {
    var latitude: Double
    var longitude: Double
    var label: String
}

/// A light ROM profile, the way the container tab's ROM switch uses them: a named set of app data containers, a
/// keychain namespace number, its own proxy, the device/iOS identity its apps report and, when chosen, a location.
///
/// The apps themselves are shared — one `.app` bundle and one `.ipa` cache serve every ROM; only the data folders
/// (`Documents/Data/Application/<uuid>`) belong to a profile, which is what makes a profile cheap to create and
/// snapshots cheap to keep.
struct RomProfile: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var createdAt: Date
    /// Passed to the guest as `keychainGroupId`; 0 means the container's shared keychain namespace.
    var keychainGroupId: Int
    /// Proxy the apps of this ROM are recorded with (`http://host:port`), empty for none.
    var proxy: String
    /// `iPhone14,2` … `iPhone17,4`; empty leaves the real device model.
    var deviceModel: String
    /// e.g. `17.4`; empty leaves the real iOS version.
    var iosVersion: String
    var location: RomLocation?
    var note: String
    var colorHex: String
    // The virtual iPhone this ROM pretends to be. Optional so profiles written by older builds still decode.
    var deviceName: String? = nil
    var language: String? = nil
    var region: String? = nil
    var appearance: String? = nil
    var wallpaper: String? = nil
    var faceIDPasscode: String? = nil
    var clipboard: String? = nil

    var keychainNamespace: String {
        "com.kdt.livecontainer.shared" + (keychainGroupId == 0 ? "" : ".\(keychainGroupId)")
    }

    /// The name to show. The default profile is created once, in whatever language was active then
    /// (`RomStore.fallback`: «Основний» / “Main”), and its name is stored as data — showing it unchanged is what put
    /// Russian and Ukrainian on one line (`3 приложений · ROM «Основний»`). Only that stock name is translated; a
    /// name the user typed is always shown as typed.
    var displayName: String {
        let stock = ["Основний", "Основной", "Main", "Haupt"]
        guard id == "main", stock.contains(name) else { return name }
        return L10n.t("Основний", "Main", ru: "Основной", de: "Haupt")
    }

    var subtitle: String {
        var parts: [String] = []
        parts.append(keychainGroupId == 0 ? L10n.t("спільний keychain", "shared keychain")
                                          : L10n.t("keychain #\(keychainGroupId)", "keychain #\(keychainGroupId)", ru: "keychain #\(keychainGroupId)", de: "Schlüsselanhänger #\(keychainGroupId)"))
        if !deviceModel.isEmpty { parts.append(deviceModel) }
        if !iosVersion.isEmpty { parts.append("iOS \(iosVersion)") }
        if !proxy.isEmpty { parts.append(L10n.t("проксі", "proxy")) }
        if location != nil { parts.append(L10n.t("геолокація", "location")) }
        return parts.joined(separator: " · ")
    }
}

/// The ROM profiles themselves plus everything that changes when one is switched: the per-ROM data folders of the
/// installed apps (written into each app's `LCAppInfo.plist` as `LCDataUUID`), the container info the runtime reads
/// (`LCContainerInfo.plist`: `keychainGroupId`, the ROM's proxy and identity) and snapshots of a ROM's data.
@MainActor
final class RomStore: ObservableObject {
    static let shared = RomStore()

    @Published private(set) var profiles: [RomProfile] = []
    @Published private(set) var currentID: String = ""
    @Published var statusLine = ""

    private let fm = FileManager.default
    private let indexKey = "sidebot.rom.current"

    private init() {
        load()
    }

    // MARK: Storage

    var root: URL { RuntimePaths.documents.appendingPathComponent("Roms", isDirectory: true) }

    private var indexURL: URL { root.appendingPathComponent("profiles.json") }

    var current: RomProfile {
        profiles.first(where: { $0.id == currentID }) ?? profiles.first ?? RomStore.fallback
    }

    func directory(for profile: RomProfile) -> URL {
        root.appendingPathComponent(profile.id, isDirectory: true)
    }

    func appsMap(for profile: RomProfile) -> [String: String] {
        let url = directory(for: profile).appendingPathComponent("apps.json")
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    private func writeAppsMap(_ map: [String: String], for profile: RomProfile) {
        try? fm.createDirectory(at: directory(for: profile), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: directory(for: profile).appendingPathComponent("apps.json"))
        }
    }

    private func load() {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([RomProfile].self, from: data), !decoded.isEmpty {
            profiles = decoded
        } else {
            profiles = [RomStore.fallback]
            save()
        }
        currentID = UserDefaults.standard.string(forKey: indexKey) ?? profiles[0].id
        if !profiles.contains(where: { $0.id == currentID }) { currentID = profiles[0].id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) {
            try? data.write(to: indexURL)
        }
    }

    // MARK: Editing

    @discardableResult
    func create(name: String, copying copyDataFromActive: Bool = false) -> RomProfile {
        var profile = RomStore.fallback
        profile.id = UUID().uuidString
        profile.name = name.isEmpty ? L10n.t("ROM \(profiles.count + 1)", "ROM \(profiles.count + 1)", ru: "ROM \(profiles.count + 1)", de: "ROM \(profiles.count + 1)") : name
        profile.createdAt = Date()
        profile.keychainGroupId = profiles.count
        profile.colorHex = RomStore.palette[profiles.count % RomStore.palette.count]
        profiles.append(profile)
        save()
        if copyDataFromActive { copyData(from: self.current, to: profile) }
        return profile
    }

    func update(_ profile: RomProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index] = profile
        save()
    }

    func delete(_ profile: RomProfile) {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == profile.id }
        if currentID == profile.id { currentID = profiles[0].id }
        try? fm.removeItem(at: directory(for: profile))
        save()
        activate(current)
    }

    /// Switches the ROM: every installed app is pointed at this profile's data folder (created on first use) and
    /// the container info the runtime reads is rewritten for the new profile.
    func activate(_ profile: RomProfile) {
        currentID = profile.id
        UserDefaults.standard.set(profile.id, forKey: indexKey)
        var map = appsMap(for: profile)
        for app in GuestLibrary.shared.installedApps() {
            var uuid = map[app.bundleID]
            if uuid == nil {
                // An app that already has a data folder keeps it: the folder is adopted into this ROM unless
                // another profile already claims it, so switching ROMs never hides existing app data.
                let existing = app.dataUUID
                let claimed = profiles.contains { other in
                    other.id != profile.id && appsMap(for: other).values.contains(existing)
                }
                let existsOnDisk = !existing.isEmpty
                    && fm.fileExists(atPath: RuntimePaths.data.appendingPathComponent(existing).path)
                uuid = (!existing.isEmpty && !claimed && existsOnDisk) ? existing : UUID().uuidString
                map[app.bundleID] = uuid
            }
            if let uuid {
                try? fm.createDirectory(at: RuntimePaths.data.appendingPathComponent(uuid, isDirectory: true),
                                        withIntermediateDirectories: true)
                apply(profile: profile, dataUUID: uuid, to: app)
            }
        }
        writeAppsMap(map, for: profile)
        statusLine = L10n.t("Активний ROM: \(profile.name)", "Active ROM: \(profile.name)", ru: "Активный ROM: \(profile.name)", de: "Aktives ROM: \(profile.name)")
        objectWillChange.send()
    }

    /// Writes the ROM's identity into the app's `LCAppInfo.plist` and its `LCContainerInfo.plist`.
    func apply(profile: RomProfile, dataUUID: String, to app: GuestApp) {
        AppInfoStore.mutate(app.appURL) { info in
            info["LCDataUUID"] = dataUUID
            info["LCContainers"] = [["folderName": dataUUID, "name": profile.name]]
            if !profile.deviceModel.isEmpty { info["SBDeviceModel"] = profile.deviceModel }
            if !profile.iosVersion.isEmpty { info["SBIOSVersion"] = profile.iosVersion }
        }
        let containerInfoURL = RuntimePaths.data
            .appendingPathComponent(dataUUID, isDirectory: true)
            .appendingPathComponent("LCContainerInfo.plist")
        var container: [String: Any] = (NSDictionary(contentsOf: containerInfoURL) as? [String: Any]) ?? [:]
        container["keychainGroupId"] = profile.keychainGroupId
        container["name"] = profile.name
        if !profile.proxy.isEmpty { container["sbProxy"] = profile.proxy }
        if let location = profile.location {
            container["sbLocation"] = ["lat": location.latitude, "lon": location.longitude, "label": location.label]
        }
        if !profile.deviceModel.isEmpty { container["sbDeviceModel"] = profile.deviceModel }
        if !profile.iosVersion.isEmpty { container["sbIOSVersion"] = profile.iosVersion }
        let data = try? PropertyListSerialization.data(fromPropertyList: container, format: .binary, options: 0)
        try? data?.write(to: containerInfoURL)
    }

    /// The ROM name an app's current data folder belongs to, for the banner's profile line.
    func romName(for dataUUID: String) -> String? {
        for profile in profiles where appsMap(for: profile)[dataUUID] != nil || appsMap(for: profile).values.contains(dataUUID) {
            return profile.name
        }
        return nil
    }

    func romName(forApp app: GuestApp) -> String? {
        for profile in profiles where appsMap(for: profile)[app.bundleID] == app.dataUUID {
            return profile.displayName
        }
        return nil
    }

    // MARK: Data copies, snapshots and export

    private func copyData(from source: RomProfile, to destination: RomProfile) {
        let sourceMap = appsMap(for: source)
        var destinationMap: [String: String] = [:]
        for (bundle, uuid) in sourceMap {
            let newUUID = UUID().uuidString
            let from = RuntimePaths.data.appendingPathComponent(uuid, isDirectory: true)
            let to = RuntimePaths.data.appendingPathComponent(newUUID, isDirectory: true)
            try? fm.copyItem(at: from, to: to)
            destinationMap[bundle] = newUUID
        }
        writeAppsMap(destinationMap, for: destination)
    }

    /// Packs one app's data folder of the current ROM into `Roms/<rom>/Snapshots/`.
    @discardableResult
    func snapshot(app: GuestApp) -> URL? {
        let profile = current
        guard let uuid = appsMap(for: profile)[app.bundleID] else { return nil }
        let source = RuntimePaths.data.appendingPathComponent(uuid, isDirectory: true)
        guard fm.fileExists(atPath: source.path) else { return nil }
        let folder = directory(for: profile).appendingPathComponent("Snapshots", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = folder.appendingPathComponent("\(app.bundleID)-\(stamp).zip")
        do {
            try fm.zipItem(at: source, to: destination, shouldKeepParent: false, compressionMethod: .deflate)
            statusLine = L10n.t("Знімок \(app.displayName) збережено", "Snapshot of \(app.displayName) saved", ru: "Снимок \(app.displayName) сохранен", de: "Schnappschuss \(app.displayName) gespeichert")
            return destination
        } catch {
            statusLine = error.localizedDescription
            return nil
        }
    }

    func snapshots(for app: GuestApp) -> [URL] {
        let folder = directory(for: current).appendingPathComponent("Snapshots", isDirectory: true)
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix(app.bundleID) && $0.pathExtension == "zip" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Restores a snapshot into the app's data folder, keeping the old one beside it as `.before-restore`.
    func restore(app: GuestApp, from snapshot: URL) -> String? {
        guard let uuid = appsMap(for: current)[app.bundleID] else {
            return L10n.t("У цьому ROM у додатка ще немає теки даних.", "This app has no data folder in this ROM yet.")
        }
        let target = RuntimePaths.data.appendingPathComponent(uuid, isDirectory: true)
        let backup = RuntimePaths.data.appendingPathComponent(uuid + ".before-restore", isDirectory: true)
        do {
            try? fm.removeItem(at: backup)
            if fm.fileExists(atPath: target.path) { try fm.moveItem(at: target, to: backup) }
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.unzipItem(at: snapshot, to: target)
            statusLine = L10n.t("Дані відновлено зі знімка", "Data restored from the snapshot")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// One file that carries a whole ROM: the profile, its app map and its snapshots.
    func export(_ profile: RomProfile) -> URL? {
        let staging = fm.temporaryDirectory.appendingPathComponent("rom-\(profile.id)", isDirectory: true)
        try? fm.removeItem(at: staging)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: staging.appendingPathComponent("profile.json"))
        }
        if let data = try? JSONEncoder().encode(appsMap(for: profile)) {
            try? data.write(to: staging.appendingPathComponent("apps.json"))
        }
        let snapshots = directory(for: profile).appendingPathComponent("Snapshots", isDirectory: true)
        if fm.fileExists(atPath: snapshots.path) {
            try? fm.copyItem(at: snapshots, to: staging.appendingPathComponent("Snapshots", isDirectory: true))
        }
        let destination = fm.temporaryDirectory
            .appendingPathComponent("SideBot-ROM-\(profile.name.replacingOccurrences(of: " ", with: "-")).zip")
        try? fm.removeItem(at: destination)
        do {
            try fm.zipItem(at: staging, to: destination, shouldKeepParent: false, compressionMethod: .deflate)
            return destination
        } catch {
            statusLine = error.localizedDescription
            return nil
        }
    }

    func importProfile(from url: URL) -> String? {
        let staging = fm.temporaryDirectory.appendingPathComponent("rom-import-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try fm.unzipItem(at: url, to: staging)
        } catch {
            return error.localizedDescription
        }
        let profileURL = staging.appendingPathComponent("profile.json")
        guard let data = try? Data(contentsOf: profileURL),
              var profile = try? JSONDecoder().decode(RomProfile.self, from: data) else {
            return L10n.t("У файлі немає profile.json.", "The file carries no profile.json.")
        }
        profile.id = UUID().uuidString
        profile.name = profile.name.isEmpty ? L10n.t("Імпортований ROM", "Imported ROM") : profile.name
        profiles.append(profile)
        save()
        try? fm.createDirectory(at: directory(for: profile), withIntermediateDirectories: true)
        if let mapData = try? Data(contentsOf: staging.appendingPathComponent("apps.json")),
           let map = try? JSONDecoder().decode([String: String].self, from: mapData) {
            writeAppsMap(map, for: profile)
        }
        let snapshots = staging.appendingPathComponent("Snapshots", isDirectory: true)
        if fm.fileExists(atPath: snapshots.path) {
            try? fm.copyItem(at: snapshots,
                             to: directory(for: profile).appendingPathComponent("Snapshots", isDirectory: true))
        }
        statusLine = L10n.t("ROM «\(profile.name)» імпортовано", "ROM “\(profile.name)” imported", ru: "ROM «\(profile.name)» импортирован", de: "ROM „\(profile.name)“ importiert")
        return nil
    }

    // MARK: Defaults

    static let palette = ["4FD1FF", "7C8CFF", "FFB84D", "59E39B", "FF7A9C", "C48BFF"]

    static var fallback: RomProfile {
        RomProfile(id: "main",
                   name: L10n.t("Основний", "Main"),
                   createdAt: Date(),
                   keychainGroupId: 0,
                   proxy: "",
                   deviceModel: "",
                   iosVersion: "",
                   location: nil,
                   note: "",
                   colorHex: "4FD1FF")
    }
}

/// The device models the per-app/per-ROM identity picker offers: iPhone 13 Pro through 16 Pro Max.
struct DeviceModelCatalog {
    struct Model: Identifiable, Hashable {
        let id: String
        let title: String
    }

    static let models: [Model] = [
        Model(id: "iPhone14,2", title: "iPhone 13 Pro"),
        Model(id: "iPhone14,3", title: "iPhone 13 Pro Max"),
        Model(id: "iPhone14,5", title: "iPhone 13"),
        Model(id: "iPhone15,2", title: "iPhone 14 Pro"),
        Model(id: "iPhone15,3", title: "iPhone 14 Pro Max"),
        Model(id: "iPhone15,4", title: "iPhone 15"),
        Model(id: "iPhone15,5", title: "iPhone 15 Plus"),
        Model(id: "iPhone16,1", title: "iPhone 15 Pro"),
        Model(id: "iPhone16,2", title: "iPhone 15 Pro Max"),
        Model(id: "iPhone17,3", title: "iPhone 16"),
        Model(id: "iPhone17,4", title: "iPhone 16 Plus"),
        Model(id: "iPhone17,1", title: "iPhone 16 Pro"),
        Model(id: "iPhone17,2", title: "iPhone 16 Pro Max"),
    ]

    static func title(for id: String) -> String {
        models.first(where: { $0.id == id })?.title ?? (id.isEmpty ? L10n.t("як на пристрої", "as on the device") : id)
    }
}
