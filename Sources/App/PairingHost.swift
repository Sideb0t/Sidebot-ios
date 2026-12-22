import Foundation

/// This iPhone pairing with itself, from the app already on it — no computer, no VPN, no second device.
///
/// Three parts meet here:
/// - the listener and the SRP pair-setup, in the Rust sideloader (`sideloader_pair_host`, the same `PairableHost`
///   the shell sideloader's `pair` command runs);
/// - the `_remotepairing-pairable-host._tcp` advertisement, which iOS needs before it lists a host in
///   Settings › Privacy & Security › Developer Mode › “Pair with SideBot”. An app cannot send that multicast from
///   Rust, so it is a `NetService` here — published only once the port is really being listened on;
/// - the person's eye: the six digits Settings asks for are shown on the page *and* posted as a local
///   notification, because the screen that needs them is Settings, which covers the app.
///
/// The finished record is written by Rust into `Documents/Pairing/ALTPairingFile.mobiledevicepairing`, the folder
/// the rest of the app already reads (`SideBotModel.pairingFiles`, `SideloaderClient.pairingFile`).
final class PairingHost: NSObject, NetServiceDelegate {
    static let shared = PairingHost()

    /// The job's progress channel: the line to show, and an optional percentage.
    typealias Report = (String, Int?) -> Void

    /// What Settings shows and the TXT `name` carries. `model` stays a Mac identifier: iOS treats a pairable host
    /// as a computer and a phone identifier in that field is refused.
    static let hostName = "SideBot"
    static let hostModel = "Mac17,7"

    private var service: NetService?
    private var poller: Task<Void, Never>?
    /// Every run gets a number: a poller of an older run stops as soon as a newer one starts.
    private var generation = 0
    private var publishedPin = ""
    private var publishError = ""
    private var published = false
    /// What the current run advertises, so it can be put back after iOS withdraws it.
    private var announcement: (type: String, identifier: String, port: Int, txt: [String: String])?
    private var lastPublishAttempt = Date.distantPast
    private var lastRepublishLog = Date.distantPast
    private var previousMode: KeepAliveMode?
    private var heldBackground = false
    private var finish: ((Bool, String) -> Void)?
    private(set) var running = false

    private override init() {
        super.init()
    }

    /// The folder every pairing record lives in.
    static func pairingDirectory() -> URL {
        RuntimePaths.prepareDirectories()
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Starts a run and waits for it: the listener is up and advertised within a second, the person leaves for
    /// Settings, and the call returns when the record is written, the run gives up, or it is stopped.
    func run(report: @escaping Report) async -> (Bool, String) {
        stop()
        // The code has to be readable on top of the Settings screen, so the banner is the point of the permission.
        BackgroundServices.register()
        SideBotDiagLog.log("pairing: run start name=\(PairingHost.hostName) model=\(PairingHost.hostModel)")

        let directory = PairingHost.pairingDirectory()
        let path = directory.path
        SideBotDiagLog.log("pairing: pairHost dir=\(path) files=\(((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted().joined(separator: ","))")
        let started = await Task.detached(priority: .userInitiated) {
            SideloaderClient.pairHost(name: PairingHost.hostName,
                                      model: PairingHost.hostModel,
                                      directory: path)
        }.value
        let state: SideloaderClient.PairState
        switch started {
        case .failure(let failure):
            SideBotDiagLog.log("pairing: pairHost failed: \(failure.message)")
            return (false, failure.message)
        case .success(let value):
            state = value
        }
        guard let port = state.port, let identifier = state.identifier else {
            let portText = state.port.map { String($0) } ?? "-"
            SideBotDiagLog.log("pairing: pairHost opened no port: state=\(state.state) port=\(portText) identifier=\(state.identifier ?? "-") error=\(state.error ?? "-")")
            return (false, L10n.t("Парування не відкрило порт.", "Pairing did not open a port.",
                                  ru: "Спаривание не открыло порт.", de: "Die Kopplung hat keinen Port geöffnet."))
        }
        running = true
        publishedPin = ""
        publishError = ""
        published = false
        generation += 1
        let run = generation
        let txt = state.txt ?? [:]
        let type = PairingHost.serviceType(state.service)
        SideBotDiagLog.log("pairing: publish type=\(type) id=\(identifier) port=\(port) txt=\(txt.keys.sorted().joined(separator: ","))")

        // NetService draws on the run loop it is published from, so publishing and withdrawing happen on main —
        // the poller below, and the person, then only read the result.
        await MainActor.run { [weak self] in
            self?.publish(type: type, identifier: identifier, port: port, txt: txt)
            self?.holdBackground()
        }

        let first = L10n.t(
            "«Pair with SideBot» чекає в Параметрах: Конфіденційність і безпека → Режим розробника → Pair with SideBot. Код зʼявиться тут і банером.",
            "“Pair with SideBot” is waiting in Settings: Privacy & Security → Developer Mode → Pair with SideBot. The code appears here and as a banner.",
            ru: "«Pair with SideBot» ждёт в Настройках: Конфиденциальность и безопасность → Режим разработчика → Pair with SideBot. Код появится здесь и баннером.",
            de: "„Pair with SideBot“ wartet in den Einstellungen: Datenschutz & Sicherheit → Entwicklermodus → Pair with SideBot. Der Code erscheint hier und als Banner.")
        report(first, 10)

        return await withCheckedContinuation { continuation in
            self.finish = { ok, text in continuation.resume(returning: (ok, text)) }
            self.startPolling(run: run, report: report)
            // A run the library never ends (a wedged connection) must not hold the job for ever.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(13 * 60) * 1_000_000_000)
                guard let self, self.generation == run, self.finish != nil else { return }
                SideBotDiagLog.log("pairing: timed out after 13 minutes")
                self.complete(false, L10n.t("Парування не завершилося за 13 хвилин. Спробуйте ще раз.",
                                            "Pairing did not finish within 13 minutes. Try again.",
                                            ru: "Спаривание не завершилось за 13 минут. Попробуйте ещё раз.",
                                            de: "Die Kopplung war nach 13 Minuten nicht fertig. Versuche es erneut."))
                self.stop()
            }
        }
    }

