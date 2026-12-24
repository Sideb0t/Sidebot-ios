import Foundation

/// The console behind the Terminal tab. Local commands act on this SideBot.ipa only; anything that needs a
/// shell runs on the connected server (Minis / sidehost), never inside the sandbox.
enum SideBotTerminal {
    struct Line {
        let text: String
        let kind: String   // "out" | "dim" | "ok" | "err"
        init(_ text: String, _ kind: String = "out") {
            self.text = text
            self.kind = kind
        }
    }

    struct RemoteStatus {
        var alive = false
        var terminal = false
        var detail = ""
    }

    static let deployStable = """
    docker run -d --name idroid --restart unless-stopped --platform linux/arm64 --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-data:/data ghcr.io/tiann/idroid:latest
    """

    static let deploySileo = """
    docker build --platform linux/arm64 -t idroid-sileo https://github.com/tiann/iDroid.git#refs/pull/1381/head && docker run -d --name idroid-sileo --restart unless-stopped --platform linux/arm64 --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-sileo-data:/data idroid-sileo
    """

    // MARK: Local commands

    @MainActor
    static func runLocal(command raw: String, model: SideBotModel) async -> [Line] {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return [] }
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = parts[0].lowercased()
        let argument = parts.count > 1 ? parts[1] : ""

