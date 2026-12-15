import Foundation
import Network

/// The local SideBot backend: an HTTP server on `127.0.0.1:8080` that serves the interface bundled in the app and
/// a small JSON API over the same state the native tabs use. It is what makes the first tab work with no Minis,
/// no sidehost and no network — one tap on the Linux tab brings it up.
///
/// Cross-origin-isolation headers are sent with every response so a WebAssembly guest page loaded from here can use
/// `SharedArrayBuffer`; loopback is treated as a secure context by WebKit.
final class LocalBotServer {
    static let shared = LocalBotServer()
    static let defaultPort: UInt16 = 8080

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.sidebot.localbot")
    private(set) var running = false
    /// True once the listener is actually accepting connections, not merely created: the web tab waits for this
    /// before it loads `http://127.0.0.1:8080/sidebot.html`, which is the fix for the `file://` race.
    private(set) var ready = false

    private init() {}

    // MARK: Lifecycle

    func start(port: UInt16 = LocalBotServer.defaultPort) throws {
        guard !running else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"),
                                                               port: NWEndpoint.Port(rawValue: port) ?? 8080)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready = true
            case .failed, .cancelled, .waiting:
                self.ready = false
            default:
                break
            }
            if case .failed = state { self.running = false }
        }
        listener.start(queue: queue)
        self.listener = listener
        running = true
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
        ready = false
    }

    /// Stop and bring the listener back up on the same port; the one-tap button in Settings and the Linux tab.
    func restart(port: UInt16 = LocalBotServer.defaultPort) throws {
        stop()
        try start(port: port)
    }

    // MARK: Connection handling

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = HTTPRequest(data: accumulated) {
                self.respond(request, on: connection)
                return
            }
            if isComplete || error != nil || accumulated.count > 2_000_000 {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: accumulated)
        }
    }

    private func respond(_ request: HTTPRequest, on connection: NWConnection) {
        Task { @MainActor in KernariumRuntime.shared.noteBotRequest() }

        // API first: /api/…, the /miniapp-* endpoints the real sidebot.html and agent.html call, and app icons.
        if request.path.hasPrefix("/api/") || request.path.hasPrefix("/miniapp-")
            || request.path.hasPrefix("/appicon/") || request.path == "/health" {
            api(request) { [weak self] status, type, body in
                self?.send(status: status, type: type, body: body, on: connection)
            }
            return
        }

        // Static files from the bundle: the real sidebot.html, agent.html, appstore.html and their icons.
        let file = staticFile(for: request.path)
        guard let file, let data = try? Data(contentsOf: file) else {
            let body = Data("Not found: \(request.path)\n".utf8)
            send(status: 404, type: "text/plain; charset=utf-8", body: body, on: connection)
            return
        }
        send(status: 200, type: mimeType(for: file.pathExtension), body: data, on: connection)
    }

    private func staticFile(for path: String) -> URL? {
        // "/" and "/sidebot.html" are the interface itself.
        let last = (path as NSString).lastPathComponent
        let name = (last.isEmpty || last == "/") ? "sidebot.html" : last
        let candidates = ["sidebot.html", "agent.html", "appstore.html", "sidebyside.html",
                          "manifest.json", "sidebot.mobileconfig", "appstore.mobileconfig"]
        let isHtml = candidates.contains(name)
        let isIcon = name.hasSuffix(".png")
        guard isHtml || isIcon else { return nil }
        // A page downloaded after the last install wins over the bundled copy.
        if isHtml, let updated = WebResourceUpdater.downloadedPage(name) { return updated }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        if let url = Bundle.main.url(forResource: stem, withExtension: ext) { return url }
        if let root = OfflineWebUI.webRoot {
            let candidate = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private func send(status: Int, type: String, body: Data, on connection: NWConnection) {
        var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        header += "Content-Type: \(type)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Cross-Origin-Opener-Policy: same-origin\r\n"
        header += "Cross-Origin-Embedder-Policy: require-corp\r\n"
        header += "Cross-Origin-Resource-Policy: cross-origin\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Access-Control-Allow-Headers: *\r\n"
        header += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        header += "\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func mimeType(for extensionName: String) -> String {
        switch extensionName.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "wav": return "audio/wav"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }

    // MARK: API

    private func api(_ request: HTTPRequest, completion: @escaping (Int, String, Data) -> Void) {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            completion(200, "application/json; charset=utf-8", json(["ok": true, "server": "sidebot-local"]))

        case ("GET", "/api/status"):
            Task { @MainActor in
                let model = SideBotModel.shared
                let kernarium = KernariumRuntime.shared
                kernarium.refreshMemory()
                let payload: [String: Any] = [
                    "server": "sidebot-local",
                    "mode": "local",
                    "address": "http://127.0.0.1:\(LocalBotServer.defaultPort)",
                    "certificateDays": model.certificateDays,
                    "teamID": model.certificate?.teamID ?? "",
                    "apps": DeviceAppsStore.shared.apps.count,
                    "containerApps": model.installed.count,
                    "localReady": LocalBotServer.shared.ready,
                    "mcp": MCPServer.shared.running,
                    "apk": AndroidStore.shared.entries.count,
                    "keepAlive": model.keeper.mode.rawValue,
                    "linux": [
                        "kernel": KernariumRuntime.kernelTitle,
                        "mode": "user-mode",
                        "totalRAM": kernarium.totalMegabytes,
                        "freeRAM": kernarium.availableMegabytes,
                        "bot": kernarium.botRunning,
                    ],
                    "paired": model.pairingFiles.count,
                ]
                completion(200, "application/json; charset=utf-8", json(payload))
            }

        case ("GET", "/api/apps"):
            Task { @MainActor in
                // The apps on the iPhone itself, as in «Мої додатки»; container guests have their own endpoint.
                let apps = DeviceAppsStore.shared.apps.map { app -> [String: Any] in
                    ["name": app.name, "bundle": app.bundleID, "version": app.version]
                }
                completion(200, "application/json; charset=utf-8", json(["apps": apps]))
            }

        case ("GET", "/api/container"):
            Task { @MainActor in
                let apps = SideBotModel.shared.installed.map { app -> [String: Any] in
                    ["name": app.displayName, "bundle": app.bundleID, "version": app.version,
                     "rom": RomStore.shared.romName(forApp: app) ?? RomStore.shared.current.name]
                }
                let roms = RomStore.shared.profiles.map { ["id": $0.id, "name": $0.name] }
                completion(200, "application/json; charset=utf-8",
                           json(["apps": apps, "roms": roms, "active": RomStore.shared.current.id]))
            }

        case ("GET", "/api/kernarium"):
            Task { @MainActor in
                let kernarium = KernariumRuntime.shared
                kernarium.refreshMemory()
                let payload: [String: Any] = [
                    "kernel": KernariumRuntime.kernelTitle,
                    "cwd": kernarium.cwd,
                    "totalRAM": kernarium.totalMegabytes,
                    "freeRAM": kernarium.availableMegabytes,
                    "bot": kernarium.botRunning,
                    "botPort": Int(kernarium.botPort),
                    "background": BackgroundKeeper.shared.isEnabled,
                ]
                completion(200, "application/json; charset=utf-8", json(payload))
            }

        case ("POST", "/api/bot/start"):
            Task { @MainActor in
                await KernariumRuntime.shared.startBot()
                completion(200, "application/json; charset=utf-8", json(["ok": true]))
            }

        case ("POST", "/api/bot/stop"):
            Task { @MainActor in
                await KernariumRuntime.shared.stopBot()
                completion(200, "application/json; charset=utf-8", json(["ok": true]))
            }

        case ("POST", "/api/install"):
            Task { @MainActor in
                guard let raw = request.json?["url"] as? String, let url = URL(string: raw) else {
                    completion(400, "application/json; charset=utf-8", json(["ok": false, "error": "url"]))
                    return
                }
                let name = request.json?["name"] as? String
                if let error = await SideBotModel.shared.install(remoteURL: url, nameHint: name) {
                    completion(500, "application/json; charset=utf-8", json(["ok": false, "error": error]))
                } else {
                    completion(200, "application/json; charset=utf-8", json(["ok": true]))
                }
            }

        case ("POST", "/api/launch"):
            Task { @MainActor in
                let guest = (request.json?["guest"] as? String) ?? (request.json?["bundle"] as? String) ?? ""
                let jit = (request.json?["jit"] as? Bool) ?? false
                if let error = await SideBotModel.shared.launch(argument: guest, jit: jit) {
                    completion(400, "application/json; charset=utf-8", json(["ok": false, "error": error]))
                } else {
                    completion(200, "application/json; charset=utf-8", json(["ok": true]))
                }
            }

        case ("POST", "/api/keepalive"):
            Task { @MainActor in
                let raw = (request.json?["mode"] as? String) ?? "off"
                SideBotModel.shared.setKeepAlive(KeepAliveMode(rawValue: raw) ?? .off)
                completion(200, "application/json; charset=utf-8", json(["ok": true, "mode": raw]))
            }

        // ---- The real sidebot.html / agent.html talk to these ----

        case ("POST", "/miniapp-api/state"):
            Task { @MainActor in
                completion(200, "application/json; charset=utf-8", statePayload())
            }

        case ("POST", "/miniapp-api"):
            Task { @MainActor in
                // The real page sends every command here; only get_state (and a bare ping) is answered from the
                // native state, the rest goes through the same action router as /miniapp-api/action.
                let action = (request.json?["action"] as? String) ?? ""
                if action.isEmpty || action == "get_state" {
                    completion(200, "application/json; charset=utf-8", statePayload())
                } else {
                    let reply = await LocalBotServer.perform(action: action, body: request.json ?? [:])
                    completion(200, "application/json; charset=utf-8", json(reply))
                }
            }

        case ("POST", "/miniapp-api/status"):
            Task { @MainActor in
                completion(200, "application/json; charset=utf-8",
                           json(["ok": true, "status": "done", "text": L10n.t("Готово", "Done"), "pct": 100, "logs": []]))
            }

        case ("POST", "/miniapp-api/action"):
            Task { @MainActor in
                let action = (request.json?["action"] as? String) ?? ""
                let reply = await LocalBotServer.perform(action: action, body: request.json ?? [:])
                completion(200, "application/json; charset=utf-8", json(reply))
            }

        case ("GET", "/miniapp-botlog"):
            Task { @MainActor in
                let text = KernariumRuntime.shared.lines.suffix(40).map { $0.text }.joined(separator: "\n")
                completion(200, "text/plain; charset=utf-8", Data(text.utf8))
            }

        case ("OPTIONS", _):
            completion(204, "text/plain", Data())

        default:
            if request.path.hasPrefix("/appicon/") {
                Task { @MainActor in
                    let bundle = (request.path as NSString).lastPathComponent
                        .replacingOccurrences(of: ".png", with: "")
                    // Icons of the apps on the iPhone (pushed by the sideloader); a container guest's icon is
                    // served only when the phone list has no entry, so the page never mixes the two lists up.
                    if let image = DeviceAppsStore.shared.icon(for: bundle), let data = image.pngData() {
                        completion(200, "image/png", data)
                    } else if let image = DeviceAppsStore.shared.icon(for: bundle + ".app"),
                              let data = image.pngData() {
                        completion(200, "image/png", data)
                    } else {
                        completion(404, "text/plain", Data())
                    }
                }
                return
            }
            completion(404, "application/json; charset=utf-8", json(["ok": false, "error": "no such endpoint"]))
        }
    }

    /// What the page's commands do here: the ones the native tabs can answer are mapped to them, the rest say
    /// plainly where they run.
    @MainActor
    static func perform(action: String, body: [String: Any]) async -> [String: Any] {
        switch action {
        case "vpn_check":
            return ["ok": true, "reachable": LoopbackVPN.anyInstalled, "host": "10.7.0.1"]
        case "pairing_delete":
            return ["ok": true, "state": ["has_pairing": false, "pairing_path": ""]]
        case "sign_all", "refresh_all":
            await SideBotModel.shared.refreshAll()
            return ["ok": true, "text": SideBotModel.shared.statusLine]
        case "install":
            guard let raw = body["url"] as? String, let url = URL(string: raw) else {
                return ["ok": false, "text": "url"]
            }
            if let error = await SideBotModel.shared.install(remoteURL: url, nameHint: body["name"] as? String) {
                return ["ok": false, "text": error]
            }
            return ["ok": true, "text": SideBotModel.shared.statusLine]
        case "launch", "open":
            let guest = (body["bundle"] as? String) ?? (body["guest"] as? String) ?? (body["name"] as? String) ?? ""
            if let error = await SideBotModel.shared.launch(argument: guest, jit: (body["jit"] as? Bool) ?? false) {
                return ["ok": false, "text": error]
            }
            return ["ok": true]
        case "get_state":
            return ["ok": true]
        case "open_tab":
            let raw = (body["tab"] as? String) ?? "sidebot"
            let tab = SideBotTab(rawValue: raw) ?? (raw == "appstore" ? .appStore : .sidebot)
            SideBotModel.shared.open(tab: tab)
            return ["ok": true, "tab": raw]
        case "roms":
            return ["ok": true,
                    "active": RomStore.shared.current.name,
                    "profiles": RomStore.shared.profiles.map { ["id": $0.id, "name": $0.name] }]
        case "rom_switch":
            guard let id = (body["id"] as? String) ?? (body["name"] as? String),
                  let profile = RomStore.shared.profiles.first(where: { $0.id == id || $0.name == id }) else {
                return ["ok": false, "text": "rom"]
            }
            RomStore.shared.activate(profile)
            return ["ok": true, "active": profile.name]
        case "mcp_status":
            return MCPServer.shared.statusPayload
        case "device_apps":
            DeviceAppsStore.shared.reload()
            return ["ok": true, "count": DeviceAppsStore.shared.apps.count,
                    "source": DeviceAppsStore.shared.sourceLabel]
        case "installed_apps", "phone_apps":
            // The page's «Синхронізувати з iPhone»: the phone's own list, never the container's guests.
            DeviceAppsStore.shared.reload()
            let list = DeviceAppsStore.shared.apps
            guard !list.isEmpty else {
                return ["ok": false,
                        "text": DeviceAppsStore.shared.sourceLabel + " · " + InstallationProxy.status]
            }
            return ["ok": true,
                    "bundles": list.map { $0.bundleID },
                    "source": DeviceAppsStore.shared.sourceLabel]
        case "local_restart":
            KernariumRuntime.shared.restartLocal()
            return ["ok": true, "ready": LocalBotServer.shared.ready]
        default:
            return ["ok": false, "text": L10n.t("Ця дія виконується нативними вкладками SideBot (\(action)).", "This action runs in SideBot's native tabs (\(action)).", ru: "Это действие выполняется нативными вкладками SideBot (\(action)).", de: "Diese Aktion wird von den nativen Registerkarten von SideBot ausgeführt (\(action)).")]
        }
    }

    /// The state object the real sidebot.html applies on load.
    ///
    /// «Мої додатки» is the list of apps installed **on the iPhone** (`DeviceAppsStore`: InstallationProxy when a
    /// pairing client is linked, else the sideloader's cache). The container's guest apps are deliberately not mixed
    /// in here — they belong to the Контейнер tab and reach the page as their own `containerApps` count.
    @MainActor
    private func statePayload() -> Data {
        let model = SideBotModel.shared
        let formatter = ISO8601DateFormatter()
        let apps: [[String: Any]] = DeviceAppsStore.shared.apps.map { app in
            var entry: [String: Any] = [
                "b": app.bundleID,
                "bundle": app.bundleID,
                "n": app.name,
                "name": app.name,
                "v": app.version,
                "t": "\(app.name) v\(app.version)",
                "disabled": false,
                "source": app.source,
            ]
            if let expires = app.expiresAt {
                entry["e"] = formatter.string(from: expires)
            } else if let expires = model.certificate?.expiresAt {
                entry["e"] = formatter.string(from: expires)
            }
            if let team = app.teamID { entry["team"] = team }
            return entry
        }
        let state: [String: Any] = [
            "ok": true,
            "lang": L10n.language.rawValue,
            "backend": "local",
            "version": "SideBot.ipa 2.0 (native)",
            "apps": apps,
            "containerApps": model.installed.count,
            "deviceAppsSource": DeviceAppsStore.shared.sourceLabel,
            "updates": 0,
            "has_pairing": !model.pairingFiles.isEmpty,
            "pairing_path": model.pairingFiles.first ?? "",
            "cert": ["n": model.certificateDays, "a": model.certificate?.teamID ?? ""],
            "profiles": [],
            "current_profile": model.certificate?.teamID ?? "",
            "auto": ["on": model.keeper.isEnabled, "apps": [], "log": []],
            "cell": false,
            "ask": false,
        ]
        return json(["ok": true, "state": state])
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

// MARK: - Minimal HTTP

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    var json: [String: Any]? {
        guard !body.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// `nil` while the request is still incomplete.
    init?(data: Data) {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headData = data[data.startIndex..<separator.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        method = String(parts[0]).uppercased()
        let target = String(parts[1])
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = value
        }
        headers = fields
        let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        path = String(split.first ?? "/")
        var pairs: [String: String] = [:]
        if split.count > 1 {
            for pair in String(split[1]).split(separator: "&") {
                let pieces = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(pieces.first ?? "").removingPercentEncoding ?? String(pieces.first ?? "")
                let value = pieces.count > 1 ? (String(pieces[1]).removingPercentEncoding ?? String(pieces[1])) : ""
                if !key.isEmpty { pairs[key] = value }
            }
        }
        query = pairs
        let length = Int(fields["content-length"] ?? "0") ?? 0
        let bodyStart = separator.upperBound
        let available = data.distance(from: bodyStart, to: data.endIndex)
        guard available >= length else { return nil }
        body = data.subdata(in: bodyStart..<data.index(bodyStart, offsetBy: length))
    }
}

enum HTTPStatus {
    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}
