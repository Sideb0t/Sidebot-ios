import Foundation

/// Reads a Debian package the way the container's tweak support needs it: the `ar` container, the control file,
/// the tar payload (gzip or plain) and every regular file inside, written under the app's tweak folder.
///
/// The extraction is complete and real; what runs the extracted code is the runtime's `TweakLoader.dylib`, which
/// must be present in `Documents/Tweaks`. `TweaksInstaller.loaderAvailable` says whether it is, and the app shows
/// that state rather than implying an injected tweak.
enum TweaksInstaller {
    enum InstallError: LocalizedError {
        case notDeb
        case notDylib
        case noDataPayload
        case unsupportedArchive(String)
        case emptyPayload

        var errorDescription: String? {
            switch self {
            case .notDeb:
                return L10n.t("Це не .deb: файл не починається з ar-архіву.", "This is not a .deb: the file does not start with an ar archive.")
            case .notDylib:
                return L10n.t("Це не .dylib.", "This is not a .dylib.", ru: "Это не .dylib.", de: "Das ist keine .dylib.")
            case .noDataPayload:
                return L10n.t("У .deb немає data.tar — нема що розпаковувати.", "The .deb carries no data.tar — nothing to unpack.")
            case .unsupportedArchive(let kind):
                return L10n.t("Стиснення \(kind) ще не підтримується: потрібен data.tar.gz або нестиснений data.tar.", "\(kind) compression is not supported yet: data.tar.gz or an uncompressed data.tar is needed.", ru: "Сжатие \(kind) еще не поддерживается: требуется data.tar.gz или несжатый data.tar.", de: "\(kind) Komprimierung wird noch nicht unterstützt: data.tar.gz oder unkomprimiertes data.tar ist erforderlich.")
            case .emptyPayload:
                return L10n.t("У data.tar не знайшлося жодного файлу.", "data.tar holds no files.")
            }
        }
    }

    struct Entry {
        var path: String
        var data: Data
        var mode: Int
    }

    struct Payload {
        var control: [String: String]
        var entries: [Entry]
        var package: String
    }

    // MARK: Public

    static var tweaksRoot: URL { RuntimePaths.tweaks }

    /// The loader the runtime injects, if it is there.
    static var loaderAvailable: Bool {
        FileManager.default.fileExists(atPath: tweaksRoot.appendingPathComponent("TweakLoader.dylib").path)
    }

    /// Unpacks a `.deb` into `Documents/Tweaks/<bundle>/<package>` and copies its dylibs to the shared tweak folder.
    @discardableResult
    static func install(deb url: URL, for app: GuestApp?) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let raw = try? Data(contentsOf: url) else { throw InstallError.notDeb }
        let payload = try unpack(raw)

