import Foundation
import ZIPFoundation
import UIKit

struct GuestApp: Identifiable, Hashable {
    let bundleID: String
    let appURL: URL
    let displayName: String
    let version: String
    let build: String
    var dataUUID: String

    var id: String { bundleID }
    /// What LiveContainer calls `selected`: the bundle's folder name under `Applications/`.
    var folderName: String { appURL.lastPathComponent }
    var executableName: String? {
        (NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String)
    }
    var icon: UIImage? {
        guard let icons = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist"))?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String]
        else { return nil }
        for name in files.reversed() {
            for scale in ["@3x", "@2x", ""] {
                let url = appURL.appendingPathComponent(name + scale + ".png")
                if let image = UIImage(contentsOfFile: url.path) { return image }
            }
        }
        return nil
    }
}

enum GuestLibraryError: LocalizedError {
    case notAnIPA
    case missingAppInPayload
    case unsafeBundleID(String)
    case noCertificate

    var errorDescription: String? {
        switch self {
        case .notAnIPA:
            return L10n.t("Файл не схожий на .ipa: всередині немає теки Payload.",
                          "This file does not look like an .ipa: no Payload folder inside.")
        case .missingAppInPayload:
            return L10n.t("У Payload немає жодного .app.", "No .app inside Payload.")
        case .unsafeBundleID(let id):
            return L10n.t("Небезпечний CFBundleIdentifier: \(id)", "Unsafe CFBundleIdentifier: \(id)", ru: "Опасный CFBundleIdentifier: \(id)", de: "Gefährlicher CFBundleIdentifier: \(id)")
        case .noCertificate:
            return L10n.t("Спочатку імпортуйте .p12 у Налаштуваннях: гостьові додатки підписуються вашим сертифікатом.",
                          "Import a .p12 in Settings first: guest apps are signed with your certificate.")
        }
    }
}

/// Installs, signs, lists and removes guests in the layout the embedded LiveContainer runtime expects:
/// `Documents/Applications/<bundleID>.app` with an `LCAppInfo.plist`, plus `Documents/Data/Application/<uuid>`.
final class GuestLibrary {
    static let shared = GuestLibrary()

    private let fm = FileManager.default

    // MARK: Listing

