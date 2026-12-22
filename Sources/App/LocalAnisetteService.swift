import Combine
import Foundation
#if canImport(SwiptermKit)
import SwiptermKit
#endif

extension Notification.Name {
    /// Posted when the active Anisette server changes from the native local-Anisette controls (start brings
    /// `http://127.0.0.1:6969` online, stop restores the previous server), so open settings screens refresh the
    /// server field they hold in `@State`.
    static let sideBotAnisetteChanged = Notification.Name("SideBotAnisetteChanged")
}

/// One failure of the local Anisette service with the text to show the person.
struct LocalAnisetteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The built-in local Anisette server of SideBot.ipa: `dadoum/anisette-v3-server:latest` (arm64) pulled from
/// Docker Hub and run inside the SwiptermKit 64-bit ARM64 Linux machine — no JIT, no external server, one tap.
///
/// The flow mirrors the Minis #119 local Anisette:
/// 1. the rootfs is built if it is not there yet (OCI `debian:bookworm-slim` → `Documents/swipterm`), and the
///    machine is booted when it is not already running;
/// 2. inside the guest the libraries the server loads at runtime are installed (`ca-certificates`, `libcurl4`,
///    `libplist`, `openssl`, `zlib`, `libgcc`; on an Alpine root `gcompat` + the LD_PRELOAD shim, like Minis);
/// 3. the `opt/anisette-v3-server` ELF is taken from the Docker Hub image layers on the host (the OCI client
///    and archive reader of SwiptermKit), checked for the ELF magic and written into the guest as
///    `/opt/anisette-v3-server`;
/// 4. the server is started on `0.0.0.0:6969` with `HOME=/root`, its log goes to `/opt/anisette-v3/anisette.log`
///    and its pid to `/run/local-anisette.pid`; SwiptermKit mirrors the guest port to `127.0.0.1:6969` here;
/// 5. the service waits for `GET http://127.0.0.1:6969/v3/client_info` (200 with `client_info`) and makes
///    `http://127.0.0.1:6969` the active Anisette server in the settings.
@MainActor
final class LocalAnisetteService: ObservableObject {
    static let shared = LocalAnisetteService()

    static let port: UInt16 = 6969
    static let url = "http://127.0.0.1:6969"
    static let image = "dadoum/anisette-v3-server:latest"
    static let guestBinary = "/opt/anisette-v3-server"
    static let guestDir = "/opt/anisette-v3"
    static let guestLog = "/opt/anisette-v3/anisette.log"
    static let guestPid = "/run/local-anisette.pid"
    static let guestShim = "/opt/anisette-v3/anisette_shim.so"

    enum Phase: String, Equatable {
        case idle = ""
        case checking
        case packages
        case shim
        case download
        case start
        case waiting
        case ready
        case failed
    }

    @Published private(set) var busy = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var error = ""
    @Published private(set) var healthy = false
    @Published private(set) var running = false
    @Published private(set) var installed = false
    @Published private(set) var shimInstalled = false
    @Published private(set) var pid = 0
    @Published private(set) var progress = 0
    @Published private(set) var detail = ""
    @Published private(set) var logTail = ""

    private var startTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var bootedForService = false
    private var stopping = false

    private init() {
        installed = WebSettings.bool("local_anisette_installed")
        shimInstalled = WebSettings.bool("local_anisette_shim")
        SwiptermBridge.shared.$booted
            .receive(on: RunLoop.main)
            .sink { [weak self] booted in
                Task { @MainActor in
                    guard let self, !booted, !self.busy, self.running else { return }
                    self.running = false
                    self.healthy = false
                    self.pid = 0
                    self.phase = .idle
                    self.detail = ""
                    self.progress = 0
                }
            }
            .store(in: &cancellables)
    }

    // MARK: What the page and the native screen ask

    /// Whether this build can run the local Anisette at all (SwiptermKit is linked).
    static var supported: Bool { SwiptermBridge.isLinked }

    static func isLocalURL(_ raw: String) -> Bool {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value == "http://127.0.0.1:\(port)" || value == "http://localhost:\(port)"
            || value == "http://[::1]:\(port)"
    }

    var isActive: Bool { Self.isLocalURL(WebSettings.string("anisette")) }

