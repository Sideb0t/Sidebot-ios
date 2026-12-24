import Darwin
import Foundation
import Network

/// The socket queue lives outside the actor: the listener's callbacks run here, and only their results hop to main.
private let mcpQueue = DispatchQueue(label: "com.sidebot.mcp")

/// A local MCP server (Model Context Protocol, Streamable HTTP) on `http://127.0.0.1:8787/mcp` — and, because the
/// listener is on every interface, on the phone's own Wi-Fi address too (`http://<en0>:8787/mcp`), so an agent on a
/// laptop beside it (`nanoMuse`, Claude, Cursor) can drive SideBot without Minis, a tunnel or an account.
///
/// It speaks JSON-RPC 2.0 over a single POST endpoint — the Streamable HTTP transport's JSON response mode:
/// `initialize`, `tools/list`, `tools/call` and `ping`, answered with `application/json`. No SSE stream is offered,
/// which the transport allows for servers whose tools answer immediately.
///
/// Every tool maps onto something the native tabs already do; nothing here is a separate implementation that could
/// drift from the app.
@MainActor
final class MCPServer: ObservableObject {
    static let shared = MCPServer()
    static let defaultPort: UInt16 = 8787
    static let endpoint = "http://127.0.0.1:8787/mcp"
    /// The same server over the phone's Wi-Fi address, when it has one: what another device on the network opens.
    /// `nonisolated`: it reads the interfaces and nothing of the server's state, so a request handler on any thread
    /// can ask for it.
    nonisolated static var lanEndpoint: String? {
        guard let address = wifiIPv4() else { return nil }
        return "http://\(address):8787/mcp"
    }