    func installedApps() -> [GuestApp] {
        RuntimePaths.prepareDirectories()
        let entries = (try? fm.contentsOfDirectory(at: RuntimePaths.applications,
                                                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return entries.compactMap { url -> GuestApp? in
            let name = url.lastPathComponent
            guard name.hasSuffix(".app"), !name.hasPrefix(".") else { return nil }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { return nil }
            let bundleID = String(name.dropLast(4))
            guard RuntimePaths.isSafeBundleID(bundleID),
                  let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
            else { return nil }
            let displayName = (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String)
                ?? bundleID
            return GuestApp(bundleID: bundleID,
                            appURL: url,
                            displayName: displayName,
                            version: info["CFBundleShortVersionString"] as? String ?? "—",
                            build: info["CFBundleVersion"] as? String ?? "—",
                            dataUUID: dataUUID(at: url) ?? "")
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func dataUUID(at appURL: URL) -> String? {
        let plist = NSDictionary(contentsOf: appURL.appendingPathComponent("LCAppInfo.plist"))
        guard let uuid = plist?["LCDataUUID"] as? String, UUID(uuidString: uuid) != nil else { return nil }
        return uuid
    }

    // MARK: Install

    /// Unpacks the .ipa, moves its bundle into place and signs it with the imported certificate.
    @discardableResult
    func install(ipaAt source: URL, progress: @escaping (String) -> Void) async throws -> GuestApp {
        RuntimePaths.prepareDirectories()
        guard CertificateStore.shared.isConfigured else {
            throw GuestLibraryError.noCertificate
        }

        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }

        let work = RuntimePaths.imports.appendingPathComponent("unpack-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        progress(L10n.t("Розпаковую .ipa…", "Unpacking the .ipa…"))
        do {
            try fm.unzipItem(at: source, to: work)
        } catch {
            throw GuestLibraryError.notAnIPA
        }

        let payload = work.appendingPathComponent("Payload", isDirectory: true)
        guard fm.fileExists(atPath: payload.path) else { throw GuestLibraryError.notAnIPA }
        let apps = ((try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard let sourceApp = apps.first else { throw GuestLibraryError.missingAppInPayload }
        guard let info = NSDictionary(contentsOf: sourceApp.appendingPathComponent("Info.plist")),
              let bundleID = info["CFBundleIdentifier"] as? String,
              RuntimePaths.isSafeBundleID(bundleID)
        else { throw GuestLibraryError.unsafeBundleID(sourceApp.lastPathComponent) }

        let destination = RuntimePaths.applications.appendingPathComponent("\(bundleID).app", isDirectory: true)
        let uuid = dataUUID(at: destination) ?? UUID().uuidString
        try fm.createDirectory(at: RuntimePaths.data.appendingPathComponent(uuid, isDirectory: true),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: RuntimePaths.tweaks, withIntermediateDirectories: true)

        let staging = RuntimePaths.applications.appendingPathComponent(".\(bundleID).app.staging", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.moveItem(at: sourceApp, to: staging)
        try appInfoPlist(dataUUID: uuid).write(to: staging.appendingPathComponent("LCAppInfo.plist"))
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: staging, to: destination)

        progress(L10n.t("Підписую \(bundleID)…", "Signing \(bundleID)…", ru: "Подписываю \(bundleID)…", de: "Ich unterschreibe \(bundleID)..."))
        if let error = await sign(path: destination.path, force: true) {
            throw NSError(domain: "SideBot.Sign", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        }

        guard let installed = installedApps().first(where: { $0.bundleID == bundleID }) else {
            throw GuestLibraryError.missingAppInPayload
        }
        // A new app joins the active ROM profile: it gets a data folder of that profile and the container info the
        // runtime reads (keychain namespace, identity, proxy).
        await MainActor.run { RomStore.shared.activate(RomStore.shared.current) }
        progress(L10n.t("Готово: \(installed.displayName)", "Done: \(installed.displayName)", ru: "Готово: \(installed.displayName)", de: "Erledigt: \(installed.displayName)"))
        return installed
    }

    /// A fresh LCAppInfo.plist: no LCPatchRevision, so the runtime patches and signs the new binary, including the
    /// `TweakLoader.dylib` load command its tweak injection needs. (Older builds wrote `dontInjectTweakLoader` /
    /// `dontLoadTweakLoader` here because no loader was bundled; `sign(path:force:)` upgrades those guests.)
    private func appInfoPlist(dataUUID: String) throws -> Data {
        let info: [String: Any] = [
            "LCDataUUID": dataUUID,
            "LCContainers": [["folderName": dataUUID, "name": dataUUID]],
            "lcDisableSecItemHooks": true,
        ]
        return try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
    }

    // MARK: Sign

    /// Patches and signs one bundle. Returns the error string, or nil on success.
    ///
    /// TweakLoader is only injected into a guest that actually has tweaks selected (`LCTweakFolder` with an enabled
    /// dylib, or a user dylib in the global tweaks folder). Every other guest gets `dontInjectTweakLoader` and
    /// `dontLoadTweakLoader` set so its binary carries no TweakLoader load command: injecting the loader into every
    /// guest broke plain .ipa launches (`TweakLoader.dylib (code signature invalid)` / different Team IDs). When the
    /// loader is used, TweakLoader.dylib and the tweak libraries are re-signed with the guest's own certificate.
    func sign(path: String, force: Bool) async -> String? {
        let plan = configureTweakInjection(at: path)
        if plan.inject {
            if let error = await signTweakLibraries(paths: plan.paths) {
                SideBotDiagLog.log("container: signing tweak libraries failed (\(error)) — disabling tweak injection for \(URL(fileURLWithPath: path).lastPathComponent)")
                disableTweakInjection(at: path)
            }
        }
        return await withCheckedContinuation { continuation in
            SideBotLCRuntime.signApp(atPath: path, force: force) { error in
                continuation.resume(returning: error)
            }
        }
    }

    private struct TweakInjectionPlan {
        var inject: Bool
        var paths: [String]
    }

    private func boolValue(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return false
    }

    private func readAppInfo(at path: String) -> (url: URL, info: [String: Any])? {
        let url = URL(fileURLWithPath: path).appendingPathComponent("LCAppInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
        else { return nil }
        return (url, info)
    }

    private func writeAppInfo(_ info: [String: Any], to url: URL) {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Enabled `.dylib` / `.framework` files under a folder (a `.framework` counts once, via its binary).
    private func enabledLibraryFiles(in folder: URL) -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path),
              let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        var result: [String] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name.hasSuffix(".disabled") { continue }
            if name.hasSuffix(".dylib") { result.append(url.path); continue }
            if name.hasSuffix(".framework") {
                let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
                if let binary = info?["CFBundleExecutable"] as? String {
                    let path = url.appendingPathComponent(binary).path
                    if fm.fileExists(atPath: path) { result.append(path) }
                }
                enumerator.skipDescendants()
            }
        }
        return result
    }

    /// User libraries in `Documents/Tweaks` itself (TweakLoader loads them into every tweak-enabled guest).
    /// TweakLoader.dylib and the built-in SideBotAgent.dylib are not user tweaks.
    private func globalUserTweakFiles() -> [String] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: RuntimePaths.tweaks, includingPropertiesForKeys: nil)) ?? []
        var result: [String] = []
        for url in items {
            let name = url.lastPathComponent
            if ["TweakLoader.dylib", "SideBotAgent.dylib"].contains(name) || name.hasSuffix(".disabled") { continue }
            if name.hasSuffix(".dylib") { result.append(url.path) }
            if name.hasSuffix(".framework") {
                let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
                if let binary = info?["CFBundleExecutable"] as? String {
                    let path = url.appendingPathComponent(binary).path
                    if fm.fileExists(atPath: path) { result.append(path) }
                }
            }
        }
        return result
    }

    /// Every library in `Documents/Tweaks` itself (root dylibs/frameworks, including the built-in SideBotAgent),
    /// except TweakLoader.dylib. When injection is on TweakLoader loads these into the guest.
    private func allRootLibraryFiles() -> [String] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: RuntimePaths.tweaks, includingPropertiesForKeys: nil)) ?? []
        var result: [String] = []
        for url in items {
            let name = url.lastPathComponent
            if name == "TweakLoader.dylib" || name.hasSuffix(".disabled") { continue }
            if name.hasSuffix(".dylib") { result.append(url.path) }
            if name.hasSuffix(".framework") {
                let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
                if let binary = info?["CFBundleExecutable"] as? String {
                    let path = url.appendingPathComponent(binary).path
                    if fm.fileExists(atPath: path) { result.append(path) }
                }
            }
        }
        return result
    }

