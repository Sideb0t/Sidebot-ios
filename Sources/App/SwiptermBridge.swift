import Combine
import Foundation

/// SwiptermKit is a 64-bit ARM64 Linux machine for iOS: a user-space VMM that boots an unmodified Linux kernel
/// without JIT or hypervisor entitlements, with a libghostty terminal. `scripts/fetch-swipterm.sh` vendors it and
/// wires the package into the generated project; the code below disappears from the build when the package is
/// not there, which is why it is wrapped in `canImport`.
///
/// The root image is not in the package: this bridge pulls an OCI image (an arm64 Linux rootfs such as
/// `debian:bookworm-slim`), builds `Documents/swipterm/root.ext4` with `LinuxRootImageBuilder`, and boots it with
/// the bundled `SwiptermKernel` (no kernel has to live inside the rootfs). Booting never needs JIT: the VMM's
/// interpreter runs every instruction; a JIT is only used when a debugger prepared one.
/// What a script run inside the SwiptermKit guest answered: whether the guest process was started at all, its
/// exit code (nil when a signal or a timeout ended it) and everything the shell wrote to the terminal.
struct GuestScriptResult {
    let launched: Bool
    let exitCode: Int32?
    let output: String
    var ok: Bool { launched && exitCode == 0 }
}

/// Collects the bytes a guest terminal returns; the terminal streams from its own queue while the script waits.
private final class GuestOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func append(_ text: String) {
        lock.lock()
        value += text
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

#if canImport(SwiptermKit)
import SwiptermKit
#if canImport(SwiptermKernel)
import SwiptermKernel
#endif

@MainActor
final class SwiptermBridge: ObservableObject {
    static let shared = SwiptermBridge()

    /// The default OCI image: a small arm64 Debian rootfs with apt.
    static let defaultReference = "debian:bookworm-slim"

    /// The host port the guest's local Anisette server (anisette-v3-server) listens on; SwiptermKit mirrors the
    /// guest's listener on 0.0.0.0:6969 to the same port on this phone.
    static let anisettePort: UInt16 = 6969

    enum ImagePhase: Equatable {
        case idle
        case pulling(Double)
        case building(Double)
        case ready
        case failed(String)
    }

    static var isLinked: Bool { true }

    /// Whether the bundled kernel (`SwiptermKernel`) is in this build. Without it an OCI root has no kernel to
    /// boot (the root only carries one for distribution images that include it).
    static var hasNativeKernel: Bool {
        #if canImport(SwiptermKernel)
        return true
        #else
        return false
        #endif
    }

    @Published private(set) var booted = false
    @Published private(set) var booting = false
    @Published private(set) var lastError: String?
    @Published private(set) var consoleLines: [String] = []
    @Published private(set) var imagePhase: ImagePhase = .idle
    @Published private(set) var imageStatus = ""
    @Published private(set) var desktopPreparing = false
    @Published private(set) var desktopRunning = false
    @Published private(set) var desktopLog: [String] = []
    @Published var desktopURL: String?
    /// The guest's noVNC port, mirrored to the same port on the host by SwiptermKit's port mirror.
    let desktopPort: UInt16 = 6080

    private var runtime: LinuxRuntime?
    private var consoleBuffer = ""
    private var desktopProcess: LinuxProcess?
    private var desktopTerminal: LinuxTerminal?
    /// The interpreter `/usr/bin/dash`, `/usr/bin/bash`, `/usr/bin/sh`, `/bin/bash` or `/bin/sh` this guest really has.
    private var guestShell: String?
    private var started = false
    private static let path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

    private init() {}

    // MARK: Paths

    /// Where `LinuxRootImage` keeps `swipterm.json` + `root.ext4`.
    var rootPath: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swipterm", isDirectory: true)
    }

    var rootInstalled: Bool {
        LinuxRootImage.isInstalled(at: rootPath)
    }

    var layersPath: URL { rootPath.appendingPathComponent("layers", isDirectory: true) }

    // MARK: Image (OCI → LinuxRootImage)