    /// Ends the run: the advertisement is withdrawn, the keep-alive is put back the way the person had it.
    func stop() {
        if running { SideBotDiagLog.log("pairing: stop requested") }
        complete(false, L10n.t("Парування зупинено.", "Pairing stopped.",
                              ru: "Спаривание остановлено.", de: "Die Kopplung wurde beendet."))
        generation += 1
        poller?.cancel()
        poller = nil
        if running { _ = SideloaderClient.pairStop() }
        running = false
        publishedPin = ""
        DispatchQueue.main.async { [weak self] in
            self?.withdraw()
            self?.releaseBackground()
            // The Live Activity goes back to the certificate state as soon as the run is over.
            LiveActivityManager.shared.clearPairingCode()
        }
    }

    // MARK: Polling the run

    private func startPolling(run: Int, report: @escaping Report) {
        poller?.cancel()
        poller = Task { [weak self] in
            var quiet = 0
            var lastLine = ""
            var lastError = ""
            var lastState = ""
            while !Task.isCancelled {
                guard let self, self.generation == run else { return }
                let state = await Task.detached(priority: .utility) { SideloaderClient.pairStatus() }.value
                guard self.generation == run else { return }
                guard let state else {
                    quiet += 1
                    if quiet == 1 { SideBotDiagLog.log("pairing: pairStatus returned nil") }
                    if quiet > 20 {
                        SideBotDiagLog.log("pairing: lost touch with the listener (pairStatus nil 21 times)")
                        self.complete(false, L10n.t("Парування втратило звʼязок зі своїм слухачем.",
                                                    "Pairing lost touch with its listener.",
                                                    ru: "Спаривание потеряло связь со своим слушателем.",
                                                    de: "Die Kopplung hat ihren Listener verloren."))
                        self.stop()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    continue
                }
                quiet = 0
                let stateKey = "\(state.state)|\(state.error ?? "")"
                if stateKey != lastState {
                    lastState = stateKey
                    let pinText = (state.pin?.isEmpty == false) ? "yes" : "no"
                    SideBotDiagLog.log("pairing: status=\(state.state) pin=\(pinText) attempts=\(state.attempts ?? 0) running=\(state.running ?? false) error=\(state.error ?? "-")")
                }

                switch state.state {
                case "code":
                    let pin = state.pin ?? ""
                    // The code also goes to the Live Activity / Dynamic Island, where Settings covers the app.
                    if !pin.isEmpty { await MainActor.run { LiveActivityManager.shared.updatePairingCode(pin) } }
                    if !pin.isEmpty, pin != self.publishedPin {
                        self.publishedPin = pin
                        SideBotDiagLog.log("pairing: code received (6 digits shown to the person)")
                        let line = L10n.t("Код спарювання: \(pin) — введіть його в Параметрах.",
                                          "Pairing code: \(pin) — type it in Settings.",
                                          ru: "Код спаривания: \(pin) — введите его в Настройках.",
                                          de: "Kopplungscode: \(pin) — gib ihn in den Einstellungen ein.")
                        report(line, 55)
                        lastLine = line
                        self.notifyCode(pin)
                    } else if !self.publishedPin.isEmpty {
                        let waiting = L10n.t("Чекаю на підтвердження коду \(self.publishedPin)…",
                                             "Waiting for the code \(self.publishedPin) to be confirmed…",
                                             ru: "Жду подтверждения кода \(self.publishedPin)…",
                                             de: "Warte auf die Bestätigung des Codes \(self.publishedPin)…")
                        if waiting != lastLine { report(waiting, 60); lastLine = waiting }
                    }
                case "connected":
                    let line = L10n.t("Параметри підключилися — зараз буде код.",
                                      "Settings connected — the code is coming.",
                                      ru: "Настройки подключились — сейчас будет код.",
                                      de: "Die Einstellungen sind verbunden — der Code kommt.")
                    if line != lastLine { report(line, 30); lastLine = line }
                case "paired":
                    let peer = state.peer.map { "\($0.name) · \($0.model)" } ?? ""
                    let file = state.file.map { ($0 as NSString).lastPathComponent }
                        ?? "ALTPairingFile.mobiledevicepairing"
                    SideBotDiagLog.log("pairing: paired peer=\(peer) file=\(file)")
                    await MainActor.run { LiveActivityManager.shared.clearPairingCode() }
                    await MainActor.run { [weak self] in self?.withdraw() }
                    await MainActor.run { [weak self] in self?.releaseBackground() }
                    self.running = false
                    self.poller?.cancel()
                    self.poller = nil
                    self.refreshPairingState()
                    self.complete(true, L10n.t("Готово: цей iPhone спаровано з собою (\(peer)). Файл парування: \(file)",
                                               "Done: this iPhone is paired with itself (\(peer)). Pairing file: \(file)",
                                               ru: "Готово: этот iPhone спарен с самим собой (\(peer)). Файл спаривания: \(file)",
                                               de: "Fertig: dieses iPhone ist mit sich selbst gekoppelt (\(peer)). Kopplungsdatei: \(file)"))
                    return
                case "failed":
                    let error = state.error ?? ""
                    SideBotDiagLog.log("pairing: failed: \(error)")
                    self.complete(false, L10n.t("Парування не вдалося: \(error)",
                                                "Pairing failed: \(error)",
                                                ru: "Спаривание не удалось: \(error)",
                                                de: "Die Kopplung ist fehlgeschlagen: \(error)"))
                    self.stop()
                    return
                case "stopped":
                    SideBotDiagLog.log("pairing: listener stopped")
                    await MainActor.run { LiveActivityManager.shared.clearPairingCode() }
                    return
                default:
                    // A mistyped code or a connection that closed before the code was asked puts the library back
                    // to "listening" with the reason in `error`: say it instead of staying silent.
                    if let failure = state.error, !failure.isEmpty, failure != lastError {
                        lastError = failure
                        SideBotDiagLog.log("pairing: attempt failed: \(failure)")
                        let line = L10n.t("Спроба не вдалася: \(failure). Чекаю ще раз…",
                                          "That try failed: \(failure). Waiting again…",
                                          ru: "Попытка не удалась: \(failure). Жду ещё раз…",
                                          de: "Dieser Versuch ist fehlgeschlagen: \(failure). Warte wieder…")
                        report(line, 15)
                        lastLine = line
                    }
                    if self.published {
                        if lastLine != self.firstLine {
                            lastLine = self.firstLine
                            report(self.firstLine, 10)
                        }
                    } else {
                        if !self.publishError.isEmpty, lastLine != self.publishError {
                            lastLine = self.publishError
                            SideBotDiagLog.log("pairing: publish error shown: \(self.publishError)")
                            report(self.publishError, 5)
                        }
                        // iOS withdraws the advertisement when the app goes to the background — which the person
                        // does to reach Settings — and a failed publish can succeed once the local-network
                        // permission is granted: put it back every few seconds while the run lasts.
                        if Date().timeIntervalSince(self.lastPublishAttempt) > 4 {
                            await MainActor.run { [weak self] in self?.republish() }
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
    }

    private var firstLine: String {
        L10n.t("Чекаю на «Pair with SideBot» у Параметрах: Конфіденційність і безпека → Режим розробника.",
               "Waiting for “Pair with SideBot” in Settings: Privacy & Security → Developer Mode.",
               ru: "Жду «Pair with SideBot» в Настройках: Конфиденциальность и безопасность → Режим разработчика.",
               de: "Warte in den Einstellungen auf „Pair with SideBot“: Datenschutz & Sicherheit → Entwicklermodus.")
    }

    /// Exactly one answer per run: the continuation is taken before it is called.
    private func complete(_ ok: Bool, _ text: String) {
        let closure = finish
        finish = nil
        closure?(ok, text)
    }

    // MARK: Advertisement

    /// A NetService type from the library's own spelling: `_remotepairing-pairable-host._tcp.local.` loses the
    /// domain NetService adds itself, and keeps the trailing dot it requires.
    static func serviceType(_ raw: String?) -> String {
        var type = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if type.isEmpty { type = "_remotepairing-pairable-host._tcp.local." }
        if type.hasSuffix(".local.") { type = String(type.dropLast(".local.".count)) }
        if !type.hasSuffix(".") { type += "." }
        return type
    }

    private func publish(type: String, identifier: String, port: Int, txt: [String: String]) {
        withdraw()
        let service = NetService(domain: "local.",
                                 type: type,
                                 name: identifier,
                                 port: Int32(port))
        service.delegate = self
        // On a network that has no Wi-Fi (5G only, an isolated link) peer-to-peer is what is left.
        service.includesPeerToPeer = true
        service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
        service.publish(options: [])
        self.service = service
        self.announcement = (type, identifier, port, txt)
        self.lastPublishAttempt = Date()
        published = false
        if lastRepublishLog == .distantPast {
            lastRepublishLog = Date()
            SideBotDiagLog.log("pairing: NetService publish requested")
        }
    }

    /// Publishes the current run's advertisement again after iOS withdrew it or a publish failed.
    private func republish() {
        guard running, let announcement else { return }
        if Date().timeIntervalSince(lastRepublishLog) > 30 {
            lastRepublishLog = Date()
            SideBotDiagLog.log("pairing: republish after \(Int(Date().timeIntervalSince(lastPublishAttempt)))s without a publish")
        }
        publish(type: announcement.type, identifier: announcement.identifier,
                port: announcement.port, txt: announcement.txt)
    }

    private func withdraw() {
        service?.stop()
        service?.delegate = nil
        service = nil
        announcement = nil
        published = false
    }

    func netServiceDidPublish(_ sender: NetService) {
        published = true
        publishError = ""
        SideBotDiagLog.log("pairing: NetService didPublish name=\(sender.name) type=\(sender.type) port=\(sender.port)")
    }

    func netServiceDidStop(_ sender: NetService) {
        // iOS takes the entry away when the app goes to the background: the poller publishes it again.
        guard sender === service else { return }
        published = false
        SideBotDiagLog.log("pairing: NetService didStop (withdrawn by iOS or us)")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        published = false
        lastPublishAttempt = Date()
        let code = errorDict["NSNetServicesErrorCode"]?.intValue ?? 0
        SideBotDiagLog.log("pairing: NetService didNotPublish code=\(code) dict=\(errorDict)")
        publishError = L10n.t(
            "iOS не дала опублікувати «Pair with SideBot» (код \(code)). Дозвольте локальну мережу для SideBot у Параметрах.",
            "iOS would not publish “Pair with SideBot” (code \(code)). Allow SideBot the local network in Settings.",
            ru: "iOS не разрешила опубликовать «Pair with SideBot» (код \(code)). Разрешите SideBot локальную сеть в Настройках.",
            de: "iOS hat „Pair with SideBot“ nicht veröffentlicht (Code \(code)). Erlaube SideBot das lokale Netzwerk in den Einstellungen.")
    }

    // MARK: The code, and the background while it waits

    private func notifyCode(_ pin: String) {
        BackgroundServices.notify(title: L10n.t("Код спарювання SideBot", "SideBot pairing code",
                                                ru: "Код спаривания SideBot", de: "SideBot-Kopplungscode"),
                                  body: L10n.t("Введіть код: \(pin)", "Type this code: \(pin)",
                                               ru: "Введите код: \(pin)", de: "Gib diesen Code ein: \(pin)"),
                                  sound: true)
    }

    /// Silent audio for as long as the run lasts: Settings is in front of the person, so iOS would otherwise
    /// suspend the app — and a suspended process answers no Settings connection.
    private func holdBackground() {
        guard !heldBackground else { return }
        let keeper = BackgroundKeeper.shared
        previousMode = keeper.mode
        heldBackground = true
        if !keeper.mode.wantsAudio {
            keeper.setMode(.audio)
        }
    }

    private func releaseBackground() {
        guard heldBackground else { return }
        heldBackground = false
        if let previousMode {
            BackgroundKeeper.shared.setMode(previousMode)
            self.previousMode = nil
        }
    }

    /// The page and the Settings tab read `pairingFiles` from the model, so the new record shows up at once.
    private func refreshPairingState() {
        Task { @MainActor in
            let files = SideBotModel.shared.pairingFiles
            if let name = files.first {
                SideBotModel.shared.statusLine = L10n.t("Файл парування готовий: \(name)",
                                                        "The pairing file is ready: \(name)",
                                                        ru: "Файл спаривания готов: \(name)",
                                                        de: "Die Kopplungsdatei ist fertig: \(name)")
            }
        }
    }
}
