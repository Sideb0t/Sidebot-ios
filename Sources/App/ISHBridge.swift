import Foundation
import ObjectiveC
import ZIPFoundation

/// The bridge to iSH-ARM64 when it is built into the app.
///
/// iSH is a Linux kernel plus interpreter that runs an aarch64 Alpine guest inside the app process — a real
/// Linux (fork, exec, pipes, sockets, `apk`), which an unsigned sideloaded build can host because the guest is
/// interpreted instead of needing a JIT entitlement. `scripts/fetch-ish.sh` builds `libish.a`, `libish_emu.a`
/// and `libfakefs.a`; when they are linked, the `ISHKernel` class exists and this bridge uses it.
///
/// Everything is looked up at runtime, so this file compiles whether or not iSH is part of the build: with no
/// class the Linux tab keeps its honest "kernel not built" state.
@MainActor
final class ISHBridge {
    static let shared = ISHBridge()

    private var kernel: NSObject?
    private(set) var booted = false
    private(set) var lastError: String?
    private(set) var extracting = false

    private let queue = DispatchQueue(label: "com.sidebot.ish.bridge", qos: .userInitiated)

    private func implementation(of selector: Selector, on object: NSObject) -> IMP? {
        guard let method = class_getInstanceMethod(type(of: object), selector) else { return nil }
        return method_getImplementation(method)
    }

    private typealias SharedFn = @convention(c) (AnyObject, Selector) -> AnyObject
    private typealias BootFn = @convention(c) (AnyObject, Selector, NSString) -> Int32
    private typealias ExecWaitFn = @convention(c) (AnyObject, Selector, NSString, Double,
                                                   @convention(block) (NSString?, NSError?) -> Void) -> Void
    private typealias InputFn = @convention(c) (AnyObject, Selector, NSString) -> Void
    private typealias SizeFn = @convention(c) (AnyObject, Selector, Int32, Int32) -> Void

    private init() {}

    /// Whether the iSH kernel class is in this binary (the libraries were built and linked).
    static var isLinked: Bool { NSClassFromString("ISHKernel") != nil }

