import Foundation

/// SwiptermKit is a 64-bit ARM64 Linux machine for iOS: a user-space VMM that boots an unmodified Linux kernel
/// without JIT or hypervisor entitlements, with a libghostty terminal. `scripts/fetch-swipterm.sh` vendors it and
/// wires the package into the generated project; the whole file below disappears from the build when the package
/// is not there, which is why it is wrapped in `canImport`.
///
/// The root image is not in the package: it is built from a distribution archive (or an OCI image) with
/// `LinuxRootImage`, and the kernel comes from the project's `kernel.*` releases. Until that image is installed the
/// bridge reports exactly that instead of pretending to boot.
#if canImport(SwiptermKit)
import SwiptermKit

@MainActor
final class SwiptermBridge {
    static let shared = SwiptermBridge()

    private(set) var booted = false
    private(set) var booting = false
    private(set) var lastError: String?
    private var runtime: LinuxRuntime?

    private init() {}

    static var isLinked: Bool { true }

    /// Where `LinuxRootImage` keeps `swipterm.json` + `root.ext4`.
    var rootPath: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swipterm", isDirectory: true)
    }

    var rootInstalled: Bool {
        LinuxRootImage.isInstalled(at: rootPath)
    }

    /// Boots the kernel with the console wired into the Linux tab's log.
    func boot(console: @escaping @Sendable (String) -> Void) async {
        guard !booted, !booting else { return }
        guard rootInstalled else {
            lastError = L10n.t("root-образ ще не встановлено (Documents/swipterm)",
                               "no root image installed yet (Documents/swipterm)")
            return
        }
        booting = true
        defer { booting = false }
        let configuration = LinuxRuntime.Configuration(
            root: rootPath,
            hostname: "kernarium",
            consoleOutput: { data in
                if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                    console(text)
                }
            },
            haltHandler: { reason in
                console("машина зупинилась: \(String(describing: reason))")
            }
        )
        do {
            runtime = try await LinuxRuntime.boot(configuration) { _ in }
            booted = true
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func shutdown() {
        runtime?.shutdown()
        runtime = nil
        booted = false
    }
}
#else
@MainActor
final class SwiptermBridge {
    static let shared = SwiptermBridge()
    static var isLinked: Bool { false }
    private(set) var booted = false
    private(set) var booting = false
    private(set) var lastError: String? =
        L10n.t("Linux VMM не підключений у цій збірці", "The Linux VMM is not part of this build")

    var rootPath: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swipterm", isDirectory: true)
    }

    var rootInstalled: Bool { false }

    func boot(console: @escaping @Sendable (String) -> Void) async {}
    func shutdown() {}
}
#endif
