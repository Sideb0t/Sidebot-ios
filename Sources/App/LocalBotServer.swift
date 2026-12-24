import Darwin
import Foundation
import Network
import UserNotifications

/// The local SideBot backend: an HTTP server on `127.0.0.1:8080` that serves the interface bundled in the app and
/// a JSON API over the same state the native tabs use. It is what makes the first tab work with no Minis,
/// no sidehost and no network — one tap on the Linux tab brings it up.
///
/// The `/miniapp-api` handlers are the real ones: the phone's own app list, the container guests, sources and their
/// repo.json catalogs, App IDs and certificates, signing through ZSign and installing through the in-process
/// sideloader, and jobs whose progress the page polls through `/miniapp-api/status`.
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
                SideBotDiagLog.log("server: listener ready on 127.0.0.1:\(port)")
            case .failed(let error):
                self.ready = false
                SideBotDiagLog.log("server: listener failed: \(String(describing: error))")
            case .cancelled, .waiting:
                self.ready = false
            default:
                break
            }
            if case .failed = state { self.running = false }
        }
        listener.start(queue: queue)
        self.listener = listener
        running = true
        SideBotDiagLog.log("server: starting on 127.0.0.1:\(port)")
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
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = HTTPRequest(data: accumulated) {
                self.respond(request, on: connection)
                return
            }
            // An upload from the page's file picker carries a whole .ipa; every other request stays small.
            let limit = Self.looksLikeUpload(accumulated) ? 800 * 1024 * 1024 : 2_000_000
            if isComplete || error != nil || accumulated.count > limit {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: accumulated)
        }
    }

    private static func looksLikeUpload(_ data: Data) -> Bool {
        guard let head = String(data: data.prefix(256), encoding: .utf8) else { return false }
        return head.contains("POST /miniapp-upload")
    }

    private func respond(_ request: HTTPRequest, on connection: NWConnection) {
        Task { @MainActor in KernariumRuntime.shared.noteBotRequest() }

        // The /miniapp-api/export endpoint (the Minis page's export row and onboarding) answers with a
        // Content-Disposition filename, so it goes before the generic JSON API closure.
        if request.path == "/miniapp-api/export" && request.method == "GET" {
            exportRespond(request, on: connection)
            return
        }

        // The App Store library's .ipa download: `GET /appstore-api/ipa?file=<name>` answers with the file itself
        // (Range supported, so the OTA installer and LiveContainer stream it too), never the JSON action router.
        if request.path == "/appstore-api/ipa" {
            appstoreIpaRespond(request, on: connection)
            return
        }

        // API first: /api/…, the /miniapp-* endpoints the real sidebot.html and agent.html call, app icons, and the
        // notification endpoints scripts in Alpine use. /bonjour/* is the minis-bonjour bridge for the guest.
        if request.path.hasPrefix("/api/") || request.path.hasPrefix("/miniapp-")
            || request.path.hasPrefix("/appstore-api/") || request.path.hasPrefix("/appicon/")
            || request.path.hasPrefix("/bonjour/")
            || request.path == "/health" || request.path == "/notify" || request.path == "/live" {
            api(request) { [weak self] status, type, body in
                self?.send(status: status, type: type, body: body, on: connection)
            }
            return
        }

        // The local files for the system installer: /ota lists prepared .ipa files, /ota/<id>.ipa streams one (with
        // Range), /ota/<id>/manifest.plist is the OTA plist and /ota/<id>.png its icon.
        if request.path == "/ota" || request.path.hasPrefix("/ota/") {
            otaRespond(request, on: connection)
            return
        }

        // An imported .apk for the Android guest: /apk lists them, /apk/<id>/base.apk streams one. The Kernarium
        // runtime gives the guest two disks, an adb key and port forwarding and no shared folder with iOS, so a file
        // reaches Android by being fetched from inside it, never by a copy into the guest.
        if request.path == "/apk" || request.path.hasPrefix("/apk/") {
            apkRespond(request, on: connection)
            return
        }

        // The Settings and onboarding «Web Clip» buttons link straight to these names; answer them with the
        // profile the `/miniapp-api/export?what=…` path builds (the plain hrefs used to fall through to a 404).
        if request.method == "GET", request.path == "/sidebot.mobileconfig" || request.path == "/appstore.mobileconfig" {
            let what = request.path == "/sidebot.mobileconfig" ? "sidebot.mobileconfig" : "appstore.mobileconfig"
            Task { @MainActor in
                let (status, type, data, _) = Self.exportPayload(["what": what])
                self.send(status: status, type: type, body: data, on: connection)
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

    private func send(status: Int, type: String, body: Data, headers extraHeaders: [String: String] = [:],
                      on connection: NWConnection) {
        var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        header += "Content-Type: \(type)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        for (key, value) in extraHeaders where key.lowercased() != "cache-control" {
            header += "\(key): \(value)\r\n"
        }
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

    // MARK: App Store library download

    /// `GET /appstore-api/ipa?file=<name>`: streams a `.ipa` from the App Store library — the download button, the
    /// share sheet, `livecontainer://install` and OTA all read it. Only a bare file name inside the library folders
    /// is served; anything pointing outside is refused with `400`, a missing file with `404`.
    private func appstoreIpaRespond(_ request: HTTPRequest, on connection: NWConnection) {
        guard request.method == "GET" || request.method == "HEAD" else {
            send(status: 405, type: "text/plain; charset=utf-8", body: Data("method not allowed\n".utf8), on: connection)
            return
        }
        let headOnly = request.method == "HEAD"
        let raw = request.query["file"] ?? ""
        let folder = request.query["folder"] ?? ""
        Task { @MainActor in
            switch AppStoreBackend.ipaDownloadURL(name: raw, folder: folder) {
            case .file(let file):
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                SideBotDiagLog.log("appstore-api/ipa: \(file.lastPathComponent) \(size) bytes")
                self.serveFile(request, file: file, contentType: "application/octet-stream", headOnly: headOnly,
                               disposition: "attachment", on: connection)
            case .invalid:
                SideBotDiagLog.log("appstore-api/ipa 400: invalid path")
                self.send(status: 400, type: "application/json; charset=utf-8",
                          body: Self.jsonData(["ok": false,
                                               "error": L10n.t("Невалідний шлях до .ipa.", "Invalid .ipa path.",
                                                               ru: "Неверный путь к .ipa.", de: "Ungültiger .ipa-Pfad.")]),
                          on: connection)
            case .missing:
                SideBotDiagLog.log("appstore-api/ipa 404: \(raw)")
                self.send(status: 404, type: "application/json; charset=utf-8",
                          body: Self.jsonData(["ok": false,
                                               "error": L10n.t("Файл .ipa не знайдено в бібліотеці.",
                                                              "No such .ipa in the library.",
                                                              ru: "Файл .ipa не найден в библиотеке.",
                                                              de: "Keine solche .ipa in der Bibliothek.")]),
                          on: connection)
            }
        }
    }

    // MARK: OTA (itms-services)

    /// Serves the files iOS's system installer reads: the signed `.ipa` on loopback (Range supported, streamed in
    /// chunks and never held in memory) and the manifest plist that points at it. iOS fetches the manifest over
    /// HTTPS, so the app hands `itms-services://` an HTTPS reflector URL when one is configured; the plist shape
    /// served here is identical to what the reflector returns.
    private func otaRespond(_ request: HTTPRequest, on connection: NWConnection) {
        guard request.method == "GET" || request.method == "HEAD" else {
            send(status: 405, type: "text/plain; charset=utf-8", body: Data("method not allowed\n".utf8), on: connection)
            return
        }
        let headOnly = request.method == "HEAD"
        let path = request.path
        if path == "/ota" || path == "/ota/" {
            Task { @MainActor in
                OTAStore.shared.reload()
                let rows = OTAStore.shared.items.map { OTAStore.shared.row(for: $0) }
                let payload: [String: Any] = ["ok": true, "items": rows,
                                              "reflector": OTAStore.shared.hasReflector ? OTAStore.shared.reflector : ""]
                let data = Self.jsonData(payload)
                SideBotDiagLog.log("ota: list \(rows.count) item(s)")
                if headOnly {
                    self.sendEmpty(status: 200, type: "application/json; charset=utf-8", length: data.count, on: connection)
                } else {
                    self.send(status: 200, type: "application/json; charset=utf-8", body: data, on: connection)
                }
            }
            return
        }
        let rest = String(path.dropFirst("/ota/".count))
        if rest.hasSuffix("/manifest.plist") {
            let id = String(rest.dropLast("/manifest.plist".count))
            Task { @MainActor in
                let host = request.headers["host"] ?? "127.0.0.1:\(LocalBotServer.defaultPort)"
                guard let item = OTAStore.shared.item(id: id),
                      let xml = OTAStore.shared.manifestXML(for: item, host: host) else {
                    SideBotDiagLog.log("ota: manifest 404 id=\(id)")
                    self.send(status: 404, type: "application/json; charset=utf-8",
                              body: Self.jsonData(["ok": false, "error": "no such item"]), on: connection)
                    return
                }
                SideBotDiagLog.log("ota: manifest \(request.method) id=\(id) host=\(host) bytes=\(xml.count)")
                if headOnly {
                    self.sendEmpty(status: 200, type: "application/xml", length: xml.count, on: connection)
                } else {
                    self.send(status: 200, type: "application/xml", body: xml, on: connection)
                }
            }
            return
        }
        let last = (rest as NSString).lastPathComponent
        let kind: String
        let id: String
        if last.hasSuffix(".ipa") {
            kind = "ipa"
            id = String(last.dropLast(4))
        } else if last.hasSuffix(".png") {
            kind = "png"
            id = String(last.dropLast(4))
        } else {
            send(status: 404, type: "text/plain; charset=utf-8", body: Data("not found\n".utf8), on: connection)
            return
        }
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            send(status: 404, type: "text/plain; charset=utf-8", body: Data("not found\n".utf8), on: connection)
            return
        }
        Task { @MainActor in
            guard let item = OTAStore.shared.item(id: id) else {
                SideBotDiagLog.log("ota: 404 \(request.method) \(path)")
                self.send(status: 404, type: "application/json; charset=utf-8",
                          body: Self.jsonData(["ok": false, "error": "no such item"]), on: connection)
                return
            }
            let file = kind == "ipa" ? OTAStore.shared.ipaURL(for: item) : OTAStore.shared.iconURL(for: item)
            let type = kind == "ipa" ? "application/octet-stream" : "image/png"
            let range = request.headers["range"].flatMap { $0.isEmpty ? nil : $0 } ?? "-"
            let fileSize = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
            SideBotDiagLog.log("ota: \(request.method) \(path) range=\(range) size=\(fileSize)")
            let release = kind == "ipa" ? BackgroundRun.hold("sidebot.ota.serve") : nil
            self.serveFile(request, file: file, contentType: type, headOnly: headOnly, on: connection, onFinish: {
                if kind == "ipa" {
                    SideBotDiagLog.log("ota: finished \(request.method) \(path) range=\(range)")
                    release?()
                }
            })
        }
    }

    /// `/apk` lists the imported `.apk` files with the loopback address the Android guest opens; `/apk/<id>/base.apk`
    /// streams one. SideBot does not install anything in the guest — the guest fetches the file itself (its browser,
    /// or adb), because the runtime gives it two disks and no shared folder.
    private func apkRespond(_ request: HTTPRequest, on connection: NWConnection) {
        guard request.method == "GET" || request.method == "HEAD" else {
            send(status: 405, type: "text/plain; charset=utf-8", body: Data("method not allowed\n".utf8), on: connection)
            return
        }
        let headOnly = request.method == "HEAD"
        if request.path == "/apk" || request.path == "/apk/" {
            Task { @MainActor in
                let rows = AndroidStore.shared.entries.map { entry -> [String: Any] in
                    [
                        "id": entry.id,
                        "name": entry.name,
                        "size": ((try? entry.apkURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0,
                        "url": AndroidStore.shared.guestURL(for: entry),
                    ]
                }
                let data = Self.jsonData(["ok": true, "items": rows])
                if headOnly {
                    self.sendEmpty(status: 200, type: "application/json; charset=utf-8", length: data.count, on: connection)
                } else {
                    self.send(status: 200, type: "application/json; charset=utf-8", body: data, on: connection)
                }
            }
            return
        }
        var id = String(request.path.dropFirst("/apk/".count))
        if id.hasSuffix("/base.apk") {
            id = String(id.dropLast("/base.apk".count))
        } else if id.hasSuffix("/") {
            id = String(id.dropLast())
        }
        guard let file = AndroidStore.apkFile(id: id) else {
            send(status: 404, type: "text/plain; charset=utf-8", body: Data("not found\n".utf8), on: connection)
            return
        }
        serveFile(request, file: file, contentType: "application/vnd.android.package-archive",
                  headOnly: headOnly, on: connection)
    }

    /// A file on loopback with `Range` support and a streamed body (an .ipa can be hundreds of megabytes).
    /// `onFinish` runs once when the response is over in every path (404, 416, HEAD, streamed body, broken pipe),
    /// so an OTA caller can release its background allowance there.
    private func serveFile(_ request: HTTPRequest, file: URL, contentType: String, headOnly: Bool,
                           disposition: String = "inline", on connection: NWConnection,
                           onFinish: (() -> Void)? = nil) {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            send(status: 404, type: "text/plain; charset=utf-8", body: Data("not found\n".utf8), on: connection)
            onFinish?()
            return
        }
        var start = 0
        var end = max(0, size - 1)
        var status = 200
        var contentRange: String?
        if let range = request.headers["range"]?.trimmingCharacters(in: .whitespaces), range.lowercased().hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
            let sides = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            var valid = false
            if sides.count == 2 {
                if sides[0].isEmpty, let suffix = Int(sides[1]), suffix > 0, size > 0 {
                    start = max(0, size - suffix)
                    end = size - 1
                    valid = true
                } else if let from = Int(sides[0]), from >= 0, from < size {
                    start = from
                    if sides[1].isEmpty {
                        end = size - 1
                        valid = true
                    } else if let to = Int(sides[1]), to >= from {
                        end = min(to, size - 1)
                        valid = true
                    }
                }
            }
            if valid {
                status = 206
                contentRange = "bytes \(start)-\(end)/\(size)"
            } else {
                var header = "HTTP/1.1 416 \(HTTPStatus.reason(416))\r\n"
                header += "Content-Range: bytes */\(size)\r\n"
                header += "Content-Length: 0\r\nConnection: close\r\nAccept-Ranges: bytes\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                    onFinish?()
                })
                return
            }
        }
        let length = size > 0 ? end - start + 1 : 0
        let safeName = file.lastPathComponent
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var headers: [String: String] = [
            "Content-Type": contentType,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "Content-Disposition": "\(disposition.isEmpty ? "attachment" : disposition); filename=\"\(safeName)\"",
        ]
        if let contentRange { headers["Content-Range"] = contentRange }
        if headOnly || length == 0 {
            var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
            for key in headers.keys.sorted() { header += "\(key): \(headers[key] ?? "")\r\n" }
            header += "Connection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                connection.cancel()
                onFinish?()
            })
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            send(status: 500, type: "text/plain; charset=utf-8", body: Data("cannot read file\n".utf8), on: connection)
            onFinish?()
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        for key in headers.keys.sorted() { header += "\(key): \(headers[key] ?? "")\r\n" }
        header += "Connection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { try? handle.close(); connection.cancel(); onFinish?(); return }
            self?.streamChunks(handle: handle, remaining: UInt64(length), on: connection, onFinish: onFinish)
        })
    }

    private func streamChunks(handle: FileHandle, remaining: UInt64, on connection: NWConnection,
                              onFinish: (() -> Void)? = nil) {
        guard remaining > 0 else { try? handle.close(); connection.cancel(); onFinish?(); return }
        let want = Int(min(remaining, 512 * 1024))
        let chunk = (try? handle.read(upToCount: want)) ?? Data()
        guard !chunk.isEmpty else { try? handle.close(); connection.cancel(); onFinish?(); return }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard error == nil else { try? handle.close(); connection.cancel(); onFinish?(); return }
            self?.streamChunks(handle: handle, remaining: remaining - UInt64(chunk.count), on: connection,
                               onFinish: onFinish)
        })
    }

    /// A body-less response that still carries Content-Length (for HEAD).
    private func sendEmpty(status: Int, type: String, length: Int, on connection: NWConnection) {
        var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        header += "Content-Type: \(type)\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Connection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: API

    private func api(_ request: HTTPRequest, completion: @escaping (Int, String, Data) -> Void) {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true, "server": "sidebot-local",
                                                                              "version": Self.versionLine()]))

        case ("GET", "/api/status"):
            Task { @MainActor in
                let model = SideBotModel.shared
                let kernarium = KernariumRuntime.shared
                kernarium.refreshMemory()
                let payload: [String: Any] = [
                    "server": "sidebot-local",
                    "mode": "local",
                    "version": Self.versionLine(),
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
                completion(200, "application/json; charset=utf-8", Self.jsonData(payload))
            }

        case ("GET", "/api/apps"):
            Task { @MainActor in
                // The apps on the iPhone itself, as in «Мої додатки»; container guests have their own endpoint.
                let apps = DeviceAppsStore.shared.apps.map { app -> [String: Any] in
                    ["name": app.name, "bundle": app.bundleID, "version": app.version]
                }
                completion(200, "application/json; charset=utf-8", Self.jsonData(["apps": apps]))
            }

        case ("GET", "/api/container"):
            Task { @MainActor in
                let apps = SideBotModel.shared.installed.map { app -> [String: Any] in
                    ["name": app.displayName, "bundle": app.bundleID, "version": app.version,
                     "rom": RomStore.shared.romName(forApp: app) ?? RomStore.shared.current.name]
                }
                let roms = RomStore.shared.profiles.map { ["id": $0.id, "name": $0.name] }
                completion(200, "application/json; charset=utf-8",
                           Self.jsonData(["apps": apps, "roms": roms, "active": RomStore.shared.current.id]))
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
                completion(200, "application/json; charset=utf-8", Self.jsonData(payload))
            }

        case ("POST", "/api/bot/start"):
            Task { @MainActor in
                await KernariumRuntime.shared.startBot()
                completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true]))
            }

        case ("POST", "/api/bot/stop"):
            Task { @MainActor in
                await KernariumRuntime.shared.stopBot()
                completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true]))
            }

        case ("POST", "/api/install"):
            Task { @MainActor in
                guard let raw = request.json?["url"] as? String, let url = URL(string: raw) else {
                    completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": "url"]))
                    return
                }
                let name = request.json?["name"] as? String
                if let error = await SideBotModel.shared.install(remoteURL: url, nameHint: name) {
                    completion(500, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": error]))
                } else {
                    completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true]))
                }
            }

        case ("POST", "/api/launch"):
            Task { @MainActor in
                let guest = (request.json?["guest"] as? String) ?? (request.json?["bundle"] as? String) ?? ""
                let jit = (request.json?["jit"] as? Bool) ?? false
                if let error = await SideBotModel.shared.launch(argument: guest, jit: jit) {
                    completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": error]))
                } else {
                    completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true]))
                }
            }

        case ("POST", "/api/keepalive"):
            Task { @MainActor in
                let raw = (request.json?["mode"] as? String) ?? "off"
                SideBotModel.shared.setKeepAlive(KeepAliveMode(rawValue: raw) ?? .off)
                completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true, "mode": raw]))
            }

        // ---- Notification endpoints for scripts in Alpine ----

        case ("POST", "/notify"), ("GET", "/notify"):
            Task { @MainActor in
                let json = request.json
                let title = (json?["title"] as? String) ?? request.query["title"] ?? "SideBot"
                let text = (json?["text"] as? String) ?? (json?["body"] as? String)
                    ?? request.query["text"] ?? request.query["body"] ?? ""
                let sound = (json?["sound"] as? Bool) ?? (request.query["sound"] != "0")
                BackgroundServices.notify(title: title, body: text, sound: sound)
                KernariumRuntime.shared.append("notify: \(title) — \(text)", .ok)
                completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true, "title": title, "text": text]))
            }

        case ("POST", "/live"), ("GET", "/live"):
            Task { @MainActor in
                let json = request.json
                let text = (json?["text"] as? String) ?? request.query["text"] ?? ""
                let pct: Int? = (json?["pct"] as? NSNumber)?.intValue
                    ?? (request.query["pct"]).flatMap { Int($0) }
                LiveActivityManager.shared.updateLive(text: text, pct: pct)
                KernariumRuntime.shared.append("live: \(text)\(pct.map { " · \($0)%" } ?? "")", .ok)
                completion(200, "application/json; charset=utf-8", Self.jsonData(["ok": true]))
            }

        // ---- The real sidebot.html / agent.html talk to these ----

        case ("POST", "/miniapp-api/state"):
            Task { @MainActor in
                if DeviceAppsStore.shared.apps.isEmpty { DeviceAppsStore.shared.reload() }
                completion(200, "application/json; charset=utf-8",
                           Self.jsonData(["ok": true, "state": Self.buildState()]))
            }

        case ("POST", "/miniapp-api"):
            Task { @MainActor in
                // The real page sends every command here; get_state (and a bare ping) is answered with the native
                // state, the rest goes through the action router.
                let action = (request.json?["action"] as? String) ?? ""
                if action.isEmpty || action == "get_state" {
                    completion(200, "application/json; charset=utf-8",
                               Self.jsonData(["ok": true, "state": Self.buildState()]))
                } else {
                    let reply = await LocalBotServer.perform(action: action, body: request.json ?? [:])
                    if let ok = reply["ok"] as? Bool, !ok { Self.logFailure(action: action, reply: reply) }
                    completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
                }
            }

        case ("POST", "/miniapp-api/status"):
            Task { @MainActor in
                let job = (request.json?["job"] as? String) ?? ""
                if !job.isEmpty, let status = MiniappJobs.shared.statusPayload(job) {
                    completion(200, "application/json; charset=utf-8", Self.jsonData(status))
                } else {
                    let model = SideBotModel.shared
                    completion(200, "application/json; charset=utf-8",
                               Self.jsonData(["ok": true, "status": "done", "text": model.statusLine.isEmpty ? L10n.t("Готово", "Done") : model.statusLine,
                                              "pct": 100, "logs": [model.statusLine]]))
                }
            }

        case ("POST", "/miniapp-api/action"):
            Task { @MainActor in
                let body = request.json ?? [:]
                let action = (body["action"] as? String) ?? ""
                let reply = await LocalBotServer.perform(action: action, body: body)
                if let ok = reply["ok"] as? Bool, !ok { Self.logFailure(action: action, reply: reply) }
                completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
            }

        case ("POST", "/miniapp-api/2fa"), ("POST", "/miniapp-api/2fa-choice"), ("POST", "/miniapp-api/revoke"):
            Task { @MainActor in
                // Apple is waiting: the code the person typed, the way they want the code sent, or which certificate
                // to revoke. The answer goes to the Rust call that is blocked on it.
                let body = request.json ?? [:]
                let job = (body["job"] as? String) ?? ""
                let value = LocalBotServer.appleAnswer(path: request.path, body: body)
                let accepted = SideBotApple.answer(value)
                if accepted, !job.isEmpty { MiniappJobs.shared.setNeed(job, "") }
                let text = accepted
                    ? L10n.t("Прийнято", "Accepted")
                    : L10n.t("Нічого не чекає на відповідь: спробуйте ще раз.", "Nothing is waiting for an answer: try again.")
                completion(accepted ? 200 : 400, "application/json; charset=utf-8",
                           Self.jsonData(["ok": accepted, "text": text]))
            }

        case ("POST", "/miniapp-api/refresh_all"):
            Task { @MainActor in
                let reply = await LocalBotServer.perform(action: "refresh_all", body: request.json ?? [:])
                completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
            }

        case ("POST", "/miniapp-upload"):
            handleUpload(request, completion: completion)

        case ("POST", "/miniapp-pairing"):
            // The page's «Імпортувати файл пари» posts the picked .mobiledevicepairing / .plist here. Without this
            // route the upload fell through to the 404 below and every import ended in «Невалідний файл пари».
            Task { @MainActor in
                Self.handlePairingUpload(request, completion: completion)
            }

        case ("POST", "/miniapp-dylib"):
            // «Файли» in the sign sheet: one `.dylib` from the phone, copied into the app's own folder and added to
            // the list the signer uses.
            let contentType = request.headers["content-type"] ?? ""
            guard let form = MultipartForm(body: request.body, contentType: contentType), let file = form.file() else {
                completion(400, "application/json; charset=utf-8",
                           Self.jsonData(["ok": false,
                                          "error": L10n.t("Не вдалося прочитати файл із форми.", "Could not read the uploaded file.")]))
                return
            }
            let name = (file.fileName ?? "tweak.dylib").replacingOccurrences(of: "/", with: "_")
            let data = file.data
            Task { @MainActor in
                let reply = TweakRepos.addDylib(data: data, name: name)
                completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
            }

        case ("GET", "/miniapp-cert-export"):
            Task { @MainActor in
                let kind = request.query["kind"] ?? "p12"
                if kind == "provision" {
                    if let data = Self.provisioningData() {
                        completion(200, "application/octet-stream", data)
                    } else {
                        completion(404, "text/plain; charset=utf-8",
                                   Data(L10n.t("Профіль підпису не імпортовано.", "No provisioning profile imported.").utf8))
                    }
                } else if let data = CertificateStore.shared.p12 {
                    completion(200, "application/octet-stream", data)
                } else {
                    completion(404, "text/plain; charset=utf-8",
                               Data(L10n.t("Сертифікат не імпортовано.", "No certificate imported.").utf8))
                }
            }

        case ("GET", "/miniapp-pairing-export"):
            let name = request.query["name"] ?? ""
            let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
            let safe = !name.isEmpty && !name.contains("/") && !name.contains("..")
            // The page's «Export .plist» buttons send no name; they mean the record the sideloader uses.
            var chosen: URL?
            if safe, FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
                chosen = directory.appendingPathComponent(name)
            } else if let path = SideloaderClient.pairingFile {
                chosen = URL(fileURLWithPath: path)
            }
            if let url = chosen, let data = try? Data(contentsOf: url) {
                completion(200, "application/octet-stream", data)
            } else {
                completion(404, "text/plain; charset=utf-8", Data("no pairing file\n".utf8))
            }

        case ("GET", "/miniapp-botlog"):
            Task { @MainActor in
                // Both halves of bot.log: what SideBot itself did (pairing, sideloader, jobs, server errors) and
                // the Linux console, each in its own marked section so a copied log says which one reported it.
                let diag = SideBotDiagLog.text()
                let linux = KernariumRuntime.shared.lines.suffix(40).map { $0.text }.joined(separator: "\n")
                let text = "--- SideBot / Pairing / Jobs ---\n" + diag + "\n--- Linux / Kernarium ---\n" + linux + "\n"
                completion(200, "text/plain; charset=utf-8", Data(text.utf8))
            }

        // The image a `tool_screenshot` / `tool_tapd {sub:'shot'}` answer points at.
        case ("GET", "/agent-shot.png"):
            Task { @MainActor in
                if let data = LocalAgent.cachedScreenshot() ?? LocalAgent.windowScreenshot(), !data.isEmpty {
                    LocalAgent.cacheScreenshot(data)
                    completion(200, "image/png", data)
                } else {
                    completion(404, "text/plain; charset=utf-8", Data("no screenshot\n".utf8))
                }
            }

        case ("OPTIONS", _):
            completion(204, "text/plain", Data())

        case ("GET", "/miniapp-icon"):
            Task { @MainActor in
                await Self.proxyIcon(request, completion: completion)
            }

        case ("GET", "/bonjour/list"):
            Task { @MainActor in
                let advertisements = BonjourBridge.shared.list()
                completion(200, "application/json; charset=utf-8",
                           Self.jsonData(["ok": true, "data": ["advertisements": advertisements, "forwards": []]]))
            }

        case ("GET", "/bonjour/types"):
            completion(200, "application/json; charset=utf-8",
                       Self.jsonData(["ok": true, "data": ["types": BonjourBridge.supportedTypes]]))

        case ("POST", "/bonjour/advertise"):
            Task { @MainActor in
                let body = Self.bonjourBody(request)
                let type = (body["type"] as? String) ?? ""
                let name = (body["name"] as? String) ?? ""
                let port = (body["port"] as? NSNumber)?.intValue ?? Int((body["port"] as? String) ?? "") ?? 0
                var txt: [String: String] = [:]
                if let given = body["txt"] as? [String: Any] {
                    for (key, value) in given { txt[key] = "\(value)" }
                }
                for (key, value) in body where !["type", "name", "port", "compact", "txt"].contains(key) {
                    if let text = value as? String { txt[key] = text }
                }
                let data = BonjourBridge.shared.advertise(type: type, name: name, port: port, txt: txt)
                let ok = (data["state"] as? String) != "failed"
                var reply: [String: Any] = ["ok": ok, "data": data]
                if !ok, let error = data["error"] as? String { reply["error"] = error }
                completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
            }

        case ("POST", "/bonjour/stop"):
            Task { @MainActor in
                let body = Self.bonjourBody(request)
                var all = (body["all"] as? Bool) ?? false
                if !all, let number = body["all"] as? NSNumber { all = number.boolValue }
                if !all, let text = body["all"] as? String { all = (text == "1" || text.lowercased() == "true") }
                let name = (body["name"] as? String) ?? ""
                let type = (body["type"] as? String) ?? ""
                let stopped = BonjourBridge.shared.stop(all: all, name: name, type: type)
                completion(200, "application/json; charset=utf-8",
                           Self.jsonData(["ok": true, "data": ["stopped": stopped]]))
            }

        default:
            // The App Store tab's own endpoints: `appstore-api/<action>`, JSON in and JSON out.
            if request.path.hasPrefix("/appstore-api/") {
                Task { @MainActor in
                    let action = (request.path as NSString).lastPathComponent
                    let reply = await AppStoreBackend.handle(action: action, body: request.json ?? [:])
                    completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
                }
                return
            }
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
            completion(404, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": "no such endpoint"]))
            SideBotDiagLog.log("api 404: \(request.method) \(request.path)")
        }
    }

    /// Records a failed page action in the diagnostic log: the action name and the text the page was shown.
    private static func logFailure(action: String, reply: [String: Any]) {
        let text = (reply["text"] as? String) ?? (reply["error"] as? String) ?? ""
        SideBotDiagLog.log("action \(action.isEmpty ? "(none)" : action) failed: \(text.isEmpty ? "(no text)" : text)")
    }

    // MARK: Upload

    /// The last `.ipa` saved by `handleUpload`: the page's post-import «Встановити» button (and an `ota_install`
    /// sent without a link, bundle or id) refers to this file.
    private struct PendingImport {
        let path: String
        let name: String
    }
    @MainActor private static var pendingImport: PendingImport?

    /// `POST /miniapp-upload`: the page's «+ Import IPA» sends a multipart form with the file and the destination.
    /// The file is saved under Documents/Imports and a job signs/installs it (to the phone through ZSign + the
    /// sideloader, into the container through the LiveContainer signer, or as an OTA package with the `ota` flag
    /// or the `ota` destination).
    private func handleUpload(_ request: HTTPRequest, completion: @escaping (Int, String, Data) -> Void) {
        let contentType = request.headers["content-type"] ?? ""
        guard let form = MultipartForm(body: request.body, contentType: contentType), let file = form.file() else {
            let message = L10n.t("Не вдалося прочитати файл із форми.", "Could not read the uploaded file.")
            SideBotDiagLog.log("upload: could not read the multipart form (content-type=\(contentType))")
            completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": message]))
            return
        }
        let originalName = (file.fileName ?? "upload").replacingOccurrences(of: "/", with: "_")
        let lower = originalName.lowercased()
        let isAPK = lower.hasSuffix(".apk")
        guard isAPK || lower.hasSuffix(".ipa") else {
            let message = L10n.t("Це не .ipa і не .apk.", "This is neither an .ipa nor an .apk.")
            SideBotDiagLog.log("upload: rejected \(originalName) (not .ipa/.apk)")
            completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "error": message]))
            return
        }
        RuntimePaths.prepareDirectories()
        let destination = RuntimePaths.imports.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(originalName)")
        do {
            try file.data.write(to: destination, options: .atomic)
        } catch {
            SideBotDiagLog.log("upload: could not save \(originalName): \(error.localizedDescription)")
            completion(500, "application/json; charset=utf-8",
                       Self.jsonData(["ok": false, "error": error.localizedDescription]))
            return
        }
        let dest = form.text("dest") ?? "phone"
        let otaRaw = (form.text("ota") ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let ota = !isAPK && (dest == "ota" || ["1", "true", "on", "yes"].contains(otaRaw))
        let displayName = originalName
        SideBotDiagLog.log("upload: \(displayName) \(file.data.count) bytes dest=\(dest) ota=\(ota)")
        Task { @MainActor in
            Self.pendingImport = PendingImport(path: destination.path, name: originalName)
            if isAPK {
                let job = MiniappJobs.shared.start(kind: "apk", label: L10n.t("Імпорт \(displayName)…", "Importing \(displayName)…",
                                                                             ru: "Импорт \(displayName)…", de: "Importiere \(displayName)…")) { report in
                    report(L10n.t("Сканую \(displayName)…", "Scanning \(displayName)…",
                                  ru: "Сканирую \(displayName)…", de: "Prüfe \(displayName)…"), 30)
                    await AndroidStore.shared.importAPK(from: destination)
                    report(L10n.t("Готово: \(displayName)", "Done: \(displayName)",
                                  ru: "Готово: \(displayName)", de: "Fertig: \(displayName)"), 100)
                    return (true, L10n.t("APK додано в контейнер: \(displayName)", "APK added to the container: \(displayName)",
                                         ru: "APK добавлен в контейнер: \(displayName)", de: "APK in den Container gelegt: \(displayName)"))
                }
                completion(200, "application/json; charset=utf-8",
                           Self.jsonData(["ok": true, "job": job, "kind": "apk", "text": L10n.t("Імпортую…", "Importing…")]))
                return
            }
            let reply = Self.startImportJob(fileURL: destination, displayName: displayName, dest: dest, ota: ota)
            completion(200, "application/json; charset=utf-8", Self.jsonData(reply))
        }
    }

    /// Starts the job for an imported `.ipa`: sign + install on the iPhone, into the container, or (`ota`) sign
    /// with the Apple ID, package it for the system installer and open `itms-services://`. Shared by `handleUpload`
    /// and the `install` action's last-import fallback so both behave the same.
    @MainActor
    private static func startImportJob(fileURL: URL, displayName: String, dest: String, ota: Bool) -> [String: Any] {
        if ota {
            let label = L10n.t("Готую встановлення без VPN…", "Preparing the no-VPN install…",
                               ru: "Готовлю установку без VPN…", de: "Bereite die Installation ohne VPN vor…")
            SideBotDiagLog.log("ota: import job \(displayName)")
            let job = MiniappJobs.shared.start(kind: "ota", label: label, display: displayName) { report in
                let memory = (WebSettings.dictionary("sign_opts")["increased_memory"] as? Bool) ?? false
                report(L10n.t("Підписую \(displayName)…", "Signing \(displayName)…",
                              ru: "Подписываю \(displayName)…", de: "Signiere \(displayName)…"), 10)
                switch await AppleIDJobs.signForOTA(appPath: fileURL.path, memory: memory, report: { line in report(line, nil) }) {
                case .failure(let failure):
                    SideBotDiagLog.log("ota: sign failed for \(displayName): \(failure.message)")
                    return (false, failure.message)
                case .success(let item):
                    return await launchOTAInstaller(item)
                }
            }
            return ["ok": true, "job": job, "status": "started", "kind": "ota", "text": label]
        }
        if dest == "container" {
            let job = MiniappJobs.shared.start(kind: "import", label: L10n.t("Встановлюю в контейнер…", "Installing into the container…")) { report in
                report(L10n.t("Розпаковую .ipa…", "Unpacking the .ipa…"), 10)
                if let error = await SideBotModel.shared.install(fileURL: fileURL) {
                    return (false, error)
                }
                report(L10n.t("Підписано й додано в контейнер", "Signed and added to the container"), 100)
                return (true, L10n.t("Встановлено в контейнер. Запускайте з «Моїх додатків».", "Installed into the container. Launch it from My Apps."))
            }
            return ["ok": true, "job": job, "kind": "import", "status": "started", "text": L10n.t("Встановлюю…", "Installing…")]
        }
        let job = MiniappJobs.shared.start(kind: "import", label: L10n.t("Підписую й встановлюю на iPhone…", "Signing and installing on the iPhone…")) { report in
            let result = await PhoneInstaller.installIPA(fileURL: fileURL) { line in
                report(line, nil)
            }
            switch result {
            case .success(let text):
                report(L10n.t("Встановлено на iPhone", "Installed on the iPhone"), 100)
                return (true, text.isEmpty ? L10n.t("Встановлено на iPhone", "Installed on the iPhone") : text)
            case .failure(let failure):
                return (false, failure.message)
            }
        }
        return ["ok": true, "job": job, "kind": "import", "status": "started",
                "text": L10n.t("Підписую й встановлюю…", "Signing and installing…")]
    }

    // MARK: Pairing file upload

    /// `POST /miniapp-pairing`: the onboarding / Settings «Import pairing file» button sends the picked file as a
    /// multipart form. It is checked to be a RemotePairing record (the plist RpPairingFile reads: 32-byte
    /// `public_key` and `private_key` and an `identifier`) and stored as `ALTPairingFile.mobiledevicepairing`,
    /// the name the in-process sideloader prefers. Anything else is answered with what was wrong with it instead
    /// of a silent failure.
    @MainActor
    private static func handlePairingUpload(_ request: HTTPRequest, completion: @escaping (Int, String, Data) -> Void) {
        let contentType = request.headers["content-type"] ?? ""
        guard let form = MultipartForm(body: request.body, contentType: contentType), let file = form.file() else {
            let message = L10n.t("Не вдалося прочитати файл із форми.", "Could not read the uploaded file.",
                                 ru: "Не удалось прочитать файл из формы.", de: "Die hochgeladene Datei konnte nicht gelesen werden.")
            SideBotDiagLog.log("pairing upload: could not read the multipart form")
            completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "text": message]))
            return
        }
        let object = try? PropertyListSerialization.propertyList(from: file.data, options: [], format: nil)
        let plist = object as? [String: Any]
        let publicKey = plist?["public_key"] as? Data
        let privateKey = plist?["private_key"] as? Data
        let identifier = plist?["identifier"] as? String ?? ""
        guard let publicKey, publicKey.count == 32, let privateKey, privateKey.count == 32,
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let message = L10n.t("Це не файл парування RemotePairing: потрібен .mobiledevicepairing або .plist з ключами (public_key, private_key, identifier).",
                                 "This is not a RemotePairing pairing file: it needs to be a .mobiledevicepairing or .plist with the keys (public_key, private_key, identifier).",
                                 ru: "Это не файл спаривания RemotePairing: нужен .mobiledevicepairing или .plist с ключами (public_key, private_key, identifier).",
                                 de: "Das ist keine RemotePairing-Pairing-Datei: nötig ist eine .mobiledevicepairing oder .plist mit den Schlüsseln (public_key, private_key, identifier).")
            let uploadedName = file.fileName ?? "file"
            SideBotDiagLog.log("pairing upload: rejected \(uploadedName) \(file.data.count) bytes (not a RemotePairing record)")
            completion(400, "application/json; charset=utf-8", Self.jsonData(["ok": false, "text": message]))
            return
        }
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(SideloaderClient.recordName)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try file.data.write(to: destination, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let original = (file.fileName ?? "pairing").replacingOccurrences(of: "/", with: "_")
            SideBotModel.shared.statusLine = L10n.t("Файл парування збережено: \(original) → \(destination.lastPathComponent)",
                                                    "Pairing file saved: \(original) → \(destination.lastPathComponent)",
                                                    ru: "Файл спаривания сохранён: \(original) → \(destination.lastPathComponent)",
                                                    de: "Pairing-Datei gespeichert: \(original) → \(destination.lastPathComponent)")
            let message = L10n.t("Файл парування збережено: \(destination.lastPathComponent)",
                                 "Pairing file saved: \(destination.lastPathComponent)",
                                 ru: "Файл спаривания сохранён: \(destination.lastPathComponent)",
                                 de: "Pairing-Datei gespeichert: \(destination.lastPathComponent)")
            let uploadedName = file.fileName ?? "file"
            SideBotDiagLog.log("pairing upload: saved \(uploadedName) → \(destination.lastPathComponent) id=\(identifier.prefix(8))…")
            completion(200, "application/json; charset=utf-8",
                       Self.jsonData(["ok": true, "text": message, "pairing_path": destination.path,
                                      "has_pairing": true]))
        } catch {
            let message = L10n.t("Не вдалося зберегти файл парування: \(error.localizedDescription)",
                                 "Could not save the pairing file: \(error.localizedDescription)",
                                 ru: "Не удалось сохранить файл спаривания: \(error.localizedDescription)",
                                 de: "Die Pairing-Datei konnte nicht gespeichert werden: \(error.localizedDescription)")
            SideBotDiagLog.log("pairing upload: save failed: \(error.localizedDescription)")
            completion(500, "application/json; charset=utf-8", Self.jsonData(["ok": false, "text": message]))
        }
    }

    // MARK: Actions the SideBot page calls

    private static func string(_ body: [String: Any], _ key: String) -> String {
        if let value = body[key] as? String { return value }
        if let number = body[key] as? NSNumber { return number.stringValue }
        return ""
    }

    private static func flag(_ body: [String: Any], _ key: String, default fallback: Bool = false) -> Bool {
        if let value = body[key] as? Bool { return value }
        if let number = body[key] as? NSNumber { return number.boolValue }
        if let text = body[key] as? String { return ["1", "true", "on", "yes"].contains(text.lowercased()) }
        return fallback
    }

    /// A URL for `SideBotDiagLog`: scheme, host, port and path only — query values (a custom reflector’s token,
    /// for example) never reach the log.
    private static func diagURL(_ raw: String) -> String {
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme, !scheme.isEmpty else {
            return String(raw.prefix(120))
        }
        var out = "\(scheme)://\(parts.host ?? "")"
        if let port = parts.port { out += ":\(port)" }
        out += parts.path
        return out
    }

    @MainActor
    private static func stateReply(_ text: String, extra: [String: Any] = [:]) -> [String: Any] {
        var reply: [String: Any] = ["ok": true, "text": text, "state": buildState()]
        for (key, value) in extra { reply[key] = value }
        return reply
    }

    /// What to do when the phone did not answer a pair-verify: the tunnel address first, and the honest note that
    /// a record from another iPhone (or from another identity) is what to re-pair over.
    @MainActor
    private static func pairCheckHint() -> String {
        var lines: [String] = []
        if OTAStore.shared.hasReflector {
            lines.append(L10n.t("Встановлення без VPN уже доступне через системний інсталятор (HTTPS-рефлектор у Налаштуваннях) — парування потрібне лише власному sideloader.",
                                "The no-VPN install through the system installer already works (the HTTPS reflector in Settings) — the pairing is only for the in-app sideloader.",
                                ru: "Установка без VPN уже доступна через системный установщик (HTTPS-рефлектор в Настройках) — спаривание нужно только встроенному sideloader.",
                                de: "Die Installation ohne VPN über den System-Installer funktioniert bereits (HTTPS-Reflektor in den Einstellungen) — die Kopplung braucht nur der eingebaute sideloader."))
        } else {
            lines.append(L10n.t("Увімкніть LocalDevVPN (10.7.0.1) — тоді адреса тунелю зʼявиться в списку вище.",
                                "Turn on LocalDevVPN (10.7.0.1) — the tunnel address then appears in the list above.",
                                ru: "Включите LocalDevVPN (10.7.0.1) — тогда адрес туннеля появится в списке выше.",
                                de: "Schalte LocalDevVPN (10.7.0.1) ein — dann erscheint die Tunneladresse in der Liste oben."))
        }
        lines.append(L10n.t("Якщо 10.7.0.1:49152 немає в списку вище — LocalDevVPN вимкнено: без тунелю iOS 27 не приймає pair-verify до власного iPhone.",
                            "If 10.7.0.1:49152 is not in the list above, LocalDevVPN is off: without the tunnel iOS 27 refuses pair-verify to the phone itself.",
                            ru: "Если 10.7.0.1:49152 нет в списке выше — LocalDevVPN выключен: без туннеля iOS 27 не принимает pair-verify к самому iPhone.",
                            de: "Steht 10.7.0.1:49152 nicht in der Liste oben, ist LocalDevVPN aus: ohne Tunnel lehnt iOS 27 pair-verify zum eigenen iPhone ab."))
        lines.append(L10n.t("«Pair with SideBot» не з'являється в Параметрах → Конфіденційність і безпека → Режим розробника? Перевірте, що Режим розробника увімкнено і SideBot дозволено локальну мережу, потім натисніть «Спарувати знову»: SideBot створить новий ключ хоста.",
                            "“Pair with SideBot” not in Settings → Privacy & Security → Developer Mode? Check Developer Mode is on and SideBot is allowed the local network, then tap “Pair again”: SideBot makes a new host key.",
                            ru: "«Pair with SideBot» не появляется в Настройках → Конфиденциальность и безопасность → Режим разработчика? Проверьте, что Режим разработчика включён и SideBot разрешена локальная сеть, затем нажмите «Спарить заново»: SideBot создаст новый ключ хоста.",
                            de: "„Pair with SideBot“ fehlt in Einstellungen → Datenschutz & Sicherheit → Entwicklermodus? Prüfe, dass der Entwicklermodus an ist und SideBot das lokale Netzwerk darf, und tippe dann „Erneut koppeln“: SideBot erzeugt einen neuen Host-Schlüssel."))
        lines.append(L10n.t("Файл парування з іншого iPhone чи компʼютера можна просто імпортувати: «Імпортувати файл пари» → .mobiledevicepairing або .plist.",
                            "A pairing file from another iPhone or a computer can simply be imported: “Import pairing file” → .mobiledevicepairing or .plist.",
                            ru: "Файл спаривания с другого iPhone или компьютера можно просто импортировать: «Импортировать файл пары» → .mobiledevicepairing или .plist.",
                            de: "Eine Pairing-Datei von einem anderen iPhone oder Computer lässt sich einfach importieren: „Pairing-Datei importieren“ → .mobiledevicepairing oder .plist."))
        return "\n" + lines.joined(separator: "\n")
    }

    @MainActor
    private static func certItems() -> [[String: Any]] {
        let store = CertificateStore.shared
        guard store.isConfigured else { return [] }
        let info = store.info
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var meta = info?.subject ?? ""
        if let expires = info?.expiresAt {
            meta += (meta.isEmpty ? "" : " · ") + L10n.t("до \(formatter.string(from: expires))", "until \(formatter.string(from: expires))")
        }
        if let days = info?.daysRemaining {
            meta += " · \(L10n.t("\(days) дн.", "\(days) d"))"
        }
        let team = info?.teamID ?? ""
        return [[
            "cid": "keychain",
            "name": team.isEmpty ? L10n.t("Сертифікат у Keychain", "Certificate in the Keychain") : "Team \(team)",
            "meta": meta,
            "active": true,
        ]]
    }

    @MainActor
    private static func appIDItems() -> [[String: Any]] {
        var seen = Set<String>()
        var items: [[String: Any]] = []
        let model = SideBotModel.shared
        let device = DeviceAppsStore.shared.apps
        var rows: [(bundle: String, name: String)] = model.installed.map { ($0.bundleID, $0.displayName) }
        rows.append(contentsOf: device.map { ($0.bundleID, $0.name) })
        let certificateTeam = model.certificate?.teamID ?? ""
        for row in rows where seen.insert(row.bundle).inserted {
            let team = device.first { $0.bundleID == row.bundle }?.teamID ?? certificateTeam
            var item: [String: Any] = [
                "name": row.name,
                "meta": row.bundle + (team.isEmpty ? "" : " · \(team)"),
                "bundle_id": row.bundle,
            ]
            if WebAppIDs.isRAM(row.bundle) { item["mem"] = true }
            items.append(item)
        }
        return items
    }

    @MainActor
    private static func pairingItems() -> [[String: Any]] {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // Only records: the scratch files a pairing run keeps beside them (`pair_host_alt_irk`) are not pairings.
        return SideloaderClient.orderedPairingNames(names).map { name in
            let url = directory.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return ["name": name,
                    "meta": ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file),
                    "export_pairing": name]
        }
    }

    /// Resolves the bundle id the catalog page passes to its install action.
    @MainActor
    private static func catalogEntry(for bundle: String) async -> CatalogEntry? {
        if let cached = CatalogStore.shared.entry(forBundle: bundle) { return cached }
        let loaded = await CatalogStore.shared.load()
        return loaded.apps.first { $0.bundleID == bundle } ?? CatalogStore.shared.entry(forBundle: bundle)
    }

    private static func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// A day, as the page's rows show it: `2026-12-23`.
    static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// The answer to what Apple is waiting for, in the shape the Rust side reads.
    static func appleAnswer(path: String, body: [String: Any]) -> String {
        let code = ((body["code"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch path {
        case "/miniapp-api/2fa":
            return "code:\(code)"
        case "/miniapp-api/revoke":
            let choice = ((body["choice"] as? String) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)
            guard choice != "0", choice != "" else { return "abort" }
            // The page confirms with 1: the first certificate the sign-in offered is the one revoked.
            let pending = SideBotApple.pending()
            if let serial = pending?.options.first(where: { $0.value.hasPrefix("revoke:") })?.value {
                return serial
            }
            return "revoke:\(choice)"
        default:
            let choice = ((body["choice"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if choice == "CODE" { return "code:\(code)" }
            return choice.isEmpty ? "abort" : choice
        }
    }

    // MARK: Screen tools (agent.html, the terminal tab)

    /// `tool_tapd` and the `tool_*` family: every branch is a real answer about this build. A screenshot is real
    /// (SBAAgent's screen when it is loaded, otherwise SideBot's own window through the public API), a tap is
    /// forwarded to SBAAgent, and what cannot work says why — never “only on an external SideBot server”.
    @MainActor
    private static func performTool(action: String, body: [String: Any], model: SideBotModel) async -> [String: Any] {
        let sub = string(body, "sub").lowercased()

        switch action {
        case "tool_screenshot":
            return await toolScreenshot()
        case "tool_tap":
            return await toolTap(x: LocalAgent.double(body["x"]), y: LocalAgent.double(body["y"]))
        case "tool_swipe":
            return await toolSwipe(x1: LocalAgent.double(body["x1"] ?? body["x"]), y1: LocalAgent.double(body["y1"] ?? body["y"]),
                                  x2: LocalAgent.double(body["x2"]), y2: LocalAgent.double(body["y2"]),
                                  ms: LocalAgent.double(body["ms"] ?? body["duration"]))
        case "tool_home":
            return await toolHome(model: model)
        case "tool_text":
            return await toolText(string(body, "text"))
        case "tool_tapd_ai":
            return await toolTapdAI(sub: sub, body: body)
        case "tool_agent_run":
            // The same path the Autoclicker's «Запустити агента» takes: one step from a model that can see the screen.
            return await agentStep(body)
        default:
            break
        }

        // tool_tapd
        switch sub {
        case "", "check", "status":
            return await toolTapdStatus()
        case "shot", "screenshot":
            return await toolScreenshot()
        case "tap":
            return await toolTap(x: LocalAgent.double(body["x"]), y: LocalAgent.double(body["y"]))
        case "drag":
            return await toolSwipe(x1: LocalAgent.double(body["x1"]), y1: LocalAgent.double(body["y1"]),
                                  x2: LocalAgent.double(body["x2"]), y2: LocalAgent.double(body["y2"]),
                                  ms: LocalAgent.double(body["ms"]))
        case "button":
            return await toolButton(name: string(body, "name"))
        case "type":
            return await toolText(string(body, "text"))
        case "home":
            return await toolHome(model: model)
        case "play", "run":
            return await toolPlay(body: body)
        case "play_status":
            return ["ok": true, "running": LocalAgent.isPlaying, "ok_all": LocalAgent.playAllOK,
                    "text": LocalAgent.playText]
        case "stop":
            LocalAgent.stopPlay()
            return ["ok": true, "text": L10n.t("Сценарій зупинено.", "The scenario is stopped.")]
        case "ddi":
            return ["ok": false,
                    "text": L10n.t("Developer Disk Image з SideBot.ipa не монтується: DDI ставить хост із кабелем. Для тапів у застосунку є SBAAgent на 127.0.0.1:\(LocalAgent.port).",
                                   "A Developer Disk Image cannot be mounted from SideBot.ipa: a cabled host does that. Taps inside an app go through SBAAgent on 127.0.0.1:\(LocalAgent.port).")]
        default:
            return ["ok": false, "text": L10n.t("Невідомий крок tapd «\(sub)».", "Unknown tapd step “\(sub)”.")]
        }
    }

    /// What the Автоклікер page can really do here: SBAAgent, the phone link (pair-verify with the pairing file) and
    /// the honest limit of an app with no debugger.
    @MainActor
    private static func toolTapdStatus() async -> [String: Any] {
        var lines: [String] = []
        let agent = await LocalAgent.status()
        lines.append(agent.text)
        if SideloaderClient.isReal {
            if SideloaderClient.pairingFile == nil {
                lines.append(L10n.t("iPhone: файлу парування немає — зв'язок не перевіряється.",
                                    "iPhone: there is no pairing file — the link is not checked."))
            } else {
                let found = await Task.detached(priority: .userInitiated) { SideloaderClient.checkFirst() }.value
                switch found {
                case .success(let answer):
                    lines.append(L10n.t("iPhone: \(answer.endpoint) · \(answer.identity.name), iOS \(answer.identity.ios)",
                                        "iPhone: \(answer.endpoint) · \(answer.identity.name), iOS \(answer.identity.ios)"))
                case .failure(let failure):
                    lines.append(L10n.t("iPhone: без відповіді — \(SideloaderClient.oneLine(failure.message))",
                                        "iPhone: no answer — \(SideloaderClient.oneLine(failure.message))"))
                }
            }
        } else {
            lines.append(L10n.t("sideloader: у цій збірці заглушка.", "sideloader: a stub in this build."))
        }
        lines.append(agent.ok
            ? L10n.t("Екран і тапи: через SBAAgent (127.0.0.1:\(LocalAgent.port)).",
                     "Screen and taps: through SBAAgent (127.0.0.1:\(LocalAgent.port)).")
            : L10n.t("Екран: знімок самого SideBot (публічний API). Тапи по інших застосунках без SBAAgent неможливі.",
                     "Screen: a shot of SideBot itself (public API). Taps in other apps need SBAAgent."))
        return ["ok": agent.ok, "text": lines.joined(separator: "\n")]
    }

    private static let noAgentTouch = L10n.t("Тап не надіслано: SBAAgent на 127.0.0.1:\(LocalAgent.port) не запущено, а iOS не дає застосунку синтезувати дотики в інший застосунок. Завантажте SBAAgent у потрібний застосунок або керуйте пристроєм через сервер SideBot.",
                                              "The tap was not sent: SBAAgent on 127.0.0.1:\(LocalAgent.port) is not running, and iOS does not let an app synthesize touches into another app. Load SBAAgent into that app, or drive the device through a SideBot server.")

    @MainActor
    private static func toolScreenshot() async -> [String: Any] {
        let stamp = Int(Date().timeIntervalSince1970)
        if let data = await LocalAgent.screenshot(), !data.isEmpty {
            LocalAgent.cacheScreenshot(data)
            return ["ok": true, "image": "/agent-shot.png?ts=\(stamp)",
                    "text": L10n.t("Екран від SBAAgent · 127.0.0.1:\(LocalAgent.port)",
                                   "Screen from SBAAgent · 127.0.0.1:\(LocalAgent.port)")]
        }
        if let data = LocalAgent.windowScreenshot(), !data.isEmpty {
            LocalAgent.cacheScreenshot(data)
            return ["ok": true, "image": "/agent-shot.png?ts=\(stamp)",
                    "text": L10n.t("SBAAgent не запущено: це екран самого SideBot.",
                                   "SBAAgent is not running: this is SideBot's own screen.")]
        }
        return ["ok": false, "text": L10n.t("Не вдалося зняти екран.", "Could not take the screen.")]
    }

    @MainActor
    private static func toolTap(x: Double?, y: Double?) async -> [String: Any] {
        guard let x, let y else {
            return ["ok": false, "text": L10n.t("Потрібні x і y у відсотках екрана.", "x and y in percent of the screen are required.")]
        }
        if let reply = await LocalAgent.post("/tap", ["x": LocalAgent.fraction(x), "y": LocalAgent.fraction(y)]) {
            return ["ok": reply.ok, "text": reply.text]
        }
        return ["ok": false, "text": noAgentTouch]
    }

    @MainActor
    private static func toolSwipe(x1: Double?, y1: Double?, x2: Double?, y2: Double?, ms: Double?) async -> [String: Any] {
        guard let x1, let y1, let x2, let y2 else {
            return ["ok": false, "text": L10n.t("Потрібні x1, y1, x2, y2 у відсотках екрана.",
                                                "x1, y1, x2 and y2 in percent of the screen are required.")]
        }
        let payload: [String: Any] = ["x1": LocalAgent.fraction(x1), "y1": LocalAgent.fraction(y1),
                                      "x2": LocalAgent.fraction(x2), "y2": LocalAgent.fraction(y2),
                                      "duration": max(0.05, (ms ?? 400) / 1000)]
        if let reply = await LocalAgent.post("/swipe", payload) {
            return ["ok": reply.ok, "text": reply.text]
        }
        return ["ok": false, "text": noAgentTouch]
    }

    @MainActor
    private static func toolButton(name: String) async -> [String: Any] {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else {
            return ["ok": false, "text": L10n.t("Назва кнопки порожня.", "The button name is empty.")]
        }
        if let reply = await LocalAgent.post("/button", ["name": key]) {
            return ["ok": reply.ok, "text": reply.text]
        }
        return ["ok": false, "text": noAgentTouch]
    }

    @MainActor
    private static func toolText(_ text: String) async -> [String: Any] {
        guard !text.isEmpty else {
            return ["ok": false, "text": L10n.t("Текст порожній.", "The text is empty.")]
        }
        if let reply = await LocalAgent.post("/type", ["text": text, "enter": true]) {
            return ["ok": reply.ok, "text": reply.text]
        }
        // No agent: the clipboard is the one thing that crosses into another app without a debugger.
        UIPasteboard.general.string = text
        return ["ok": false,
                "text": L10n.t("Текст у буфері обміну. SBAAgent не запущено, а друкувати в іншому застосунку SideBot не може.",
                               "The text is on the clipboard. SBAAgent is not running, and SideBot cannot type into another app.")]
    }

    @MainActor
    private static func toolHome(model: SideBotModel) async -> [String: Any] {
        if let reply = await LocalAgent.post("/button", ["name": "home"]) {
            return ["ok": reply.ok, "text": reply.text]
        }
        if model.launchedApp != nil {
            model.launchedApp = nil
            return ["ok": true, "text": L10n.t("Гостьовий додаток закрито — SideBot на екрані.",
                                               "The guest app is closed — SideBot is on screen.")]
        }
        return ["ok": false,
                "text": L10n.t("Кнопку Home на iPhone з SideBot.ipa не натиснути; у контейнері ця дія закриває гостьовий додаток.",
                               "The iPhone's Home button cannot be pressed from SideBot.ipa; inside the container this closes the guest app.")]
    }

    @MainActor
    private static func toolLaunchApp(bundle: String, model: SideBotModel, jit: Bool = false) async -> [String: Any] {
        let needle = bundle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return ["ok": false, "text": L10n.t("Не вказано bundle або схему.", "No bundle or scheme given.")]
        }
        if let app = model.installed.first(where: {
            $0.bundleID.caseInsensitiveCompare(needle) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            if let error = await model.launch(argument: app.bundleID, jit: jit) {
                return ["ok": false, "text": error]
            }
            if jit {
                return ["ok": true, "text": L10n.t("Запускаю \(app.displayName) у контейнері з JIT.",
                                                   "Launching \(app.displayName) in the container with JIT.",
                                                   ru: "Запускаю \(app.displayName) в контейнере с JIT.",
                                                   de: "Starte \(app.displayName) im Container mit JIT.")]
            }
            return ["ok": true, "text": L10n.t("Запускаю \(app.displayName) у контейнері.",
                                               "Launching \(app.displayName) in the container.")]
        }
        let raw = needle.contains("://") ? needle : "\(needle)://"
        if let url = URL(string: raw), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            return ["ok": true, "text": L10n.t("Відкриваю \(needle).", "Opening \(needle).")]
        }
        return ["ok": false,
                "text": L10n.t("«\(needle)» немає ні в контейнері, ні серед схем на цьому iPhone.",
                               "“\(needle)” is neither in the container nor an installed URL scheme on this iPhone.")]
    }

    @MainActor
    private static func toolPlay(body: [String: Any]) async -> [String: Any] {
        let raw = (body["steps"] as? [[String: Any]]) ?? []
        guard !raw.isEmpty else {
            return ["ok": false, "text": L10n.t("Сценарій без кроків.", "The scenario has no steps.")]
        }
        let agent = await LocalAgent.status()
        guard agent.ok else {
            return ["ok": false, "text": noAgentTouch + "\n" + agent.text]
        }
        let interval = LocalAgent.double(body["interval_ms"]).map { $0 / 1000 } ?? 0.5
        LocalAgent.play(steps: raw, interval: interval)
        return ["ok": true, "running": true,
                "text": L10n.t("Виконую \(raw.count) крок(ів) через SBAAgent.", "Playing \(raw.count) step(s) through SBAAgent.")]
    }

    @MainActor
    private static func toolTapdAI(sub: String, body: [String: Any]) async -> [String: Any] {
        switch sub {
        case "status":
            let agent = await LocalAgent.status()
            let played = LocalAgent.playText
            let running = agentRunRunning || LocalAgent.isPlaying
            // The background `run` loop keeps its own step log; a bare `step`/play still answers from what
            // SBAAgent reports.
            var lines: [String] = []
            if agentRunRunning || !agentRunLog.isEmpty { lines.append(agentRunLog.joined(separator: "\n")) }
            if !played.isEmpty { lines.append(played) }
            if lines.isEmpty { lines.append(agent.text) }
            return ["ok": true, "running": running, "text": lines.joined(separator: "\n")]
        case "get_cfg":
            // The Autoclicker page's key/model fields read these: the cloud model, its endpoint and
            // whether a key is in the Keychain (AIStore is the same store the native AI tab writes).
            let store = AIStore.shared
            let base = store.cloudBase
            let isLocalServer = base.contains("127.0.0.1") || base.contains("localhost") || base.contains("10.")
            return ["ok": true, "record": WebSettings.bool("tapd_record"),
                    "has_key": !store.cloudKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "api_url": base, "model": store.cloudModel, "local": isLocalServer, "text": ""]
        case "save_cfg":
            if let record = body["record"] as? Bool { WebSettings.set("tapd_record", record) }
            let store = AIStore.shared
            var changed = false
            if flag(body, "clear_key") { store.cloudKey = ""; changed = true }
            if let key = body["api_key"] as? String {
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { store.cloudKey = trimmed; changed = true }
            }
            // A local model (Ollama / LM Studio) is sent per run, so it must not overwrite the cloud preset.
            let localRequest = flag(body, "local")
            if !localRequest, let model = body["model"] as? String,
               !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.cloudModel = model.trimmingCharacters(in: .whitespacesAndNewlines); changed = true
            }
            if !localRequest, let url = body["api_url"] as? String,
               !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.cloudBase = url.trimmingCharacters(in: .whitespacesAndNewlines); changed = true
            }
            if changed { store.saveCloudSettings() }
            return ["ok": true, "has_key": !store.cloudKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "text": L10n.t("Збережено.", "Saved.")]
        case "rec_clear":
            return ["ok": true, "text": L10n.t("Записи очищено.", "Records cleared.")]
        case "stop":
            stopAgentRun()
            LocalAgent.stopPlay()
            return ["ok": true, "running": false, "text": L10n.t("Зупинено.", "Stopped.", ru: "Остановлено.", de: "Gestoppt.")]
        case "run", "step":
            // A ready-made step list is still replayed as before; a goal runs the multi-step loop (`run`) or one
            // confirmed step (`step`).
            if let steps = body["steps"] as? [[String: Any]], !steps.isEmpty { return await toolPlay(body: body) }
            if sub == "run" { return await startAgentRun(body) }
            return await agentStep(body)
        case "mcp_test", "mcp_start":
            // A URL that is not this app's own server is another MCP server the page lists: probe it instead of
            // answering about SideBot's.
            if let target = mcpTarget(body), !isOwnMCPEndpoint(target.url) {
                let probe = await MCPServer.probe(url: target.url, token: target.token)
                let server: [String: Any] = ["name": target.name, "url": target.url, "ok": probe.ok,
                                             "tools": probe.tools, "names": probe.names, "error": probe.error]
                return ["ok": probe.ok, "servers": [server], "tools": probe.tools, "names": probe.names,
                        "text": probe.ok
                            ? L10n.t("MCP \(target.url): \(probe.tools) інструментів.", "\(target.url): \(probe.tools) tools.")
                            : L10n.t("MCP \(target.url) не відповів: \(probe.error)", "\(target.url) did not answer: \(probe.error)")]
            }
            MCPServer.shared.enabled = true
            MCPServer.shared.autoStart()
            return mcpReply(started: true)
        case "mcp_stop":
            MCPServer.shared.stop()
            return ["ok": true, "running": false,
                    "text": L10n.t("MCP-сервер зупинено.", "The MCP server is stopped.")]
        default:
            return ["ok": false, "text": L10n.t("Невідомий крок AI-агента «\(sub)».", "Unknown AI agent step “\(sub)”.")]
        }
    }

    /// The server a `mcp_test` / `mcp_start` call is about: a name, a URL and an optional token, from either
    /// `servers: [{…}]`, `servers: ["url"]` or a bare `url`.
    private static func mcpTarget(_ body: [String: Any]) -> (name: String, url: String, token: String)? {
        if let rows = body["servers"] as? [[String: Any]], let first = rows.first,
           let url = first["url"] as? String, !url.isEmpty {
            return ((first["name"] as? String) ?? "MCP", url, (first["token"] as? String) ?? "")
        }
        if let rows = body["servers"] as? [String], let first = rows.first, !first.isEmpty {
            return ("MCP", first, "")
        }
        let url = string(body, "url")
        return url.isEmpty ? nil : ("MCP", url, string(body, "token"))
    }

    /// Whether a URL is this app's own MCP server, over loopback or the phone's Wi-Fi address.
    private static func isOwnMCPEndpoint(_ url: String) -> Bool {
        guard url.contains(":8787") else { return false }
        if url.contains("127.0.0.1") || url.contains("localhost") { return true }
        return url == MCPServer.lanEndpoint
    }

    /// The MCP half of the Autoclicker screen: the server is SideBot's own, so it is started, stopped and reported
    /// here instead of being described as a separate package.
    @MainActor
    private static func mcpReply(started: Bool) -> [String: Any] {
        let mcp = MCPServer.shared
        let lan = MCPServer.lanEndpoint
        var text: [String] = []
        if !mcp.enabled {
            text.append(L10n.t("MCP вимкнено в налаштуваннях.", "MCP is off in Settings."))
        } else if mcp.running {
            text.append(L10n.t("MCP слухає на всіх інтерфейсах: \(MCPServer.endpoint)",
                               "MCP listens on every interface: \(MCPServer.endpoint)"))
            if let lan { text.append(L10n.t("З іншого пристрою: \(lan)", "From another device: \(lan)")) }
            text.append(L10n.t("\(MCPServer.toolCount) інструментів: додатки, контейнер, ROM-профілі, сертифікат, файли, Пульт.",
                               "\(MCPServer.toolCount) tools: apps, the container, ROM profiles, the certificate, files, the remote."))
        } else {
            text.append(L10n.t("MCP не слухає: \(mcp.lastError ?? "порт 8787 зайнятий або listener не піднявся")",
                               "MCP is not listening: \(mcp.lastError ?? "port 8787 is taken or the listener did not start")"))
        }
        // Both shapes: the page's own MCP row reads `servers[0]` (name, ok, tools, names), the rest of the reply is
        // for a client that just wants the endpoint.
        let server: [String: Any] = ["name": "SideBot", "url": MCPServer.endpoint, "ok": mcp.running,
                                     "tools": MCPServer.toolCount, "names": MCPServer.toolNames]
        return ["ok": mcp.running, "running": mcp.running, "endpoint": MCPServer.endpoint,
                "lan_endpoint": lan ?? "", "tools": MCPServer.toolCount, "names": MCPServer.toolNames,
                "started": started, "servers": [server],
                "text": text.joined(separator: "\n")]
    }

    /// What one vision step needs: the goal and the model endpoint/key already resolved from the request or the
    /// AI tab's stored settings.
    private struct AgentContext {
        let goal: String
        let base: String
        let model: String
        let key: String
    }

    /// Either the context for a vision step or the reply that says what is missing.
    private enum AgentContextResult {
        case success(AgentContext)
        case failure([String: Any])
    }

    /// Resolves the goal and the model settings, or the reply that says what is missing.
    @MainActor
    private static func agentContext(_ body: [String: Any]) async -> AgentContextResult {
        let goal = string(body, "goal").isEmpty
            ? (string(body, "text").isEmpty ? string(body, "command") : string(body, "text"))
            : string(body, "goal")
        let agent = await LocalAgent.status()
        // What the caller stated wins (the Autoclicker page keeps its own provider choice and can point at a local
        // OpenAI-compatible server); otherwise the provider the AI tab is set to, with its key from the Keychain.
        let store = AIStore.shared
        let statedKey = string(body, "api_key")
        let statedModel = string(body, "model")
        let statedBase = string(body, "api_url")
        let key = statedKey.isEmpty ? store.cloudKey : statedKey
        let model = statedModel.isEmpty ? store.cloudModel : statedModel
        let base = statedBase.isEmpty ? store.cloudBase : statedBase
        guard agent.ok else {
            return .failure(["ok": false, "running": false,
                    "text": noAgentTouch + "\n" + agent.text + "\n"
                        + L10n.t("Пульт і агент працюють через SBAAgent: відкрийте його (вкладка «Контейнер» → «Пульт») і повторіть.",
                                 "The remote and the agent work through SBAAgent: open it (Container tab → Пульт) and try again.")])
        }
        guard !goal.isEmpty else {
            return .failure(["ok": false, "running": false,
                    "text": L10n.t("Немає мети: передайте goal (що зробити) або steps (готові кроки Пульта).",
                                   "No goal: pass goal (what to do) or steps (ready-made remote steps).")])
        }
        // A model on this machine (Ollama, LM Studio) needs no key; a cloud one does.
        let isLocalServer = base.contains("127.0.0.1") || base.contains("localhost") || base.contains("10.")
        guard !model.isEmpty, !base.isEmpty, (!key.isEmpty || isLocalServer) else {
            return .failure(["ok": false, "running": false,
                    "text": L10n.t("Агент бачить екран через модель, яка розуміє знімки: у вкладці AI (або в «API-ключ» цієї сторінки) виберіть провайдера й вставте ключ — Gemini, GPT-4.1 mini або Claude. Без ключа кроки Пульта і сценарії виконуються, а «подивись і зроби» — ні.",
                                   "The agent sees the screen through a model that understands pictures: pick a provider and paste a key in the AI tab (or in this page's «API key») — Gemini, GPT-4.1 mini or Claude. Without a key the remote's steps and scenarios run, but “look and do” cannot.")])
        }
        return .success(AgentContext(goal: goal, base: base, model: model, key: key.isEmpty ? "local" : key))
    }

    /// `step` of the Autoclicker's AI agent: with `steps` in the body it is the remote itself (the steps run through
    /// SBAAgent); with a `goal` it takes one screenshot, asks a vision model for the next step, plays it through
    /// SBAAgent and waits until the tap has been played, so the next call sees the screen after the action.
    @MainActor
    private static func agentStep(_ body: [String: Any]) async -> [String: Any] {
        let steps = (body["steps"] as? [[String: Any]]) ?? []
        if !steps.isEmpty {
            return await toolPlay(body: body)
        }
        let context: AgentContext
        switch await agentContext(body) {
        case .success(let value): context = value
        case .failure(let reply): return reply
        }
        guard let shot = await LocalAgent.screenshot() else {
            return ["ok": false, "running": false,
                    "text": L10n.t("SBAAgent не дав знімок екрана.", "SBAAgent gave no screenshot.")]
        }
        do {
            let step = try await AIAgent.visionStep(baseURL: context.base, model: context.model,
                                                    apiKey: context.key, screenshot: shot, goal: context.goal)
            if (step["done"] as? Bool) == true {
                let text = (step["text"] as? String) ?? ""
                return ["ok": true, "running": false, "done": true,
                        "text": L10n.t("Готово: \(text)", "Done: \(text)")]
            }
            var runnable = step
            if let button = step["button"] as? String {
                runnable = ["button": button]
            }
            guard runnable["x"] != nil || runnable["button"] != nil || runnable["text"] != nil
                    || runnable["x1"] != nil else {
                return ["ok": false, "running": false,
                        "text": L10n.t("Модель не дала виконуваного кроку: \(step)", "The model gave no runnable step: \(step)")]
            }
            LocalAgent.play(steps: [runnable], interval: 0.4)
            _ = await waitForPlayFinish(timeout: 12)
            return ["ok": true, "running": true, "step": runnable,
                    "text": L10n.t("Крок: \(describeStep(runnable))", "Step: \(describeStep(runnable))",
                                   ru: "Шаг: \(describeStep(runnable))", de: "Schritt: \(describeStep(runnable))")]
        } catch {
            return ["ok": false, "running": false, "text": error.localizedDescription]
        }
    }

    // MARK: Multi-step agent run (tool_tapd_ai run)

    @MainActor private static var agentRunTask: Task<Void, Never>?
    @MainActor private static var agentRunRunning = false
    @MainActor private static var agentRunStop = false
    @MainActor private static var agentRunGeneration = 0
    @MainActor private static var agentRunLog: [String] = []

    /// `run` of the Autoclicker's AI agent — the same shape as Minis: the request returns at once with "started",
    /// and a background loop takes a screenshot, asks the vision model for one step, plays it through SBAAgent,
    /// waits for it to land and repeats up to `steps` times (`0` = until the model says done). The page polls
    /// `status`, which reports `running` and the step log, and `stop` ends the loop.
    @MainActor
    private static func startAgentRun(_ body: [String: Any]) async -> [String: Any] {
        if agentRunRunning {
            return ["ok": true, "running": true,
                    "text": L10n.t("⏳ AI-Агент уже працює…", "⏳ The AI agent is already running…",
                                   ru: "⏳ AI-Агент уже работает…", de: "⏳ Der KI-Agent läuft bereits…")]
        }
        let context: AgentContext
        switch await agentContext(body) {
        case .success(let value): context = value
        case .failure(let reply): return reply
        }
        let given = Int(string(body, "steps")) ?? 20
        let limit = max(0, min(given, 200))
        agentRunGeneration += 1
        let generation = agentRunGeneration
        agentRunStop = false
        agentRunRunning = true
        agentRunLog = []
        let summary = limit == 0
            ? L10n.t("🤖 AI-Агент запущений (без обмеження кроків)", "🤖 AI agent started (no step limit)",
                     ru: "🤖 AI-Агент запущен (без ограничения шагов)", de: "🤖 KI-Agent gestartet (ohne Schrittlimit)")
            : L10n.t("🤖 AI-Агент запущений (до \(limit) кроків)", "🤖 AI agent started (up to \(limit) steps)",
                     ru: "🤖 AI-Агент запущен (до \(limit) шагов)", de: "🤖 KI-Agent gestartet (bis \(limit) Schritte)")
        SideBotDiagLog.log("agent run: started, limit \(limit)")
        agentRunTask = Task { @MainActor in
            var log: [String] = []
            var stepNo = 0
            var errorStreak = 0
            while agentRunGeneration == generation, !agentRunStop, limit == 0 || stepNo < limit {
                stepNo += 1
                let outcome = await agentRunStep(context: context, stepNo: stepNo)
                log.append(outcome.line)
                if log.count > 20 { log.removeFirst(log.count - 20) }
                agentRunLog = log
                if outcome.done { break }
                if outcome.failed {
                    errorStreak += 1
                    if errorStreak >= 3 { break }
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    continue
                }
                errorStreak = 0
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            guard agentRunGeneration == generation else { return }
            if agentRunStop {
                log.append(L10n.t("⏹ Зупинено", "⏹ Stopped", ru: "⏹ Остановлено", de: "⏹ Gestoppt"))
            } else if limit > 0, stepNo >= limit {
                // The step cap is reached: say so instead of pretending the goal was met.
                log.append(L10n.t("⏹ Досягнуто ліміт кроків: \(limit)", "⏹ Step limit reached: \(limit)",
                                  ru: "⏹ Достигнут лимит шагов: \(limit)", de: "⏹ Schrittlimit erreicht: \(limit)"))
            }
            agentRunLog = log
            agentRunRunning = false
            agentRunTask = nil
            SideBotDiagLog.log("agent run: finished after \(stepNo) step(s)")
        }
        return ["ok": true, "running": true, "text": summary]
    }

    @MainActor
    private static func stopAgentRun() {
        agentRunStop = true
        agentRunGeneration += 1
        agentRunTask?.cancel()
        agentRunTask = nil
        agentRunRunning = false
    }

    /// One iteration of the `run` loop: screenshot → model step → play → wait. Never throws: a failure becomes the
    /// line the page shows, and three failures in a row end the run.
    private struct AgentStepOutcome {
        let line: String
        let done: Bool
        let failed: Bool
    }

    @MainActor
    private static func agentRunStep(context: AgentContext, stepNo: Int) async -> AgentStepOutcome {
        guard let shot = await LocalAgent.screenshot() else {
            return AgentStepOutcome(line: L10n.t("❌ Крок \(stepNo): SBAAgent не дав знімок екрана.",
                                                  "❌ Step \(stepNo): SBAAgent gave no screenshot.",
                                                  ru: "❌ Шаг \(stepNo): SBAAgent не дал снимок экрана.",
                                                  de: "❌ Schritt \(stepNo): SBAAgent gab keinen Screenshot."),
                                    done: false, failed: true)
        }
        do {
            let step = try await AIAgent.visionStep(baseURL: context.base, model: context.model,
                                                    apiKey: context.key, screenshot: shot, goal: context.goal)
            if (step["done"] as? Bool) == true {
                let text = ((step["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let line = text.isEmpty
                    ? L10n.t("✅ Крок \(stepNo): готово", "✅ Step \(stepNo): done",
                             ru: "✅ Шаг \(stepNo): готово", de: "✅ Schritt \(stepNo): fertig")
                    : L10n.t("✅ Крок \(stepNo): готово — \(text)", "✅ Step \(stepNo): done — \(text)",
                             ru: "✅ Шаг \(stepNo): готово — \(text)", de: "✅ Schritt \(stepNo): fertig — \(text)")
                return AgentStepOutcome(line: line, done: true, failed: false)
            }
            var runnable = step
            if let button = step["button"] as? String { runnable = ["button": button] }
            guard runnable["x"] != nil || runnable["button"] != nil || runnable["text"] != nil
                    || runnable["x1"] != nil else {
                return AgentStepOutcome(line: L10n.t("❌ Крок \(stepNo): модель не дала виконуваного кроку — \(step)",
                                                      "❌ Step \(stepNo): the model gave no runnable step — \(step)",
                                                      ru: "❌ Шаг \(stepNo): модель не дала выполнимого шага — \(step)",
                                                      de: "❌ Schritt \(stepNo): das Modell gab keinen ausführbaren Schritt — \(step)"),
                                        done: false, failed: true)
            }
            LocalAgent.play(steps: [runnable], interval: 0.4)
            _ = await waitForPlayFinish(timeout: 12)
            let line = L10n.t("🤖 Крок \(stepNo): \(describeStep(runnable))",
                              "🤖 Step \(stepNo): \(describeStep(runnable))",
                              ru: "🤖 Шаг \(stepNo): \(describeStep(runnable))",
                              de: "🤖 Schritt \(stepNo): \(describeStep(runnable))")
            return AgentStepOutcome(line: line, done: false, failed: false)
        } catch {
            return AgentStepOutcome(line: L10n.t("❌ Крок \(stepNo): \(error.localizedDescription)",
                                                  "❌ Step \(stepNo): \(error.localizedDescription)",
                                                  ru: "❌ Шаг \(stepNo): \(error.localizedDescription)",
                                                  de: "❌ Schritt \(stepNo): \(error.localizedDescription)"),
                                    done: false, failed: true)
        }
    }

    /// The action of one step as the log line names it; taps keep the page's `Tap (x%, y%)` shape so its pin
    /// parser keeps placing the marker.
    private static func describeStep(_ step: [String: Any]) -> String {
        if let x = LocalAgent.double(step["x"]), let y = LocalAgent.double(step["y"]) {
            return String(format: "Tap (%.1f%%, %.1f%%)", x, y)
        }
        if let x1 = LocalAgent.double(step["x1"]), let y1 = LocalAgent.double(step["y1"]),
           let x2 = LocalAgent.double(step["x2"]), let y2 = LocalAgent.double(step["y2"]) {
            return String(format: "Swipe (%.1f%%, %.1f%%) → (%.1f%%, %.1f%%)", x1, y1, x2, y2)
        }
        if let name = step["button"] as? String { return "button \(name)" }
        if let text = step["text"] as? String { return "text «\(text.prefix(24))»" }
        return "\(step)"
    }

    /// Waits for `LocalAgent.play` to finish the queued step (its 0.4 s pause included) so the next screenshot is
    /// taken after the action has landed. Returns false when the timeout ran out first.
    private static func waitForPlayFinish(timeout: TimeInterval = 12) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while LocalAgent.isPlaying, Date() < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return !LocalAgent.isPlaying
    }

    // MARK: iPhone tools of the terminal tab

    /// `tool_diag`, `tool_location`, `tool_devmode`, `tool_syslog`, `tool_crashes` — the terminal tab's «Інструменти
    /// iPhone» card. What this app can answer for real it does: `tool_diag` is the one-tap `SideBotDiag` report
    /// (checks, log and the live battery level) and `tool_syslog` is `SideBotDiagLog`. The rest needs a host-side
    /// `sideloader` command over a tunnel (`diag`, `location`, `devmode`, `syslog`, `crashes`) that the in-process
    /// sideloader of this build does not carry, so those say so in four languages instead of inventing data.
    @MainActor
    private static func deviceTool(action: String, body: [String: Any]) async -> [String: Any] {
        let sub = string(body, "sub").lowercased()
        switch action {
        case "tool_diag":
            if sub == "reboot" || sub == "shutdown" {
                let what = sub == "reboot"
                    ? L10n.t("перезавантажити iPhone", "reboot the iPhone", ru: "перезагрузить iPhone", de: "das iPhone neu starten")
                    : L10n.t("вимкнути iPhone", "shut the iPhone down", ru: "выключить iPhone", de: "das iPhone ausschalten")
                return ["ok": false,
                        "text": L10n.t("❌ Не вдалося \(what): ребут і вимкнення йдуть через diagnostics_relay з хоста по тунелю — у SideBot.ipa цього каналу немає. Перезавантаж iPhone кнопками, а тут доступна діагностика (Перевірити).",
                                       "❌ Could not \(what): reboot and shutdown go through diagnostics_relay from a host over a tunnel — SideBot.ipa has no such channel. Reboot the iPhone with the buttons; here the diagnostics (Check) are available.",
                                       ru: "❌ Не удалось \(what): перезагрузка и выключение идут через diagnostics_relay с хоста по туннелю — в SideBot.ipa такого канала нет. Перезагрузи iPhone кнопками, а здесь доступна диагностика (Проверить).",
                                       de: "❌ \(what) war nicht möglich: Neustart und Ausschalten laufen über diagnostics_relay von einem Host über einen Tunnel — SideBot.ipa hat diesen Kanal nicht. Starte das iPhone mit den Tasten neu; hier ist die Diagnose (Prüfen) verfügbar.")]
            }
            let direct = await AppleIDJobs.blocking { DirectLockdownProbe.probe() }
            var report = SideBotDiag.report(direct: direct)
            if let battery = batteryLine(), let existing = report["report"] as? String {
                report["report"] = battery + "\n" + existing
            }
            report["ok"] = true
            report["text"] = (report["report"] as? String) ?? ""
            SideBotDiagLog.log("tool_diag: \(report["summary"] as? String ?? "report")")
            return report
        case "tool_location":
            let hint = L10n.t("Підміну GPS для всього iPhone робить `sideloader location` з хоста по RSD-тунелю, а вбудований sideloader цієї збірки такої команди не має. Окремим додаткам у контейнері геолокацію можна задати в Налаштуваннях додатка → «Геолокація».",
                               "Whole-iPhone GPS simulation is done by `sideloader location` from a host over the RSD tunnel, and this build's in-process sideloader has no such command. For apps in the container, set the location in the app's settings → “Location”.",
                               ru: "Подмену GPS для всего iPhone делает `sideloader location` с хоста по RSD-туннелю, а встроенный sideloader этой сборки такой команды не имеет. Отдельным приложениям в контейнере геолокацию можно задать в Настройках приложения → «Геолокация».",
                               de: "Die GPS-Simulation für das ganze iPhone macht `sideloader location` von einem Host über den RSD-Tunnel, und der eingebaute Sideloader dieses Builds hat diesen Befehl nicht. Für Apps im Container lässt sich der Standort in den App-Einstellungen → „Standort“ setzen.")
            if flag(body, "clear") {
                return ["ok": false,
                        "text": L10n.t("❌ GPS не скинуто: \(hint)", "❌ GPS was not reset: \(hint)",
                                       ru: "❌ GPS не сброшен: \(hint)", de: "❌ GPS wurde nicht zurückgesetzt: \(hint)")]
            }
            guard let lat = LocalAgent.double(body["lat"]), let lon = LocalAgent.double(body["lon"]),
                  (-90...90).contains(lat), (-180...180).contains(lon) else {
                return ["ok": false,
                        "text": L10n.t("Невірні координати: потрібні lat (−90…90) і lon (−180…180).",
                                       "Invalid coordinates: lat (−90…90) and lon (−180…180) are required.",
                                       ru: "Неверные координаты: нужны lat (−90…90) и lon (−180…180).",
                                       de: "Ungültige Koordinaten: lat (−90…90) und lon (−180…180) erforderlich.")]
            }
            let coords = String(format: "%.5f, %.5f", lat, lon)
            return ["ok": false,
                    "text": L10n.t("❌ GPS на \(coords) не задано: \(hint)", "❌ GPS was not set to \(coords): \(hint)",
                                   ru: "❌ GPS на \(coords) не задан: \(hint)", de: "❌ GPS wurde nicht auf \(coords) gesetzt: \(hint)")]
        case "tool_devmode":
            return ["ok": false,
                    "text": L10n.t("❌ SideBot.ipa не може відкрити перемикач Режиму розробника: iOS не дає застосунку таку команду чи посилання в Параметри. Відкрийте вручну: Параметри → Конфіденційність і безпека → Режим розробника. У Minis це робив `sideloader devmode` по тунелю.",
                                   "❌ SideBot.ipa cannot open the Developer Mode toggle: iOS gives an app no command or Settings deep link for it. Open it by hand: Settings → Privacy & Security → Developer Mode. In Minis `sideloader devmode` did it over the tunnel.",
                                   ru: "❌ SideBot.ipa не может открыть переключатель Режима разработчика: iOS не даёт приложению такую команду или ссылку в Настройки. Открой вручную: Настройки → Конфиденциальность и безопасность → Режим разработчика. В Minis это делал `sideloader devmode` по туннелю.",
                                   de: "❌ SideBot.ipa kann den Entwicklermodus-Schalter nicht öffnen: iOS gibt einer App dafür keinen Befehl und keinen Link in die Einstellungen. Öffne ihn von Hand: Einstellungen → Datenschutz & Sicherheit → Entwicklermodus. In Minis machte das `sideloader devmode` über den Tunnel.")]
        case "tool_syslog":
            let lines = SideBotDiagLog.lines
            let shown = min(60, lines.count)
            let header = L10n.t("📜 Журнал SideBot — останні \(shown) з \(lines.count) рядків. Це власний журнал додатка (паринг, sideloader, сервер, помилки), а не системний syslog iPhone: його дає лише `sideloader syslog` з хоста по тунелю.",
                                "📜 SideBot log — last \(shown) of \(lines.count) lines. This is the app's own journal (pairing, sideloader, server, errors), not the iPhone system syslog: that one comes only from a host-side `sideloader syslog` over a tunnel.",
                                ru: "📜 Журнал SideBot — последние \(shown) из \(lines.count) строк. Это собственный журнал приложения (паринг, sideloader, сервер, ошибки), а не системный syslog iPhone: его даёт только `sideloader syslog` с хоста по туннелю.",
                                de: "📜 SideBot-Protokoll — die letzten \(shown) von \(lines.count) Zeilen. Das ist das eigene Journal der App (Pairing, Sideloader, Server, Fehler), nicht der System-Syslog des iPhone: den liefert nur `sideloader syslog` von einem Host über einen Tunnel.")
            let tail = lines.suffix(60).joined(separator: "\n")
            let text = tail.isEmpty
                ? header + "\n" + L10n.t("Журнал поки порожній.", "The journal is empty so far.", ru: "Журнал пока пуст.", de: "Das Protokoll ist noch leer.")
                : header + "\n" + tail
            return ["ok": true, "text": text]
        case "tool_crashes":
            return ["ok": false,
                    "text": L10n.t("❌ Краш-репорти iPhone у SideBot.ipa не прочитати: iOS не пускає застосунок до /var/mobile/Library/Logs/CrashReporter, а вбудований sideloader цієї збірки не має команди `crashes`. Краші видно в Параметри → Конфіденційність і безпека → Аналіз та покращення → Дані аналізу.",
                                   "❌ iPhone crash reports cannot be read from SideBot.ipa: iOS keeps an app out of /var/mobile/Library/Logs/CrashReporter, and this build's in-process sideloader has no `crashes` command. See them in Settings → Privacy & Security → Analytics & Improvements → Analytics Data.",
                                   ru: "❌ Краш-репорты iPhone из SideBot.ipa не прочитать: iOS не пускает приложение в /var/mobile/Library/Logs/CrashReporter, а встроенный sideloader этой сборки не имеет команды `crashes`. Краши видны в Настройки → Конфиденциальность и безопасность → Анализ и улучшения → Данные анализа.",
                                   de: "❌ Crash-Berichte des iPhone lassen sich in SideBot.ipa nicht lesen: iOS lässt eine App nicht an /var/mobile/Library/Logs/CrashReporter heran, und der eingebaute Sideloader dieses Builds hat keinen `crashes`-Befehl. Sie stehen in Einstellungen → Datenschutz & Sicherheit → Analyse & Verbesserungen → Analysedaten.")]
        default:
            return ["ok": false, "text": L10n.t("Невідомий інструмент \(action).", "Unknown tool \(action).",
                                                   ru: "Неизвестный инструмент \(action).", de: "Unbekanntes Werkzeug \(action).")]
        }
    }

    /// The live battery percentage and state from the public `UIDevice` API — the only battery data an app may read;
    /// health, cycle count, temperature and voltage come only from a host-side `sideloader diag`.
    @MainActor
    private static func batteryLine() -> String? {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        guard level >= 0 else { return nil }
        let pct = Int((level * 100).rounded())
        let stateText: String
        switch device.batteryState {
        case .charging: stateText = L10n.t("заряджається", "charging", ru: "заряжается", de: "lädt")
        case .full: stateText = L10n.t("заряджено", "full", ru: "заряжен", de: "voll")
        case .unplugged: stateText = L10n.t("від батареї", "on battery", ru: "от батареи", de: "im Akkubetrieb")
        default: stateText = L10n.t("стан невідомий", "state unknown", ru: "состояние неизвестно", de: "Zustand unbekannt")
        }
        return L10n.t("🔋 Заряд батареї: \(pct)% · \(stateText). Здоров'я, цикли, температуру й напругу iOS застосунку не показує — це дає лише `sideloader diag` з хоста по тунелю.",
                      "🔋 Battery level: \(pct)% · \(stateText). Health, cycles, temperature and voltage are not exposed to an app by iOS — only a host-side `sideloader diag` over a tunnel gives those.",
                      ru: "🔋 Заряд батареи: \(pct)% · \(stateText). Здоровье, циклы, температуру и напряжение iOS приложению не показывает — это даёт только `sideloader diag` с хоста по туннелю.",
                      de: "🔋 Akkustand: \(pct)% · \(stateText). Zustand, Zyklen, Temperatur und Spannung gibt iOS einer App nicht heraus — das liefert nur `sideloader diag` von einem Host über einen Tunnel.")
    }

    private static func provisioningData() -> Data? {
        var candidates: [URL] = []
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") { candidates.append(url) }
        candidates.append(contentsOf: ProvisioningProfile.candidateFiles())
        for url in candidates {
            if let data = try? Data(contentsOf: url) { return data }
        }
        return nil
    }

    /// What the page's commands do here. Every branch is a real action on this app's own state: the container,
    /// the phone's app list, the sources, the certificate, ZSign and the sideloader. A command that needs an Apple
    /// ID session or a desktop-only tool says so plainly instead of answering with a placeholder.
    @MainActor
    static func perform(action: String, body: [String: Any]) async -> [String: Any] {
        let model = SideBotModel.shared
        switch action {
        case "vpn_check", "loopback_probe":
            let probe: LoopbackVPN.ProbeResult = await withCheckedContinuation { continuation in
                LoopbackVPN.probe { continuation.resume(returning: $0) }
            }
            switch probe {
            case .up(let port):
                return ["ok": true, "reachable": true, "host": "10.7.0.1", "port": Int(port), "rsd_ok": true,
                        "text": L10n.t("10.7.0.1:\(port) відповідає", "10.7.0.1:\(port) answers")]
            case .down:
                return ["ok": true, "reachable": false, "host": "10.7.0.1", "rsd_ok": false,
                        "text": L10n.t("10.7.0.1 не відповідає (VPN вимкнено)", "10.7.0.1 does not answer (the VPN is off)")]
            case .unknown:
                return ["ok": true, "reachable": false, "host": "10.7.0.1", "text": "unknown"]
            }

        case "set_loopback":
            let mode = string(body, "mode")
            WebSettings.set("loopback_mode", mode.isEmpty ? "localdev" : mode)
            return stateReply(L10n.t("Режим тунелю: \(mode)", "Tunnel mode: \(mode)"), extra: ["mode": mode])

        case "pairing_delete":
            let fm = FileManager.default
            let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? fm.removeItem(at: file) }
            for name in ["ALTPairingFile.mobiledevicepairing", "ALTPairingFile.mobiledevicepairingrecord"] {
                try? fm.removeItem(at: RuntimePaths.documents.appendingPathComponent(name))
            }
            return stateReply(L10n.t("Файл парування видалено.", "The pairing file was removed."),
                              extra: ["has_pairing": false, "pairing_path": ""])

        case "refresh_all", "sign_all":
            guard CertificateStore.shared.isConfigured else {
                return ["ok": false, "text": GuestLibraryError.noCertificate.errorDescription ?? "no certificate"]
            }
            let job = MiniappJobs.shared.start(kind: "refresh_all",
                                               label: L10n.t("Перепідписую додатки…", "Re-signing the apps…"),
                                               display: L10n.t("Оновлення додатків", "Updating apps")) { report in
                let result = await GuestLibrary.shared.signAll { done, total in
                    let pct = total > 0 ? done * 100 / total : nil
                    report(L10n.t("Підписано \(done) з \(total)…", "Signed \(done) of \(total)…",
                                  ru: "Подписано \(done) из \(total)…", de: "\(done) von \(total) signiert…"), pct)
                }
                SideBotModel.shared.refreshInstalled()
                if result.failures.isEmpty {
                    return (true, L10n.t("Оновлено \(result.signed) додатків.", "Refreshed \(result.signed) app(s).",
                                         ru: "Обновлено приложений: \(result.signed).", de: "\(result.signed) App(s) erneuert."))
                }
                let detail = result.failures.map { "\($0.0): \($0.1)" }.joined(separator: " · ")
                return (false, L10n.t("Оновлено \(result.signed), з помилками \(result.failures.count): \(detail)",
                                      "Refreshed \(result.signed), \(result.failures.count) failed: \(detail)",
                                      ru: "Обновлено \(result.signed), с ошибками \(result.failures.count): \(detail)",
                                      de: "\(result.signed) erneuert, \(result.failures.count) fehlgeschlagen: \(detail)"))
            }
            return ["ok": true, "job": job, "status": "started",
                    "text": L10n.t("Перепідписую додатки…", "Re-signing the apps…")]

        case "refresh", "resign":
            let bundle = string(body, "bundle")
            let guest = model.installed.first(where: { $0.bundleID == bundle || $0.displayName == bundle })
            if guest == nil, !bundle.isEmpty {
                // An app installed on the iPhone from an .ipa is re-signed from that file: iOS does not let one app
                // re-sign another app's installed bundle, but the same `.ipa` in this app's folders can be signed and
                // installed again — which is what a sideloaded app's 7-day expiry needs.
                if let ipa = AppStoreBackend.ipaFile(forBundle: bundle) {
                    let label = L10n.t("Перепідписую \(bundle)…", "Re-signing \(bundle)…",
                                       ru: "Переподписываю \(bundle)…", de: "Signiere \(bundle) neu…")
                    let job = MiniappJobs.shared.start(kind: "refresh", label: label) { report in
                        report(label, 20)
                        let result = await PhoneInstaller.installIPA(fileURL: ipa) { line in report(line, nil) }
                        switch result {
                        case .success(let text): return (true, text)
                        case .failure(let failure): return (false, failure.message)
                        }
                    }
                    return ["ok": true, "job": job, "status": "started", "text": label, "source": "ipa"]
                }
                if let entry = await catalogEntry(for: bundle), let url = URL(string: entry.downloadURL) {
                    return startInstall(url: url, name: entry.name, dest: "phone", kind: "install_program")
                }
                return ["ok": false,
                        "text": L10n.t("«\(bundle)» немає ні в контейнері, ні серед .ipa у Documents. Перепідпис на iPhone іде з файлу: додайте .ipa (Документи → Imports) або посилання в джерелах — далі ZSign, Apple ID і sideloader підпишуть і встановлять його.",
                                       "“\(bundle)” is neither in the container nor among the .ipa files in Documents. Re-signing on the iPhone starts from a file: add the .ipa (Documents → Imports) or a source link, and ZSign, the Apple ID and the sideloader sign and install it.",
                                       ru: "«\(bundle)» нет ни в контейнере, ни среди .ipa в Documents. Переподпись на iPhone идёт из файла: добавьте .ipa (Документы → Imports) или ссылку в источниках — дальше ZSign, Apple ID и sideloader подпишут и установят его.",
                                       de: "„\(bundle)“ ist weder im Container noch unter den .ipa-Dateien in Documents. Die Neusignatur auf dem iPhone beginnt mit einer Datei: die .ipa (Dokumente → Imports) oder einen Quellen-Link hinzufügen — ZSign, Apple ID und der Sideloader signieren und installieren sie.")]
            }
            guard let app = guest else {
                return ["ok": false,
                        "text": L10n.t("Не вказано bundle додатка для перепідпису.",
                                       "No app bundle was given to re-sign.",
                                       ru: "Не указан bundle приложения для переподписи.",
                                       de: "Keine App-Bundle zum Neusignieren angegeben.")]
            }
            guard CertificateStore.shared.isConfigured else {
                return ["ok": false, "text": GuestLibraryError.noCertificate.errorDescription ?? "no certificate"]
            }
            let job = MiniappJobs.shared.start(kind: "refresh", label: L10n.t("Підписую \(app.displayName)…", "Signing \(app.displayName)…")) { report in
                report(L10n.t("Підписую \(app.displayName)…", "Signing \(app.displayName)…"), 40)
                if let error = await GuestLibrary.shared.sign(path: app.appURL.path, force: true) {
                    return (false, error)
                }
                SideBotModel.shared.refreshInstalled()
                return (true, L10n.t("\(app.displayName) перепідписано.", "\(app.displayName) re-signed."))
            }
            return ["ok": true, "job": job, "status": "started", "text": L10n.t("Підписую…", "Signing…")]

        case "reinstall":
            let bundle = string(body, "bundle")
            guard let entry = await catalogEntry(for: bundle), let url = URL(string: entry.downloadURL) else {
                return ["ok": false, "text": L10n.t("У джерелах немає посилання для «\(bundle)».",
                                                    "No source offers a download URL for “\(bundle)”.")]
            }
            let dest = string(body, "dest").isEmpty ? WebSettings.string("installDest", default: "phone") : string(body, "dest")
            if dest == "ota" { return await startOTAInstall(url: url, body: ["bundle": bundle, "url": entry.downloadURL]) }
            return startInstall(url: url, name: entry.name, dest: dest, kind: "install_program")

        case "install":
            let dest = string(body, "dest").isEmpty ? WebSettings.string("installDest", default: "phone") : string(body, "dest")
            if let raw = string(body, "url").isEmpty ? nil : string(body, "url"), let url = URL(string: raw) {
                if dest == "ota" { return await startOTAInstall(url: url, body: body) }
                return startInstall(url: url, name: body["name"] as? String, dest: dest, kind: "install_program")
            }
            // No link: an import followed by the page's install button refers to the file just uploaded.
            if let pending = pendingImport, pending.path.lowercased().hasSuffix(".ipa") {
                SideBotDiagLog.log("install: using last imported file \(pending.name)")
                if dest == "ota" { return await startOTAInstall(url: nil, body: body) }
                return startImportJob(fileURL: URL(fileURLWithPath: pending.path), displayName: pending.name,
                                      dest: dest, ota: false)
            }
            return ["ok": false, "text": L10n.t("Немає посилання на .ipa. Виберіть файл через «+ Імпорт IPA» або вставте URL.",
                                                "No .ipa link was given. Pick a file with “+ Import IPA” or paste a URL.")]

        case "install_url":
            let raw = string(body, "url")
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return ["ok": false, "text": L10n.t("Потрібне посилання http(s) на .ipa або .apk.",
                                                    "An http(s) link to an .ipa or .apk is needed.")]
            }
            if flag(body, "ota") {
                if url.pathExtension.lowercased() == "apk" {
                    return await startAPKDownload(url: url)
                }
                return await startOTAInstall(url: url)
            }
            if url.pathExtension.lowercased() == "apk" {
                return await startAPKDownload(url: url)
            }
            let dest = string(body, "dest").isEmpty ? WebSettings.string("installDest", default: "phone") : string(body, "dest")
            if dest == "ota" { return await startOTAInstall(url: url, body: body) }
            return startInstall(url: url, name: nil, dest: dest, kind: "install_program")

        case "install_program":
            let bundle = string(body, "bundle")
            guard let entry = await catalogEntry(for: bundle), let url = URL(string: entry.downloadURL) else {
                return ["ok": false, "text": L10n.t("Джерела не дали посилання для «\(bundle)».", "The sources gave no download for “\(bundle)”.")]
            }
            let dest = string(body, "dest").isEmpty ? WebSettings.string("installDest", default: "phone") : string(body, "dest")
            if dest == "ota" { return await startOTAInstall(url: url, body: ["bundle": bundle, "url": entry.downloadURL]) }
            return startInstall(url: url, name: entry.name, dest: dest, kind: "install_program")

        case "ota_install":
            return await startOTAInstall(url: nil, body: body)

        case "ota_config":
            let raw = string(body, "reflector").trimmingCharacters(in: .whitespacesAndNewlines)
            // Stored even when empty: "" means the no-VPN install is off, nil would fall back to the built-in default.
            WebSettings.set("ota_reflector", raw)
            return stateReply(raw.isEmpty
                              ? L10n.t("HTTPS-рефлектор прибрано: системне встановлення без VPN вимкнено.",
                                       "HTTPS reflector cleared: no-VPN system installation is off.")
                              : L10n.t("HTTPS-рефлектор: \(raw)", "HTTPS reflector: \(raw)"),
                              extra: ["ota_reflector": raw, "reflector_ok": OTAStore.shared.hasReflector])

        case "ota_list":
            OTAStore.shared.reload()
            let rows = OTAStore.shared.items.map { OTAStore.shared.row(for: $0) }
            return ["ok": true, "items": rows,
                    "reflector": OTAStore.shared.reflector, "reflector_ok": OTAStore.shared.hasReflector,
                    "text": rows.isEmpty
                        ? L10n.t("Немає підготовлених .ipa для OTA.", "No .ipa is prepared for OTA.")
                        : L10n.t("Готових .ipa: \(rows.count)", "Prepared .ipa files: \(rows.count)")]

        case "ota_delete":
            let id = string(body, "id")
            if let item = OTAStore.shared.item(id: id) {
                OTAStore.shared.remove(item)
                return stateReply(L10n.t("OTA-файл видалено: \(item.title)", "OTA file removed: \(item.title)"))
            }
            return ["ok": false, "text": L10n.t("Немає такого OTA-файлу.", "No such OTA file.")]

        case "delete_app":
            let bundle = string(body, "bundle")
            if let app = model.installed.first(where: { $0.bundleID == bundle || $0.displayName == bundle }) {
                model.remove(app)
                return stateReply(L10n.t("Видалено з контейнера: \(app.displayName)", "Removed from the container: \(app.displayName)"),
                                  extra: ["uninstalled": true])
            }
            if DeviceAppsStore.shared.apps.contains(where: { $0.bundleID == bundle }) {
                return ["ok": false, "text": L10n.t("\(bundle) встановлено на iPhone поза контейнером — видалення з пристрою в цій збірці недоступне.",
                                                    "\(bundle) is installed on the iPhone outside the container — uninstalling from the device is not available in this build.")]
            }
            return ["ok": false, "text": L10n.t("Додаток «\(bundle)» не знайдено.", "App “\(bundle)” was not found.")]

        case "deactivate_app", "reactivate_app":
            let bundle = string(body, "bundle")
            guard let app = model.installed.first(where: { $0.bundleID == bundle }) else {
                return ["ok": false, "text": L10n.t("Немає такого додатка в контейнері.", "No such app in the container.")]
            }
            AppInfoStore.set("isHidden", action == "deactivate_app" ? true : nil, appURL: app.appURL)
            GuestLibraryPublisher.shared.reload()
            let verb = action == "deactivate_app" ? L10n.t("Приховано", "Hidden") : L10n.t("Повернуто", "Restored")
            return stateReply("\(verb): \(app.displayName)", extra: ["items": []])

        case "info":
            let bundle = string(body, "bundle")
            if let app = model.installed.first(where: { $0.bundleID == bundle }) {
                let data = RuntimePaths.data.appendingPathComponent(app.dataUUID, isDirectory: true).path
                let text = """
                \(app.displayName)
                \(L10n.t("Bundle", "Bundle")): \(app.bundleID)
                \(L10n.t("Версія", "Version")): \(app.version) (\(app.build))
                ROM: \(RomStore.shared.romName(forApp: app) ?? RomStore.shared.current.name)
                \(L10n.t("Тека", "Folder")): \(app.appURL.path)
                \(L10n.t("Дані", "Data")): \(data)
                """
                return ["ok": true, "text": text, "items": []]
            }
            if let app = DeviceAppsStore.shared.apps.first(where: { $0.bundleID == bundle }) {
                let text = "\(app.name)\nBundle: \(app.bundleID)\n\(L10n.t("Версія", "Version")): \(app.version)\n\(L10n.t("Джерело", "Source")): \(app.source)"
                return ["ok": true, "text": text, "items": []]
            }
            return ["ok": false, "text": L10n.t("Немає відомостей про «\(bundle)».", "No details for “\(bundle)”.")]

        case "appdata":
            let bundle = string(body, "bundle")
            guard let app = model.installed.first(where: { $0.bundleID == bundle }) else {
                return ["ok": false, "text": L10n.t("Немає такого додатка в контейнері.", "No such app in the container.")]
            }
            let folder = RuntimePaths.data.appendingPathComponent(app.dataUUID, isDirectory: true)
            let snapshots = RomStore.shared.snapshots(for: app)
            var items: [[String: Any]] = []
            for (index, url) in snapshots.enumerated() {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                items.append(["name": url.lastPathComponent, "meta": formatSize(Int64(size)), "idx": index, "bundle": app.bundleID])
            }
            let text = L10n.t("Тека даних: \(folder.path)\nЗнімків: \(snapshots.count)",
                              "Data folder: \(folder.path)\nSnapshots: \(snapshots.count)")
            return ["ok": true, "text": text, "items": items]

        case "appdata_backup":
            let bundle = string(body, "bundle")
            guard let app = model.installed.first(where: { $0.bundleID == bundle }) else {
                return ["ok": false, "text": L10n.t("Немає такого додатка в контейнері.", "No such app in the container.")]
            }
            if let url = RomStore.shared.snapshot(app: app) {
                return stateReply(L10n.t("Знімок збережено: \(url.lastPathComponent)", "Snapshot saved: \(url.lastPathComponent)"))
            }
            return ["ok": false, "text": RomStore.shared.statusLine.isEmpty
                    ? L10n.t("Не вдалося зробити знімок.", "Could not make the snapshot.") : RomStore.shared.statusLine]

        case "appdata_restore":
            let bundle = string(body, "bundle")
            guard let app = model.installed.first(where: { $0.bundleID == bundle }) else {
                return ["ok": false, "text": L10n.t("Немає такого додатка в контейнері.", "No such app in the container.")]
            }
            let snapshots = RomStore.shared.snapshots(for: app)
            let index = (body["idx"] as? NSNumber)?.intValue ?? Int(string(body, "idx")) ?? -1
            guard index >= 0, index < snapshots.count else {
                return ["ok": false, "text": L10n.t("Знімок не знайдено.", "Snapshot not found.")]
            }
            if let error = RomStore.shared.restore(app: app, from: snapshots[index]) {
                return ["ok": false, "text": error]
            }
            return stateReply(L10n.t("Дані відновлено зі знімка.", "Data restored from the snapshot."))

        case "tool_launch_app":
            // Also opens a URL scheme, which the plain «launch» does not: the agent page sends a bundle or a scheme.
            return await toolLaunchApp(bundle: string(body, "bundle"), model: model, jit: flag(body, "jit"))

        case "tool_jit", "lc_run":
            // The app card's JIT / «in SideBot with JIT» buttons and the JIT tool: the container's own JIT launch
            // for a guest app (the only place this build can turn JIT on); an iPhone app is answered honestly.
            return await toolLaunchApp(bundle: string(body, "bundle"), model: model, jit: true)

        case "launch", "open":
            let guest = string(body, "bundle").isEmpty
                ? (string(body, "guest").isEmpty ? string(body, "name") : string(body, "guest"))
                : string(body, "bundle")
            if let error = await model.launch(argument: guest, jit: flag(body, "jit")) {
                return ["ok": false, "text": error]
            }
            return ["ok": true, "text": L10n.t("Запускаю \(guest)…", "Starting \(guest)…")]

        case "open_tab":
            let raw = string(body, "tab").isEmpty ? "sidebot" : string(body, "tab")
            let tab = SideBotTab(rawValue: raw) ?? (raw == "appstore" ? .appStore : .sidebot)
            model.open(tab: tab)
            return ["ok": true, "tab": raw]

        case "roms":
            return ["ok": true,
                    "active": RomStore.shared.current.name,
                    "profiles": RomStore.shared.profiles.map { ["id": $0.id, "name": $0.name] }]

        case "rom_switch":
            let id = string(body, "id").isEmpty ? string(body, "name") : string(body, "id")
            guard let profile = RomStore.shared.profiles.first(where: { $0.id == id || $0.name == id }) else {
                return ["ok": false, "text": L10n.t("Немає ROM «\(id)».", "No ROM “\(id)”.")]
            }
            RomStore.shared.activate(profile)
            return stateReply(L10n.t("Активний ROM: \(profile.name)", "Active ROM: \(profile.name)"),
                              extra: ["active": profile.name])

        case "add_source":
            let raw = string(body, "url").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let normalized = CatalogStore.normalize(raw) else {
                return ["ok": false, "text": L10n.t("Некоректна адреса джерела.", "The source address is invalid.")]
            }
            guard let url = URL(string: normalized) else {
                return ["ok": false, "text": L10n.t("Некоректна адреса джерела.", "The source address is invalid.")]
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    return ["ok": false, "text": "HTTP \(http.statusCode)"]
                }
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["apps"] is [[String: Any]] else {
                    return ["ok": false, "text": L10n.t("Файл не схожий на repo.json (немає списку apps).",
                                                        "The file is not a repo.json (no apps list).")]
                }
                let name = string(body, "name").isEmpty ? ((object["name"] as? String) ?? "") : string(body, "name")
                CatalogStore.shared.addSource(normalized, name: name)
                let loaded = await CatalogStore.shared.load()
                return stateReply(L10n.t("Джерело додано. Оновлюю каталог…", "Source added. Refreshing the catalog…"),
                                  extra: ["apps": loaded.apps.count])
            } catch {
                return ["ok": false, "text": error.localizedDescription]
            }

        case "remove_source":
            let id = string(body, "id")
            CatalogStore.shared.removeSource(id)
            return stateReply(L10n.t("Джерело видалено.", "Source removed."))

        case "toggle_source":
            let id = string(body, "id")
            CatalogStore.shared.toggleSource(id)
            let row = CatalogStore.shared.allSources().first { $0.url == id }
            let state = row?.enabled == true ? L10n.t("увімкнено", "enabled") : L10n.t("вимкнено", "disabled")
            return stateReply("\(CatalogStore.shared.sourceName(id)): \(state)")

        case "search_programs":
            let result = await CatalogStore.shared.load()
            let query = string(body, "query").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let categoryFilter = string(body, "category").lowercased()
            let sourceFilter = string(body, "source").lowercased()
            let items: [[String: Any]] = result.apps.compactMap { entry in
                if !query.isEmpty {
                    let haystack = "\(entry.name) \(entry.developer) \(entry.bundleID)".lowercased()
                    if !haystack.contains(query) { return nil }
                }
                if !categoryFilter.isEmpty, entry.category.lowercased() != categoryFilter { return nil }
                if !sourceFilter.isEmpty,
                   entry.sourceName.lowercased() != sourceFilter, entry.sourceURL.lowercased() != sourceFilter {
                    return nil
                }
                return entry.card
            }
            return ["ok": true, "items": items]

        case "app_ids":
            if SideBotApple.isSignedIn {
                switch await AppleIDJobs.blocking({ SideBotApple.appIDs() }) {
                case .success(let answer):
                    let items = answer.items.map { row -> [String: Any] in
                        var meta = row.bundle
                        if let expires = row.expires {
                            meta += " · " + Self.shortDate(expires)
                        }
                        if row.memory { meta += " · RAM+" }
                        return ["name": row.name,
                                "meta": meta,
                                "bundle_id": row.bundle,
                                "first": String(row.name.prefix(1)).uppercased(),
                                "mem": row.memory]
                    }
                    let text = L10n.t("\(items.count) App IDs на Apple ID \(SideBotApple.savedEmail ?? "") · team \(answer.team). Apple дозволяє близько 10 на тиждень.",
                                      "\(items.count) App IDs on \(SideBotApple.savedEmail ?? "the account") · team \(answer.team). Apple allows about 10 a week.")
                    return ["ok": true, "text": text, "items": items]
                case .failure(let failure):
                    let local = appIDItems()
                    return ["ok": false,
                            "text": L10n.t("Apple не відповів: \(failure.message)", "Apple did not answer: \(failure.message)"),
                            "items": local]
                }
            }
            let items = appIDItems()
            let text = L10n.t("Це бандли з контейнера й iPhone. Справжні App IDs Apple покаже після входу в Apple ID.",
                              "These are the container's and the iPhone's bundles. Apple's real App IDs appear after signing in.")
            return ["ok": true, "text": text, "items": items]

        case "appid_more_ram", "app_more_ram":
            let bundle = string(body, "bundle")
            guard !bundle.isEmpty else { return ["ok": false, "text": "bundle"] }
            WebAppIDs.setRAM(bundle, true)
            if action == "app_more_ram", let app = model.installed.first(where: { $0.bundleID == bundle }) {
                if CertificateStore.shared.isConfigured {
                    _ = await GuestLibrary.shared.sign(path: app.appURL.path, force: true)
                }
                return stateReply(L10n.t("RAM+ увімкнено для \(app.displayName); додаток перепідписано.",
                                         "RAM+ enabled for \(app.displayName); the app was re-signed."),
                                  extra: ["items": appIDItems()])
            }
            return stateReply(L10n.t("RAM+ позначено для \(bundle).", "RAM+ marked for \(bundle)."),
                              extra: ["items": appIDItems()])

        case "certs", "cert_use", "cert_remove":
            if action == "cert_remove" {
                model.removeCertificate()
                return stateReply(L10n.t("Сертифікат видалено з Keychain.", "The certificate was removed from the Keychain."),
                                  extra: ["items": certItems()])
            }
            if action == "cert_use" {
                let cid = string(body, "cid")
                if cid == "documents", CertificateStore.shared.autoImportFromDocuments() {
                    model.certificate = CertificateStore.shared.info
                    return stateReply(L10n.t("Сертифікат імпортовано з Documents.", "Certificate imported from Documents."),
                                      extra: ["items": certItems()])
                }
                return stateReply(L10n.t("Активний сертифікат: \(CertificateStore.shared.info?.teamID ?? "—")",
                                         "Active certificate: \(CertificateStore.shared.info?.teamID ?? "—")"),
                                  extra: ["items": certItems()])
            }
            if SideBotApple.isSignedIn {
                switch await AppleIDJobs.blocking({ SideBotApple.certificates() }) {
                case .success(let rows):
                    let activeTeam = CertificateStore.shared.info?.teamID ?? ""
                    var items: [[String: Any]] = rows.map { row in
                        var meta = row.machine.isEmpty ? row.name : "\(row.name) · \(row.machine)"
                        meta += " · " + L10n.t("серійний ", "serial ") + row.serial
                        if let expires = row.expires {
                            meta += " · " + L10n.t("до ", "until ") + Self.shortDate(expires)
                        }
                        // Apple's own rows are not removable from here: the certificate this phone signs with is the
                        // Keychain row below, and revoking one is done from the sign-in, where the warning is.
                        return ["cid": "builtin",
                                "name": row.name,
                                "meta": meta,
                                "active": !activeTeam.isEmpty && row.serial.hasSuffix(activeTeam) ? true : false,
                                "serial": row.serial]
                    }
                    // The identity this phone actually signs with: the Keychain certificate, when there is one.
                    if !activeTeam.isEmpty {
                        items.insert(["cid": "keychain",
                                      "name": L10n.t("Сертифікат у Keychain (SideBot підписує ним)",
                                                     "Certificate in the Keychain (SideBot signs with it)"),
                                      "meta": "Team \(activeTeam)",
                                      "active": true], at: 0)
                    }
                    return ["ok": true,
                            "text": L10n.t("\(rows.count) сертифікатів Apple на цьому акаунті. Підписує SideBot своїм ключем — він у Keychain.",
                                           "\(rows.count) Apple certificates on this account. SideBot signs with its own key, kept in the Keychain."),
                            "items": items]
                case .failure(let failure):
                    return ["ok": false,
                            "text": L10n.t("Apple не відповів: \(failure.message)", "Apple did not answer: \(failure.message)"),
                            "items": certItems()]
                }
            }
            let items = certItems()
            let text = items.isEmpty
                ? L10n.t("Сертифіката ще немає. Увійдіть в Apple ID — Certificate Wizard видасть його сам.",
                         "No certificate yet. Sign in to the Apple ID and it is issued on the first install.")
                : L10n.t("Сертифікат зберігається в Keychain і використовується ZSign для підпису.",
                         "The certificate is kept in the Keychain and used by ZSign for signing.")
            return ["ok": true, "text": text, "items": items]

        case "show":
            let screen = string(body, "screen")
            switch screen {
            case "appids":
                return await perform(action: "app_ids", body: body)
            case "certs":
                return await perform(action: "certs", body: body)
            case "pairings":
                let items = pairingItems()
                return ["ok": true, "text": items.isEmpty ? L10n.t("Файлів парування немає.", "No pairing files.") : "", "items": items]
            case "anisette":
                // The servers the sign-in can go through, and the one the page picked. The built-in local
                // Anisette (Minis #119 parity) sits first while it answers or is the active choice.
                let current = SideBotApple.anisetteURL
                let local = LocalAnisetteService.shared
                var items: [[String: Any]] = []
                if LocalAnisetteService.isLocalURL(current) || local.healthy {
                    items.append(["name": "127.0.0.1:\(LocalAnisetteService.port)",
                                  "meta": local.healthy
                                     ? L10n.t("локальний · працює · натисніть, щоб вибрати", "local · running · tap to use",
                                             ru: "локальный · работает · нажмите, чтобы выбрать",
                                             de: "lokal · läuft · tippen zum Auswählen")
                                     : L10n.t("локальний · натисніть, щоб вибрати", "local · tap to use",
                                             ru: "локальный · нажмите, чтобы выбрать",
                                             de: "lokal · tippen zum Auswählen"),
                                  "anisette_url": LocalAnisetteService.url,
                                  "active": LocalAnisetteService.isLocalURL(current)])
                }
                let remoteItems: [[String: Any]] = SideBotApple.servers.map { url in
                    let meta: String
                    if SideBotApple.isCooledDown(url: url) {
                        meta = L10n.t("401 нещодавно · натисніть, щоб вибрати", "401 recently · tap to use",
                                      ru: "401 недавно · нажмите, чтобы выбрать",
                                      de: "vor Kurzem 401 · tippen zum Auswählen")
                    } else if SideBotApple.isMacADI(url) {
                        meta = L10n.t("Mac-ADI · Apple приймає · натисніть, щоб вибрати",
                                      "Mac-ADI · Apple accepts · tap to use",
                                      ru: "Mac-ADI · Apple принимает · нажмите, чтобы выбрать",
                                      de: "Mac-ADI · Apple akzeptiert · tippen zum Auswählen")
                    } else {
                        meta = L10n.t("натисніть, щоб вибрати", "tap to use",
                                      ru: "нажмите, чтобы выбрать", de: "tippen zum Auswählen")
                    }
                    return ["name": url.replacingOccurrences(of: "https://", with: ""),
                            "meta": meta,
                            "anisette_url": url,
                            "active": url == current]
                }
                items += remoteItems
                return ["ok": true,
                        "text": L10n.t("Anisette-сервер видає Apple ідентичність Mac для входу. Зараз: \(current)",
                                       "The Anisette server makes the Mac identity Apple expects. Now: \(current)"),
                        "items": items]
            default:
                return ["ok": true, "text": "", "items": []]
            }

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
                    "source": DeviceAppsStore.shared.sourceLabel,
                    "state": buildState()]

        case "device_apps":
            DeviceAppsStore.shared.reload()
            return stateReply(L10n.t("Список iPhone: \(DeviceAppsStore.shared.apps.count)", "iPhone list: \(DeviceAppsStore.shared.apps.count)"))

        case "set_language":
            let raw = string(body, "lang")
            if let language = L10n.Language(rawValue: raw) {
                L10n.setLanguage(language)
                WebSettings.set("lang", raw)
            }
            return stateReply(L10n.t("Мову збережено", "Language saved"))

        case "set_loopback_mode":
            WebSettings.set("loopback_mode", string(body, "mode"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "set_backend":
            WebSettings.set("backend", string(body, "backend"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "set_install_dest":
            WebSettings.set("installDest", string(body, "dest"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "toggle_autorefresh":
            var auto = WebSettings.dictionary("auto")
            let current = (auto["on"] as? Bool) ?? !flag(body, "value", default: false)
            auto["on"] = !current
            WebSettings.set("auto", auto)
            return stateReply(L10n.t("Автооновлення: \(!current ? "увімкнено" : "вимкнено")",
                                     "Auto-refresh: \(!current ? "on" : "off")"))

        case "set_auto":
            var auto = WebSettings.dictionary("auto")
            if let mins = body["mins"] as? NSNumber { auto["hours"] = max(1, mins.intValue / 60) }
            if let days = body["days"] as? NSNumber { auto["days"] = max(1, min(6, days.intValue)) }
            WebSettings.set("auto", auto)
            return stateReply(L10n.t("Розклад збережено", "Schedule saved"))

        case "set_cell":
            WebSettings.set("cell", flag(body, "value"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "set_ask_signopts":
            WebSettings.set("ask_signopts", flag(body, "value"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "toggle_uc":
            var uc = WebSettings.dictionary("uc")
            let key = string(body, "key")
            uc[key] = !((uc[key] as? Bool) ?? false)
            WebSettings.set("uc", uc)
            return stateReply(L10n.t("Збережено", "Saved"))

        case "reset_uc":
            WebSettings.set("uc", [:])
            return stateReply(L10n.t("Скинуто", "Reset"))

        case "set_ext":
            WebSettings.set("ext", string(body, "mode"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "sign_opts_get":
            // The sheet reads `sign_opts` and the dylib list next to it; `opts` stays for older callers.
            let options = WebSettings.dictionary("sign_opts")
            return ["ok": true, "sign_opts": options, "opts": options, "dylibs_info": TweakRepos.dylibsInfo()]

        case "sign_opts_set":
            // The page sends its choices as `sign_opts`; the dylib list the sheet already built is kept unless the
            // new options carry one of their own.
            var opts = (body["sign_opts"] as? [String: Any]) ?? body
            opts.removeValue(forKey: "action")
            opts.removeValue(forKey: "token")
            opts.removeValue(forKey: "sign_opts")
            let existing = WebSettings.dictionary("sign_opts")
            if opts["dylibs"] == nil, let dylibs = existing["dylibs"] { opts["dylibs"] = dylibs }
            WebSettings.set("sign_opts", opts)
            if body["ask"] != nil { WebSettings.set("ask_signopts", flag(body, "ask")) }
            return stateReply(L10n.t("Параметри підпису збережено", "Signing options saved",
                                     ru: "Параметры подписи сохранены", de: "Signieroptionen gespeichert"),
                              extra: ["sign_opts": opts, "dylibs_info": TweakRepos.dylibsInfo()])

        case "preset_toggle":
            // A preset is one pinned dylib: turning it on downloads it (SHA-256 checked) and adds it to sign_opts,
            // turning it off takes it out. The sheet redraws from `presets` in the answer.
            let id = string(body, "id").isEmpty ? string(body, "key") : string(body, "id")
            let on = body["on"] != nil ? flag(body, "on") : !flag(body, "value")
            return await TweakRepos.togglePreset(id: id, on: on)

        case "set_ntfy":
            WebSettings.set("ntfy", string(body, "url").isEmpty ? string(body, "topic") : string(body, "url"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "test_ntfy":
            // The page's field holds an ntfy topic («sidebot-mytopic»); a full URL is accepted too. A bare topic
            // used to reach URLSession as a relative URL and every Test failed with “unsupported URL”.
            let raw = (string(body, "url").isEmpty ? WebSettings.string("ntfy") : string(body, "url"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let target: String
            if raw.contains("://") {
                target = raw
            } else if !raw.isEmpty {
                target = "https://ntfy.sh/" + raw
            } else {
                target = ""
            }
            guard !target.isEmpty, let url = URL(string: target) else {
                return ["ok": false, "text": L10n.t("Адресу ntfy не задано.", "No ntfy address set.")]
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data("SideBot: тест сповіщення".utf8)
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return ["ok": code < 400, "text": "HTTP \(code)"]
            } catch {
                return ["ok": false, "text": error.localizedDescription]
            }

        case "set_udid":
            WebSettings.set("udid", string(body, "udid").isEmpty ? string(body, "value") : string(body, "udid"))
            return stateReply(L10n.t("Збережено", "Saved"))

        case "set_update_channel", "toggle_ack", "set_anisette", "set_cell_delay", "set_cell_name":
            if action == "set_update_channel" { WebSettings.set("update_channel", string(body, "channel")) }
            if action == "toggle_ack" { WebSettings.set("ack", flag(body, "value", default: true)) }
            if action == "set_anisette" {
                let raw = string(body, "url").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    WebSettings.set("anisette", "")
                    return stateReply(L10n.t("Anisette-сервер скинуто на типовий.",
                                             "The Anisette server is reset to the default.",
                                             ru: "Anisette-сервер сброшен на стандартный.",
                                             de: "Der Anisette-Server wurde auf den Standard zurückgesetzt."))
                }
                guard let valid = SideBotApple.normalizeAnisetteURL(raw) else {
                    return ["ok": false,
                            "text": L10n.t("Anisette-сервер має бути https://… або http://127.0.0.1:6969.",
                                           "The Anisette server must be https://… or http://127.0.0.1:6969.",
                                           ru: "Anisette-сервер должен быть https://… или http://127.0.0.1:6969.",
                                           de: "Der Anisette-Server muss https://… oder http://127.0.0.1:6969 sein.")]
                }
                WebSettings.set("anisette", valid)
                // #127: picking a server again is an explicit fresh try — drop its 401 cooldown.
                SideBotApple.clearFailure(url: valid)
            }
            if action == "set_cell_delay" {
                // Keep only the two delays — the request envelope (action, token, …) must not land in WebSettings.
                var delays: [String: Any] = [:]
                for key in ["off", "on"] { if let value = body[key] { delays[key] = value } }
                if delays.isEmpty, let delay = body["delay"] { delays = ["off": delay, "on": delay] }
                if !delays.isEmpty { WebSettings.set("cell_delays", delays) }
            }
            if action == "set_cell_name" {
                var names: [String: Any] = [:]
                for key in ["off", "on"] { if let value = body[key] { names[key] = value } }
                if names.isEmpty, let name = body["name"] { names = ["off": name, "on": name] }
                if !names.isEmpty { WebSettings.set("cell_names", names) }
            }
            return stateReply(L10n.t("Збережено", "Saved"))

        case "get_update_channel":
            return ["ok": true, "channel": WebSettings.string("update_channel", default: "stable")]

        case "check_update", "apply_update":
            let status = await WebResourceUpdater.shared.update()
            return stateReply(status)

        case "detect_udid":
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<(endpoint: String, identity: SideloaderClient.Identity), SideloaderFailure>, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: SideloaderClient.checkFirst())
                }
            }
            switch result {
            case .success(let answer):
                WebSettings.set("udid", answer.identity.udid)
                return stateReply("\(answer.identity.name) · \(answer.identity.model) · iOS \(answer.identity.ios) · \(answer.identity.udid)",
                                  extra: ["udid": answer.identity.udid])
            case .failure(let failure):
                return ["ok": false, "text": failure.message]
            }

        case "push_pairing":
            // The old Minis button pushed the pairing file into other apps' containers over HouseArrest. Here the
            // record lives in this app's own Documents/Pairing and the container's guests read it from there, so
            // there is nothing to push — and routing it into the pairing step below would answer with a pair-verify
            // or a self-pairing run the button never asked for.
            return ["ok": false,
                    "text": L10n.t("Пуш pairing-файлу в інші застосунки тут не потрібен: файл лежить у Documents/Pairing, і гостьові застосунки читають його звідти. Щоб віддати файл іншому застосунку, натисніть «Export .plist».",
                                   "Pushing the pairing file into other apps is not needed here: it lives in Documents/Pairing and the guest apps read it from there. To hand the file to another app, use “Export .plist”.",
                                   ru: "Отправка pairing-файла в другие приложения здесь не нужна: файл лежит в Documents/Pairing, и гостевые приложения читают его оттуда. Чтобы передать файл другому приложению, нажмите «Export .plist».",
                                   de: "Das Pairing-File in andere Apps zu schieben ist hier nicht nötig: Es liegt in Documents/Pairing und die Gast-Apps lesen es von dort. Um die Datei an eine andere App zu geben, nutze „Export .plist“.")]

        case "pair_wifi", "pair_self":
            // Two questions hide behind this button, and they get two honest answers.
            //
            // With no record there is nothing to check: this iPhone pairs with itself, over its own link, through
            // the in-app PairableHost and a NetService advertisement (`PairingHost`). With a record there is nothing
            // to pair: the answer is whether this phone still accepts it, which only pair-verify can give.
            if action == "pair_self" || model.pairingFiles.isEmpty {
                let label = L10n.t("Готую парування з самим собою…", "Preparing to pair with itself…",
                                   ru: "Готовлю спаривание с самим собой…", de: "Bereite die Kopplung mit sich selbst vor…")
                let job = MiniappJobs.shared.start(kind: "pair_self", label: label) { report in
                    let result = await PairingHost.shared.run(report: report)
                    // Safety net: whatever ended the run, the Live Activity returns to the certificate state.
                    LiveActivityManager.shared.clearPairingCode()
                    return result
                }
                return ["ok": true, "job": job, "status": "started", "kind": "pair_self", "text": label]
            }
            let checkLabel = L10n.t("Перевіряю звʼязок з iPhone…", "Checking the connection to the iPhone…",
                                    ru: "Проверяю связь с iPhone…", de: "Prüfe die Verbindung zum iPhone…")
            let job = MiniappJobs.shared.start(kind: "pair_check", label: checkLabel) { report in
                report(L10n.t("Пробую адреси пристрою…", "Trying the device's addresses…",
                              ru: "Пробую адреса устройства…", de: "Probiere die Adressen des Geräts…"), 10)
                // The addresses are only worth dialling once they are fresh: the RPPairing port changes between
                // runs, and 10.7.0.1 is only first on the list when the probe says the tunnel answers.
                if SideloaderEndpoints.needsRefresh { _ = await SideloaderEndpoints.refresh() }
                // What the probe found, before the per-address attempts: whether 10.7.0.1:49152 (LocalDevVPN on) or
                // only the local link / this phone's own Wi-Fi address is on the list.
                report(SideloaderEndpoints.summaryLine(), 30)
                let result = await AppleIDJobs.blocking { SideloaderClient.checkFirst() }
                switch result {
                case .success(let answer):
                    let identity = answer.identity
                    WebSettings.set("udid", identity.udid)
                    return (true, "\(identity.name) · \(identity.model) · iOS \(identity.ios) · \(identity.udid) · \(answer.endpoint)")
                case .failure(let failure):
                    return (false, failure.message + Self.pairCheckHint())
                }
            }
            return ["ok": true, "job": job, "status": "started", "kind": "pair_check", "text": checkLabel]

        case "provision_start":
            // The Apple ID form: a real GrandSlam sign-in through the chosen Anisette server, with the 2FA code
            // asked on this job.
            return AppleIDJobs.signIn(label: string(body, "label"),
                                      appleID: string(body, "apple_id"),
                                      password: string(body, "password"),
                                      anisetteURL: string(body, "anisette_url"),
                                      udid: string(body, "udid"))

        case "logout_profile", "delete_profile":
            let result = SideBotApple.signOut()
            // #126: signing out ends the saved session, so its expired-session notice no longer applies.
            AppleReauth.clear()
            model.refreshCertificateState()
            return stateReply(L10n.t("Вийшли з Apple ID: \(result)", "Signed out of the Apple ID: \(result)"),
                              extra: ["profiles": [], "apple_reauth": AppleReauth.load().dictionary])

        case "apple_reauth":
            // #126: one-tap sign-in again after the saved Apple ID session expired / was revoked.
            // Uses the Keychain password when there is one; otherwise answers need_password: true.
            return AppleIDJobs.reauthenticate(label: string(body, "label"),
                                              password: string(body, "password"),
                                              udid: string(body, "udid"))

        case "apple_reauth_clear":
            // #126: the page's «Приховати» dismisses the expired-session card.
            AppleReauth.clear()
            return stateReply(L10n.t("Позначку сесії прибрано", "Session notice dismissed",
                                     ru: "Пометка сессии убрана", de: "Sitzungshinweis ausgeblendet"),
                              extra: ["apple_reauth": AppleReauth.load().dictionary])

        case "edit_profile", "set_profile":
            // One account per phone: the Apple ID is the session, not a list of profiles.
            return stateReply(L10n.t("Профіль вибрано: \(SideBotApple.statusLine)",
                                     "Profile selected: \(SideBotApple.statusLine)"))

        case "mcp_status":
            return MCPServer.shared.statusPayload

        case "local_restart":
            KernariumRuntime.shared.restartLocal()
            return stateReply(L10n.t("Локалку перезапущено", "Local server restarted"),
                              extra: ["ready": LocalBotServer.shared.ready])

        case "tool_procs":
            // What this app can actually stop is what it runs: its container guests. iOS does not let an app list or
            // signal other apps' processes, so the answer is that list and not a made-up one.
            let procs = model.installed.map { app in
                ["name": app.displayName, "pid": app.bundleID, "app": true] as [String: Any]
            }
            return ["ok": true, "procs": procs,
                    "items": model.installed.map { ["name": $0.displayName, "bundle": $0.bundleID] as [String: Any] },
                    "text": procs.isEmpty
                        ? L10n.t("Контейнер порожній: немає гостьових додатків, процеси яких можна зупинити.",
                                 "The container is empty: no guest apps whose processes could be stopped.",
                                 ru: "Контейнер пуст: нет гостевых приложений, процессы которых можно остановить.",
                                 de: "Der Container ist leer: keine Gast-Apps, deren Prozesse sich stoppen ließen.")
                        : ""]

        case "tool_kill_app":
            let pid = string(body, "pid").isEmpty ? string(body, "bundle") : string(body, "pid")
            guard let app = model.installed.first(where: { $0.bundleID == pid || $0.displayName == pid }) else {
                return ["ok": false,
                        "text": L10n.t("«\(pid)» немає в контейнері. Процеси інших застосунків iOS застосунку не видно й не зупинити.",
                                       "“\(pid)” is not in the container. Other iOS apps' processes are neither visible nor stoppable from an app.",
                                       ru: "«\(pid)» нет в контейнере. Процессы других приложений iOS приложению не видны и не останавливаются.",
                                       de: "„\(pid)“ ist nicht im Container. Prozesse anderer iOS-Apps sind für eine App weder sichtbar noch stoppbar.")]
            }
            if model.launchedApp?.bundleID == app.bundleID {
                model.launchedApp = nil
                return stateReply(L10n.t("Гостя \(app.displayName) закрито.", "\(app.displayName) is closed.",
                                         ru: "Гость \(app.displayName) закрыт.", de: "Gast \(app.displayName) ist geschlossen."))
            }
            return ["ok": false,
                    "text": L10n.t("\(app.displayName) зараз не запущено в контейнері — зупиняти нічого.",
                                   "\(app.displayName) is not running in the container — nothing to stop.",
                                   ru: "\(app.displayName) сейчас не запущен в контейнере — останавливать нечего.",
                                   de: "\(app.displayName) läuft gerade nicht im Container — nichts zu stoppen.")]

        case "tool_net_cond":
            // Network Link Conditioner is a developer setting on the Mac (or Apple Configurator), not something an
            // app may switch on the phone: the list is empty and the answer says where the profiles live.
            let profile = string(body, "profile")
            if profile.isEmpty {
                return ["ok": false, "profiles": [],
                        "text": L10n.t("Мережеві умови (Network Link Conditioner) вмикаються на Mac або через Apple Configurator — iOS не дає застосунку їх змінювати. Тому список профілів порожній.",
                                       "Network conditions (Network Link Conditioner) are switched on a Mac or through Apple Configurator — iOS does not let an app change them. That is why the profile list is empty.",
                                       ru: "Сетевые условия (Network Link Conditioner) включаются на Mac или через Apple Configurator — iOS не даёт приложению их менять. Поэтому список профилей пуст.",
                                       de: "Netzwerkbedingungen (Network Link Conditioner) werden auf einem Mac oder über Apple Configurator gesetzt — iOS lässt eine App sie nicht ändern. Deshalb ist die Profilliste leer.")]
            }
            return ["ok": false,
                    "text": L10n.t("Профіль «\(profile)» не застосовано: iOS не дає застосунку змінювати мережеві умови пристрою.",
                                   "Profile “\(profile)” was not applied: iOS does not let an app change the device's network conditions.",
                                   ru: "Профиль «\(profile)» не применён: iOS не даёт приложению менять сетевые условия устройства.",
                                   de: "Profil „\(profile)“ wurde nicht angewendet: iOS lässt eine App die Netzwerkbedingungen des Geräts nicht ändern.")]

        case "tool_tailcat":
            // Tailcat is Minis' relay binary; this app has no such binary and no relay. What it does have is a local
            // server the same Wi-Fi can reach, and that address is the useful answer.
            if string(body, "sub").lowercased() == "stop" {
                return ["ok": true, "running": false, "addr": "",
                        "text": L10n.t("Tailcat у цій збірці не працює — зупиняти нічого.",
                                       "Tailcat does not run in this build — there is nothing to stop.",
                                       ru: "Tailcat в этой сборке не работает — останавливать нечего.",
                                       de: "Tailcat läuft in diesem Build nicht — nichts zu stoppen.")]
            }
            let address = localIPv4()
            let port = LocalBotServer.defaultPort
            if address.isEmpty {
                return ["ok": false,
                        "text": L10n.t("Tailcat — релей Minis, у SideBot.ipa його немає. Локальний сервер слухає 127.0.0.1:\(port); адреси в цій мережі зараз не видно (Wi-Fi вимкнено або ізольовано).",
                                       "Tailcat is Minis' relay and SideBot.ipa has none. The local server listens on 127.0.0.1:\(port); no address on this network is visible right now (Wi-Fi off or isolated).",
                                       ru: "Tailcat — релей Minis, в SideBot.ipa его нет. Локальный сервер слушает 127.0.0.1:\(port); адреса в этой сети сейчас не видно (Wi-Fi выключен или изолирован).",
                                       de: "Tailcat ist Minis' Relay und SideBot.ipa hat keines. Der lokale Server hört auf 127.0.0.1:\(port); eine Adresse in diesem Netz ist gerade nicht sichtbar (WLAN aus oder isoliert).")]
            }
            return ["ok": true, "running": false, "addr": "\(address):\(port)", "port": Int(port),
                    "text": L10n.t("Tailcat — релей Minis, у SideBot.ipa його немає. Локальний сервер цього iPhone відповідає в тій самій мережі: http://\(address):\(port)/ — відкрийте цю адресу з компʼютера.",
                                   "Tailcat is Minis' relay and SideBot.ipa has none. This iPhone's local server answers on the same network: http://\(address):\(port)/ — open that address from the computer.",
                                   ru: "Tailcat — релей Minis, в SideBot.ipa его нет. Локальный сервер этого iPhone отвечает в той же сети: http://\(address):\(port)/ — откройте этот адрес с компьютера.",
                                   de: "Tailcat ist Minis' Relay und SideBot.ipa hat keines. Der lokale Server dieses iPhone antwortet im selben Netz: http://\(address):\(port)/ — diese Adresse vom Computer öffnen.")]

        case "fetch_games_site":
            return await fetchGamesSite(string(body, "url"))

        case "test_cell_notify":
            return await testCellNotify()

        case "cell_trigger":
            // Manual TurnOffData / TurnOnData from the page's buttons.
            let phase = CellularRefresh.Phase(rawValue: string(body, "phase")) ?? .off
            let outcome = await CellularRefresh.manualTrigger(phase: phase)
            return ["ok": outcome.ok, "text": outcome.text]

        case "list_programs":
            return await listPrograms(body)

        case "tweak_repos_get":
            return TweakRepos.reposPayload()

        case "tweak_repo_add":
            return TweakRepos.addRepo(string(body, "repo"))

        case "tweak_repo_remove":
            return TweakRepos.removeRepo(string(body, "repo"))

        case "tweak_repo_list":
            return await TweakRepos.items(repo: string(body, "repo"), force: flag(body, "force"))

        case "tweak_add":
            return await TweakRepos.addTweak(url: string(body, "url"), name: string(body, "name"))

        case "sign_dylib_remove":
            return TweakRepos.removeDylib(path: string(body, "path"))

        case "ha_list", "ha_read", "ha_write", "ha_delete":
            return haAction(action: action, body: body, model: model)

        // The screen tools of the «AI Автоклікер» page (agent.html) and of the terminal tab. They answer for real
        // through SBAAgent on 127.0.0.1:8788 when it is loaded, and say exactly what is missing when it is not.
        case "tool_tapd", "tool_tapd_ai", "tool_screenshot", "tool_tap", "tool_swipe", "tool_home", "tool_text",
             "tool_agent_run":
            return await performTool(action: action, body: body, model: model)

        // The terminal tab's iPhone tools: diagnostics and the journal answer from the real SideBotDiag /
        // SideBotDiagLog; what needs a host-side command over a tunnel says so plainly in four languages.
        case "tool_diag", "tool_location", "tool_devmode", "tool_syslog", "tool_crashes":
            return await deviceTool(action: action, body: body)

        // The built-in local (own) Anisette server in the SwiptermKit Linux machine — the same three actions the
        // Minis #119 page calls, with `local_anisette` in the state carrying the honest phase, error and log tail.
        case "local_anisette_status":
            return await LocalAnisetteService.shared.statusAction()

        case "local_anisette_start":
            return await LocalAnisetteService.shared.startAction()

        case "local_anisette_stop":
            return await LocalAnisetteService.shared.stopAction()

        // #124: fast parallel check of the live Anisette servers for Settings → «Перевірити сервери»
        // (2.5 s timeout, 10 s memory cache, force resets). Same reply shape as Minis.
        case "anisette_ping_all":
            return await anisettePingAll(force: flag(body, "force"))

        // #128: one-tap diagnostics (#sbDiagCard) — real checks, a copyable report with the last 80 log
        // lines redacted, stale download-cache clean-up and the Anisette 401-cooldown reset
        // (Minis #93–#95 + #127 parity).
        case "diag_check":
            let direct = await AppleIDJobs.blocking { DirectLockdownProbe.probe() }
            var reply = SideBotDiag.check(direct: direct)
            reply["state"] = buildState()
            return reply

        case "diag_report":
            let direct = await AppleIDJobs.blocking { DirectLockdownProbe.probe() }
            var reply = SideBotDiag.report(direct: direct)
            reply["state"] = buildState()
            return reply

        case "clear_dl_cache":
            var reply = SideBotDiag.clearDownloadCache()
            reply["state"] = buildState()
            return reply

        case "reset_anisette":
            let previous = SideBotApple.cooldownSnapshot().count
            SideBotApple.clearAllFailures()
            // The cached ping answer still carries the old `cooled` flags — drop it so the card refreshes for real.
            aniPingLock.lock()
            aniPingCache = nil
            aniPingLock.unlock()
            SideBotDiagLog.log("diag: reset_anisette cleared \(previous) cooldown(s)")
            let text = previous > 0
                ? L10n.t("Скинуто 401-кулдаун Anisette: \(previous) сервер(ів)",
                         "Anisette 401 cooldown reset: \(previous) server(s)",
                         ru: "Сброшен 401-кулдаун Anisette: \(previous) сервер(ов)",
                         de: "Anisette-401-Cooldown zurückgesetzt: \(previous) Server")
                : L10n.t("Активних 401-пауз Anisette немає",
                         "No active Anisette 401 cooldowns",
                         ru: "Активных 401-пауз Anisette нет",
                         de: "Keine aktiven Anisette-401-Cooldowns")
            return ["ok": true, "cleared": true, "servers": previous, "text": text, "state": buildState()]

        default:
            return ["ok": false,
                    "text": L10n.t("Локальний бекенд не вміє дію «\(action)». Вона доступна лише на зовнішньому сервері SideBot.",
                                   "The local backend does not implement “\(action)”. That action is only available on an external SideBot server.")]
        }
    }

    // MARK: Anisette servers check (#124)

    /// 10 s memory cache of the last `anisette_ping_all` answer, keyed by the active server URL.
    private static let aniPingLock = NSLock()
    private static var aniPingCache: (at: Date, active: String, data: [String: Any])?

    private struct AniPingRow {
        let name: String
        let url: String
        let ok: Bool
        let ms: Int
        let local: Bool
        let active: Bool
        let why: String
        /// #127: one of the four Mac-ADI hosts Apple accepts today.
        let mac: Bool
        /// #127: in the 30-minute 401 cooldown (ranked after the healthy hosts and before the reserve).
        let cooled: Bool

        var dict: [String: Any] {
            ["name": name, "url": url, "ok": ok, "ms": ms, "local": local, "active": active,
             "why": why, "mac": mac, "cooled": cooled]
        }
    }

    /// One `GET <url>/v3/client_info` within the timeout: alive only on HTTP 200 with a non-empty JSON object.
    /// Never throws and never waits past the timeout (the race task ends it with `timeout`).
    private static func pingAnisetteOnce(_ url: String, timeout: TimeInterval) async -> (ok: Bool, ms: Int, why: String) {
        let started = Date()
        var base = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty, let target = URL(string: base + "/v3/client_info") else {
            return (false, 0, "no url")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: target)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("SideBot-anisette-ping", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let answer = await withTaskGroup(of: (ok: Bool, ms: Int, why: String)?.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await session.data(for: request)
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    guard let http = response as? HTTPURLResponse else { return (false, ms, "no response") }
                    guard http.statusCode == 200 else { return (false, ms, "HTTP \(http.statusCode)") }
                    if let object = (try? JSONSerialization.jsonObject(with: data.prefix(65536))) as? [String: Any],
                       !object.isEmpty {
                        return (true, ms, "ok")
                    }
                    return (false, ms, "not JSON")
                } catch {
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    let raw = (error as? URLError)?.code == .timedOut
                        ? "timeout"
                        : (error as NSError).localizedDescription
                    return (false, ms, String((raw.isEmpty ? "error" : raw).prefix(80)))
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64((timeout + 0.05) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return answer ?? (false, Int(timeout * 1000), "timeout")
    }

    /// `anisette_ping_all`: pings the local server (when this build can run it) and every preset in parallel,
    /// live servers first by latency, and caches the reply in memory for 10 s (`force` clears it). The shape
    /// matches `telegram_iloader_bot.py` and `sidebot_bridge.rs`:
    /// `{ok, results: [{name, url, ok, ms, local, active, why}], best, count_ok, total, active, cached, text, state}`.
    @MainActor
    private static func anisettePingAll(force: Bool) async -> [String: Any] {
        let timeout: TimeInterval = 2.5
        let ttl: TimeInterval = 10
        var current = SideBotApple.anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while current.hasSuffix("/") { current.removeLast() }
        aniPingLock.lock()
        let cached = aniPingCache
        aniPingLock.unlock()
        if !force, let cached, cached.active == current, Date().timeIntervalSince(cached.at) < ttl {
            var reply = cached.data
            reply["cached"] = true
            reply["state"] = buildState()
            return reply
        }
        var targets: [(name: String, url: String, local: Bool)] = []
        let activeURL = current
        if LocalAnisetteService.supported || LocalAnisetteService.isLocalURL(current) {
            targets.append(("local", LocalAnisetteService.url, true))
        }
        for preset in SideBotApple.anisettePresets where !preset.url.isEmpty {
            if !targets.contains(where: { $0.url == preset.url }) {
                targets.append((preset.name, preset.url, false))
            }
        }
        if !current.isEmpty, !targets.contains(where: { $0.url == current }) {
            targets.insert(("custom", current, LocalAnisetteService.isLocalURL(current)), at: 0)
        }
        let rows: [AniPingRow] = await withTaskGroup(of: AniPingRow.self) { group in
            for target in targets {
                group.addTask {
                    let (ok, ms, why) = await pingAnisetteOnce(target.url, timeout: timeout)
                    return AniPingRow(name: target.name, url: target.url, ok: ok, ms: ms, local: target.local,
                                      active: activeURL == target.url, why: why,
                                      mac: SideBotApple.isMacADI(target.url),
                                      cooled: SideBotApple.isCooledDown(url: target.url))
                }
            }
            var collected: [AniPingRow] = []
            for await row in group { collected.append(row) }
            return collected
        }
        // #127: live Mac-ADI hosts always first (fixed order iloader, mac-ani, sidestore-new, stikstore),
        // regardless of ping; then the other healthy hosts by ms, then hosts in 401 cooldown, and
        // ani3server.fly.dev always last.
        let macOrder = SideBotApple.macADIURLs
        func aniRank(_ row: AniPingRow) -> Int {
            let key = SideBotApple.normalizeAnisetteKey(row.url)
            if SideBotApple.isReserveAnisette(key) { return 4 }
            if row.cooled { return 2 }
            if row.ok { return SideBotApple.isMacADI(key) ? 0 : 1 }
            return 3
        }
        let sorted = rows.sorted { left, right in
            let lr = aniRank(left), rr = aniRank(right)
            if lr != rr { return lr < rr }
            if lr == 0 {
                let li = macOrder.firstIndex(of: SideBotApple.normalizeAnisetteKey(left.url)) ?? Int.max
                let ri = macOrder.firstIndex(of: SideBotApple.normalizeAnisetteKey(right.url)) ?? Int.max
                if li != ri { return li < ri }
            }
            if left.ok, right.ok, left.ms != right.ms { return left.ms < right.ms }
            return left.url < right.url
        }
        let alive = sorted.filter { $0.ok }
        let countOk = alive.count
        let text = L10n.t("Anisette: живих \(countOk) з \(sorted.count)",
                          "Anisette: \(countOk) of \(sorted.count) alive",
                          ru: "Anisette: живых \(countOk) из \(sorted.count)",
                          de: "Anisette: \(countOk) von \(sorted.count) erreichbar")
        let payload: [String: Any] = [
            "ok": true,
            "results": sorted.map { $0.dict },
            "best": alive.first?.dict ?? NSNull(),
            "count_ok": countOk,
            "total": sorted.count,
            "active": current,
            "cached": false,
            "text": text,
        ]
        aniPingLock.lock()
        aniPingCache = (Date(), current, payload)
        aniPingLock.unlock()
        var reply = payload
        reply["state"] = buildState()
        return reply
    }

    // MARK: The rest of the page's actions

    /// `list_programs`: the Browse list over the enabled sources, paged, with the source filter the page draws.
    @MainActor
    private static func listPrograms(_ body: [String: Any]) async -> [String: Any] {
        let offset = max(0, intValue(body["offset"]) ?? 0)
        let limit = min(50, max(1, intValue(body["limit"]) ?? 30))
        let source = string(body, "source").lowercased()
        let result = await CatalogStore.shared.load()
        var seen = Set<String>()
        var sources: [String] = []
        var pool: [[String: Any]] = []
        for entry in result.apps {
            let key = entry.bundleID + "|" + entry.name.lowercased()
            guard seen.insert(key).inserted else { continue }
            if !sources.contains(entry.sourceName) { sources.append(entry.sourceName) }
            if !source.isEmpty,
               entry.sourceName.lowercased() != source, entry.sourceURL.lowercased() != source,
               entry.sourceName.lowercased().contains(source) == false {
                continue
            }
            var card = entry.card
            card["ram"] = WebAppIDs.isRAM(entry.bundleID)
            pool.append(card)
        }
        let slice = Array(pool.dropFirst(offset).prefix(limit))
        return ["ok": true, "items": slice, "total": pool.count,
                "more": offset + slice.count < pool.count,
                "sources_list": sources,
                "text": pool.isEmpty
                    ? L10n.t("Каталог порожній — додайте джерело (repo.json) у Налаштуваннях.",
                             "The catalog is empty — add a source (repo.json) in Settings.",
                             ru: "Каталог пуст — добавьте источник (repo.json) в настройках.",
                             de: "Der Katalog ist leer — eine Quelle (repo.json) in den Einstellungen hinzufügen.")
                    : ""]
    }

    /// `fetch_games_site`: the game links on one page, for the Автоклікер's Web-games list.
    private static func fetchGamesSite(_ raw: String) async -> [String: Any] {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["ok": false,
                    "text": L10n.t("Посилання має починатися з http:// або https://",
                                   "The link must start with http:// or https://",
                                   ru: "Ссылка должна начинаться с http:// или https://",
                                   de: "Der Link muss mit http:// oder https:// beginnen")]
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                return ["ok": false, "text": "HTTP \(http.statusCode)"]
            }
            let html = String(decoding: data.prefix(300_000), as: UTF8.self)
            let title = (regexMatches(html, "<title[^>]*>(.*?)</title>").first?.last ?? url.host ?? address)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let host = url.host ?? ""
            var games: [[String: Any]] = []
            var seen = Set<String>()
            for match in regexMatches(html, "<a[^>]+href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>") where match.count >= 3 {
                let href = match[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !href.isEmpty, !href.hasPrefix("#"), !href.lowercased().hasPrefix("javascript:"),
                      !href.lowercased().hasPrefix("mailto:") else { continue }
                let full = URL(string: href, relativeTo: url)?.absoluteString ?? href
                let text = decodeEntities(regexMatches(match[2], "<[^>]+>")
                    .map { $0[0] }
                    .reduce(match[2]) { $0.replacingOccurrences(of: $1, with: " ") })
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count >= 3, text.count <= 55, !seen.contains(full) else { continue }
                let lower = full.lowercased()
                let wanted = ["/game", "/play", "/app", "itch.io", "dos.zone", "quenq.com"]
                guard wanted.contains(where: { lower.contains($0) }) else { continue }
                seen.insert(full)
                games.append(["name": String(text.prefix(60)), "url": full, "desc": host, "cat": "custom"])
                if games.count >= 20 { break }
            }
            if games.isEmpty {
                games = [["name": title.isEmpty ? address : String(title.prefix(60)), "url": address,
                          "desc": host, "cat": "custom"]]
            }
            return ["ok": true, "games": games, "title": String(title.prefix(60))]
        } catch {
            return ["ok": false, "text": error.localizedDescription]
        }
    }

    /// `test_cell_notify`: posts the real Cellular Refresh pair through `UNUserNotificationCenter` —
    /// `TurnOffData`, the configured pause, then `TurnOnData` — so the button proves the permission, the
    /// banner and the user's Shortcuts automation instead of printing “sent”.
    private static func testCellNotify() async -> [String: Any] {
        let outcome = await CellularRefresh.testSequence()
        return ["ok": outcome.ok, "text": outcome.text]
    }

    /// The files of one container guest's data folder: `ha_list`, `ha_read`, `ha_write`, `ha_delete`.
    ///
    /// A container guest keeps its files inside this app, so they are read and written for real. A phone-installed
    /// app's container needs HouseArrest over the pairing tunnel, which this build's sideloader does not carry, and
    /// that is what the answer says for those bundles.
    @MainActor
    private static func haAction(action: String, body: [String: Any], model: SideBotModel) -> [String: Any] {
        let bundle = string(body, "bundle").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            return ["ok": false, "text": L10n.t("Вкажіть Bundle ID.", "Give a bundle ID.",
                                                ru: "Укажите Bundle ID.", de: "Bitte eine Bundle-ID angeben.")]
        }
        guard RuntimePaths.isSafeBundleID(bundle),
              let guest = model.installed.first(where: { $0.bundleID == bundle }) else {
            return ["ok": false,
                    "text": L10n.t("«\(bundle)» немає в контейнері. Файли застосунків з iPhone читаються через HouseArrest по тунелю, а в цій збірці sideloader його не має; файли гостьових .ipa — доступні тут.",
                                   "“\(bundle)” is not in the container. A phone app's files are read through HouseArrest over the tunnel, which this build's sideloader does not carry; a container guest's files are available here.",
                                   ru: "«\(bundle)» нет в контейнере. Файлы приложений с iPhone читаются через HouseArrest по туннелю, а в этой сборке sideloader его не имеет; файлы гостевых .ipa доступны здесь.",
                                   de: "„\(bundle)“ ist nicht im Container. Dateien von iPhone-Apps liest HouseArrest über den Tunnel, das dieser Sideloader nicht mitbringt; Dateien von Container-Gästen sind hier verfügbar.")]
        }
        let fm = FileManager.default
        let dataUUID = guest.dataUUID
        let root: URL = dataUUID.isEmpty
            ? RuntimePaths.data.appendingPathComponent(bundle, isDirectory: true)
            : RuntimePaths.data.appendingPathComponent(dataUUID, isDirectory: true)
        guard fm.fileExists(atPath: root.path) else {
            return ["ok": false,
                    "text": L10n.t("У \(guest.displayName) ще немає папки даних — запустіть додаток один раз у контейнері.",
                                   "\(guest.displayName) has no data folder yet — run it once in the container.",
                                   ru: "У \(guest.displayName) ещё нет папки данных — запустите приложение один раз в контейнере.",
                                   de: "\(guest.displayName) hat noch keinen Datenordner — die App einmal im Container starten.")]
        }
        let requested = string(body, "path").isEmpty ? "/Documents" : string(body, "path")
        let parts = requested.split(separator: "/").map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        var target = root
        for part in parts { target.appendPathComponent(part) }
        var remote = "/" + parts.joined(separator: "/")
        if remote == "/" { remote = "" }

        switch action {
        case "ha_list":
            let entries = (try? fm.contentsOfDirectory(at: target,
                                                       includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
            var rows: [[String: Any]] = []
            for entry in entries {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDirectory = values?.isDirectory ?? false
                rows.append(["name": entry.lastPathComponent,
                             "path": remote + "/" + entry.lastPathComponent,
                             "is_dir": isDirectory,
                             "size": isDirectory ? 0 : Int64(values?.fileSize ?? 0)])
            }
            rows.sort {
                let left = ($0["is_dir"] as? Bool) ?? false
                let right = ($1["is_dir"] as? Bool) ?? false
                if left != right { return left }
                return string($0, "name").lowercased() < string($1, "name").lowercased()
            }
            return ["ok": true, "path": remote.isEmpty ? "/" : remote, "entries": rows]
        case "ha_read":
            guard let data = try? Data(contentsOf: target) else {
                return ["ok": false, "text": L10n.t("Не вдалося прочитати файл.", "The file could not be read.",
                                                    ru: "Не удалось прочитать файл.", de: "Die Datei ließ sich nicht lesen.")]
            }
            guard data.count <= 64 * 1024 * 1024 else {
                return ["ok": false,
                        "text": L10n.t("Файл більший за 64 МБ — завантаження в сторінку стільки не тягне.",
                                       "The file is larger than 64 MB — the page cannot carry that.",
                                       ru: "Файл больше 64 МБ — страница столько не вытянет.",
                                       de: "Die Datei ist größer als 64 MB — das schafft die Seite nicht.")]
            }
            return ["ok": true, "b64": data.base64EncodedString(), "size": data.count,
                    "text": L10n.t("Прочитано \(target.lastPathComponent)", "Read \(target.lastPathComponent)",
                                   ru: "Прочитано \(target.lastPathComponent)", de: "\(target.lastPathComponent) gelesen")]
        case "ha_write":
            guard let data = Data(base64Encoded: string(body, "b64")) else {
                return ["ok": false, "text": L10n.t("Тіло файлу не в base64.", "The file body is not base64.",
                                                    ru: "Тело файла не в base64.", de: "Der Dateikörper ist kein base64.")]
            }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                return ["ok": true, "text": L10n.t("Записано \(target.lastPathComponent)", "Wrote \(target.lastPathComponent)",
                                                   ru: "Записано \(target.lastPathComponent)", de: "\(target.lastPathComponent) geschrieben")]
            } catch {
                return ["ok": false, "text": error.localizedDescription]
            }
        default:
            guard target.path != root.path else {
                return ["ok": false, "text": L10n.t("Корінь папки даних не видаляється.", "The data root is not deleted.",
                                                    ru: "Корень папки данных не удаляется.", de: "Der Datenstamm wird nicht gelöscht.")]
            }
            do {
                try fm.removeItem(at: target)
                return ["ok": true, "text": L10n.t("Видалено \(target.lastPathComponent)", "Deleted \(target.lastPathComponent)",
                                                   ru: "Удалено \(target.lastPathComponent)", de: "\(target.lastPathComponent) gelöscht")]
            } catch {
                return ["ok": false, "text": error.localizedDescription]
            }
        }
    }

    /// This phone's own address on the local network, for the answer `tool_tailcat` gives instead of a relay.
    private static func localIPv4() -> String {
        var address = ""
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return "" }
        defer { freeifaddrs(head) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = head
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            if let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_LOOPBACK == 0, flags & IFF_UP != 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(cString: host)
                    let private4 = text.hasPrefix("192.168.") || text.hasPrefix("10.")
                        || text.hasPrefix("172.") || text.hasPrefix("100.")
                    if private4 {
                        address = text
                        break
                    }
                }
            }
            pointer = current.pointee.ifa_next
        }
        return address
    }

    private static func regexMatches(_ text: String, _ pattern: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern,
                                                        options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        return expression.matches(in: text, range: range).map { match in
            (0 ..< match.numberOfRanges).map { index in
                guard let found = Range(match.range(at: index), in: text) else { return "" }
                return String(text[found])
            }
        }
    }

    private static func decodeEntities(_ text: String) -> String {
        var value = text
        for (entity, replacement) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                                      ("&#39;", "'"), ("&nbsp;", " ")] {
            value = value.replacingOccurrences(of: entity, with: replacement)
        }
        return value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    // MARK: Install jobs

    @MainActor
    private static func startInstall(url: URL, name: String?, dest: String, kind: String) -> [String: Any] {
        let label = name ?? url.lastPathComponent
        let toPhone = dest != "container" && dest != "local"
        let job = MiniappJobs.shared.start(kind: kind,
                                           label: L10n.t("Завантажую \(label)…", "Downloading \(label)…"),
                                           display: label) { id, report in
            if toPhone {
                // Streaming download: report text + percent every second, and the ETA / MB/s the page and Live
                // Activity show. The download is 0–70%; signing and installing take the remaining steps.
                let result = await PhoneInstaller.installIPA(remoteURL: url, progress: nil) { line, pct, eta, speed in
                    report(line, pct)
                    if eta != nil || speed != nil {
                        MiniappJobs.shared.setMetrics(id, eta: eta, speed: speed)
                    }
                }
                switch result {
                case .success(let text):
                    report(L10n.t("Встановлено на iPhone", "Installed on the iPhone"), 100)
                    return (true, text.isEmpty ? L10n.t("Встановлено на iPhone: \(label)", "Installed on the iPhone: \(label)") : text)
                case .failure(let failure):
                    return (false, failure.message)
                }
            }
            report(L10n.t("Завантажую \(label)…", "Downloading \(label)…"), 0)
            let installResult = await SideBotModel.shared.install(remoteURL: url, nameHint: name, update: { line, pct, eta, speed in
                report(line, pct)
                if eta != nil || speed != nil {
                    MiniappJobs.shared.setMetrics(id, eta: eta, speed: speed)
                }
            })
            if let error = installResult {
                return (false, error)
            }
            report(L10n.t("Встановлено в контейнер", "Installed into the container"), 100)
            return (true, L10n.t("Встановлено в контейнер: \(label)", "Installed into the container: \(label)"))
        }
        return ["ok": true, "job": job, "status": "started", "kind": kind,
                "text": L10n.t("Завантажую \(label)…", "Downloading \(label)…")]
    }

    /// `ota_install` / `install_url {ota: true}`: signs with the Apple ID and hands the package to iOS's system
    /// installer through `itms-services://` (no pairing, no VPN). An already prepared item's `id` only reopens
    /// the installer.
    @MainActor
    private static func startOTAInstall(url: URL?, body: [String: Any] = [:]) async -> [String: Any] {
        let id = string(body, "id")
        if !id.isEmpty, let item = OTAStore.shared.item(id: id) {
            SideBotDiagLog.log("ota_install: reopen id=\(id)")
            let (ok, text) = await launchOTAInstaller(item)
            return ["ok": ok, "text": text, "item": OTAStore.shared.row(for: item)]
        }
        let bundle = string(body, "bundle")
        let rawURL = string(body, "url")
        SideBotDiagLog.log("ota_install: id=\(id.isEmpty ? "-" : id) bundle=\(bundle.isEmpty ? "-" : bundle) url=\(rawURL.isEmpty ? "-" : diagURL(rawURL)) pending=\(pendingImport?.name ?? "-")")
        var sourcePath: String?
        var downloadURL: URL? = url
        if downloadURL == nil, !rawURL.isEmpty { downloadURL = URL(string: rawURL) }
        // A local file (an `.ipa` or an unpacked `.app`) is signed where it is; only http(s) is downloaded.
        if let candidate = downloadURL, candidate.isFileURL {
            sourcePath = candidate.path
            downloadURL = nil
        }
        if sourcePath == nil, downloadURL == nil, !bundle.isEmpty,
           let guest = SideBotModel.shared.installed.first(where: { $0.bundleID == bundle || $0.displayName == bundle }) {
            sourcePath = guest.appURL.path
        }
        if sourcePath == nil, downloadURL == nil, !bundle.isEmpty {
            if let entry = await catalogEntry(for: bundle), let link = URL(string: entry.downloadURL) {
                downloadURL = link
            } else {
                return ["ok": false, "text": L10n.t("Немає посилання на .ipa для «\(bundle)».",
                                                    "No .ipa link is known for “\(bundle)”.")]
            }
        }
        // Nothing named: the last file imported from the page (the import → «Встановити» button).
        if sourcePath == nil, downloadURL == nil, bundle.isEmpty, let pending = pendingImport,
           pending.path.lowercased().hasSuffix(".ipa") || pending.path.lowercased().hasSuffix(".app") {
            sourcePath = pending.path
            SideBotDiagLog.log("ota_install: using last imported file \(pending.name)")
        }
        guard sourcePath != nil || downloadURL != nil else {
            return ["ok": false, "text": L10n.t("Вкажіть посилання на .ipa, додаток контейнера (bundle) або id готового OTA-файлу.",
                                                "Give an .ipa link, a container app (bundle) or the id of a prepared OTA file.")]
        }
        let otaLabel = L10n.t("Готую встановлення без VPN…", "Preparing the no-VPN install…",
                              ru: "Готовлю установку без VPN…", de: "Bereite die Installation ohne VPN vor…")
        let otaJobTitle = URL(string: rawURL)?.lastPathComponent
            ?? (sourcePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? (bundle.isEmpty ? "OTA" : bundle))
        let job = MiniappJobs.shared.start(kind: "ota", label: otaLabel, display: otaJobTitle) { id, report in
            var appPath = sourcePath
            if appPath == nil, let downloadURL {
                do {
                    report(L10n.t("Завантажую \(downloadURL.lastPathComponent)…", "Downloading \(downloadURL.lastPathComponent)…"), 5)
                    let local = RuntimePaths.imports.appendingPathComponent("ota-\(UUID().uuidString.prefix(8))-\(downloadURL.lastPathComponent)")
                    let downloader = RemoteDownloader(label: downloadURL.lastPathComponent, destination: local) { line, pct, eta, speed in
                        report(line, Int(Double(pct) * 0.7))
                        if eta != nil || speed != nil { MiniappJobs.shared.setMetrics(id, eta: eta, speed: speed) }
                    }
                    try await downloader.start(from: downloadURL)
                    appPath = local.path
                } catch {
                    SideBotDiagLog.log("ota: download failed: \(error.localizedDescription)")
                    return (false, error.localizedDescription)
                }
            }
            guard let appPath else {
                return (false, L10n.t("Немає файлу для підпису.", "Nothing to sign."))
            }
            SideBotDiagLog.log("ota: sign start \(URL(fileURLWithPath: appPath).lastPathComponent)")
            let memory = (WebSettings.dictionary("sign_opts")["increased_memory"] as? Bool) ?? false
            switch await AppleIDJobs.signForOTA(appPath: appPath, memory: memory, report: { line in report(line, nil) }) {
            case .failure(let failure):
                SideBotDiagLog.log("ota: sign failed: \(failure.message)")
                return (false, failure.message)
            case .success(let item):
                SideBotDiagLog.log("ota: sign ok id=\(item.id) bundle=\(item.bundleID) version=\(item.version)")
                return await launchOTAInstaller(item)
            }
        }
        return ["ok": true, "job": job, "status": "started", "kind": "ota", "text": otaLabel]
    }

    /// Opens `itms-services://` for a prepared item; without an HTTPS reflector it says what is missing instead
    /// of handing iOS a URL it refuses.
    @MainActor
    private static func launchOTAInstaller(_ item: OTAItem) async -> (Bool, String) {
        guard let url = OTAStore.shared.itmsURL(for: item) else {
            let local = OTAStore.shared.localManifestURLString(for: item)
            SideBotDiagLog.log("ota: no HTTPS reflector, local manifest \(local)")
            return (false, L10n.t("iOS приймає встановлення лише з HTTPS-manifest. Локальний manifest готовий: \(local) — увімкніть HTTPS-рефлектор у Налаштуваннях → «Встановлення без VPN» (типово https://sidebot-ota.sidebot.workers.dev, скрипт scripts/ota-reflector-worker.js).",
                                   "iOS accepts an install only from an HTTPS manifest. The local manifest is ready: \(local) — turn the HTTPS reflector on in Settings → “No-VPN install” (the default is https://sidebot-ota.sidebot.workers.dev, the script is scripts/ota-reflector-worker.js)."))
        }
        let manifest = OTAStore.shared.manifestURLString(for: item) ?? ""
        SideBotDiagLog.log("ota: open id=\(item.id) manifest=\(diagURL(manifest)) ipa=\(OTAStore.shared.localIPAURLString(for: item)) bundle=\(item.bundleID) version=\(item.version)")
        let opened = await OTAStore.shared.open(url)
        SideBotDiagLog.log("ota: open result=\(opened) id=\(item.id)")
        if opened {
            return (true, L10n.t("Системний інсталятор iOS відкрито для \(item.title) — підтвердьте встановлення на екрані.",
                                 "iOS's system installer is open for \(item.title) — confirm the install on screen."))
        }
        return (false, L10n.t("iOS не прийняв itms-services-посилання (перевірте, що рефлектор відкривається в Safari).",
                               "iOS did not accept the itms-services link (check that the reflector opens in Safari)."))
    }

    @MainActor
    private static func startAPKDownload(url: URL) async -> [String: Any] {
        let label = url.lastPathComponent
        let job = MiniappJobs.shared.start(kind: "apk", label: L10n.t("Завантажую \(label)…", "Downloading \(label)…")) { report in
            do {
                report(L10n.t("Завантажую \(label)…", "Downloading \(label)…"), 20)
                let (temp, response) = try await URLSession.shared.download(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    return (false, "HTTP \(http.statusCode)")
                }
                let local = RuntimePaths.imports.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(label)")
                try? FileManager.default.moveItem(at: temp, to: local)
                report(L10n.t("Сканую \(label)…", "Scanning \(label)…"), 60)
                await AndroidStore.shared.importAPK(from: local)
                report(L10n.t("APK додано", "APK added"), 100)
                return (true, L10n.t("APK додано в контейнер: \(label)", "APK added to the container: \(label)"))
            } catch {
                return (false, error.localizedDescription)
            }
        }
        return ["ok": true, "job": job, "kind": "apk", "status": "started",
                "text": L10n.t("Завантажую \(label)…", "Downloading \(label)…")]
    }

    // MARK: Catalog warm-up, icon proxy, export and the bonjour bridge

    @MainActor private static var catalogKickInFlight = false
    @MainActor private static var iconCache: [String: (data: Data, type: String)] = [:]

    /// The first catalog read starts in the background when the page asks for state before it has happened, so
    /// News and «Свіжі оновлення» are filled in as soon as the feeds answer.
    @MainActor
    static func kickCatalogLoad() {
        if CatalogStore.shared.hasLoaded || catalogKickInFlight { return }
        catalogKickInFlight = true
        Task { @MainActor in
            _ = await CatalogStore.shared.load()
            catalogKickInFlight = false
            SideBotModel.shared.webController?.pushState()
        }
    }

    /// `/miniapp-icon?u=<encoded remote URL>`: fetches a catalog icon through the host. The page's responses carry
    /// `Cross-Origin-Embedder-Policy: require-corp`, which blocks plain remote <img> loads in WKWebView, so every
    /// catalog icon is served from this same-origin route instead.
    @MainActor
    private static func proxyIcon(_ request: HTTPRequest, completion: @escaping (Int, String, Data) -> Void) async {
        let raw = (request.query["u"] ?? request.query["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            completion(404, "text/plain; charset=utf-8", Data()); return
        }
        if let hit = iconCache[raw] {
            completion(200, hit.type, hit.data); return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            guard code < 400, !data.isEmpty, data.count <= 4_000_000 else {
                completion(404, "text/plain; charset=utf-8", Data()); return
            }
            let mime = (http?.value(forHTTPHeaderField: "Content-Type") ?? "image/png").lowercased()
            let type = mime.hasPrefix("image/") ? mime : "image/png"
            if iconCache.count >= 120 { iconCache.removeAll() }
            iconCache[raw] = (data, type)
            completion(200, type, data)
        } catch {
            completion(404, "text/plain; charset=utf-8", Data())
        }
    }

    /// `GET /miniapp-api/export` needs a Content-Disposition filename, which the JSON completion closure does not
    /// carry, so it is answered here directly.
    private func exportRespond(_ request: HTTPRequest, on connection: NWConnection) {
        Task { @MainActor in
            let (status, type, data, filename) = Self.exportPayload(request.query)
            var headers = ["X-Content-Type-Options": "nosniff"]
            if let filename {
                headers["Content-Disposition"] = "attachment; filename=\"\(filename.replacingOccurrences(of: "\"", with: ""))\""
            }
            self.send(status: status, type: type, body: data, headers: headers, on: connection)
        }
    }

    /// The exports the Minis page asks for (`what=p12|provision|pairing|mobileconfig|appstore|yaml|conf`) and, for
    /// an empty `what` or `backup`, a JSON backup of profiles, settings and sources (never a password).
    @MainActor
    private static func exportPayload(_ query: [String: String]) -> (Int, String, Data, String?) {
        let what = (query["what"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = (query["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch what {
        case "p12":
            if let data = CertificateStore.shared.p12 { return (200, "application/octet-stream", data, "cert.p12") }
            return (404, "text/plain; charset=utf-8", Data("no certificate\n".utf8), nil)
        case "provision", "mobileprovision":
            if let data = provisioningData() { return (200, "application/octet-stream", data, "cert.mobileprovision") }
            return (404, "text/plain; charset=utf-8", Data("no provisioning profile\n".utf8), nil)
        case "pairing":
            let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
            var chosen: URL?
            if !name.isEmpty, !name.contains("/"), !name.contains("..") {
                let candidate = directory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) { chosen = candidate }
            }
            if chosen == nil, let path = SideloaderClient.pairingFile { chosen = URL(fileURLWithPath: path) }
            if chosen == nil {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                if let first = SideloaderClient.orderedPairingNames(names).first {
                    chosen = directory.appendingPathComponent(first)
                }
            }
            if let url = chosen, let data = try? Data(contentsOf: url) {
                return (200, "application/octet-stream", data, url.lastPathComponent)
            }
            return (404, "text/plain; charset=utf-8", Data("no pairing file\n".utf8), nil)
        case "mobileconfig", "webclip", "sidebot.mobileconfig":
            let icon = (try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("sidebot-icon.png"))) ?? Data()
            let data = webClipProfile(title: "SideBot", identifier: "com.sidebot.webclip",
                                      urlString: "http://127.0.0.1:8080/sidebot.html", icon: icon)
            return (200, "application/x-apple-aspen-config", data, "SideBot.mobileconfig")
        case "appstore", "appstore.mobileconfig":
            let icon = (try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("sidebot-icon.png"))) ?? Data()
            let data = webClipProfile(title: "App Store", identifier: "com.sidebot.webclip.appstore",
                                      urlString: "http://127.0.0.1:8080/appstore.html", icon: icon)
            return (200, "application/x-apple-aspen-config", data, "AppStore.mobileconfig")
        case "yaml", "localdev", "conf", "loopback":
            return (404, "text/plain; charset=utf-8",
                    Data("loopback profile is not generated on this device\n".utf8), nil)
        default:
            let formatter = ISO8601DateFormatter()
            let apple = SideBotApple.state()
            let settings = WebSettings.all().filter { !$0.key.lowercased().contains("password") }
            let sources = CatalogStore.shared.allSources().map { row -> [String: Any] in
                ["id": row.id, "name": row.name, "url": row.url, "enabled": row.enabled, "builtin": row.builtin]
            }
            let pairingDir = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
            let pairingNames = (try? FileManager.default.contentsOfDirectory(atPath: pairingDir.path)) ?? []
            var profiles: [[String: Any]] = []
            if let email = SideBotApple.savedEmail, !email.isEmpty {
                let label = apple.team.isEmpty ? email : apple.team
                profiles.append(["id": email, "apple_id": email, "label": label, "name": label,
                                 "team": apple.teamID, "udid": WebSettings.string("udid"),
                                 "active": true, "signed_in": apple.signedIn])
            }
            let backup: [String: Any] = [
                "ok": true,
                "app": versionLine(),
                "exported_at": formatter.string(from: Date()),
                "profiles": profiles,
                "apple": ["email": SideBotApple.savedEmail ?? "", "signed_in": apple.signedIn,
                          "team": apple.team, "team_id": apple.teamID],
                "settings": settings,
                "sources": sources,
                "pairings": SideloaderClient.orderedPairingNames(pairingNames),
                "apps": SideBotModel.shared.installed.map { ["bundle": $0.bundleID, "name": $0.displayName, "version": $0.version] },
            ]
            return (200, "application/json; charset=utf-8", jsonData(backup), "sidebot-backup.json")
        }
    }

    @MainActor
    private static func webClipProfile(title: String, identifier: String, urlString: String, icon: Data) -> Data {
        let payload: [String: Any] = [
            "PayloadType": "com.apple.webClip.managed",
            "PayloadIdentifier": identifier,
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "Label": title,
            "URL": urlString,
            "IsRemovable": true,
            "FullScreen": true,
            "Icon": icon,
        ]
        let profile: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadIdentifier": identifier + ".profile",
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "PayloadDisplayName": title,
            "PayloadOrganization": "SideBot",
            "PayloadDescription": "\(title) — SideBot Web Clip",
            "PayloadContent": [payload],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)) ?? Data()
    }

    @MainActor
    private static func bonjourBody(_ request: HTTPRequest) -> [String: Any] {
        let contentType = request.headers["content-type"]?.lowercased() ?? ""
        if contentType.contains("x-sidebot-bonjour") {
            let text = String(data: request.body, encoding: .utf8) ?? ""
            var raw: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<eq])
                let value = String(trimmed[trimmed.index(after: eq)...])
                if !key.isEmpty { raw[key] = value }
            }
            return raw.mapValues { $0 as Any }
        }
        if let json = request.json { return json }
        var body = parseFormBody(request.body)
        body.removeValue(forKey: "compact")
        return body.mapValues { $0 as Any }
    }

    private static func parseFormBody(_ data: Data) -> [String: String] {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return [:] }
        func decode(_ part: Substring) -> String {
            let plus = String(part).replacingOccurrences(of: "+", with: " ")
            return plus.removingPercentEncoding ?? plus
        }
        var out: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let pieces = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = pieces.isEmpty ? "" : decode(pieces[0])
            let value = pieces.count > 1 ? decode(pieces[1]) : ""
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    @MainActor
    static func buildState() -> [String: Any] {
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
        let sources: [[String: Any]] = CatalogStore.shared.allSources().map { row in
            ["id": row.id, "n": row.name, "u": row.url, "e": row.enabled]
        }
        let news: [[String: Any]] = CatalogStore.shared.cachedNews.prefix(12).map { item in
            ["t": item.title, "c": item.caption, "d": item.date]
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let appIDs = appIDItems()
        let settings = WebSettings.all()
        let team = model.certificate?.teamID ?? ""
        let configured = CertificateStore.shared.isConfigured
        let savedUDID = WebSettings.string("udid").trimmingCharacters(in: .whitespacesAndNewlines)
        Self.kickCatalogLoad()
        let appleAccount = SideBotApple.state()
        let profiles: [[String: Any]] = {
            guard let email = SideBotApple.savedEmail, !email.isEmpty else {
                return configured
                    ? [["id": "keychain", "name": team.isEmpty ? "Certificate" : "Team \(team)",
                        "label": team.isEmpty ? "Certificate" : "Team \(team)", "team": team,
                        "active": true, "current": true]]
                    : []
            }
            let label = appleAccount.team.isEmpty ? email : appleAccount.team
            var row: [String: Any] = ["id": email, "apple_id": email,
                                      "label": label,
                                      "name": label,
                                      "team": appleAccount.teamID.isEmpty ? team : appleAccount.teamID,
                                      "team_name": appleAccount.team,
                                      "udid": savedUDID,
                                      "active": true,
                                      "current": true,
                                      "authed": appleAccount.signedIn]
            if let expires = appleAccount.expires {
                row["expires"] = formatter.string(from: expires)
            }
            return [row]
        }()
        let currentProfile: String = (profiles.first?["label"] as? String) ?? ""
        let appleState: [String: Any] = {
            var row: [String: Any] = ["signed_in": appleAccount.signedIn,
                                      "expired": appleAccount.expired,
                                      "email": SideBotApple.savedEmail ?? "",
                                      "team": appleAccount.team,
                                      "team_id": appleAccount.teamID,
                                      "has_password": SideBotApple.savedPassword != nil]
            if let expires = appleAccount.expires { row["expires"] = formatter.string(from: expires) }
            return row
        }()
        let catalogLoaded = CatalogStore.shared.hasLoaded
        let recentUpdates: [[String: Any]] = catalogLoaded ? CatalogStore.shared.recentUpdates(limit: 15) : []
        let autoDict = (settings["auto"] as? [String: Any]) ?? ["on": true, "days": 5, "hours": 1, "last": "", "n": 0]
        let cellNames = (settings["cell_names"] as? [String: Any]) ?? ["off": "TurnOffData", "on": "TurnOnData"]
        let cellDelays = (settings["cell_delays"] as? [String: Any]) ?? ["off": 1, "on": 1]
        let state: [String: Any] = [
            "ok": true,
            "lang": L10n.language.rawValue,
            "backend": "local",
            "version": "SideBot.ipa \(version) (\(build))",
            "build": version,
            "status": ["build": "\(version) (\(build))", "apps": apps.count, "srcs": sources.count, "backend": "local"],
            "apps": apps,
            "containerApps": model.installed.count,
            "deviceAppsSource": DeviceAppsStore.shared.sourceLabel,
            "updates": 0,
            "has_pairing": !model.pairingFiles.isEmpty,
            "pairing_path": model.pairingFiles.first.map {
                RuntimePaths.documents.appendingPathComponent("Pairing/\($0)").path
            } ?? "",
            "cert": ["n": model.certificateDays, "a": team],
            "profiles": profiles,
            "current_profile": currentProfile,
            "device_udid": savedUDID,
            "apple": appleState,
            // #126: expired / revoked Apple ID session (persisted in apple_reauth.json, no secrets).
            "apple_reauth": AppleReauth.load().dictionary,
            "anisette_url": SideBotApple.anisetteURL,
            "anisette_fail_until": SideBotApple.cooldownSnapshot(),
            "local_anisette": LocalAnisetteService.shared.snapshot(),
            "apple_signin": true,
            "auto": autoDict,
            "cell": WebSettings.bool("cell"),
            "ask": WebSettings.bool("ask_signopts"),
            "srcs": sources,
            "news": news,
            "recent_updates": recentUpdates,
            "ids": ["u": appIDs.count, "l": 10, "n": 10, "a": 0, "al": 3],
            "cell_names": cellNames,
            "cell_delays": cellDelays,
            "loopback": ["mode": WebSettings.string("loopback_mode", default: "localdev"),
                         "modes": ["localdev", "clashmi", "wireguard"]],
            "cert_mode": WebSettings.string("cert_mode", default: "reuse"),
            "installDest": WebSettings.string("installDest", default: "phone"),
            "ext": WebSettings.string("ext"),
            "ntfy": WebSettings.string("ntfy"),
            "uc": WebSettings.dictionary("uc"),
        ]
        return state
    }

    static func versionLine() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "SideBot.ipa \(version) (\(build))"
    }

    nonisolated static func jsonData(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func json(_ object: Any) -> Data { Self.jsonData(object) }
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
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}
