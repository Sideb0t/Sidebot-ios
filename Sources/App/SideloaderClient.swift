import Foundation

/// Which build of the in-process sideloader is linked: the Rust one (vendor/idevice, real lockdownd and
/// InstallationProxy), the C stub (the symbols are there, the protocol is not), or nothing at all.
enum SideloaderBackend: String {
    case rust
    case stub
    case missing

    var title: String {
        switch self {
        case .rust: return L10n.t("sideloader (без VPN)", "sideloader (no VPN)", ru: "sideloader (без VPN)", de: "sideloader (ohne VPN)")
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

    struct Identity: Codable, Equatable {
        var udid: String
        var name: String
        var ios: String
        var model: String
    }

    /// The RPPairing listener is 49152 on the phone itself; the Wi-Fi address of the link is added by the caller.
    static var defaultEndpoints: [String] {
        ["127.0.0.1:49152", "[::ffff:127.0.0.1]:49152"]
    }

    /// The first pairing record the sideloader left in `Documents/Pairing`.
    static var pairingFile: String? {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        let record = files.first { $0.hasSuffix(".mobiledevicepairing") || $0.hasSuffix(".mobiledevicepairingrecord") }
        return record.map { directory.appendingPathComponent($0).path }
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
        return code == 0 ? .success(text)
                         : .failure(SideloaderFailure(message: text.isEmpty ? "install failed (\(code))" : text))
    }

    private static var notLinked: String {
        L10n.t("У цій збірці немає sideloader: лише заглушка.",
               "This build carries the sideloader stub, not the client.",
               ru: "В этой сборке нет sideloader: только заглушка.",
               de: "Dieser Build enthält nur die sideloader-Attrappe.")
    }
}