    /// The state the page reads from `/miniapp-api/state` under `local_anisette`, and from
    /// `local_anisette_status` together with the refreshed `state`.
    func snapshot() -> [String: Any] {
        let bridge = SwiptermBridge.shared
        let phaseValue: String = phase == .idle ? "" : phase.rawValue
        return [
            "supported": Self.supported,
            "running": running,
            "healthy": healthy,
            "url": Self.url,
            "installed": installed && bridge.rootInstalled,
            "arch": "arm64",
            "error": error,
            "phase": phaseValue,
            "busy": busy,
            "pid": pid,
            "port": Int(Self.port),
            "shim": shimInstalled,
            "active": isActive,
            "log_tail": logTail,
            "detail": detail,
            "progress": progress,
            "machine": bridge.booted,
        ]
    }

    func statusText() -> String {
        if busy {
            return L10n.t("Локальний Anisette встановлюється…", "Local Anisette is installing…",
                          ru: "Локальный Anisette устанавливается…", de: "Lokaler Anisette wird installiert…")
        }
        if healthy {
            return L10n.t("Локальний Anisette працює: \(Self.url)", "Local Anisette is running: \(Self.url)",
                          ru: "Локальный Anisette работает: \(Self.url)", de: "Lokaler Anisette läuft: \(Self.url)")
        }
        if running {
            return L10n.t("Локальний Anisette запущений, але ще не відповідає…",
                          "Local Anisette is running but not answering yet…",
                          ru: "Локальный Anisette запущен, но ещё не отвечает…",
                          de: "Lokaler Anisette gestartet, antwortet aber noch nicht…")
        }
        return L10n.t("Локальний Anisette зупинено", "Local Anisette is stopped",
                      ru: "Локальный Anisette остановлен", de: "Lokaler Anisette gestoppt")
    }

    // MARK: Actions (the page's local_anisette_* and the native Settings buttons)

    func statusAction() async -> [String: Any] {
        _ = await refreshStatus()
        let st = snapshot()
        var reply: [String: Any] = ["ok": true, "local_anisette": st, "status": st, "text": statusText()]
        reply["state"] = LocalBotServer.buildState()
        return reply
    }

    func startAction() async -> [String: Any] {
        if busy {
            let st = snapshot()
            return ["ok": true, "starting": true, "already": false, "local_anisette": st, "status": st,
                    "text": statusText(), "state": LocalBotServer.buildState()]
        }
        let (ok, _) = await probeHealth(timeout: 1.0)
        if ok {
            healthy = true
            running = true
            phase = .ready
            error = ""
            progress = 100
            detail = L10n.t("Локальний Anisette працює на \(Self.url)", "Local Anisette works on \(Self.url)",
                            ru: "Локальный Anisette работает на \(Self.url)", de: "Lokaler Anisette läuft auf \(Self.url)")
            activateLocalServer()
            let st = snapshot()
            return ["ok": true, "starting": false, "already": true, "local_anisette": st, "status": st,
                    "text": L10n.t("Локальний Anisette вже працює: \(Self.url)",
                                   "Local Anisette is already running: \(Self.url)",
                                   ru: "Локальный Anisette уже работает: \(Self.url)",
                                   de: "Lokaler Anisette läuft bereits: \(Self.url)"),
                    "state": LocalBotServer.buildState()]
        }
        guard Self.supported else {
            let message = L10n.t("У цій збірці немає SwiptermKit — локальному Anisette ніде працювати.",
                                 "This build has no SwiptermKit, so there is nowhere to run the local Anisette.",
                                 ru: "В этой сборке нет SwiptermKit — локальному Anisette негде работать.",
                                 de: "Dieser Build hat kein SwiptermKit – der lokale Anisette kann nirgends laufen.")
            error = message
            phase = .failed
            detail = message
            let st = snapshot()
            return ["ok": false, "starting": false, "local_anisette": st, "status": st, "text": message,
                    "state": LocalBotServer.buildState()]
        }
        beginStart()
        let st = snapshot()
        return ["ok": true, "starting": true, "already": false, "local_anisette": st, "status": st,
                "text": L10n.t("Запускаю локальний Anisette…", "Starting the local Anisette…",
                               ru: "Запускаю локальный Anisette…", de: "Lokaler Anisette wird gestartet…"),
                "state": LocalBotServer.buildState()]
    }