    /// The dylibs of the guest's selected tweak folder (`LCTweakFolder`, relative to `Documents/Tweaks`).
    private func selectedTweakPaths(for info: [String: Any]) -> [String] {
        let folderName = ((info["LCTweakFolder"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folderName.isEmpty else { return [] }
        let folder = RuntimePaths.tweaks.appendingPathComponent(folderName, isDirectory: true)
        return enabledLibraryFiles(in: folder)
    }

    /// Decides whether this guest gets TweakLoader and makes `LCAppInfo.plist` say so. Changing either flag resets
    /// `LCPatchRevision` so the next `signApp` re-patches the executable accordingly.
    private func configureTweakInjection(at path: String) -> TweakInjectionPlan {
        guard let stored = readAppInfo(at: path) else {
            return TweakInjectionPlan(inject: false, paths: [])
        }
        let infoURL = stored.url
        var info = stored.info
        let loader = RuntimePaths.tweaks.appendingPathComponent("TweakLoader.dylib")
        let hasLoader = fm.fileExists(atPath: loader.path)
        let cantInject = boolValue(info["LCTweakLoaderCantInject"])
        let forced = boolValue(info["SBTweaksEnabled"])
        let selected = selectedTweakPaths(for: info)
        let global = globalUserTweakFiles()
        let wants = hasLoader && !cantInject && (!selected.isEmpty || !global.isEmpty || forced)

        let oldInject = boolValue(info["dontInjectTweakLoader"])
        let oldLoad = boolValue(info["dontLoadTweakLoader"])
        let hadInjectKey = info["dontInjectTweakLoader"] != nil
        let hadLoadKey = info["dontLoadTweakLoader"] != nil
        let newInject = !wants
        let newLoad = !wants
        var changed = false
        if oldInject != newInject || !hadInjectKey {
            info["dontInjectTweakLoader"] = NSNumber(value: newInject)
            changed = true
        }
        if oldLoad != newLoad || !hadLoadKey {
            info["dontLoadTweakLoader"] = NSNumber(value: newLoad)
            changed = true
        }
        if changed {
            info["LCPatchRevision"] = 0
            writeAppInfo(info, to: infoURL)
        }
        var paths: [String] = []
        if wants {
            paths.append(loader.path)
            paths.append(contentsOf: selected)
            paths.append(contentsOf: allRootLibraryFiles())
            var seen = Set<String>()
            paths = paths.filter { seen.insert($0).inserted }
        }
        return TweakInjectionPlan(inject: wants, paths: paths)
    }

    /// Falls back to a guest without tweak injection when the loader or a tweak could not be signed with the
    /// certificate: launching plain is better than AMFI killing the process on a foreign Team ID.
    private func disableTweakInjection(at path: String) {
        guard let stored = readAppInfo(at: path) else { return }
        var info = stored.info
        info["dontInjectTweakLoader"] = NSNumber(value: true)
        info["dontLoadTweakLoader"] = NSNumber(value: true)
        info["LCPatchRevision"] = 0
        writeAppInfo(info, to: stored.url)
    }

    private func signTweakLibraries(paths: [String]) async -> String? {
        guard !paths.isEmpty else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            SideBotLCRuntime.signFiles(atPaths: paths) { success, message in
                continuation.resume(returning: success ? nil : (message ?? "ZSign failed"))
            }
        }
    }

    /// Used by the settings screen when the user turns a tweak on for one guest: flags false and re-sign the guest.
    @discardableResult
    func enableTweaks(for app: GuestApp) async -> String? {
        AppInfoStore.mutate(app.appURL) { info in
            info["dontInjectTweakLoader"] = false
            info["dontLoadTweakLoader"] = false
            info["LCPatchRevision"] = 0
        }
        return await sign(path: app.appURL.path, force: true)
    }

    /// Re-signs every installed guest (the Shortcuts "refresh all" action and Settings → Підписати все).
    func signAll(force: Bool = true, progress: @escaping (Int, Int) -> Void) async -> (signed: Int, failures: [(String, String)]) {
        let apps = installedApps()
        var signed = 0
        var failures: [(String, String)] = []
        for (index, app) in apps.enumerated() {
            progress(index, apps.count)
            if let error = await sign(path: app.appURL.path, force: force) {
                failures.append((app.displayName, error))
            } else {
                signed += 1
            }
        }
        progress(apps.count, apps.count)
        return (signed, failures)
    }

    // MARK: Remove

    /// Deletes the guest's bundle. Its data container is kept (reinstalling the same bundle id reuses it).
    func remove(_ app: GuestApp) throws {
        guard RuntimePaths.isSafeBundleID(app.bundleID) else {
            throw GuestLibraryError.unsafeBundleID(app.bundleID)
        }
        let url = RuntimePaths.applications.appendingPathComponent("\(app.bundleID).app", isDirectory: true)
        guard fm.fileExists(atPath: url.path) else { return }
        try fm.removeItem(at: url)
    }

    /// Installed apps as `bundleID — display name`, for the Shortcuts parameter picker.
    func pickerOptions() -> [String] {
        installedApps().map { "\($0.displayName) — \($0.bundleID)" }
    }

    /// Resolves a Shortcuts/deep-link argument: a bundle id, a folder name or a display name.
    func app(matching argument: String) -> GuestApp? {
        let needle = argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let apps = installedApps()
        return apps.first { $0.bundleID.lowercased() == needle }
            ?? apps.first { $0.folderName.lowercased() == needle }
            ?? apps.first { $0.bundleID.lowercased() == needle + ".app" }
            ?? apps.first { $0.displayName.lowercased() == needle }
            ?? apps.first { $0.displayName.lowercased().contains(needle) }
    }
}