    /// Pulls `reference` from an OCI registry, unpacks its layers into `Documents/swipterm` and records the
    /// result as an installed `LinuxRootImage`. One tap in the Linux tab calls this, then `boot()`.
    func installImage(reference: String = SwiptermBridge.defaultReference) async {
        guard !isPulling else { return }
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? SwiptermBridge.defaultReference : trimmed
        imagePhase = .pulling(0)
        imageStatus = L10n.t("Звертаюсь до реєстру образів: \(text)…", "Asking the image registry for \(text)…")
        let fm = FileManager.default
        let staging = rootPath.deletingLastPathComponent()
            .appendingPathComponent("swipterm-build-\(UUID().uuidString.prefix(6))", isDirectory: true)
        do {
            let parsed = try OCIReference(parsing: text)
            let client = OCIRegistryClient()
            let image = try await client.resolve(parsed)
            let total = image.layers.reduce(Int64(0)) { $0 + $1.size }
            let layerDirectory = staging.appendingPathComponent("layers", isDirectory: true)
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: layerDirectory, withIntermediateDirectories: true)
            var completed: Int64 = 0
            var layerFiles: [URL] = []
            for (index, layer) in image.layers.enumerated() {
                let name = layer.digest.replacingOccurrences(of: ":", with: "-")
                let file = layerDirectory.appendingPathComponent(name)
                if !fm.fileExists(atPath: file.path) {
                    let base = completed
                    let totalBytes = max(total, 1)
                    try await client.download(layer, of: parsed, to: file) { written, _ in
                        let done = base + written
                        let fraction = min(0.95, Double(done) / Double(totalBytes))
                        Task { @MainActor in
                            SwiptermBridge.shared.setPhase(.pulling(fraction),
                                                            L10n.t("Завантажую шар \(index + 1) з \(image.layers.count) · \(Self.megabytes(done)) з \(Self.megabytes(totalBytes))",
                                                                   "Downloading layer \(index + 1) of \(image.layers.count) · \(Self.megabytes(done)) of \(Self.megabytes(totalBytes))"))
                        }
                    }
                }
                completed += layer.size
                layerFiles.append(file)
            }
            let layers = zip(image.layers, layerFiles).map { descriptor, url in
                LinuxRootLayer(url: url, size: descriptor.size)
            }
            imagePhase = .building(0)
            imageStatus = L10n.t("Розпаковую шари в root.ext4 (\(image.configuration.architecture) \(image.configuration.os))…",
                                 "Unpacking the layers into root.ext4 (\(image.configuration.architecture) \(image.configuration.os))…")
            let builder = try LinuxRootImageBuilder(root: staging)
            try await builder.addLayers(layers) { fraction in
                Task { @MainActor in
                    SwiptermBridge.shared.setPhase(.building(min(0.99, fraction)),
                                                    L10n.t("Розпаковую root.ext4 · \(Int(fraction * 100))%",
                                                           "Unpacking root.ext4 · \(Int(fraction * 100))%"))
                }
            }
            try await builder.finish()
            try? fm.removeItem(at: layerDirectory)
            try? fm.removeItem(at: rootPath)
            try fm.moveItem(at: staging, to: rootPath)
            imagePhase = .ready
            imageStatus = L10n.t("Root-образ готовий: \(text)", "The root image is ready: \(text)")
        } catch {
            try? fm.removeItem(at: staging)
            let message = error.localizedDescription
            imagePhase = .failed(message)
            imageStatus = L10n.t("Не вдалося зібрати образ: \(message)", "Could not build the image: \(message)")
        }
    }

    private var isPulling: Bool {
        switch imagePhase {
        case .pulling, .building: return true
        default: return false
        }
    }

    private func setPhase(_ phase: ImagePhase, _ status: String) {
        imagePhase = phase
        imageStatus = status
    }

    private static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func removeImage() {
        guard !isPulling, !booted else { return }
        try? FileManager.default.removeItem(at: rootPath)
        imagePhase = .idle
        imageStatus = L10n.t("Root-образ видалено.", "The root image is removed.")
    }

    // MARK: Boot

    /// Boots the kernel with the assembled root in managed mode (no /sbin/init needed: the guest agent
    /// configures the disk, network and mounts, and commands run through `spawn`).
    func boot(console: @escaping @Sendable (String) -> Void = { _ in }) async {
        guard !booted, !booting else { return }
        guard rootInstalled else {
            lastError = L10n.t("root-образ ще не встановлено (Documents/swipterm)",
                               "no root image installed yet (Documents/swipterm)")
            return
        }
        #if !canImport(SwiptermKernel)
        lastError = L10n.t("У цій збірці немає SwiptermKernel — OCI-образ без ядра в root не завантажити.",
                           "This build has no SwiptermKernel — an OCI image without a kernel in the root cannot boot.")
        return
        #endif
        booting = true
        defer { booting = false }
        consoleLines.removeAll()
        lastError = nil
        let port = LinuxPort(.tcp, desktopPort)
        let anisette = LinuxPort(.tcp, Self.anisettePort)
        let configuration = LinuxRuntime.Configuration(
            root: rootPath,
            initMode: .managed,
            kernel: kernelChoice,
            hostname: "swipterm",
            forwarding: [port: true, LinuxPort(.tcp, 5900): true, anisette: true],
            consoleOutput: { data in
                if let text = String(data: data, encoding: .utf8), !text.isEmpty { console(text) }
            },
            haltHandler: { reason in
                Task { @MainActor in SwiptermBridge.shared.runtimeDidHalt(reason) }
            }
        )
        do {
            let instance = try await LinuxRuntime.boot(configuration) { runtime in
                // The guest agent already configured the interface and /run/host/resolv.conf; touch nothing here.
                _ = runtime
            }
            runtime = instance
            instance.setForwarding(port, enabled: true)
            instance.setForwarding(LinuxPort(.tcp, 5900), enabled: true)
            instance.setForwarding(anisette, enabled: true)
            booted = true
            console(L10n.t("Linux (Swipterm) завантажено · ядро без JIT · порт робочого стола \(desktopPort)",
                           "Linux (Swipterm) booted · no-JIT kernel · desktop port \(desktopPort)"))
        } catch {
            lastError = error.localizedDescription
        }
    }

    private var kernelChoice: LinuxRuntime.Configuration.Kernel {
        #if canImport(SwiptermKernel)
        return .native(.swipterm)
        #else
        return .installed
        #endif
    }

    private func runtimeDidHalt(_ reason: LinuxRuntime.HaltReason) {
        booted = false
        runtime = nil
        guestShell = nil
        desktopRunning = false
        desktopProcess = nil
        desktopTerminal = nil
        lastError = L10n.t("Машина зупинилась: \(String(describing: reason))", "The machine stopped: \(String(describing: reason))")
    }

    func shutdown() {
        if let desktopProcess { try? desktopProcess.send(.kill) }
        desktopProcess = nil
        desktopTerminal = nil
        desktopRunning = false
        runtime?.shutdown()
        runtime = nil
        guestShell = nil
        booted = false
    }

    func suspend() {
        runtime?.suspend()
    }

    func resume() {
        runtime?.resume()
    }

    private func console(_ line: String) {
        consoleLines.append(line)
        if consoleLines.count > 300 { consoleLines.removeFirst(consoleLines.count - 300) }
    }

    // MARK: Desktop (Xvfb + x11vnc + noVNC inside the guest)

    /// Installs and starts Xvfb, x11vnc and noVNC inside the guest with one script. The guest's port 6080 is
    /// mirrored by SwiptermKit to the host's 127.0.0.1:6080, which `desktopURL` opens in the desktop sheet.
    /// Needs apt (a Debian/Ubuntu image) and the guest's own network; no JIT is involved at any point.
    func startDesktop() async {
        guard booted, let runtime else {
            lastError = L10n.t("Спочатку завантажте Linux-машину.", "Boot the Linux machine first.")
            return
        }
        guard !desktopPreparing else { return }
        desktopPreparing = true
        desktopRunning = false
        desktopURL = nil
        desktopLog.removeAll()
        defer { desktopPreparing = false }
        let script = Self.desktopScript(port: desktopPort)
        // The guest has no init in managed mode, so bring up the standard kernel filesystems the tools expect.
        await runSetupCommands(runtime)
        guard let shell = await shellPath(for: runtime) else {
            lastError = noShell
            return
        }
        // A copy of the script for inspection; the run itself passes it to the shell with -c, so a guest whose
        // /root cannot be created or entered still starts. The folder is created first so the write succeeds.
        _ = try? await runtime.fileSystem.createDirectory("/root", permissions: 0o755, withIntermediateDirectories: true)
        do {
            try await runtime.fileSystem.writeFile("/root/sidebot-desktop.sh", contents: Data(script.utf8),
                                                   permissions: 0o755)
        } catch {
            appendDesktopLog("could not write /root/sidebot-desktop.sh: \(error.localizedDescription)")
            SideBotDiagLog.log("desktop: writeFile /root/sidebot-desktop.sh failed: \(error.localizedDescription)")
        }
        guard let terminal = try? runtime.makeTerminal(size: LinuxTerminal.Size(columns: 110, rows: 30)) else {
            lastError = L10n.t("Не вдалося відкрити термінал гостя.", "Could not open a guest terminal.")
            return
        }
        let environment = ["PATH": Self.path, "HOME": "/root", "TERM": "xterm", "DEBIAN_FRONTEND": "noninteractive"]
        let launch = LinuxProcess.Configuration(
            executablePath: shell,
            arguments: ["-c", script],
            environment: environment,
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .terminal(terminal),
            standardError: .terminal(terminal)
        )
        SideBotDiagLog.log("desktop: spawning \(shell) -c script (cwd=/) port=\(desktopPort)")
        do {
            let process = try await runtime.spawn(launch)
            adoptDesktop(process: process, terminal: terminal)
        } catch let spawnError {
            // The spawn path starts the interpreter directly; a guest that refuses that can still run the
            // command through its login shell. Try that before reporting the failure.
            SideBotDiagLog.log("desktop: spawn \(shell) -c failed: \(spawnError.localizedDescription); trying login")
            do {
                let process = try await runtime.login(user: "root", on: terminal, workingDirectory: "/",
                                                      command: script, environment: environment)
                SideBotDiagLog.log("desktop: login fallback started")
                adoptDesktop(process: process, terminal: terminal)
            } catch {
                lastError = L10n.t("Не вдалося запустити скрипт робочого стола: \(spawnError.localizedDescription)",
                                   "Could not start the desktop script: \(spawnError.localizedDescription)")
                SideBotDiagLog.log("desktop: login fallback failed: \(error.localizedDescription)")
            }
        }
    }

    /// Wires a started desktop process to its terminal output and its exit notification.
    private func adoptDesktop(process: LinuxProcess, terminal: LinuxTerminal) {
        desktopProcess = process
        desktopTerminal = terminal
        desktopRunning = true
        desktopURL = "http://127.0.0.1:\(desktopPort)/vnc.html?autoconnect=1&resize=scale"
        Task { [weak self] in
            for await chunk in terminal.output {
                let text = String(decoding: chunk, as: UTF8.self)
                Task { @MainActor in self?.appendDesktopLog(text) }
            }
        }
        Task { [weak self] in
            let termination = await process.termination
            Task { @MainActor in self?.desktopExited(termination) }
        }
    }

    /// The shells a Debian or Ubuntu image actually carries. `debian:bookworm-slim` keeps `/bin` as a symlink into
    /// `/usr/bin`, and the guest filesystem the VMM presents does not always follow it: asking for `/bin/sh` then
    /// answers `No such file or directory` even though the image boots fine. So the path is never assumed — each
    /// candidate is started for real and the first one the guest can run wins.
    private static let shellCandidates = ["/usr/bin/dash", "/usr/bin/bash", "/usr/bin/sh", "/bin/bash", "/bin/sh"]

    private var noShell: String {
        L10n.t("У гостьовій системі немає жодної оболонки з /usr/bin/dash, /usr/bin/bash, /usr/bin/sh, /bin/bash, /bin/sh — скрипт робочого стола запустити нічим.",
               "The guest has none of /usr/bin/dash, /usr/bin/bash, /usr/bin/sh, /bin/bash, /bin/sh — there is no shell to run the desktop script with.",
               ru: "В гостевой системе нет ни одной оболочки из /usr/bin/dash, /usr/bin/bash, /usr/bin/sh, /bin/bash, /bin/sh — скрипт рабочего стола запускать нечем.",
               de: "Im Gast gibt es keine der Shells /usr/bin/dash, /usr/bin/bash, /usr/bin/sh, /bin/bash, /bin/sh — das Desktop-Skript hat keine Shell.")
    }

    /// The first interpreter the guest can start, remembered for the next call. A probe is a real spawn with
    /// `-c true`: a path the guest does not have fails there, and a path it has answers at once. A probe that
    /// starts but does not exit cleanly (a shell that is there yet cannot run, code 127 or a signal) is skipped.
    private func shellPath(for runtime: LinuxRuntime) async -> String? {
        if let guestShell { return guestShell }
        for candidate in Self.shellCandidates {
            let probe = LinuxProcess.Configuration(
                executablePath: candidate,
                arguments: ["-c", "true"],
                environment: ["PATH": Self.path],
                workingDirectory: "/",
                standardInput: .null,
                standardOutput: .null,
                standardError: .null
            )
            do {
                let process = try await runtime.spawn(probe)
                let termination = await process.termination
                if case .exited(0) = termination {
                    guestShell = candidate
                    SideBotDiagLog.log("desktop: guest shell \(candidate)")
                    console(L10n.t("оболонка гостя: \(candidate)", "guest shell: \(candidate)",
                                    ru: "оболочка гостя: \(candidate)", de: "Gast-Shell: \(candidate)"))
                    return candidate
                }
                SideBotDiagLog.log("desktop: shell probe \(candidate) exited \(termination)")
            } catch {
                SideBotDiagLog.log("desktop: shell probe \(candidate) failed: \(error.localizedDescription)")
            }
        }
        return nil
    }

    /// The kernel filesystems a managed root does not mount by itself (best effort; failures are harmless).
    /// The guest agent already prepared /dev for the container (a tmpfs with /dev/null and a devpts mount at
    /// /dev/pts), so /dev is only populated when it is empty: mounting devtmpfs over it hid /dev/pts, and a
    /// process started on a terminal then failed with `No such file or directory` opening its /dev/pts/N.
    private func runSetupCommands(_ runtime: LinuxRuntime) async {
        let setup = "mkdir -p /proc /sys /dev /dev/pts /tmp /run /etc && " +
            "([ -e /dev/pts/ptmx ] || mount -t devpts devpts /dev/pts 2>/dev/null || true) && " +
            "([ -e /dev/null ] || mount -t devtmpfs devtmpfs /dev 2>/dev/null || true) && " +
            "(mount -t proc proc /proc 2>/dev/null || true) && " +
            "(mount -t sysfs sysfs /sys 2>/dev/null || true) && " +
            "(mount -t tmpfs tmpfs /tmp 2>/dev/null || true) && " +
            "(mount -t tmpfs tmpfs /run 2>/dev/null || true) && " +
            "echo 'nameserver 100.115.92.2' > /etc/resolv.conf 2>/dev/null || true"
        guard let shell = await shellPath(for: runtime) else { return }
        let configuration = LinuxProcess.Configuration(
            executablePath: shell,
            arguments: ["-c", setup],
            environment: ["PATH": Self.path],
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .null,
            standardError: .null
        )
        if let process = try? await runtime.spawn(configuration) {
            _ = await process.termination
        }
    }

    static func desktopScript(port: UInt16) -> String {
        """
        #!/bin/sh
        # SideBot: a desktop view inside the Linux guest — Xvfb + x11vnc + noVNC. No JIT, no GPU.
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export DEBIAN_FRONTEND=noninteractive
        export HOME=/root
        echo "[sidebot] apt-get update"
        apt-get update || { echo "[sidebot] apt-get update failed (check the image's apt sources and network)"; exit 10; }
        echo "[sidebot] installing Xvfb, x11vnc, noVNC, xterm, openbox"
        apt-get install -y --no-install-recommends xvfb x11vnc novnc websockify xterm openbox xfonts-base \\
          || { echo "[sidebot] apt-get install failed"; exit 11; }
        echo "[sidebot] starting Xvfb :1"
        Xvfb :1 -screen 0 1024x768x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
        sleep 2
        DISPLAY=:1 openbox >/tmp/openbox.log 2>&1 &
        DISPLAY=:1 xterm -geometry 86x26+30+30 -title "SideBot" >/tmp/xterm.log 2>&1 &
        echo "[sidebot] starting x11vnc on 5900"
        x11vnc -display :1 -forever -shared -nopw -rfbport 5900 -listen 0.0.0.0 >/tmp/x11vnc.log 2>&1 &
        sleep 1
        WEB=/usr/share/novnc
        [ -d "$WEB" ] || WEB=/usr/share/novnc-pkg
        echo "[sidebot] starting noVNC on 0.0.0.0:\(port)"
        exec websockify --web="$WEB" 0.0.0.0:\(port) 127.0.0.1:5900
        """
    }

    private func appendDesktopLog(_ chunk: String) {
        let cleaned = chunk.replacingOccurrences(of: "\r", with: "")
        for line in cleaned.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            desktopLog.append(String(text))
        }
        if desktopLog.count > 200 { desktopLog.removeFirst(desktopLog.count - 200) }
    }

    private func desktopExited(_ termination: LinuxProcess.Termination) {
        desktopRunning = false
        desktopProcess = nil
        desktopTerminal = nil
        SideBotDiagLog.log("desktop: process exited \(termination)")
        switch termination {
        case .exited(let code) where code != 0:
            lastError = L10n.t("Скрипт робочого стола завершився з кодом \(code) — дивіться лог.",
                               "The desktop script exited with code \(code) — see the log.")
        case .signaled(let signal):
            lastError = L10n.t("Скрипт робочого стола зупинено сигналом \(signal.rawValue).",
                               "The desktop script was stopped by signal \(signal.rawValue).")
        default:
            break
        }
    }

    // MARK: Scripts and files for the local Anisette service

    /// Turns the mirror of the guest's port 6969 on or off without rebooting: the local Anisette service calls this
    /// before it starts the server and when the machine stays up after a stop.
    func setAnisetteForwarding(_ enabled: Bool) {
        runtime?.setForwarding(LinuxPort(.tcp, Self.anisettePort), enabled: enabled)
    }

    /// Writes a file into the guest's filesystem (creating the parent folder first), returning nil on success or
    /// the error text. Goes through SwiptermKit's own file API, so it works on the mounted ext4 root as root.
    func guestWriteFile(_ path: String, contents: Data, permissions: UInt32 = 0o644) async -> String? {
        guard booted, let runtime else {
            return L10n.t("Linux-машина не запущена.", "The Linux machine is not running.",
                          ru: "Linux-машина не запущена.", de: "Die Linux-Maschine läuft nicht.")
        }
        do {
            let parent = (path as NSString).deletingLastPathComponent
            if !parent.isEmpty, parent != "/" {
                try await runtime.fileSystem.createDirectory(parent, permissions: 0o755,
                                                              withIntermediateDirectories: true)
            }
            try await runtime.fileSystem.writeFile(path, contents: contents, permissions: permissions)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Whether a file exists inside the guest (false when the machine is not running).
    func guestFileExists(_ path: String) async -> Bool {
        guard booted, let runtime else { return false }
        return (try? await runtime.fileSystem.stat(path)) != nil
    }

    /// Runs a shell script inside the guest as root and waits for it to finish. The output is returned as the
    /// terminal wrote it (with ANSI escape codes, if any) and also handed to `onOutput` line by line so a job can
    /// show live progress. The same shell-path resolution and login fallback the desktop script uses apply here.
    func runGuestScript(_ script: String, timeout: TimeInterval = 0,
                        onOutput: @escaping @MainActor (String) -> Void = { _ in }) async -> GuestScriptResult {
        guard booted, let runtime else {
            return GuestScriptResult(launched: false, exitCode: nil,
                                     output: L10n.t("Linux-машина не запущена.", "The Linux machine is not running.",
                                                    ru: "Linux-машина не запущена.", de: "Die Linux-Maschine läuft nicht."))
        }
        await runSetupCommands(runtime)
        var shell: String?
        for _ in 0 ..< 40 {
            if let found = await shellPath(for: runtime) {
                shell = found
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let shell else {
            return GuestScriptResult(launched: false, exitCode: nil, output: noShell)
        }
        guard let terminal = try? runtime.makeTerminal(size: LinuxTerminal.Size(columns: 120, rows: 30)) else {
            return GuestScriptResult(launched: false, exitCode: nil,
                                     output: L10n.t("Не вдалося відкрити термінал гостя.", "Could not open a guest terminal."))
        }
        let environment = ["PATH": Self.path, "HOME": "/root", "TERM": "xterm", "DEBIAN_FRONTEND": "noninteractive"]
        let launch = LinuxProcess.Configuration(
            executablePath: shell,
            arguments: ["-c", script],
            environment: environment,
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .terminal(terminal),
            standardError: .terminal(terminal)
        )
        let process: LinuxProcess
        do {
            process = try await runtime.spawn(launch)
        } catch {
            SideBotDiagLog.log("guest: spawn \(shell) -c failed: \(error.localizedDescription); trying login")
            do {
                process = try await runtime.login(user: "root", on: terminal, workingDirectory: "/",
                                                  command: script, environment: environment)
            } catch {
                terminal.close()
                return GuestScriptResult(launched: false, exitCode: nil, output: error.localizedDescription)
            }
        }
        let box = GuestOutputBox()
        let reader = Task { @MainActor in
            for await chunk in terminal.output {
                let text = String(decoding: chunk, as: UTF8.self)
                box.append(text)
                onOutput(text)
            }
        }
        let termination: LinuxProcess.Termination
        if timeout > 0 {
            termination = await withTaskGroup(of: LinuxProcess.Termination?.self) { group in
                group.addTask { await process.termination }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                if let first { return first }
                try? process.send(.kill)
                return await process.termination
            }
        } else {
            termination = await process.termination
        }
        // Let the reader drain whatever the shell wrote before it exited, then close the terminal to end the stream.
        try? await Task.sleep(nanoseconds: 250_000_000)
        terminal.close()
        reader.cancel()
        let exitCode: Int32?
        switch termination {
        case .exited(let code): exitCode = code
        case .signaled: exitCode = nil
        }
        return GuestScriptResult(launched: true, exitCode: exitCode, output: box.text)
    }
}
#else
@MainActor
final class SwiptermBridge: ObservableObject {
    static let shared = SwiptermBridge()
    static var isLinked: Bool { false }
    static var hasNativeKernel: Bool { false }
    static let defaultReference = "debian:bookworm-slim"
    static let anisettePort: UInt16 = 6969

    enum ImagePhase: Equatable {
        case idle
        case pulling(Double)
        case building(Double)
        case ready
        case failed(String)
    }

    @Published private(set) var booted = false
    @Published private(set) var booting = false
    @Published private(set) var lastError: String? =
        L10n.t("Linux VMM не підключений у цій збірці", "The Linux VMM is not part of this build")
    @Published private(set) var consoleLines: [String] = []
    @Published private(set) var imagePhase: ImagePhase = .idle
    @Published private(set) var imageStatus = ""
    @Published private(set) var desktopPreparing = false
    @Published private(set) var desktopRunning = false
    @Published private(set) var desktopLog: [String] = []
    @Published var desktopURL: String?
    let desktopPort: UInt16 = 6080

    var rootPath: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swipterm", isDirectory: true)
    }

    var rootInstalled: Bool { false }

    private init() {}

    func installImage(reference: String = SwiptermBridge.defaultReference) async {}
    func removeImage() {}
    func boot(console: @escaping @Sendable (String) -> Void = { _ in }) async {}
    func shutdown() {}
    func suspend() {}
    func resume() {}
    func startDesktop() async {}

    static func desktopScript(port: UInt16) -> String { "" }

    func setAnisetteForwarding(_ enabled: Bool) {}

    func guestWriteFile(_ path: String, contents: Data, permissions: UInt32 = 0o644) async -> String? {
        lastError ?? L10n.t("Linux VMM не підключений у цій збірці", "The Linux VMM is not part of this build")
    }

    func guestFileExists(_ path: String) async -> Bool { false }

    func runGuestScript(_ script: String, timeout: TimeInterval = 0,
                        onOutput: @escaping @MainActor (String) -> Void = { _ in }) async -> GuestScriptResult {
        GuestScriptResult(launched: false, exitCode: nil,
                          output: lastError ?? L10n.t("Linux VMM не підключений у цій збірці",
                                                      "The Linux VMM is not part of this build"))
    }
}
#endif