    func stopAction() async -> [String: Any] {
        if busy {
            startTask?.cancel()
            busy = false
            phase = .idle
            detail = L10n.t("Зупиняю запуск…", "Stopping the start…", ru: "Останавливаю запуск…",
                            de: "Start wird gestoppt…")
        }
        stopping = true
        defer { stopping = false }
        let bridge = SwiptermBridge.shared
        if bridge.booted {
            let result = await bridge.runGuestScript(Self.stopScript, timeout: 20)
            SideBotDiagLog.log("local anisette: stop script exit \(String(describing: result.exitCode))")
        }
        if bootedForService, !bridge.desktopRunning, !bridge.desktopPreparing {
            bridge.shutdown()
            bootedForService = false
        }
        var still = false
        for _ in 0 ..< 6 {
            let (ok, _) = await probeHealth(timeout: 0.8)
            if !ok {
                still = false
                break
            }
            still = true
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if still {
            let st = snapshot()
            return ["ok": false, "local_anisette": st, "status": st,
                    "text": L10n.t("Локальний Anisette ще відповідає на \(Self.url)",
                                   "Local Anisette still answers on \(Self.url)",
                                   ru: "Локальный Anisette ещё отвечает на \(Self.url)",
                                   de: "Lokaler Anisette antwortet noch auf \(Self.url)"),
                    "state": LocalBotServer.buildState()]
        }
        healthy = false
        running = false
        pid = 0
        phase = .idle
        error = ""
        detail = ""
        progress = 0
        logTail = ""
        restorePreviousServer()
        let st = snapshot()
        return ["ok": true, "local_anisette": st, "status": st,
                "text": L10n.t("Локальний Anisette зупинено", "Local Anisette stopped",
                               ru: "Локальный Anisette остановлен", de: "Lokaler Anisette gestoppt"),
                "state": LocalBotServer.buildState()]
    }

    /// Buttons of the native Settings section.
    func startFromUI() async {
        _ = await startAction()
    }

    func stopFromUI() async {
        _ = await stopAction()
    }

    func refreshFromUI() async {
        _ = await refreshStatus()
    }

    // MARK: Health

    func probeHealth(timeout: TimeInterval = 1.5) async -> (ok: Bool, why: String) {
        guard let url = URL(string: Self.url + "/v3/client_info") else { return (false, "bad url") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 1
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("SideBot-local-anisette", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return (false, "no HTTP") }
            guard http.statusCode == 200 else { return (false, "HTTP \(http.statusCode)") }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let info = json["client_info"] as? String, !info.isEmpty
            else { return (false, "no client_info") }
            return (true, "")
        } catch {
            let message = (error as NSError).localizedDescription
            return (false, message.isEmpty ? "no response" : message)
        }
    }

    /// A quick status refresh for the `local_anisette_status` action: probes the server and updates the cached
    /// fields the synchronous state builder exposes.
    @discardableResult
    private func refreshStatus() async -> [String: Any] {
        let (ok, why) = await probeHealth(timeout: 1.5)
        let bridge = SwiptermBridge.shared
        if busy {
            if ok {
                healthy = true
                running = true
            }
            return snapshot()
        }
        if ok {
            healthy = true
            running = true
            if phase != .ready { phase = .ready }
            error = ""
            detail = L10n.t("Локальний Anisette працює на \(Self.url)", "Local Anisette works on \(Self.url)",
                            ru: "Локальный Anisette работает на \(Self.url)", de: "Lokaler Anisette läuft auf \(Self.url)")
            progress = 100
            return snapshot()
        }
        healthy = false
        if running {
            running = false
            pid = 0
            if phase == .ready { phase = .idle }
            error = why.isEmpty ? "not answering" : why
            detail = ""
            progress = 0
        } else if !bridge.booted, pid != 0 {
            pid = 0
            phase = .idle
        }
        return snapshot()
    }

    // MARK: Start flow

    private func beginStart() {
        busy = true
        phase = .checking
        error = ""
        progress = 0
        logTail = ""
        cleanupStaleError()
        detail = L10n.t("Перевіряю Linux-машину SwiptermKit…", "Checking the SwiptermKit Linux machine…",
                        ru: "Проверяю Linux-машину SwiptermKit…", de: "Prüfe die SwiptermKit-Linux-Maschine…")
        stopping = false
        startTask = Task { @MainActor [weak self] in
            await self?.runStart()
        }
    }

    private func cleanupStaleError() {
        if phase == .failed { phase = .checking }
    }

    private func runStart() async {
        do {
            try await prepareAndStart()
            busy = false
            phase = .ready
            error = ""
            healthy = true
            running = true
            progress = 100
            detail = L10n.t("Локальний Anisette працює на \(Self.url)", "Local Anisette works on \(Self.url)",
                            ru: "Локальный Anisette работает на \(Self.url)", de: "Lokaler Anisette läuft auf \(Self.url)")
            activateLocalServer()
            SideBotDiagLog.log("local anisette: ready on \(Self.url)")
        } catch {
            if Task.isCancelled {
                busy = false
                return
            }
            let caught = error
            let message = Self.trim((caught as? LocalAnisetteError)?.message ?? caught.localizedDescription)
            busy = false
            phase = .failed
            let finalMessage = message.isEmpty ? "?" : message
            self.error = finalMessage
            healthy = false
            running = false
            pid = 0
            detail = finalMessage
            SideBotDiagLog.log("local anisette: failed: \(finalMessage)")
            let bridge = SwiptermBridge.shared
            if bridge.booted {
                _ = await bridge.runGuestScript(Self.stopScript, timeout: 15)
            }
            if bootedForService, !bridge.desktopRunning, !bridge.desktopPreparing {
                bridge.shutdown()
                bootedForService = false
            }
        }
    }

    private func prepareAndStart() async throws {
        let bridge = SwiptermBridge.shared
        guard SwiptermBridge.isLinked, SwiptermBridge.hasNativeKernel else {
            throw LocalAnisetteError(message: L10n.t("У цій збірці немає SwiptermKit — локальному Anisette ніде працювати.",
                                                     "This build has no SwiptermKit, so there is nowhere to run the local Anisette.",
                                                     ru: "В этой сборке нет SwiptermKit — локальному Anisette негде работать.",
                                                     de: "Dieser Build hat kein SwiptermKit – der lokale Anisette kann nirgends laufen."))
        }

        // Already booted and answering (a second tap or a server from the previous start): just make it active.
        let (alreadyHealthy, _) = await probeHealth(timeout: 1.0)
        if alreadyHealthy {
            healthy = true
            running = true
            installed = await bridge.guestFileExists(Self.guestBinary)
            return
        }

        // 1. The root image.
        if !bridge.rootInstalled {
            phase = .download
            progress = 2
            detail = L10n.t("Збираю root-образ Linux (\(SwiptermBridge.defaultReference))…",
                            "Building the Linux root image (\(SwiptermBridge.defaultReference))…",
                            ru: "Собираю root-образ Linux (\(SwiptermBridge.defaultReference))…",
                            de: "Baue das Linux-Root-Image (\(SwiptermBridge.defaultReference))…")
            let installer = Task { @MainActor in
                await bridge.installImage(reference: SwiptermBridge.defaultReference)
            }
            installLoop: while true {
                try await Task.sleep(nanoseconds: 300_000_000)
                if !bridge.imageStatus.isEmpty { detail = bridge.imageStatus }
                switch bridge.imagePhase {
                case .pulling(let fraction):
                    progress = max(2, 2 + Int(fraction * 24))
                case .building(let fraction):
                    progress = max(26, 26 + Int(fraction * 10))
                case .ready:
                    break installLoop
                case .failed(let message):
                    installer.cancel()
                    throw LocalAnisetteError(message: Self.trim(message))
                default:
                    break
                }
            }
            await installer.value
            guard bridge.rootInstalled else {
                throw LocalAnisetteError(message: Self.trim(bridge.imageStatus.isEmpty
                    ? L10n.t("root-образ Linux не зібрано.", "The Linux root image was not built.",
                             ru: "root-образ Linux не собран.", de: "Das Linux-Root-Image wurde nicht gebaut.")
                    : bridge.imageStatus))
            }
        }

        // 2. The machine.
        if !bridge.booted {
            phase = .start
            progress = 38
            detail = L10n.t("Завантажую Linux-машину SwiptermKit…", "Booting the SwiptermKit Linux machine…",
                            ru: "Загружаю Linux-машину SwiptermKit…", de: "Starte die SwiptermKit-Linux-Maschine…")
            let booter = Task { @MainActor in
                await bridge.boot()
            }
            var waited = 0.0
            while waited < 240 {
                try await Task.sleep(nanoseconds: 300_000_000)
                waited += 0.3
                if let last = bridge.consoleLines.last, !last.isEmpty { detail = last }
                if bridge.booted { break }
                if !bridge.booting, waited > 1.2 { break }
            }
            await booter.value
            guard bridge.booted else {
                throw LocalAnisetteError(message: Self.trim(bridge.lastError ?? L10n.t("Linux-машина не завантажилась.",
                    "The Linux machine did not boot.", ru: "Linux-машина не загрузилась.", de: "Die Linux-Maschine wurde nicht gestartet.")))
            }
            bootedForService = true
        }
        bridge.setAnisetteForwarding(true)

        // 3. Guest packages (and the musl shim on an Alpine root).
        phase = .packages
        progress = 42
        detail = L10n.t("Готую гостьову систему й ставлю залежності…", "Preparing the guest and installing dependencies…",
                        ru: "Готовлю гостевую систему и ставлю зависимости…",
                        de: "Bereite den Gast vor und installiere Abhängigkeiten…")
        let provision = await bridge.runGuestScript(Self.provisionScript, timeout: 1200) { [weak self] chunk in
            let line = Self.lastLine(chunk)
            if let line { self?.detail = line }
        }
        let provisionOutput = provision.output
        guard provision.launched else {
            throw LocalAnisetteError(message: Self.trim(provisionOutput))
        }
        if provisionOutput.contains("SIDEBOT_APK_FAILED") || provisionOutput.contains("SIDEBOT_APT_MISSING")
            || provisionOutput.contains("SIDEBOT_APT_FAILED") {
            throw LocalAnisetteError(message: Self.trim(Self.tail(provisionOutput, 300)))
        }
        let musl = provisionOutput.contains("SIDEBOT_PM=apk") || provisionOutput.contains("SIDEBOT_MUSL=1")
        shimInstalled = provisionOutput.contains("SIDEBOT_SHIM_OK") || provisionOutput.contains("SIDEBOT_SHIM_PRESENT")
        WebSettings.set("local_anisette_shim", shimInstalled)
        installed = await bridge.guestFileExists(Self.guestBinary)
        WebSettings.set("local_anisette_installed", installed)

        // 4. The server binary from Docker Hub (unless the guest already has it or the server is already up).
        let (healthyNow, _) = await probeHealth(timeout: 1.0)
        if !healthyNow {
            if !installed {
                phase = .download
                progress = 50
                detail = L10n.t("Завантажую anisette-v3-server з Docker Hub…", "Downloading anisette-v3-server from Docker Hub…",
                                ru: "Загружаю anisette-v3-server с Docker Hub…", de: "Lade anisette-v3-server von Docker Hub…")
                let data = try await Self.downloadBinary(Self.image) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self else { return }
                        self.progress = max(self.progress, 50 + Int(min(1.0, max(0.0, fraction)) * 30))
                    }
                }
                guard data.count > 4, data.prefix(4) == Data([0x7F, 0x45, 0x4C, 0x46]) else {
                    throw LocalAnisetteError(message: L10n.t("Завантажений файл — не ELF-бінарник anisette-v3-server.",
                                                             "The downloaded file is not the anisette-v3-server ELF binary.",
                                                             ru: "Загруженный файл — не ELF-бинарник anisette-v3-server.",
                                                             de: "Die heruntergeladene Datei ist keine anisette-v3-server-ELF."))
                }
                if let writeError = await bridge.guestWriteFile(Self.guestBinary, contents: data, permissions: 0o755) {
                    throw LocalAnisetteError(message: writeError)
                }
                installed = true
                WebSettings.set("local_anisette_installed", true)
            }

            // 5. Start the server inside the guest.
            phase = .start
            progress = 82
            detail = L10n.t("Запускаю anisette-v3-server у Linux-машині…", "Starting anisette-v3-server in the Linux machine…",
                            ru: "Запускаю anisette-v3-server в Linux-машине…", de: "Starte anisette-v3-server in der Linux-Maschine…")
            let launch = await bridge.runGuestScript(Self.launchScript(musl: musl), timeout: 30)
            let launchOutput = launch.output
            if let parsed = Self.parseInt(after: "SIDEBOT_ANISETTE_PID=", in: launchOutput) {
                pid = parsed
            }
            if !launchOutput.contains("SIDEBOT_ANISETTE_ALIVE=1"), pid == 0 {
                let tail = await guestLogTail()
                throw LocalAnisetteError(message: L10n.t("Сервер не запустився в гості: \(tail.isEmpty ? Self.tail(launchOutput, 240) : tail)",
                                                         "The server did not start in the guest: \(tail.isEmpty ? Self.tail(launchOutput, 240) : tail)",
                                                         ru: "Сервер не запустился в госте: \(tail.isEmpty ? Self.tail(launchOutput, 240) : tail)",
                                                         de: "Der Server startete im Gast nicht: \(tail.isEmpty ? Self.tail(launchOutput, 240) : tail)"))
            }

            // 6. Wait for /v3/client_info on the host loopback.
            phase = .waiting
            progress = 85
            logTail = ""
            let startedAt = Date()
            var attempts = 0
            while true {
                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed > 420 {
                    let tail = await guestLogTail()
                    throw LocalAnisetteError(message: L10n.t("Сервер не відповів на \(Self.url) за \(Int(elapsed)) с: \(tail.isEmpty ? "no log" : tail)",
                                                             "The server did not answer on \(Self.url) within \(Int(elapsed)) s: \(tail.isEmpty ? "no log" : tail)",
                                                             ru: "Сервер не ответил на \(Self.url) за \(Int(elapsed)) с: \(tail.isEmpty ? "no log" : tail)",
                                                             de: "Der Server antwortete nicht auf \(Self.url) innerhalb von \(Int(elapsed)) s: \(tail.isEmpty ? "no log" : tail)"))
                }
                detail = L10n.t("Чекаю відповідь \(Self.url)/v3/client_info… (\(Int(elapsed)) с)",
                                "Waiting for \(Self.url)/v3/client_info… (\(Int(elapsed)) s)",
                                ru: "Жду ответа \(Self.url)/v3/client_info… (\(Int(elapsed)) с)",
                                de: "Warte auf \(Self.url)/v3/client_info… (\(Int(elapsed)) s)")
                progress = min(99, 85 + Int(elapsed / 420 * 14))
                let (ok, _) = await probeHealth(timeout: 1.5)
                if ok {
                    healthy = true
                    running = true
                    logTail = ""
                    return
                }
                attempts += 1
                if attempts % 5 == 0, elapsed > 4 {
                    let alive = await guestProcessAlive()
                    if !alive {
                        let (ok2, why2) = await probeHealth(timeout: 1.5)
                        if ok2 {
                            healthy = true
                            running = true
                            return
                        }
                        let tail = await guestLogTail()
                        throw LocalAnisetteError(message: L10n.t("anisette-v3-server завершився, не відповівши на \(Self.url): \(tail.isEmpty ? why2 : tail)",
                                                                 "anisette-v3-server exited without answering on \(Self.url): \(tail.isEmpty ? why2 : tail)",
                                                                 ru: "anisette-v3-server завершился, не ответив на \(Self.url): \(tail.isEmpty ? why2 : tail)",
                                                                 de: "anisette-v3-server beendete sich ohne Antwort auf \(Self.url): \(tail.isEmpty ? why2 : tail)"))
                    }
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        healthy = true
        running = true
    }

    private func guestProcessAlive() async -> Bool {
        let script = """
        PID=$(cat \(Self.guestPid) 2>/dev/null)
        if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then echo "SIDEBOT_ANISETTE_ALIVE=1"; else echo "SIDEBOT_ANISETTE_ALIVE=0"; fi
        """
        let result = await SwiptermBridge.shared.runGuestScript(script, timeout: 15)
        return result.output.contains("SIDEBOT_ANISETTE_ALIVE=1")
    }

    private func guestLogTail(lines: Int = 8) async -> String {
        let result = await SwiptermBridge.shared.runGuestScript("tail -n \(lines) \(Self.guestLog) 2>/dev/null || true",
                                                                 timeout: 15)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : Self.tail(text, 400)
    }

    // MARK: Active server

    private func activateLocalServer() {
        let current = WebSettings.string("anisette").trimmingCharacters(in: .whitespacesAndNewlines)
        if !Self.isLocalURL(current) {
            WebSettings.set("anisette_before_local", current)
        }
        WebSettings.set("anisette", Self.url)
        // #127: starting the local server again is a fresh try at it.
        SideBotApple.clearFailure(url: Self.url)
        NotificationCenter.default.post(name: .sideBotAnisetteChanged, object: nil)
    }

    private func restorePreviousServer() {
        guard isActive else { return }
        let previous = WebSettings.string("anisette_before_local").trimmingCharacters(in: .whitespacesAndNewlines)
        if let valid = SideloaderClient.normalizeAnisetteURL(previous), !Self.isLocalURL(valid) {
            WebSettings.set("anisette", valid)
        } else if let first = SideBotApple.servers.first {
            WebSettings.set("anisette", first)
        }
        WebSettings.set("anisette_before_local", nil)
        NotificationCenter.default.post(name: .sideBotAnisetteChanged, object: nil)
    }

    // MARK: Host-side Docker Hub download

    /// Pulls `opt/anisette-v3-server` out of the arm64 image on Docker Hub using SwiptermKit's OCI client and
    /// archive reader. Layers are tried smallest/reversed first like Minis does: the binary lives in the tiny COPY
    /// layer, so the 30 MB Debian base layer is never downloaded unless nothing smaller carries it.
    nonisolated private static func downloadBinary(
        _ reference: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        #if canImport(SwiptermKit)
        let parsed = try OCIReference(parsing: reference)
        let client = OCIRegistryClient()
        let image = try await client.resolve(parsed)
        let small = image.layers.filter { $0.size <= 16 * 1024 * 1024 }.reversed()
        let large = image.layers.filter { $0.size > 16 * 1024 * 1024 }.reversed()
        let candidates = Array(small) + Array(large)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebot-anisette-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = Double(max(candidates.count, 1))
        var last = ""
        for (index, layer) in candidates.enumerated() {
            let file = directory.appendingPathComponent("layer-\(index).tgz")
            let base = Double(index) / count
            let span = 1.0 / count
            do {
                try await client.download(layer, of: parsed, to: file) { written, total in
                    let denominator = Double(max(total ?? layer.size, 1))
                    progress(min(1.0, base + span * min(1.0, Double(written) / denominator)))
                }
                let reader = try LinuxArchiveReader(decompressing: file)
                while let entry = try reader.next() {
                    let name = entry.name.hasPrefix("./") ? String(entry.name.dropFirst(2)) : entry.name
                    if entry.type == .regular, name == "opt/anisette-v3-server" {
                        let data = try reader.readToEnd()
                        progress(1.0)
                        return data
                    }
                }
                last = "opt/anisette-v3-server not found in \(layer.digest.prefix(19))"
            } catch {
                last = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            try? FileManager.default.removeItem(at: file)
        }
        throw LocalAnisetteError(message: Self.trim(last.isEmpty
            ? L10n.t("anisette-v3-server не знайдено в шарах образу.",
                     "anisette-v3-server was not found in the image layers.",
                     ru: "anisette-v3-server не найден в слоях образа.",
                     de: "anisette-v3-server wurde in den Image-Ebenen nicht gefunden.")
            : last))
        #else
        throw LocalAnisetteError(message: L10n.t("У цій збірці немає OCI-клієнта SwiptermKit — anisette-v3-server не завантажити.",
                                                 "This build has no SwiptermKit OCI client, so anisette-v3-server cannot be downloaded.",
                                                 ru: "В этой сборке нет OCI-клиента SwiptermKit — anisette-v3-server не загрузить.",
                                                 de: "Dieser Build hat keinen SwiptermKit-OCI-Client – anisette-v3-server kann nicht geladen werden."))
        #endif
    }

    // MARK: Guest scripts

    /// Debian/Ubuntu: ca-certificates, libcurl4, libplist, libssl, zlib1g, libgcc-s1 — what anisette-v3-server
    /// loads through `dlopen("libcurl.so.4")` and its ELF interpreter. Alpine: gcompat + the 5-line LD_PRELOAD
    /// shim Minis uses (the symbols musl does not export), compiled with gcc.
    private static let provisionScript = """
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    export DEBIAN_FRONTEND=noninteractive
    export HOME=/root
    mkdir -p /opt/anisette-v3 /run /tmp 2>/dev/null || true
    if [ -f /etc/alpine-release ] || ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then
      echo "SIDEBOT_PM=apk"
      NEED=0
      [ -f /lib/ld-linux-aarch64.so.1 ] || NEED=1
      command -v gcc >/dev/null 2>&1 || NEED=1
      ldconfig -p 2>/dev/null | grep -q 'libcurl.so' || NEED=1
      if [ "$NEED" = "1" ]; then
        apk add --no-cache gcompat libplist libcurl openssl libgcc zlib gcc musl-dev || echo "SIDEBOT_APK_FAILED"
      fi
      if [ -s /opt/anisette-v3/anisette_shim.so ]; then
        echo "SIDEBOT_SHIM_PRESENT"
      else
        cat > /opt/anisette-v3/anisette_shim.c <<'SIDEBOT_SHIM_EOF'
    int __res_init(void){return 0;}
    int __register_atfork(void(*p)(void),void(*a)(void),void(*c)(void),void*d){return 0;}
    int backtrace(void**b,int s){return 0;}
    char**backtrace_symbols(void*const*b,int s){return 0;}
    void backtrace_symbols_fd(void*const*b,int s,int f){}
    SIDEBOT_SHIM_EOF
        gcc -shared -fPIC /opt/anisette-v3/anisette_shim.c -o /opt/anisette-v3/anisette_shim.so && echo "SIDEBOT_SHIM_OK" || echo "SIDEBOT_SHIM_FAILED"
      fi
    else
      echo "SIDEBOT_PM=apt"
      if ! command -v apt-get >/dev/null 2>&1; then
        echo "SIDEBOT_APT_MISSING"
        exit 3
      fi
      NEED=0
      [ -f /etc/ssl/certs/ca-certificates.crt ] || NEED=1
      ldconfig -p 2>/dev/null | grep -q 'libcurl.so.4' || NEED=1
      ldconfig -p 2>/dev/null | grep -q 'libssl.so.3' || NEED=1
      ldconfig -p 2>/dev/null | grep -q 'libplist' || NEED=1
      if [ "$NEED" = "1" ]; then
        apt-get update -o Acquire::Retries=2 || echo "SIDEBOT_APT_UPDATE_FAILED"
        PLIST=libplist3
        apt-cache show libplist-2.0-4 >/dev/null 2>&1 && PLIST=libplist-2.0-4
        SSL=libssl3
        apt-cache show libssl3t64 >/dev/null 2>&1 && SSL=libssl3t64
        if ! apt-get install -y --no-install-recommends ca-certificates libcurl4 "$PLIST" "$SSL" zlib1g libgcc-s1; then
          apt-get install -y --no-install-recommends ca-certificates libcurl4 || echo "SIDEBOT_APT_FAILED"
        fi
      fi
    fi
    if [ -x /opt/anisette-v3-server ]; then echo "SIDEBOT_BIN_PRESENT=1"; else echo "SIDEBOT_BIN_PRESENT=0"; fi
    echo "SIDEBOT_PROVISION_DONE"
    """

    private static func launchScript(musl: Bool) -> String {
        let preload = musl ? "LD_PRELOAD=/opt/anisette-v3/anisette_shim.so " : ""
        return """
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export HOME=/root
        mkdir -p /opt/anisette-v3 /run
        OLD=$(cat /run/local-anisette.pid 2>/dev/null)
        if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then kill "$OLD" 2>/dev/null; sleep 0.4; fi
        cd /opt/anisette-v3 || exit 4
        \(preload)nohup /opt/anisette-v3-server --host 0.0.0.0 --port \(port) >> /opt/anisette-v3/anisette.log 2>&1 < /dev/null &
        NEWPID=$!
        echo $NEWPID > /run/local-anisette.pid
        echo "SIDEBOT_ANISETTE_PID=$NEWPID"
        sleep 0.6
        if kill -0 $NEWPID 2>/dev/null; then echo "SIDEBOT_ANISETTE_ALIVE=1"; else echo "SIDEBOT_ANISETTE_ALIVE=0"; fi
        """
    }

    private static let stopScript = """
    PID=$(cat /run/local-anisette.pid 2>/dev/null)
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
      kill "$PID" 2>/dev/null
      sleep 0.5
      kill -9 "$PID" 2>/dev/null
    fi
    for P in /proc/[0-9]*; do
      CMD=$(tr '\\000' ' ' < "$P/cmdline" 2>/dev/null)
      case "$CMD" in
        /opt/anisette-v3-server*) kill -9 "${P#/proc/}" 2>/dev/null ;;
      esac
    done
    rm -f /run/local-anisette.pid
    echo "SIDEBOT_ANISETTE_STOPPED=1"
    """

    // MARK: Small helpers

    private nonisolated static func parseInt(after marker: String, in text: String) -> Int? {
        guard let range = text.range(of: marker) else { return nil }
        let rest = text[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }

    private nonisolated static func trim(_ text: String) -> String {
        String(text.prefix(300))
    }

    private nonisolated static func tail(_ text: String, _ limit: Int) -> String {
        String(text.suffix(limit))
    }

    private nonisolated static func lastLine(_ chunk: String) -> String? {
        let cleaned = chunk.replacingOccurrences(of: "\r", with: "")
        let lines = cleaned.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        return lines.last(where: { !$0.isEmpty })
    }
}
