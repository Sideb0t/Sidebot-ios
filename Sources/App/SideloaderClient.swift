import Foundation

/// Which build of the in-process sideloader is linked: the Rust one (vendor/idevice, real lockdownd and
/// InstallationProxy), the C stub (the symbols are there, the protocol is not), or nothing at all.
enum SideloaderBackend: String {
    case rust
    case stub
    case missing

    var title: String {
        switch self {
        case .rust: return L10n.t("sideloader (LocalDevVPN)", "sideloader (LocalDevVPN)", ru: "sideloader (LocalDevVPN)", de: "sideloader (LocalDevVPN)")
        case .stub: return L10n.t("sideloader-заглушка", "sideloader stub", ru: "заглушка sideloader", de: "sideloader-Attrappe")
        case .missing: return L10n.t("немає", "missing", ru: "нет", de: "fehlt")
        }
    }
}

/// One failure with the text the C library wrote into the buffer.
struct SideloaderFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// The app's own connection to its iPhone: pair-verify with the pairing file over the RPPairing listener, the
/// RemotePairing tunnel, RSD, lockdownd and installation_proxy — the same code the Rust sideloader runs, now inside
/// the app instead of behind LocalDevVPN.
///
/// `vendor/sideloader/include/sideloader_ios.h` is the C surface; `scripts/fetch-sideloader.sh` builds it for
/// aarch64-apple-ios and leaves a stub archive when that build is not available, so every call here answers with a
/// message instead of a missing symbol.
enum SideloaderClient {
    static var backend: SideloaderBackend {
        switch sideloader_backend() {
        case 0: return .rust
        case 1: return .stub
        default: return .missing
        }
    }

    static var isReal: Bool { backend == .rust }

    /// The Anisette server URL rule shared by the page, the Apple ID job and the settings screen: an `https://`
    /// host with a dot, or the loopback address the built-in local Anisette listens on
    /// (`http://127.0.0.1:6969`). The Rust client takes whatever URL it is handed, so the rule lives here where
    /// every Swift caller reaches it.
    static func normalizeAnisetteURL(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, !value.contains(" ") else { return nil }
        if value.hasPrefix("https://"), value.contains(".") { return value }
        let pattern = #"^http://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]{1,5})?$"#
        if let range = value.range(of: pattern, options: .regularExpression),
           range.lowerBound == value.startIndex, range.upperBound == value.endIndex {
            return value
        }
        return nil
    }

    struct Identity: Codable, Equatable {
        var udid: String
        var name: String
        var ios: String
        var model: String
    }

    /// Every place the RPPairing listener may be, most likely first: the loopback tunnel's `10.7.0.1:49152`
    /// while LocalDevVPN is up, the port `_remotepairing._tcp` advertises on the local link (resolved to
    /// `host:port` by `SideloaderEndpoints`), this phone's own Wi-Fi address with 49152, and loopback.
    static var defaultEndpoints: [String] {
        SideloaderEndpoints.candidates()
    }

    /// The name the in-app self-pairing writes: preferred over anything else left in `Documents/Pairing`.
    static let recordName = "ALTPairingFile.mobiledevicepairing"

    /// Whether a file in `Documents/Pairing` is a pairing record the sideloader can read. The scratch file a
    /// pairing run keeps beside it (`pair_host_alt_irk`) is not one, and counting it once made the app believe a
    /// record existed when it did not. A `.plist` counts too: an export from another build is called
    /// `rp_pairing_file.plist` and holds the same record.
    static func isPairingRecordName(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !name.hasPrefix("."), !lower.contains("alt_irk") else { return false }
        return lower.hasSuffix(".mobiledevicepairing")
            || lower.hasSuffix(".mobiledevicepairingrecord")
            || lower.hasSuffix(".plist")
    }

    /// The pairing records of a folder in the order worth using: the record the app itself wrote first, then the
    /// rest by name — so an older import lying beside it never shadows it.
    static func orderedPairingNames(_ names: [String]) -> [String] {
        names.filter(isPairingRecordName).sorted { lhs, rhs in
            let left = lhs == recordName ? 0 : 1
            let right = rhs == recordName ? 0 : 1
            return left == right ? lhs < rhs : left < right
        }
    }

    /// The pairing record in `Documents/Pairing` the sideloader uses: the app's own self-paired file first, then an
    /// imported `.mobiledevicepairing` / `.mobiledevicepairingrecord` / `.plist`.
    static var pairingFile: String? {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let name = orderedPairingNames(files).first else { return nil }
        return directory.appendingPathComponent(name).path
    }

