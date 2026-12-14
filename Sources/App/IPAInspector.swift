import Foundation

/// What an imported guest bundle actually is: its size, the dylibs it links, its extensions, its entitlements (from
/// the provisioning profile it carries) and its identity. The report is cached as `SBReport.json` beside the app's
/// `LCAppInfo.plist` so the per-app screen shows it without rescanning on every open.
enum IPAInspector {
    struct Report: Codable {
        var sizeBytes: Int
        var dylibs: [String]
        var appex: [String]
        var entitlements: String
        var bundleID: String
        var version: String
        var minimumOS: String
        var executable: String
        var architectures: [String]

        var sizeLabel: String {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return formatter.string(fromByteCount: Int64(sizeBytes))
        }
    }

    static func reportURL(for appURL: URL) -> URL {
        appURL.appendingPathComponent("SBReport.json")
    }

    static func cachedReport(for appURL: URL) -> Report? {
        guard let data = try? Data(contentsOf: reportURL(for: appURL)) else { return nil }
        return try? JSONDecoder().decode(Report.self, from: data)
    }

    static func storeReport(_ report: Report, for appURL: URL) {
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: reportURL(for: appURL))
        }
    }

    // MARK: Building

    static func buildReport(for appURL: URL, bundleID: String) -> Report? {
        let fm = FileManager.default
        let info = (NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")) as? [String: Any]) ?? [:]
        let executable = (info["CFBundleExecutable"] as? String) ?? ""
        let version = (info["CFBundleShortVersionString"] as? String) ?? "—"
        let minimumOS = (info["MinimumOSVersion"] as? String) ?? "—"

        var dylibs: Set<String> = []
        var appex: [String] = []
        var size = 0
        var architectures: Set<String> = []

        let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])
        var binaryURLs: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            size += values?.fileSize ?? 0
            let name = url.lastPathComponent
            if url.pathExtension.lowercased() == "appex" { appex.append(url.deletingPathExtension().lastPathComponent) }
            if url.pathExtension.lowercased() == "dylib" { dylibs.insert(name) }
            if values?.isDirectory != true, name != "Info.plist", !name.hasSuffix(".json"), !name.hasSuffix(".plist") {
                binaryURLs.append(url)
            }
        }

        // Mach-O load commands: LC_LOAD_DYLIB names plus the CPU architecture of the main binary.
        for url in binaryURLs {
            if let scan = scanMachO(url) {
                for linked in scan.dylibs { dylibs.insert((linked as NSString).lastPathComponent) }
                if let cpu = scan.cpu { architectures.insert(cpu) }
            }
        }

        return Report(sizeBytes: size,
                      dylibs: dylibs.sorted(),
                      appex: appex.sorted(),
                      entitlements: entitlements(in: appURL),
                      bundleID: bundleID,
                      version: version,
                      minimumOS: minimumOS,
                      executable: executable,
                      architectures: architectures.sorted())
    }

    struct MachOScan {
        var dylibs: [String]
        var cpu: String?
    }

    /// Reads a thin 64-bit Mach-O's load commands. Fat binaries and 32-bit images return nil rather than guesses.
    static func scanMachO(_ url: URL) -> MachOScan? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count >= 32 else { return nil }

        let magic = header.withUnsafeBytes { $0.load(as: UInt32.self) }
        // MH_MAGIC_64, little endian.
        guard magic == 0xfeedfacf else { return nil }
        let cpuType = header.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Int32.self) }
        let ncmds = header.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) }

        var dylibs: [String] = []
        var offset = 32
        var read: UInt32 = 0
        while read < min(ncmds, 4096) {
            do { try handle.seek(toOffset: UInt64(offset)) } catch { break }
            guard let command = try? handle.read(upToCount: 16), command.count >= 16 else { break }
            let cmd = command.withUnsafeBytes { $0.load(as: UInt32.self) } & 0x7fffffff
            let size = command.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
            guard size >= 8, size < 64 * 1024 else { break }
            // LC_LOAD_DYLIB = 0xc, LC_LOAD_WEAK_DYLIB = 0x80000018 (masked above), LC_REEXPORT_DYLIB = 0x1f
            if cmd == 0xc || cmd == 0x1f || cmd == 0x18 {
                if let body = try? handle.read(upToCount: Int(size) - 16), body.count >= 8 {
                    let stringOffset = body.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
                    let headerSize = 16
                    let start = Int(stringOffset) - headerSize
                    if start >= 0, start < body.count {
                        let slice = body.subdata(in: start..<body.count)
                        let name = String(data: slice.prefix { $0 != 0 }, encoding: .utf8) ?? ""
                        if !name.isEmpty { dylibs.append(name) }
                    }
                }
            }
            offset += Int(size)
            read += 1
        }

        let cpu: String
        switch cpuType {
        case 0x0100000c: cpu = "arm64"
        case 0x01000007: cpu = "x86_64"
        default: cpu = "cpu \(cpuType)"
        }
        return MachOScan(dylibs: dylibs, cpu: cpu)
    }

    /// The entitlements of the profile this bundle carries (`embedded.mobileprovision`), as readable text.
    static func entitlements(in appURL: URL) -> String {
        var candidates = [appURL.appendingPathComponent("embedded.mobileprovision")]
        if let appex = try? FileManager.default.contentsOfDirectory(at: appURL.appendingPathComponent("PlugIns"),
                                                                    includingPropertiesForKeys: nil) {
            candidates.append(contentsOf: appex.map { $0.appendingPathComponent("embedded.mobileprovision") })
        }
        for url in candidates {
            guard let data = try? Data(contentsOf: url) else { continue }
            if let text = plistText(in: data) { return text }
        }
        return ""
    }

    private static func plistText(in data: Data) -> String? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.count) else {
            return nil
        }
        let slice = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: slice, format: nil) as? [String: Any] else {
            return String(data: slice, encoding: .utf8)
        }
        if let entitlements = plist["Entitlements"] as? [String: Any],
           let json = try? JSONSerialization.data(withJSONObject: entitlements, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: json, encoding: .utf8) {
            return text
        }
        if let json = try? JSONSerialization.data(withJSONObject: plist, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: json, encoding: .utf8) {
            return text
        }
        return nil
    }

    /// Removes `PlugIns/` and `Watch/` from a guest bundle so an extension that cannot load stops being copied and
    /// signed. The bundle is re-signed on its next launch.
    static func cutExtensions(of app: GuestApp) -> String? {
        let fm = FileManager.default
        var removed: [String] = []
        for name in ["PlugIns", "Watch"] {
            let url = app.appURL.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: url.path) else { continue }
            do {
                try fm.removeItem(at: url)
                removed.append(name)
            } catch {
                return error.localizedDescription
            }
        }
        AppInfoStore.mutate(app.appURL) { info in
            info["LCPatchRevision"] = 0 // the runtime patches and signs the changed bundle again
        }
        if let report = buildReport(for: app.appURL, bundleID: app.bundleID) {
            storeReport(report, for: app.appURL)
        }
        return removed.isEmpty ? L10n.t("У цього додатка немає .appex.", "This app has no .appex.") : nil
    }
}