    /// Where the Alpine fakefs lives once it has been unpacked: `Documents/alpine-rootfs` with `data/` and
    /// `meta.db`, the layout iSH mounts.
    var rootPath: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("alpine-rootfs", isDirectory: true)
    }

    var dataPath: URL { rootPath.appendingPathComponent("data", isDirectory: true) }

    var rootInstalled: Bool {
        FileManager.default.fileExists(atPath: dataPath.appendingPathComponent("bin/sh").path)
    }

    /// Unpacks `alpine-rootfs.zip` from the bundle on first use.
    @discardableResult
    func installRootfsIfNeeded() -> Bool {
        if rootInstalled { return true }
        if let error = Self.prepareRootfs(root: rootPath,
                                          zip: Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip")) {
            lastError = error
        }
        return rootInstalled
    }

    /// The unzip itself, off the actor: thousands of entries and ~70 MB must not run on the main thread.
    nonisolated private static func prepareRootfs(root: URL, zip: URL?) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.appendingPathComponent("data/bin/sh").path) { return nil }
        guard let zip else {
            return L10n.t("alpine-rootfs.zip немає в бандлі", "alpine-rootfs.zip is not in the bundle",
                          ru: "alpine-rootfs.zip нет в бандле", de: "alpine-rootfs.zip fehlt im Bundle")
        }
        guard let archive = try? Archive(url: zip, accessMode: .read) else {
            return L10n.t("не вдалося відкрити архів rootfs", "could not open the rootfs archive",
                          ru: "не удалось открыть архив rootfs", de: "Rootfs-Archiv lässt sich nicht öffnen")
        }
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        for entry in archive {
            let destination = root.appendingPathComponent(entry.path)
            switch entry.type {
            case .directory:
                try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            case .file:
                try? fm.createDirectory(at: destination.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
                _ = try? archive.extract(entry, to: destination)
            case .symlink:
                var payload = Data()
                _ = try? archive.extract(entry, consumer: { payload.append($0) })
                guard let target = String(data: payload, encoding: .utf8) else { continue }
                try? fm.createDirectory(at: destination.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
                try? fm.removeItem(at: destination)
                try? fm.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            default:
                continue
            }
        }
        guard fm.fileExists(atPath: root.appendingPathComponent("data/bin/sh").path) else {
            return L10n.t("rootfs розпаковано неповністю", "the rootfs did not unpack fully",
                          ru: "rootfs распакован не полностью", de: "Rootfs wurde nicht vollständig entpackt")
        }
        return nil
    }

    /// Boots the kernel against the unpacked rootfs. Heavy (mount + unpack), so async callers get it off main.
    @discardableResult
    func boot() -> Bool {
        guard !booted else { return true }
        guard Self.isLinked, let cls = NSClassFromString("ISHKernel") else {
            lastError = L10n.t("iSH не зібраний у цій збірці", "iSH is not built into this build",
                               ru: "iSH не собран в этой сборке", de: "iSH ist in diesem Build nicht enthalten")
            return false
        }
        if !rootInstalled, let error = Self.prepareRootfs(root: rootPath,
                                                        zip: Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip")) {
            lastError = error
            return false
        }

        let sharedSelector = NSSelectorFromString("shared")
        guard let sharedMethod = class_getClassMethod(cls, sharedSelector) else { return false }
        let sharedIMP = method_getImplementation(sharedMethod)
        let instance = unsafeBitCast(sharedIMP, to: SharedFn.self)(cls as AnyObject, sharedSelector)
        guard let kernel = instance as? NSObject else { return false }
        self.kernel = kernel

        let bootSelector = NSSelectorFromString("bootWithRootPath:")
        guard let bootIMP = implementation(of: bootSelector, on: kernel) else { return false }
        let result = unsafeBitCast(bootIMP, to: BootFn.self)(kernel, bootSelector, rootPath.path as NSString)
        booted = result == 0
        if !booted {
            lastError = "bootWithRootPath → \(result)"
        } else {
            lastError = nil
        }
        return booted
    }

    /// Boots off the main thread so unpacking a 70 MB rootfs does not freeze the tab.
    func bootAsync() async -> Bool {
        if booted { return true }
        guard Self.isLinked else {
            boot()
            return false
        }
        let root = rootPath
        let zip = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip")
        let failure: String? = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.prepareRootfs(root: root, zip: zip))
            }
        }
        if let failure {
            lastError = failure
            return false
        }
        return boot()
    }

    /// Makes sure the guest tools this build expects exist in an already-unpacked rootfs too: a fresh rootfs has
    /// `/usr/local/bin/minis-bonjour` from the bundled zip, but a phone that unzipped an older build keeps its old
    /// `Documents/alpine-rootfs`. Written as root inside the guest from the bundled script (base64, one line).
    func installGuestToolsIfNeeded() async {
        guard booted else { return }
        guard let url = Bundle.main.url(forResource: "minis-bonjour", withExtension: "sh"),
              let script = try? String(contentsOf: url, encoding: .utf8), !script.isEmpty else { return }
        let encoded = Data(script.utf8).base64EncodedString()
        _ = await run("mkdir -p /usr/local/bin && echo '\(encoded)' | base64 -d > /usr/local/bin/minis-bonjour && chmod 755 /usr/local/bin/minis-bonjour")
    }

    func setTerminalSize(columns: Int32 = 120, rows: Int32 = 40) {
        guard let kernel else { return }
        let selector = NSSelectorFromString("setTerminalSize:rows:")
        guard let imp = implementation(of: selector, on: kernel) else { return }
        unsafeBitCast(imp, to: SizeFn.self)(kernel, selector, columns, rows)
    }

    func send(_ input: String) {
        guard let kernel else { return }
        let selector = NSSelectorFromString("sendInputString:")
        guard let imp = implementation(of: selector, on: kernel) else { return }
        unsafeBitCast(imp, to: InputFn.self)(kernel, selector, input as NSString)
    }

    /// Runs one command in the guest and returns its output. `nil` when iSH is not booted.
    func run(_ command: String, timeout: TimeInterval = 120) async -> String? {
        guard booted, let kernel else { return nil }
        let selector = NSSelectorFromString("executeCommandAndWait:timeout:completion:")
        guard let imp = implementation(of: selector, on: kernel) else { return nil }
        let function = unsafeBitCast(imp, to: ExecWaitFn.self)
        let value: String = await withCheckedContinuation { continuation in
            let block: @convention(block) (NSString?, NSError?) -> Void = { output, error in
                if let output, output.length > 0 {
                    continuation.resume(returning: output as String)
                } else if let error {
                    continuation.resume(returning: error.localizedDescription)
                } else {
                    continuation.resume(returning: "")
                }
            }
            function(kernel, selector, command as NSString, timeout, block)
        }
        return value
    }

    /// Runs a script that lives in the app's Documents: `.sh` through `sh`, `.py` through `python3`.
    /// The guest sees the same tree at `/root/Documents` (the PCM path is mapped through the fakefs root).
    func runFile(_ url: URL, timeout: TimeInterval = 300) async -> String? {
        let path = url.path
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        switch url.pathExtension.lowercased() {
        case "py":
            return await run("python3 '\(escaped)'", timeout: timeout)
        case "sh", "bash":
            return await run("sh '\(escaped)'", timeout: timeout)
        default:
            return nil
        }
    }

    var versionLine: String {
        guard booted else { return Self.isLinked ? "iSH: \(lastError ?? "не завантажено")" : "iSH: немає" }
        return "iSH-ARM64 · Alpine aarch64"
    }
}