    static func check(endpoint: String? = nil, pairing: String? = nil) -> Result<Identity, SideloaderFailure> {
        guard isReal else { return .failure(SideloaderFailure(message: notLinked)) }
        guard let endpoint, let pairing else {
            return .failure(SideloaderFailure(message: L10n.t("Немає адреси пристрою або файлу парування.",
                                                             "No device address or pairing file.")))
        }
        var buffer = [CChar](repeating: 0, count: 64 * 1024)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_check_connection(endpoint, pairing, pointer.baseAddress!, Int32(pointer.count))
        }
        let text = String(cString: buffer)
        guard code == 0 else {
            return .failure(SideloaderFailure(message: text.isEmpty ? "sideloader error \(code)" : text))
        }
        guard let data = text.data(using: .utf8), let identity = try? JSONDecoder().decode(Identity.self, from: data) else {
            return .failure(SideloaderFailure(message: text))
        }
        return .success(identity)
    }

    /// Every app on the phone, as `DeviceApp` decodes it. `nil` when the backend cannot answer.
    static func listApps(endpoint: String? = nil, pairing: String? = nil) -> [DeviceApp]? {
        guard isReal, let endpoint, let pairing else { return nil }
        var buffer = [CChar](repeating: 0, count: 1 << 20)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_list_apps(endpoint, pairing, pointer.baseAddress!, Int32(pointer.count))
        }
        guard code == 0 else { return nil }
        let text = String(cString: buffer)
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([DeviceApp].self, from: data)
    }

    /// Installs an .app directory that has already been signed (ZSign); unpacking the .ipa is the caller's job.
    static func install(appDir: String, endpoint: String? = nil, pairing: String? = nil) -> Result<String, SideloaderFailure> {
        guard isReal else { return .failure(SideloaderFailure(message: notLinked)) }
        guard let endpoint, let pairing else {
            return .failure(SideloaderFailure(message: L10n.t("Немає адреси пристрою або файлу парування.",
                                                             "No device address or pairing file.")))
        }
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_install_app(endpoint, pairing, appDir, pointer.baseAddress!, Int32(pointer.count))
        }
        let text = String(cString: buffer)
        if code == 0 {
            SideBotDiagLog.log("install \(endpoint): ok \(oneLine(text))")
            return .success(text)
        }
        let failure = SideloaderFailure(message: text.isEmpty ? "install failed (\(code))" : text)
        SideBotDiagLog.log("install \(endpoint): failed \(oneLine(failure.message))")
        return .failure(failure)
    }

    /// The first endpoint of `defaultEndpoints` that answers pair-verify, with what it said.
    ///
    /// When nothing answers, the failure carries one line per address tried (`endpoint — result`) plus what the
    /// local-link browse found, so a `_remotepairing._tcp` service that answered with an error is visible instead
    /// of being replaced by whichever address happened to be tried last.
    static func checkFirst(pairing: String? = nil) -> Result<(endpoint: String, identity: Identity), SideloaderFailure> {
        guard let pairing = pairing ?? pairingFile else {
            return .failure(SideloaderFailure(message: L10n.t("Немає файлу парування.",
                                                             "There is no pairing file.")))
        }
        let endpoints = defaultEndpoints
        SideBotDiagLog.log("pairVerify: pairing=\((pairing as NSString).lastPathComponent) endpoints=\(endpoints.count): \(endpoints.joined(separator: ", "))")
        var tried: [String] = []
        for endpoint in endpoints {
            switch check(endpoint: endpoint, pairing: pairing) {
            case .success(let identity):
                SideBotDiagLog.log("pairVerify \(endpoint): ok \(identity.name) · \(identity.model) · iOS \(identity.ios) · \(identity.udid)")
                return .success((endpoint, identity))
            case .failure(let failure):
                SideBotDiagLog.log("pairVerify \(endpoint): failed: \(oneLine(failure.message))")
                tried.append("\(endpoint) — \(oneLine(failure.message))")
            }
        }
        let header = endpoints.isEmpty
            ? L10n.t("Жодної адреси для перевірки немає.", "There is no address to check.")
            : L10n.t("Жодна адреса не відповіла (\(endpoints.count)):", "No address answered (\(endpoints.count)):",
                     ru: "Ни один адрес не ответил (\(endpoints.count)):", de: "Keine Adresse hat geantwortet (\(endpoints.count)):")
        let lines = tried.map { "• \($0)" }.joined(separator: "\n")
        let message = ([header] + (lines.isEmpty ? [] : [lines]) + [SideloaderEndpoints.summaryLine()])
            .joined(separator: "\n")
        SideBotDiagLog.log("pairVerify: no endpoint answered \(endpoints.count); \(SideloaderEndpoints.summaryLine())")
        return .failure(SideloaderFailure(message: message))
    }

    /// A library message as one diagnostic line: no newlines, no repeated whitespace, capped at 140 characters.
    static func oneLine(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard collapsed.count > 140 else { return collapsed.isEmpty ? "—" : collapsed }
        return String(collapsed.prefix(139)) + "…"
    }

    /// Installs into the first endpoint that answers.
    static func installFirst(appDir: String, pairing: String? = nil) -> Result<String, SideloaderFailure> {
        guard let pairing = pairing ?? pairingFile else {
            SideBotDiagLog.log("install: no pairing file")
            return .failure(SideloaderFailure(message: L10n.t("Немає файлу парування.",
                                                             "There is no pairing file.")))
        }
        var last = SideloaderFailure(message: L10n.t("Жодна адреса не відповіла.",
                                                      "No address answered."))
        for endpoint in defaultEndpoints {
            switch install(appDir: appDir, endpoint: endpoint, pairing: pairing) {
            case .success(let result): return .success(result)
            case .failure(let failure): last = failure
            }
        }
        return .failure(last)
    }

    // MARK: Pairing this iPhone with itself

    /// What the in-app pairable host (`sideloader_pair_host`) reports while Settings pairs with it.
    struct PairState: Decodable {
        struct Peer: Decodable {
            var name: String
            var model: String
        }

        /// `listening`, `connected`, `code`, `paired`, `failed` or `stopped`.
        var state: String
        var pin: String?
        var port: Int?
        var identifier: String?
        var txt: [String: String]?
        /// The DNS-SD type to publish: `_remotepairing-pairable-host._tcp.local.`, as the library spells it.
        var service: String?
        var error: String?
        var file: String?
        var running: Bool?
        var attempts: Int?
        var peer: Peer?

        var isRunning: Bool { running ?? (state == "listening" || state == "connected" || state == "code") }
    }

    /// Opens the listener Settings connects to and answers with its port, identity and TXT records. The pair-setup
    /// runs behind it; `pairStatus()` follows it, `pairStop()` ends it. Blocking: call it off the main thread.
    static func pairHost(name: String, model: String, directory: String) -> Result<PairState, SideloaderFailure> {
        guard isReal else { return .failure(SideloaderFailure(message: notLinked)) }
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_pair_host(name, model, directory, pointer.baseAddress!, Int32(pointer.count))
        }
        let text = String(cString: buffer)
        guard code == 0 else {
            SideBotDiagLog.log("pairHost: failed \(oneLine(text.isEmpty ? "code \(code)" : text))")
            return .failure(SideloaderFailure(message: text.isEmpty ? "pair_host failed (\(code))" : text))
        }
        guard let data = text.data(using: .utf8), let state = try? JSONDecoder().decode(PairState.self, from: data) else {
            SideBotDiagLog.log("pairHost: unexpected answer \(oneLine(text))")
            return .failure(SideloaderFailure(message: text))
        }
        let portText = state.port.map { String($0) } ?? "-"
        let txtKeys = (state.txt ?? [:]).keys.sorted().joined(separator: ",")
        SideBotDiagLog.log("pairHost: ok state=\(state.state) port=\(portText) service=\(state.service ?? "-") identifier=\(state.identifier ?? "-") txt=\(txtKeys) error=\(state.error ?? "-")")
        return .success(state)
    }

    /// The run's last state, or `nil` when the library is not in this build.
    static func pairStatus() -> PairState? {
        guard isReal else { return nil }
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_pair_status(pointer.baseAddress!, Int32(pointer.count))
        }
        guard code == 0, let data = String(cString: buffer).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PairState.self, from: data)
    }

    /// Stops the listener and the run behind it.
    @discardableResult
    static func pairStop() -> PairState? {
        guard isReal else { return nil }
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        let code = buffer.withUnsafeMutableBufferPointer { pointer in
            sideloader_pair_stop(pointer.baseAddress!, Int32(pointer.count))
        }
        guard code == 0, let data = String(cString: buffer).data(using: .utf8) else { return nil }
        let state = try? JSONDecoder().decode(PairState.self, from: data)
        SideBotDiagLog.log("pairStop: state=\(state?.state ?? "-") error=\(state?.error ?? "-")")
        return state
    }

    private static var notLinked: String {
        L10n.t("У цій збірці немає sideloader: лише заглушка.",
               "This build carries the sideloader stub, not the client.",
               ru: "В этой сборке нет sideloader: только заглушка.",
               de: "Dieser Build enthält nur die sideloader-Attrappe.")
    }
}