    /// The phone's own IPv4 on the local network, read straight from the kernel with `getifaddrs`: `en0` (Wi-Fi)
    /// first, then the first other up, non-loopback private IPv4 when `en0` has none (for example a Personal
    /// Hotspot on `bridge100`). No external request is made.
    nonisolated static func wifiIPv4() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(cString: host)
            let name = String(cString: entry.pointee.ifa_name)
            if name == "en0" {
                // The real Wi-Fi address, whatever range the network hands out.
                return value
            }
            if fallback == nil, isPrivateIPv4(value) {
                fallback = value
            }
        }
        return fallback
    }

    /// RFC 1918 private ranges plus the link-local (`169.254/16`) and carrier-grade NAT (`100.64/10`) blocks.
    nonisolated static func isPrivateIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172, (16...31).contains(parts[1]) { return true }
        if parts[0] == 192, parts[1] == 168 { return true }
        if parts[0] == 169, parts[1] == 254 { return true }
        if parts[0] == 100, (64...127).contains(parts[1]) { return true }
        return false
    }

    @Published private(set) var running = false
    @Published private(set) var requests = 0
    @Published private(set) var lastError: String?
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "sidebot.mcp.enabled")
            if enabled { autoStart() } else { stop() }
        }
    }

    private var listener: NWListener?

    private init() {
        enabled = UserDefaults.standard.object(forKey: "sidebot.mcp.enabled") as? Bool ?? true
    }

    // MARK: Lifecycle

    func autoStart() {
        guard enabled, !running else { return }
        start()
    }

    func start() {
        guard !running else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Every interface, not just loopback (#52840): the page, the MCP pill and `nanoMuse` on a laptop all reach
        // the same tools. `127.0.0.1:8787` keeps working; the phone's Wi-Fi address starts answering too.
        let port = NWEndpoint.Port(rawValue: Self.defaultPort) ?? 8787
        do {
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.running = true
                        self.lastError = nil
                    case .failed(let error):
                        self.running = false
                        self.lastError = error.localizedDescription
                    case .cancelled:
                        self.running = false
                    default:
                        break
                    }
                }
            }
            listener.start(queue: mcpQueue)
            self.listener = listener
            running = true
        } catch {
            running = false
            lastError = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
    }

    func toggle() {
        enabled.toggle()
    }

    /// Asks another MCP server — one the page lists under «Зовнішні MCP-сервери» — what it offers: `initialize`, then
    /// `tools/list`, over the same Streamable HTTP endpoint the app's own server speaks. Nothing is stored: this is
    /// the badge the page shows after «Перевірити».
    nonisolated static func probe(url: String, token: String = "") async -> (ok: Bool, tools: Int, names: [String], error: String) {
        guard let endpoint = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return (false, 0, [], "bad URL")
        }
        func call(_ method: String, _ params: [String: Any]) async -> [String: Any]? {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let payload: [String: Any] = ["jsonrpc": "2.0", "id": UUID().uuidString, "method": method, "params": params]
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    return ["__http": http.statusCode]
                }
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                if let error = object["error"] as? [String: Any] {
                    return ["__error": (error["message"] as? String) ?? "MCP error"]
                }
                return (object["result"] as? [String: Any]) ?? [:]
            } catch {
                return ["__error": error.localizedDescription]
            }
        }
        let hello = await call("initialize", ["protocolVersion": "2025-06-18",
                                              "capabilities": [String: Any](),
                                              "clientInfo": ["name": "sidebot", "version": "2"]])
        if let code = hello?["__http"] as? Int { return (false, 0, [], "HTTP \(code)") }
        if let message = hello?["__error"] as? String { return (false, 0, [], message) }
        guard hello != nil else { return (false, 0, [], "no answer") }
        let list = await call("tools/list", [:])
        if let message = list?["__error"] as? String { return (false, 0, [], message) }
        let tools = (list?["tools"] as? [[String: Any]]) ?? []
        let names = tools.compactMap { $0["name"] as? String }
        return (true, names.count, names, "")
    }

    var statusPayload: [String: Any] {
        let wifi = Self.wifiIPv4() ?? ""
        return ["ok": true,
                "enabled": enabled,
                "running": running,
                "endpoint": Self.endpoint,
                "wifi_ip": wifi,
                "lan_endpoint": wifi.isEmpty ? "" : "http://\(wifi):\(Self.defaultPort)/mcp",
                "requests": requests,
                "error": lastError ?? "",
                "tools": Self.toolNames]
    }

    /// How many tools `tools/list` offers, for the Autoclicker's MCP row.
    static var toolCount: Int { tools.count }
    /// The tools' names, so the page can list them without calling `tools/list` itself.
    static var toolNames: [String] { tools.compactMap { ($0["name"] as? String) } }

    var statusText: String {
        if !enabled { return L10n.t("MCP вимкнено", "MCP is off") }
        if running {
            if let lan = MCPServer.lanEndpoint {
                return L10n.t("MCP · 127.0.0.1:8787 · Працює · \(lan)", "MCP · 127.0.0.1:8787 · Running · \(lan)",
                              ru: "MCP · 127.0.0.1:8787 · Работает · \(lan)", de: "MCP · 127.0.0.1:8787 · Läuft · \(lan)")
            }
            return L10n.t("MCP · 127.0.0.1:8787 · Працює", "MCP · 127.0.0.1:8787 · Running")
        }
        return L10n.t("MCP · не слухає", "MCP · not listening")
    }

    // MARK: HTTP

    // The listener's callbacks arrive on `queue`, not on the main actor, so the socket half is nonisolated and only
    // the state it reports hops to the main actor.
    nonisolated private func accept(_ connection: NWConnection) {
        connection.start(queue: mcpQueue)
        receive(connection, buffer: Data())
    }

    nonisolated private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = HTTPRequest(data: accumulated) {
                self.respond(request, on: connection)
                return
            }
            if isComplete || error != nil || accumulated.count > 512 * 1024 {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: accumulated)
        }
    }

    nonisolated private func respond(_ request: HTTPRequest, on connection: NWConnection) {
        Task { @MainActor in self.requests += 1 }
        if request.method == "GET" {
            // The transport's optional server-to-client stream is not offered; a plain GET says where the endpoint is.
            let body = Data("SideBot MCP endpoint: POST \(Self.endpoint)\n".utf8)
            send(status: 200, type: "text/plain; charset=utf-8", body: body, on: connection)
            return
        }
        if request.method == "OPTIONS" {
            // The in-app agent page calls this endpoint from 127.0.0.1:8080, so the preflight has to succeed.
            send(status: 204, type: "text/plain; charset=utf-8", body: Data(), on: connection)
            return
        }
        guard request.method == "POST" else {
            send(status: 405, type: "text/plain; charset=utf-8", body: Data("POST only\n".utf8), on: connection)
            return
        }
        guard let json = request.json else {
            let error = Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error")
            send(status: 200, type: "application/json; charset=utf-8", body: error, on: connection)
            return
        }

        Task { @MainActor in
            let response = await Self.handle(json)
            if let response {
                self.send(status: 200, type: "application/json; charset=utf-8", body: response, on: connection)
            } else {
                // A notification has no response body.
                self.send(status: 202, type: "text/plain; charset=utf-8", body: Data(), on: connection)
            }
        }
    }

    nonisolated private func send(status: Int, type: String, body: Data, on connection: NWConnection) {
        var header = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        header += "Content-Type: \(type)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Access-Control-Allow-Headers: content-type, mcp-session-id, mcp-protocol-version\r\n"
        header += "Access-Control-Allow-Methods: POST, GET, OPTIONS\r\n"
        header += "Mcp-Session-Id: sidebot-local\r\n"
        var data = Data(header.utf8)
        data.append(Data("\r\n".utf8))
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: JSON-RPC

    nonisolated static func errorResponse(id: Any, code: Int, message: String) -> Data {
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private static func result(id: Any, _ result: [String: Any]) -> Data {
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// Returns nil for notifications (no `id`), which the transport answers with 202 and no body.
    private static func handle(_ json: [String: Any]) async -> Data? {
        let method = (json["method"] as? String) ?? ""
        let id = json["id"] ?? NSNull()
        let isNotification = json["id"] == nil
        let params = (json["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let handshake: [String: Any] = [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "sidebot-local", "version": "2.0"],
                "instructions": "SideBot on this iPhone. Tools read and drive the app: status, the apps installed on the phone, the container, ROM profiles, installs, launches, background mode and tabs.",
            ]
            return isNotification ? nil : result(id: id, handshake)
        case "notifications/initialized", "notifications/cancelled":
            return nil
        case "ping":
            return isNotification ? nil : result(id: id, ["ok": true])
        case "tools/list":
            return isNotification ? nil : result(id: id, ["tools": tools])
        case "tools/call":
            let name = (params["name"] as? String) ?? ""
            let arguments = (params["arguments"] as? [String: Any]) ?? [:]
            let call = await call(name: name, arguments: arguments)
            let text = (try? JSONSerialization.data(withJSONObject: call, options: [.prettyPrinted, .sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let payload: [String: Any] = [
                "content": [["type": "text", "text": text]],
                "isError": (call["ok"] as? Bool) == false,
            ]
            return isNotification ? nil : result(id: id, payload)
        default:
            return isNotification ? nil : errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: Tools

    private static var tools: [[String: Any]] {
        [
            tool("sidebot_status", "State of SideBot: local server, certificate, container and device app counts, MCP."),
            tool("sidebot_apps", "Apps installed on the iPhone (Мої додатки), with the source of the list."),
            tool("container_apps", "Guest apps inside the container, with the ROM profile each one uses."),
            tool("rom_profiles", "ROM profiles and the active one."),
            tool("rom_switch", "Switch the active ROM profile.", ["id": ["type": "string", "description": "Profile id or name"]]),
            tool("sidebot_install", "Install an .ipa from a URL into the container.",
                 ["url": ["type": "string", "description": "https address of the .ipa"],
                  "name": ["type": "string", "description": "Optional display name"]],
                 required: ["url"]),
            tool("sidebot_launch", "Launch a guest app from the container.",
                 ["guest": ["type": "string", "description": "Bundle id, folder or display name"],
                  "jit": ["type": "boolean", "description": "Launch with the JIT flag"]],
                 required: ["guest"]),
            tool("sidebot_refresh_all", "Re-sign every guest app with the imported certificate."),
            tool("sidebot_keepalive", "Set the background keep-alive mode.",
                 ["mode": ["type": "string", "enum": ["off", "audio", "location", "both"]]],
                 required: ["mode"]),
            tool("sidebot_open_tab", "Open a tab.",
                 ["tab": ["type": "string", "enum": ["sidebot", "container", "appstore", "autoclicker", "linux", "settings"]]],
                 required: ["tab"]),
            tool("sidebot_local_restart", "Start or restart the local server on 127.0.0.1:8080."),
            tool("sidebot_log", "The last lines of the in-app log."),
            tool("shell_run", "Run a shell command in the real Alpine Linux guest (iSH) on this iPhone.",
                 ["command": ["type": "string", "description": "Command line, run through /bin/sh -c"],
                  "timeout": ["type": "number", "description": "Seconds before the command is killed (default 120)"]],
                 required: ["command"]),
            tool("linux_status", "Whether the Linux guest is built, booted, and which tools it has."),
            tool("fs_list", "List a directory under the app's Documents.",
                 ["path": ["type": "string", "description": "Path under Documents; empty for the root"]],
                 required: []),
            tool("fs_read", "Read a text file under Documents.",
                 ["path": ["type": "string", "description": "Path under Documents"]],
                 required: ["path"]),
            tool("fs_write", "Write a text file under Documents.",
                 ["path": ["type": "string", "description": "Path under Documents"],
                  "content": ["type": "string", "description": "Text to write"]],
                 required: ["path", "content"]),
            tool("fs_run", "Run a .sh or .py file from Documents in the Linux guest.",
                 ["path": ["type": "string", "description": "Path under Documents"]],
                 required: ["path"]),
        ]
    }

    private static func tool(_ name: String, _ description: String,
                             _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "inputSchema": schema]
    }

    /// Paths from the agent are confined to the app's Documents; `..` cannot leave it.
    private static func documentsURL(_ path: String?) -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let raw = (path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !raw.isEmpty else { return documents }
        let url = documents.appendingPathComponent(raw).standardizedFileURL
        let root = documents.standardizedFileURL.path
        guard url.path == root || url.path.hasPrefix(root + "/") else { return documents }
        return url
    }

    private static func call(name: String, arguments: [String: Any]) async -> [String: Any] {
        switch name {
        case "sidebot_status":
            let model = SideBotModel.shared
            return ["ok": true,
                    "localServer": ["address": "http://127.0.0.1:\(LocalBotServer.defaultPort)",
                                    "running": LocalBotServer.shared.running,
                                    "ready": LocalBotServer.shared.ready],
                    "mcp": ["endpoint": endpoint, "running": shared.running],
                    "certificate": ["days": model.certificateDays, "team": model.certificate?.teamID ?? ""],
                    "containerApps": model.installed.count,
                    "deviceApps": DeviceAppsStore.shared.apps.count,
                    "deviceAppsSource": DeviceAppsStore.shared.sourceLabel,
                    "keepAlive": model.keeper.mode.rawValue,
                    "activeROM": RomStore.shared.current.name]
        case "sidebot_apps":
            DeviceAppsStore.shared.reload()
            return ["ok": true,
                    "source": DeviceAppsStore.shared.sourceLabel,
                    "installationProxy": InstallationProxy.status,
                    "apps": DeviceAppsStore.shared.apps.map { ["bundle": $0.bundleID, "name": $0.name, "version": $0.version] }]
        case "container_apps":
            let apps = SideBotModel.shared.installed.map { app in
                ["bundle": app.bundleID, "name": app.displayName, "version": app.version,
                 "rom": RomStore.shared.romName(forApp: app) ?? RomStore.shared.current.name]
            }
            return ["ok": true, "apps": apps]
        case "rom_profiles":
            return ["ok": true,
                    "active": RomStore.shared.current.id,
                    "profiles": RomStore.shared.profiles.map { ["id": $0.id, "name": $0.name, "note": $0.note] }]
        case "rom_switch":
            let key = (arguments["id"] as? String) ?? ""
            guard let profile = RomStore.shared.profiles.first(where: { $0.id == key || $0.name == key }) else {
                return ["ok": false, "text": "no such ROM profile: \(key)"]
            }
            RomStore.shared.activate(profile)
            return ["ok": true, "active": profile.name]
        case "sidebot_install":
            guard let raw = arguments["url"] as? String, let url = URL(string: raw) else {
                return ["ok": false, "text": "url"]
            }
            if let error = await SideBotModel.shared.install(remoteURL: url, nameHint: arguments["name"] as? String) {
                return ["ok": false, "text": error]
            }
            return ["ok": true, "text": SideBotModel.shared.statusLine]
        case "sidebot_launch":
            guard let guest = arguments["guest"] as? String else { return ["ok": false, "text": "guest"] }
            if let error = await SideBotModel.shared.launch(argument: guest, jit: (arguments["jit"] as? Bool) ?? false) {
                return ["ok": false, "text": error]
            }
            return ["ok": true]
        case "sidebot_refresh_all":
            await SideBotModel.shared.refreshAll()
            return ["ok": true, "text": SideBotModel.shared.statusLine]
        case "sidebot_keepalive":
            let mode = KeepAliveMode(rawValue: (arguments["mode"] as? String) ?? "off") ?? .off
            SideBotModel.shared.setKeepAlive(mode)
            return ["ok": true, "mode": mode.rawValue]
        case "sidebot_open_tab":
            let raw = (arguments["tab"] as? String) ?? "sidebot"
            let tab = SideBotTab(rawValue: raw) ?? (raw == "appstore" ? .appStore : .sidebot)
            SideBotModel.shared.open(tab: tab)
            return ["ok": true, "tab": tab.rawValue]
        case "sidebot_local_restart":
            KernariumRuntime.shared.restartLocal()
            return ["ok": true, "ready": LocalBotServer.shared.ready]
        case "sidebot_log":
            let lines = KernariumRuntime.shared.lines.suffix(60).map { $0.text }
            return ["ok": true, "lines": lines]
        case "shell_run":
            guard let command = arguments["command"] as? String, !command.isEmpty else {
                return ["ok": false, "text": "command"]
            }
            guard await ISHBridge.shared.bootAsync() else {
                return ["ok": false, "text": ISHBridge.shared.lastError ?? "the Linux guest is not available"]
            }
            let timeout = (arguments["timeout"] as? Double) ?? 120
            let output = await ISHBridge.shared.run(command, timeout: timeout) ?? ""
            return ["ok": true, "output": output]
        case "linux_status":
            let booted = await ISHBridge.shared.bootAsync()
            var tools: [String: String] = [:]
            if booted {
                for name in ["sh", "bash", "apk", "python3", "pip3", "curl", "git"] {
                    let out = await ISHBridge.shared.run("command -v \(name) || true") ?? ""
                    tools[name] = out.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return ["ok": true,
                    "linked": ISHBridge.isLinked,
                    "booted": booted,
                    "rootfs": ISHBridge.shared.rootPath.path,
                    "error": ISHBridge.shared.lastError ?? "",
                    "tools": tools]
        case "fs_list":
            let url = Self.documentsURL(arguments["path"] as? String)
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
                return ["ok": false, "text": "no such directory: \(url.path)"]
            }
            let list = entries.map { entry -> [String: Any] in
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                return ["name": entry.lastPathComponent,
                        "dir": values?.isDirectory ?? false,
                        "size": values?.fileSize ?? 0]
            }
            return ["ok": true, "path": url.path, "entries": list]
        case "fs_read":
            let url = Self.documentsURL(arguments["path"] as? String)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                return ["ok": false, "text": "cannot read \(url.path)"]
            }
            return ["ok": true, "path": url.path, "content": text]
        case "fs_write":
            guard let content = arguments["content"] as? String else { return ["ok": false, "text": "content"] }
            let url = Self.documentsURL(arguments["path"] as? String)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
                return ["ok": true, "path": url.path, "bytes": content.utf8.count]
            } catch {
                return ["ok": false, "text": error.localizedDescription]
            }
        case "fs_run":
            let url = Self.documentsURL(arguments["path"] as? String)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return ["ok": false, "text": "no such file: \(url.path)"]
            }
            guard await ISHBridge.shared.bootAsync() else {
                return ["ok": false, "text": ISHBridge.shared.lastError ?? "the Linux guest is not available"]
            }
            let output = await ISHBridge.shared.runFile(url) ?? ""
            return ["ok": true, "output": output]
        default:
            return ["ok": false, "text": "unknown tool: \(name)"]
        }
    }
}