        let folderName = app?.bundleID ?? "shared"
        let name = payload.package.isEmpty ? url.deletingPathExtension().lastPathComponent : payload.package
        let destination = RuntimePaths.tweaks
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        var copiedDylibs: [String] = []
        for entry in payload.entries {
            let relative = clean(entry.path)
            guard !relative.isEmpty, !relative.contains("..") else { continue }
            let target = destination.appendingPathComponent(relative)
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? entry.data.write(to: target)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: entry.mode)], ofItemAtPath: target.path)
            if target.pathExtension.lowercased() == "dylib" {
                copiedDylibs.append(target.lastPathComponent)
                let sharedCopy = RuntimePaths.tweaks.appendingPathComponent(target.lastPathComponent)
                try? fm.removeItem(at: sharedCopy)
                try? fm.copyItem(at: target, to: sharedCopy)
            }
        }
        if payload.entries.isEmpty { throw InstallError.emptyPayload }

        var manifest: [String: Any] = payload.control
        manifest["installedAt"] = ISO8601DateFormatter().string(from: Date())
        manifest["dylibs"] = copiedDylibs
        manifest["loader"] = loaderAvailable
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? data.write(to: destination.appendingPathComponent("SBTweak.json"))
        }
        return destination
    }

    /// One tweak folder as the Settings list shows it.
    struct Installed: Identifiable, Hashable {
        var folder: String
        var package: String
        var dylibs: [String]
        var loader: Bool

        var id: String { "\(folder)|\(package)" }
    }

    /// Lists installed tweak folders, per app and shared.
    static func installed() -> [Installed] {
        let fm = FileManager.default
        let roots = (try? fm.contentsOfDirectory(at: tweaksRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var result: [Installed] = []
        for root in roots where (try? root.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let packages = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for package in packages {
                let manifestURL = package.appendingPathComponent("SBTweak.json")
                let manifest = (try? Data(contentsOf: manifestURL))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let dylibs = (manifest["dylibs"] as? [String]) ?? []
                let loader = (manifest["loader"] as? Bool) ?? loaderAvailable
                result.append(Installed(folder: root.lastPathComponent,
                                        package: package.lastPathComponent,
                                        dylibs: dylibs,
                                        loader: loader))
            }
        }
        return result.sorted { $0.package.localizedCaseInsensitiveCompare($1.package) == .orderedAscending }
    }

    /// A library the app already carries — `SideBotAgent.dylib` from `SideBot.app/Frameworks`, put into the tweak
    /// folder by `RuntimePaths.installAgentDylib`. It gets the manifest a `.dylib` import would write, marked
    /// `source: builtin`, so the list shows a library that is embedded and ready instead of pretending the folder is
    /// empty until something is imported.
    static func registerBuiltIn(_ dylibName: String) {
        let fm = FileManager.default
        let library = tweaksRoot.appendingPathComponent(dylibName)
        guard fm.fileExists(atPath: library.path) else { return }
        let package = (dylibName as NSString).deletingPathExtension
        let folder = tweaksRoot
            .appendingPathComponent("shared", isDirectory: true)
            .appendingPathComponent(package, isDirectory: true)
        let manifestURL = folder.appendingPathComponent("SBTweak.json")
        if let data = try? Data(contentsOf: manifestURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (existing["dylibs"] as? [String])?.contains(dylibName) == true,
           existing["source"] as? String == "builtin" {
            return
        }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["Package": package,
                                       "installedAt": ISO8601DateFormatter().string(from: Date()),
                                       "dylibs": [dylibName],
                                       "loader": loaderAvailable,
                                       "source": "builtin",
                                       "note": "embedded in SideBot.app"]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? data.write(to: manifestURL)
        }
    }

    // MARK: .dylib

    /// Copies a raw `.dylib` into the tweak folder — the app's own, or `shared` — and gives it the same manifest a
    /// tweak that arrived inside a `.deb` gets. The library ends up beside the extracted ones, so the loader finds it
    /// exactly where the `.deb` path puts its libraries.
    @discardableResult
    static func install(dylib url: URL, for app: GuestApp?) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "dylib" else { throw InstallError.notDylib }
        let fm = FileManager.default
        let name = url.deletingPathExtension().lastPathComponent
        let folderName = app?.bundleID ?? "shared"
        let destination = tweaksRoot
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: destination)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let copy = destination.appendingPathComponent(url.lastPathComponent)
        try fm.copyItem(at: url, to: copy)
        // The same shared copy the .deb path leaves, which is where the loader looks for a library by name.
        let sharedCopy = tweaksRoot.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: sharedCopy)
        try? fm.copyItem(at: copy, to: sharedCopy)

        var manifest: [String: Any] = ["Package": name,
                                       "installedAt": ISO8601DateFormatter().string(from: Date()),
                                       "dylibs": [url.lastPathComponent],
                                       "loader": loaderAvailable,
                                       "source": "dylib"]
        if let app {
            manifest["bundleID"] = app.bundleID
        }
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? data.write(to: destination.appendingPathComponent("SBTweak.json"))
        }
        return destination
    }

    /// Installs whichever of the two a picker handed over: a `.deb` package or a bare `.dylib`.
    @discardableResult
    static func install(picked url: URL, for app: GuestApp?) throws -> URL {
        if url.pathExtension.lowercased() == "dylib" {
            return try install(dylib: url, for: app)
        }
        return try install(deb: url, for: app)
    }

    // MARK: .deb

    static func unpack(_ raw: Data) throws -> Payload {
        guard raw.count > 8, String(data: raw.prefix(8), encoding: .ascii) == "!<arch>\n" else {
            throw InstallError.notDeb
        }
        let members = arMembers(raw)
        var control: [String: String] = [:]
        var payloadData: Data?

        for member in members {
            let name = member.name.lowercased()
            if name.hasPrefix("control.tar") || name == "control.tar" {
                let tar = try decompress(member.data, name: name)
                control = parseControl(untar(tar))
            } else if name.hasPrefix("data.tar") || name == "data.tar" {
                payloadData = try decompress(member.data, name: name)
            }
        }
        guard let payloadData else { throw InstallError.noDataPayload }
        let entries = untar(payloadData)
        return Payload(control: control,
                       entries: entries,
                       package: control["Package"] ?? control["Name"] ?? "")
    }

    private static func decompress(_ data: Data, name: String) throws -> Data {
        if name.hasSuffix(".gz") { return try gunzip(data) }
        if name.hasSuffix(".tar") { return data }
        if name.hasSuffix(".xz") { throw InstallError.unsupportedArchive("xz") }
        if name.hasSuffix(".zst") { throw InstallError.unsupportedArchive("zstd") }
        if name.hasSuffix(".bz2") { throw InstallError.unsupportedArchive("bzip2") }
        return data
    }

    static func gunzip(_ data: Data) throws -> Data {
        var output: UnsafeMutableRawPointer?
        var length = 0
        let status = data.withUnsafeBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sb_gunzip(base, data.count, &output, &length)
        }
        guard status == 0, let output, length > 0 else {
            throw InstallError.unsupportedArchive("gzip")
        }
        defer { free(output) }
        return Data(bytes: output, count: length)
    }

    struct ArMember {
        var name: String
        var data: Data
    }

    /// The `ar` container Debian packages use: 60-byte headers, data padded to an even offset, and the `//`
    /// long-name table when a member name does not fit into 16 bytes.
    static func arMembers(_ data: Data) -> [ArMember] {
        var members: [ArMember] = []
        var offset = 8
        var longNames = Data()
        while offset + 60 <= data.count {
            let header = data.subdata(in: offset..<(offset + 60))
            guard let magic = String(data: header.subdata(in: 58..<60), encoding: .ascii), magic == "`\n" else { break }
            let rawName = String(data: header.subdata(in: 0..<16), encoding: .ascii) ?? ""
            let trimmed = rawName.trimmingCharacters(in: .whitespaces)
            let sizeText = String(data: header.subdata(in: 48..<58), encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces) ?? "0"
            let size = Int(sizeText) ?? 0
            let start = offset + 60
            guard start + size <= data.count else { break }
            let body = data.subdata(in: start..<(start + size))

            if trimmed == "//" {
                longNames = body
            } else if trimmed.hasPrefix("/") && trimmed.count > 1, let index = Int(trimmed.dropFirst()) {
                let name = longName(in: longNames, at: index)
                members.append(ArMember(name: name, data: body))
            } else {
                members.append(ArMember(name: trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed, data: body))
            }
            offset = start + size + (size % 2)
        }
        return members
    }

    private static func longName(in table: Data, at index: Int) -> String {
        guard index >= 0, index < table.count else { return "" }
        let slice = table.subdata(in: index..<table.count)
        let name = String(data: slice, encoding: .ascii) ?? ""
        if let end = name.firstIndex(of: "/") ?? name.firstIndex(of: "\n") {
            return String(name[name.startIndex..<end])
        }
        return name
    }

    // MARK: tar

    static func untar(_ data: Data) -> [Entry] {
        var entries: [Entry] = []
        var offset = 0
        var pendingLongName: String?

        while offset + 512 <= data.count {
            let header = data.subdata(in: offset..<(offset + 512))
            if header.allSatisfy({ $0 == 0 }) { break }
            func field(_ start: Int, _ length: Int) -> String {
                let slice = header.subdata(in: start..<(start + length))
                let bytes = slice.prefix { $0 != 0 }
                return String(data: Data(bytes), encoding: .utf8) ?? ""
            }
            let name = field(0, 100)
            let prefix = field(345, 155)
            let sizeText = field(124, 12).trimmingCharacters(in: .whitespaces)
            let typeflag = field(156, 1)
            let modeText = field(100, 8).trimmingCharacters(in: .whitespaces)
            let mode = Int(modeText, radix: 8) ?? 0o644
            let size = Int(sizeText, radix: 8) ?? 0
            let fullName = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let bodyStart = offset + 512
            guard bodyStart + size <= data.count else { break }
            let body = data.subdata(in: bodyStart..<(bodyStart + size))

            switch typeflag {
            case "L":
                pendingLongName = String(data: body, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0\n"))
            case "x", "g":
                if let text = String(data: body, encoding: .utf8), let range = text.range(of: "path=") {
                    let rest = text[range.upperBound...]
                    if let newline = rest.firstIndex(of: "\n") {
                        pendingLongName = String(rest[rest.startIndex..<newline])
                    }
                }
            case "0", "\0", "":
                entries.append(Entry(path: pendingLongName ?? fullName, data: body, mode: mode))
                pendingLongName = nil
            case "5", "1", "2", "3", "4", "6":
                pendingLongName = nil
            default:
                entries.append(Entry(path: pendingLongName ?? fullName, data: body, mode: mode))
                pendingLongName = nil
            }
            offset = bodyStart + size + ((512 - size % 512) % 512)
        }
        return entries
    }

    private static func parseControl(_ entries: [Entry]) -> [String: String] {
        guard let control = entries.first(where: { $0.path.hasSuffix("control") }),
              let text = String(data: control.data, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { result[key] = value }
        }
        return result
    }

    private static func clean(_ path: String) -> String {
        var value = path
        while value.hasPrefix("./") { value.removeFirst(2) }
        while value.hasPrefix("/") { value.removeFirst() }
        return value
    }
}