        switch verb {
        case "help", "?":
            return [
                Line("SideBot Terminal — локальна консоль", "ok"),
                Line("Локальні команди керують цим SideBot.ipa (контейнер, сертифікат, фон, VPN) — вони працюють без сервера.", "dim"),
                Line("Linux/shell-команди (ls, ps, docker, apt…) виконуються на підключеному сервері: Minis або sidehost. Підключіть його вгорі й перемкніть на «Сервер».", "dim"),
                Line(""),
                Line("  help             ця довідка"),
                Line("  status           .p12, VPN 10.7.0.1, фон, кількість додатків"),
                Line("  apps             додатки в контейнері"),
                Line("  cert             сертифікат: team, subject, дні"),
                Line("  ping             10.7.0.1:62078, прямий lockdownd без VPN і адреса сервера"),
                Line("  files            вміст Documents/"),
                Line("  linux            скрипт розгортання Linux / Docker + iOS-середовище"),
                Line("  notify \"Заголовок\" \"Текст\"   локальне сповіщення"),
                Line("  live \"Текст\" [%]             рядок і прогрес у Live Activity"),
                Line("  clear            очистити консоль"),
            ]

        case "clear":
            return []

        case "notify":
            let args = arguments(argument)
            let title = args.first?.isEmpty == false ? args[0] : "SideBot"
            let body = args.count > 1 ? args.dropFirst().joined(separator: " ") : L10n.t("Готово", "Done")
            BackgroundServices.notify(title: title, body: body, sound: true)
            return [Line("✓ Сповіщення: \(title) — \(body)", "ok")]

        case "live":
            let args = arguments(argument)
            guard let text = args.first, !text.isEmpty else {
                return [Line("Використання: live \"Текст\" [0-100]", "err")]
            }
            let pct = args.count > 1 ? Int(args[1].replacingOccurrences(of: "%", with: "")) : nil
            guard LiveActivityManager.shared.isEnabled else {
                return [Line("Live Activity вимкнено. Увімкніть його в Налаштуваннях → Live Activity.", "err")]
            }
            LiveActivityManager.shared.updateLive(text: text, pct: pct)
            return [Line("✓ Live Activity: \(text)\(pct.map { " · \($0)%" } ?? "")", "ok")]

        case "status":
            var lines: [Line] = []
            let cert = CertificateStore.shared
            if cert.isConfigured {
                let team = cert.info?.teamID ?? model.certificate?.teamID ?? "—"
                let days = cert.info?.daysRemaining ?? model.certificate?.daysRemaining
                lines.append(Line("сертифікат: ✓ team \(team)" + (days.map { ", \($0) дн." } ?? ""), "ok"))
            } else {
                lines.append(Line("сертифікат: ✗ не імпортовано (.p12 потрібен для запуску)", "err"))
            }
            let probe = await probeVPN()
            lines.append(Line("VPN 10.7.0.1: \(probe ? "✓ відповідає" : "✗ немає")", probe ? "ok" : "dim"))
            lines.append(Line("фон: \(model.keeper.mode.title)\(model.keeper.audioRunning ? " · аудіо" : "")\(model.keeper.locationRunning ? " · локація" : "")"))
            lines.append(Line("контейнер: \(model.installed.count) додатк(ів)"))
            lines.append(Line("сервер: \(model.serverURL) — \(model.serverMode == "server" ? "підключено" : "автономний режим")", model.serverMode == "server" ? "ok" : "dim"))
            lines.append(Line("iOS-середовище: \(model.idroidURL.isEmpty ? "адресу не задано" : model.idroidURL)"))
            return lines

        case "apps", "lsapps":
            guard !model.installed.isEmpty else { return [Line("Контейнер порожній. Імпортуйте .ipa у «Моїх додатках».", "dim")] }
            return model.installed.map { Line("\($0.displayName.padding(toLength: min(24, max(12, $0.displayName.count)), withPad: " ", startingAt: 0))  \($0.bundleID)  v\($0.version)") }

        case "cert":
            let cert = CertificateStore.shared
            guard cert.isConfigured else {
                return [Line("Сертифікат не імпортовано.", "err"),
                        Line("Налаштування → Імпорт .p12, або покладіть cert.p12 + cert_password.txt у Documents — SideBot підхопить його сам.", "dim")]
            }
            let info = cert.info ?? model.certificate
            var lines = [Line("team: \(info?.teamID ?? "—")", "ok")]
            if let subject = info?.subject, !subject.isEmpty { lines.append(Line("subject: \(subject)")) }
            if let expires = info?.expiresAt {
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                lines.append(Line("до: \(formatter.string(from: expires))"))
            }
            if let days = info?.daysRemaining { lines.append(Line("лишилось: \(days) дн.", days <= 7 ? "err" : "out")) }
            lines.append(Line("додатків під цим сертифікатом: \(model.installed.count)"))
            return lines

        case "ping":
            var lines: [Line] = []
            let vpnStart = Date()
            let vpn = await probeVPN()
            let vpnMs = Int(Date().timeIntervalSince(vpnStart) * 1000)
            lines.append(Line("10.7.0.1:62078 — \(vpn ? "✓ відкритий" : "✗ недоступний") (\(vpnMs) мс)", vpn ? "ok" : "err"))
            let directStart = Date()
            let direct = await AppleIDJobs.blocking { DirectLockdownProbe.probe() }
            let directMs = Int(Date().timeIntervalSince(directStart) * 1000)
            if direct.available {
                let iface = direct.interface ?? "?"
                let ip = direct.ip ?? "?"
                let type = direct.responseType ?? "com.apple.mobile.lockdown"
                lines.append(Line("lockdownd напряму (\(iface) \(ip):62078) — ✓ \(type) (\(directMs) мс)", "ok"))
            } else if direct.reason == .noInterface {
                lines.append(Line("lockdownd напряму — ✗ немає Wi-Fi/Hotspot IPv4 (\(directMs) мс)", "dim"))
            } else {
                let iface = direct.interface ?? "?"
                let ip = direct.ip ?? "?"
                let reason = direct.reason?.rawValue ?? "failed"
                lines.append(Line("lockdownd напряму (\(iface) \(ip):62078) — ✗ \(reason) (\(directMs) мс)", "out"))
            }
            let serverStart = Date()
            let server = await ServerProbe.check(model.serverURL, timeout: 2.0)
            let serverMs = Int(Date().timeIntervalSince(serverStart) * 1000)
            lines.append(Line("\(model.serverURL) — \(server ? "✓ відповідає" : "✗ немає") (\(serverMs) мс)", server ? "ok" : "err"))
            return lines

        case "files", "ls":
            let fm = FileManager.default
            let documents = RuntimePaths.documents
            let entries = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
            guard !entries.isEmpty else { return [Line("Documents/ порожній.", "dim")] }
            return entries.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }.map { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    return Line("\(url.lastPathComponent)/", "dim")
                }
                let size = ByteCountFormatter.string(fromByteCount: Int64(values?.fileSize ?? 0), countStyle: .file)
                return Line("\(url.lastPathComponent)  \(size)")
            }

        case "idroid", "linux":
            var lines = [
                Line("iOS-середовище в Linux / Docker (ARM64, 8+ ГБ RAM вільно, порт 8080):", "ok"),
                Line(deployStable),
                Line(""),
                Line("З пакетним менеджером усередині (збірка з гілки, PR #1381):", "ok"),
                Line(deploySileo),
                Line(""),
                Line("Потім відкрийте http://<host>:8080 — або задайте адресу в «Налаштуваннях» і натисніть «Відкрити iOS-середовище».", "dim"),
            ]
            if !model.idroidURL.isEmpty {
                lines.append(Line("Збережена адреса: \(model.idroidURL)", "ok"))
            }
            return lines

        default:
            return [
                Line("Невідома локальна команда: \(verb)", "err"),
                Line("Локально працюють: help, status, apps, cert, ping, files, linux, notify, live, clear.", "dim"),
                Line("Команду «\(command)» можна виконати на сервері — підключіть Minis/sidehost і перемкніть консоль на «Сервер».", "dim"),
            ]
        }
    }

    /// Splits a command's argument into words, honouring one level of double or single quotes.
    static func arguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        for character in text {
            if let active = quote {
                if character == active { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == " " || character == "\t" {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    @MainActor
    private static func probeVPN() async -> Bool {
        await withCheckedContinuation { continuation in
            LoopbackVPN.probe { result in
                if case .up = result { continuation.resume(returning: true) }
                else { continuation.resume(returning: false) }
            }
        }
    }

    // MARK: Remote console

    /// Checks `base` and `base/terminal`. The server SideBot serves `/terminal` only in some builds, so the
    /// answer is reported as-is instead of pretending every server has a shell.
    static func checkRemote(base raw: String) async -> RemoteStatus {
        let base = normalizeBase(raw)
        guard let url = URL(string: base) else { return RemoteStatus(alive: false, terminal: false, detail: "invalid URL") }
        var status = RemoteStatus()
        status.alive = await ServerProbe.check(url.absoluteString, timeout: 2.5)
        guard status.alive else {
            status.detail = "сервер не відповідає"
            return status
        }
        if let terminal = URL(string: base + "/terminal") {
            var request = URLRequest(url: terminal)
            request.timeoutInterval = 2.5
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode < 400 {
                status.terminal = true
                status.detail = "GET /terminal → \(http.statusCode)"
            } else {
                status.detail = "GET /terminal → немає"
            }
        }
        return status
    }

    /// Sends one command to a server console. Tries `POST {base}/terminal` with a JSON body first, then a GET
    /// with the command in the query, which some web consoles accept.
    static func runRemote(base raw: String, command: String) async -> [Line] {
        let base = normalizeBase(raw)
        guard let url = URL(string: base + "/terminal") else { return [Line("Некоректна адреса сервера.", "err")] }

        var post = URLRequest(url: url)
        post.httpMethod = "POST"
        post.timeoutInterval = 20
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        post.httpBody = try? JSONSerialization.data(withJSONObject: ["cmd": command, "command": command, "source": "sidebot"])

        if let (data, response) = try? await URLSession.shared.data(for: post),
           let http = response as? HTTPURLResponse, http.statusCode < 400 {
            return parseRemote(data: data, status: http.statusCode)
        }

        var get = URLRequest(url: url)
        get.timeoutInterval = 20
        get.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        if let encoded = command.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let queryURL = URL(string: base + "/terminal?cmd=" + encoded) {
            get.url = queryURL
        }
        if let (data, response) = try? await URLSession.shared.data(for: get),
           let http = response as? HTTPURLResponse, http.statusCode < 400 {
            return parseRemote(data: data, status: http.statusCode)
        }

        return [
            Line("Сервер \(base) не має API команд /terminal.", "err"),
            Line("Локальні команди працюють тут, у SideBot. Для shell-команд відкрийте веб-консоль сервера кнопкою вгорі або виконайте їх на Minis/sidehost.", "dim"),
        ]
    }

    private static func parseRemote(data: Data, status: Int) -> [Line] {
        let text = String(data: data, encoding: .utf8) ?? ""
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let output = object["output"] as? String ?? object["stdout"] as? String {
                return output.split(separator: "\n", omittingEmptySubsequences: false).map { Line(String($0)) }
            }
            if let lines = object["lines"] as? [String] {
                return lines.map { Line($0) }
            }
        }
        guard !text.isEmpty else { return [Line("HTTP \(status), порожня відповідь.", "dim")] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).prefix(400).map { Line(String($0)) }
    }

    static func normalizeBase(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.lowercased().hasPrefix("http://") && !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

/// Visible text from the Android engine is passed through here: the UI calls the layer "SideBot Android",
/// and the upstream project's name stays only in the licence file and the C sources.
enum SideBotAndroidText {
    static func clean(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var value = text
        for needle in ["husk_tl_", "husk-tl-", "Husk", "husk", "Leviidev", "leviidev"] {
            value = value.replacingOccurrences(of: needle, with: "")
        }
        value = value.replacingOccurrences(of: "  ", with: " ")
        value = value.replacingOccurrences(of: " :", with: ":")
        return value.trimmingCharacters(in: .whitespaces)
    }
}
