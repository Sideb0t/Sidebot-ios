import Foundation
import SwiftUI
import Darwin

/// A line in the Kernarium console.
struct KernariumLine: Identifiable {
    enum Kind { case out, dim, ok, err, command }
    let id = UUID()
    let text: String
    var kind: Kind = .out
}

/// Kernarium: the Linux side of the app.
///
/// What runs here, stated plainly because the console must not lie: this is a **user-mode environment** — a real
/// root file system inside the app's sandbox, the app's own process list and memory numbers, and a shell that
/// executes against them. The mainline 6.18 kernel is named in the header as the target the runtime is being
/// brought up on; a guest kernel needs JIT (`com.apple.security.cs.allow-jit`, only with a signing profile that
/// grants it) and ptrace/fork, which an unsigned sideloaded build does not have. `status` prints exactly that.
@MainActor
final class KernariumRuntime: ObservableObject {
    static let shared = KernariumRuntime()

    /// What the Linux tab calls itself. The version is the kernel line the project targets.
    static let kernelTitle = "Linux 6.18 LTS"

    @Published private(set) var lines: [KernariumLine] = []
    @Published private(set) var cwd = "/root"
    @Published private(set) var booted = false
    @Published private(set) var availableMegabytes = 0
    @Published private(set) var totalMegabytes = 0
    @Published private(set) var botRunning = false
    @Published private(set) var botPort: UInt16 = LocalBotServer.defaultPort
    @Published private(set) var botRequests = 0
    /// Whether the iSH guest kernel in this build has been booted from the Linux tab.
    @Published private(set) var guestRunning = false
    @Published var input = ""
    /// The shell commands the person ran, newest first, without duplicates: they outlive the app (#52945) and are
    /// what the ↑ / ↓ buttons and the «Історія» menu offer instead of retyping.
    @Published private(set) var commandHistory: [String] = []

    private static let historyKey = "sidebot.terminal.history"
    private static let historyLimit = 25
    private var history: [String] = []
    private var bootedDirs = false
    private var guestBooting = false

    private init() {
        commandHistory = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
    }

    /// Where the guest file system lives: `Documents/Kernarium`, so it survives reinstalls of the app.
    var root: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kernarium", isDirectory: true)
        return url
    }

    /// The pill in the header, e.g. `4GB`.
    var memoryLabel: String {
        let total = totalMegabytes > 0 ? totalMegabytes : 4096
        let gigabytes = max(1, Int((Double(total) / 1024.0).rounded()))
        return "\(gigabytes)GB"
    }

    /// The subtitle under the Linux tile and in the tab header.
    var menuSubtitle: String {
        L10n.t("Linux 6.18 LTS · Макс RAM · Фон ON · Локальний бот",
               "Linux 6.18 LTS · Max RAM · Background ON · Local bot")
    }

    var backgroundLabel: String { BackgroundKeeper.shared.isEnabled ? "ON" : "OFF" }

    // MARK: Boot

    @MainActor func bootIfNeeded() {
        guard !bootedDirs else { return }
        bootedDirs = true
        createRootFS()
        autoStart()
        refreshMemory()
        setBooted(true)
        append("Linux 6.18 LTS · Alpine userland · aarch64 (user-mode)", .ok)
        append(L10n.t("Працює в пісочниці застосунку. Ядро гостя (UML 6.18) потребує JIT — див. `status`.",
                      "Running inside the app sandbox. The guest kernel (UML 6.18) needs JIT — see `status`."), .dim)
        append(L10n.t("Введіть `help`, щоб побачити команди, або `bot start`, щоб підняти бекенд на 127.0.0.1:\(LocalBotServer.defaultPort).", "Type `help` for commands, or `bot start` to bring the backend up on 127.0.0.1:\(LocalBotServer.defaultPort).", ru: "Введите `help`, чтобы увидеть команды, или `bot start`, чтобы поднять бэкенд на 127.0.0.1:\(LocalBotServer.defaultPort).", de: "Geben Sie „help“ ein, um Befehle anzuzeigen, oder „bot start“, um das Backend unter 127.0.0.1:\(LocalBotServer.defaultPort) aufzurufen."), .dim)
        // The real kernel is never started here: launching the app must not unpack Alpine or run guest code.
        // `bootGuest()` runs it when the Linux tab is opened and the person asks for it.
        if ISHBridge.isLinked {
            append(L10n.t("Гостьове ядро (iSH-ARM64) є в цій збірці — натисніть «Завантажити ядро», щоб увійти в Alpine.",
                          "The guest kernel (iSH-ARM64) is in this build — press “Boot kernel” to enter Alpine."), .dim)
        } else {
            append(L10n.t("Гостьове ядро не зібране в цій збірці — працює вбудований шел", "The guest kernel is not built into this copy — the built-in shell runs"), .dim)
        }
        if SwiptermBridge.isLinked {
            let rootState = SwiptermBridge.shared.rootInstalled ? " — root-образ є" : " — root-образ ще не встановлено"
            append("Linux VMM: підключений\(rootState)", .ok)
        } else {
            append("Linux VMM: не підключений у цій збірці", .dim)
        }
    }

    @MainActor private func setBooted(_ value: Bool) { booted = value }

    /// Unpacks the Alpine rootfs and boots the iSH kernel. Only ever reached from an explicit action in the
    /// Linux tab (the button, or the `boot` command): a launch-time boot ran guest code before the UI was up,
    /// and the 1.0 build took the app down with it.
    @MainActor func bootGuest() async {
        guard !guestBooting else { return }
        guard ISHBridge.isLinked else {
            append(L10n.t("Гостьове ядро не зібране в цій збірці", "The guest kernel is not built into this copy"), .err)
            return
        }
        if ISHBridge.shared.booted {
            append(L10n.t("Гостьове ядро вже працює", "The guest kernel is already running"), .ok)
            return
        }
        guestBooting = true
        defer { guestBooting = false }
        append(L10n.t("Розпаковую Alpine і завантажую ядро…", "Unpacking Alpine and booting the kernel…"), .dim)
        let ok = await ISHBridge.shared.bootAsync()
        if ok {
            guestRunning = true
            append("Alpine aarch64: справжній Linux у цьому процесі", .ok)
            await ISHBridge.shared.installGuestToolsIfNeeded()
            if let uname = await ISHBridge.shared.run("uname -a") {
                append(uname.trimmingCharacters(in: .whitespacesAndNewlines), .out)
            }
        } else {
            append("Гостьове ядро не завантажилося: \(ISHBridge.shared.lastError ?? "невідома причина")", .err)
        }
    }

    /// The backend is the app's own: it comes up with the app so the first tab is served over HTTP (the page's
    /// absolute icon and config paths need a root) and stays up while the app runs.
    ///
    /// The call is synchronous and idempotent, so the launch path can bring the listener up before the first
    /// `WKWebView` load instead of racing it.
    @MainActor @discardableResult func autoStart() -> Bool {
        if LocalBotServer.shared.running { botRunning = true; return true }
        do {
            try LocalBotServer.shared.start(port: LocalBotServer.defaultPort)
            botRunning = true
            botPort = LocalBotServer.defaultPort
            refreshMemory()
            MCPServer.shared.autoStart()
            return true
        } catch {
            botRunning = false
            return false
        }
    }

    /// The one-tap button in Settings and in the Linux tab: start, or restart when it is already up, and report the
    /// state the button shows (`127.0.0.1:8080 · Працює`).
    @MainActor @discardableResult func restartLocal() -> Bool {
        do {
            if LocalBotServer.shared.running {
                try LocalBotServer.shared.restart(port: LocalBotServer.defaultPort)
            } else {
                try LocalBotServer.shared.start(port: LocalBotServer.defaultPort)
            }
            botRunning = true
            botPort = LocalBotServer.defaultPort
            MCPServer.shared.autoStart()
            refreshMemory()
            NotificationCenter.default.post(name: .sideBotServerChanged, object: nil)
            SideBotModel.shared.statusLine = L10n.t("Локалку перезапущено · 127.0.0.1:\(botPort)", "Local server restarted · 127.0.0.1:\(botPort)", ru: "Локалка перезапущена · 127.0.0.1:\(botPort)", de: "Der lokale Bereich wurde neu gestartet · 127.0.0.1:\(botPort)")
            append(L10n.t("локалку перезапущено: http://127.0.0.1:\(botPort)", "local server restarted: http://127.0.0.1:\(botPort)", ru: "локалка перезапущена: http://127.0.0.1:\(botPort)", de: "Das Gebietsschema wurde neu gestartet: http://127.0.0.1:\(botPort)"), .ok)
            return true
        } catch {
            botRunning = false
            append(L10n.t("локалка не піднялася: \(error.localizedDescription)", "the local server did not start: \(error.localizedDescription)", ru: "локалка не поднялась: \(error.localizedDescription)", de: "die Sperre ging nicht auf: \(error.localizedDescription)"), .err)
            return false
        }
    }

    /// `true` once the listener is actually accepting connections.
    var localReady: Bool { LocalBotServer.shared.ready }

    /// The line the one-tap button shows.
    var localStatusText: String {
        if botRunning && localReady { return L10n.t("127.0.0.1:\(botPort) · Працює", "127.0.0.1:\(botPort) · Running", ru: "127.0.0.1:\(botPort) · Работает", de: "127.0.0.1:\(botPort) · Funktioniert") }
        if botRunning { return L10n.t("127.0.0.1:\(botPort) · Піднімається", "127.0.0.1:\(botPort) · Starting", ru: "127.0.0.1:\(botPort) · Поднимается", de: "127.0.0.1:\(botPort) · Steigend") }
        return L10n.t("Локалка зупинена", "The local server is stopped")
    }

    @MainActor private func createRootFS() {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let structure = ["bin", "etc", "home", "root", "tmp", "var", "var/log", "usr", "usr/bin", "usr/lib", "opt", "data"]
        for entry in structure {
            try? fm.createDirectory(at: root.appendingPathComponent(entry, isDirectory: true),
                                    withIntermediateDirectories: true)
        }
        let osRelease = root.appendingPathComponent("etc/os-release")
        if !fm.fileExists(atPath: osRelease.path) {
            let text = """
            NAME="SideBot Linux"
            ID=kernarium
            VERSION_ID=6.18
            PRETTY_NAME="SideBot Linux 6.18 LTS (Alpine userland)"
            HOME_URL="https://github.com/Sideb0t/Sidebot-ios"
            ANSI_COLOR="0;36"
            """
            try? text.write(to: osRelease, atomically: true, encoding: .utf8)
        }
        let motd = root.appendingPathComponent("etc/motd")
        if !fm.fileExists(atPath: motd.path) {
            try? "SideBot Linux — Alpine userland.\n".write(to: motd, atomically: true, encoding: .utf8)
        }
        try? fm.createDirectory(at: root.appendingPathComponent("root", isDirectory: true), withIntermediateDirectories: true)
    }

    // MARK: Console plumbing

    @MainActor func append(_ text: String, _ kind: KernariumLine.Kind = .out) {
        for piece in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append(KernariumLine(text: String(piece), kind: kind))
        }
        if lines.count > 600 { lines.removeFirst(lines.count - 600) }
    }

    @MainActor func clear() { lines.removeAll() }

    var prompt: String { "root@kernarium:\(cwd)# " }

    @MainActor func submit(_ raw: String) async {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        guard !command.isEmpty else { return }
        history.append(command)
        remember(command)
        append(prompt + command, .command)
        await execute(command)
    }

    // MARK: History

    /// Remembers a command for the ↑ / ↓ buttons and the «Історія» menu: newest first, one copy of each, 25 at most,
    /// in `UserDefaults` so it is still there after the app is closed.
    @MainActor private func remember(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = commandHistory.filter { $0 != trimmed }
        list.insert(trimmed, at: 0)
        if list.count > Self.historyLimit { list.removeLast(list.count - Self.historyLimit) }
        commandHistory = list
        UserDefaults.standard.set(list, forKey: Self.historyKey)
    }

    /// One tap on a remembered command: put it in the field and run it.
    @MainActor func runAgain(_ command: String) {
        input = command
        Task { @MainActor in await self.submit(command) }
    }

    @MainActor func clearHistory() {
        commandHistory = []
        UserDefaults.standard.removeObject(forKey: Self.historyKey)
    }

    // MARK: Output

    /// The whole console as one string, for the one-tap «Копіювати» (#52954).
    var transcriptText: String {
        lines.map { $0.text }.joined(separator: "\n")
    }

    var lastHistory: String? { history.last }

    // MARK: Commands

    @MainActor private func execute(_ raw: String) async {
        // Very small command line: words and one level of quoting.
        let words = raw.split(separator: " ", omittingEmptySubsequences: true).map { String($0) }
        guard let verb = words.first?.lowercased() else { return }
        let args = Array(words.dropFirst())

        // With the real kernel up, everything that is not a native SideBot command runs inside the guest.
        let nativeOnly: Set<String> = ["help", "?", "clear", "status", "bot", "boot", "net", "apk", "docker", "poweroff", "exit", "notify", "live"]
        if ISHBridge.shared.booted, !nativeOnly.contains(verb),
           let output = await ISHBridge.shared.run(raw) {
            append(output.isEmpty ? "(без виводу)" : output, .out)
            return
        }

        switch verb {
        case "help", "?":
            append("""
            Kernarium shell — локальні команди:
              help                 ця довідка
              status               ядро, RAM, фон, бот, шляхи
              uname [-a]           середовище (user-mode, aarch64)
              whoami | id          користувач
              pwd | cd <dir> | ls [-l] [dir]
              cat <file> | echo <text> [> file] | touch <file>
              mkdir <dir> | rm [-r] <path> | cp <src> <dst> | mv <src> <dst>
              df | free | ps | uptime | date | env
              bot start|stop|status|url    локальний бекенд SideBot на 127.0.0.1:8080
              notify \"Заголовок\" \"Текст\"   локальне сповіщення
              live \"Текст\" [%]             рядок і прогрес у Live Activity
              boot                 розпакувати Alpine і завантажити гостьове ядро iSH
              net                  адреси en0, loopback, знайдені сервіси
              apk                  встановлені .apk (Android)
              docker               що потрібно для контейнерів
              clear | poweroff
            """)

        case "clear":
            clear()

        case "notify":
            Self.runNotify(args)

        case "live":
            Self.runLive(args)

        case "boot":
            // Explicit only: the guest is never started by launching the app.
            Task { @MainActor in await self.bootGuest() }

        case "status":
            refreshMemory()
            if ISHBridge.shared.booted {
                append("ядро:        iSH-ARM64, aarch64 Alpine у цьому процесі — справжній Linux", .ok)
                append("rootfs:      \(ISHBridge.shared.rootPath.path)", .out)
            } else {
                append("ядро:        \(Self.kernelTitle) — ціль; гостьове ядро не завантажене (iSH у цій збірці: \(ISHBridge.isLinked ? "є" : "немає"))", .dim)
            }
            append("userland:    Alpine-подібний rootfs, aarch64, \(root.path)", .out)
            append("RAM:         доступно \(availableMegabytes) MB з \(totalMegabytes) MB фізичних", .ok)
            append("фон:         \(backgroundLabel) (\(BackgroundKeeper.shared.mode.title))", .out)
            append("бот:         \(botRunning ? "працює на 127.0.0.1:\(botPort), запитів: \(botRequests)" : "зупинений")",
                   botRunning ? .ok : .dim)
            let counts = await MainActor.run { (ipa: SideBotModel.shared.installed.count, apk: AndroidStore.shared.entries.count) }
            append("контейнер:   \(counts.ipa) .ipa · \(counts.apk) .apk", .out)

        case "uname":
            if args.contains("-a") {
                append("Linux 6.18.0-sidebot #1 (user-mode) aarch64 Alpine")
            } else {
                append("Linux")
            }

        case "whoami":
            append("root")
        case "id":
            append("uid=0(root) gid=0(root) groups=0(root)")

        case "pwd":
            append(cwd)

        case "cd":
            let target = args.first ?? "/root"
            if let path = resolve(target), isDirectory(path) {
                cwd = relativePath(path)
            } else {
                append("cd: \(target): No such file or directory", .err)
            }

        case "ls":
            let flags = args.filter { $0.hasPrefix("-") }.joined()
            let target = args.first(where: { !$0.hasPrefix("-") }) ?? cwd
            guard let path = resolve(target) else { append("ls: \(target): No such file or directory", .err); return }
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: path,
                                                            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
                append("ls: \(target): No such file or directory", .err)
                return
            }
            if entries.isEmpty { append("(порожньо)", .dim); return }
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let name = entry.lastPathComponent + (values?.isDirectory == true ? "/" : "")
                if flags.contains("l") {
                    let size = values?.isDirectory == true ? 4096 : (values?.fileSize ?? 0)
                    append(String(format: "%-10@ %8d  %@", (values?.isDirectory == true ? "drwxr-xr-x" : "-rw-r--r--") as NSString,
                                  size, name as NSString))
                } else {
                    append(name)
                }
            }

        case "cat":
            guard let target = args.first else { append("cat: пропущено ім'я файлу", .err); return }
            if let path = resolve(target), let text = try? String(contentsOf: path, encoding: .utf8) {
                append(text)
            } else {
                append("cat: \(target): No such file or directory", .err)
            }

        case "echo":
            let redirectIndex = args.firstIndex(where: { $0 == ">" || $0 == ">>" })
            if let index = redirectIndex, index + 1 < args.count {
                let text = args[0..<index].joined(separator: " ")
                let appendMode = args[index] == ">>"
                let target = args[index + 1]
                guard let path = resolve(target) else { append("echo: \(target): cannot write", .err); return }
                let existing = appendMode ? ((try? String(contentsOf: path, encoding: .utf8)) ?? "") : ""
                try? (existing + text + "\n").write(to: path, atomically: true, encoding: .utf8)
            } else {
                append(args.joined(separator: " "))
            }

        case "touch":
            guard let target = args.first, let path = resolve(target) else { append("touch: bad path", .err); return }
            if !FileManager.default.fileExists(atPath: path.path) {
                FileManager.default.createFile(atPath: path.path, contents: Data())
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)

        case "mkdir":
            guard let target = args.last, let path = resolve(target) else { append("mkdir: bad path", .err); return }
            do {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            } catch {
                append("mkdir: \(error.localizedDescription)", .err)
            }

        case "rm":
            let target = args.last ?? ""
            guard let path = resolve(target) else { append("rm: \(target): No such file or directory", .err); return }
            do {
                if args.contains("-r") || args.contains("-rf") {
                    try FileManager.default.removeItem(at: path)
                } else {
                    try FileManager.default.removeItem(at: path)
                }
            } catch {
                append("rm: \(target): \(error.localizedDescription)", .err)
            }

        case "cp", "mv":
            guard args.count >= 2, let source = resolve(args[0]), let destination = resolve(args[1]) else {
                append("\(verb): потрібні два шляхи", .err)
                return
            }
            do {
                if verb == "cp" { try FileManager.default.copyItem(at: source, to: destination) }
                else { try FileManager.default.moveItem(at: source, to: destination) }
            } catch {
                append("\(verb): \(error.localizedDescription)", .err)
            }

        case "df":
            let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            let free = Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0)
            let total = Int64(values?.volumeTotalCapacity ?? 0)
            append("Filesystem      Size    Used   Avail  Mounted on")
            append(String(format: "/dev/kernarium  %5@  %5@  %5@  /",
                          bytes(total - free) as NSString, bytes(free) as NSString, bytes(free) as NSString))

        case "free":
            refreshMemory()
            let used = max(0, totalMegabytes - availableMegabytes)
            append("              total        used        free")
            append(String(format: "Mem:      %6d MB  %6d MB  %6d MB", totalMegabytes, used, availableMegabytes))
            append("Swap:          0 MB       0 MB       0 MB")

        case "ps":
            append("  PID  COMM      %CPU  STATE  COMMAND")
            append(String(format: "%5d  %-8@  %4.1f  %-5@  %@", ProcessInfo.processInfo.processIdentifier,
                          "SideBot" as NSString, 0.0, "R" as NSString, "SideBot.app (sandbox root)" as NSString))
            let apps = SideBotModel.shared.installed
            for (index, app) in apps.enumerated() {
                append(String(format: "%5d  %-8@  %4.1f  %-5@  %@", 1000 + index,
                              "guest" as NSString, 0.0, "S" as NSString,
                              (app.displayName + " (" + app.bundleID + ")") as NSString))
            }
            if AndroidStore.shared.entries.isEmpty == false {
                append(String(format: "%5d  %-8@  %4.1f  %-5@  %@", 2000, "andarium" as NSString, 0.0, "S" as NSString,
                              "Android APK store" as NSString))
            }

        case "uptime":
            let seconds = Int(ProcessInfo.processInfo.systemUptime)
            let days = seconds / 86400, hours = (seconds % 86400) / 3600, minutes = (seconds % 3600) / 60
            let load = ProcessInfo.processInfo.activeProcessorCount
            append(String(format: " up %d days, %2d:%02d, 1 user, load average: 0.00 0.00 0.00 · %d cores",
                          days, hours, minutes, load))

        case "date":
            let formatter = DateFormatter()
            formatter.dateFormat = "EEE MMM d HH:mm:ss zzz yyyy"
            append(formatter.string(from: Date()))

        case "env":
            append("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
            append("HOME=/root")
            append("USER=root")
            append("SHELL=/bin/sh")
            append("TERM=xterm-256color")
            append("LANG=C.UTF-8")
            append("KERNARIUM=\(Self.kernelTitle)")

        case "bot":
            let action = args.first?.lowercased() ?? "status"
            switch action {
            case "start", "up":
                await startBot()
            case "stop", "down":
                await stopBot()
            case "url":
                append("http://127.0.0.1:\(botPort)")
            default:
                append("бот: \(botRunning ? "працює на 127.0.0.1:\(botPort) · запитів: \(botRequests)" : "зупинений")",
                       botRunning ? .ok : .dim)
            }

        case "net":
            let lines = await MainActor.run { () -> [String] in
                LocalNetworkDiscovery.shared.refreshInterfaces()
                return LocalNetworkDiscovery.interfaceAddresses()
            }
            for line in lines { append("мережа: \(line)") }
            append(botRunning ? "loopback: 127.0.0.1:\(botPort) (локальний бот)" : "loopback: 127.0.0.1 — бот не запущений",
                   botRunning ? .ok : .dim)

        case "apk":
            let entries = await MainActor.run { AndroidStore.shared.entries }
            if entries.isEmpty { append("Android: жодного .apk. Імпорт — у вкладці «Контейнер» → APK.", .dim); return }
            for entry in entries {
                append("\(entry.name) — \(entry.subtitle)")
            }

        case "docker":
            append("Docker усередині застосунку потребує гостьового ядра з namespaces (UML 6.18 + JIT).", .dim)
            append("Поки можна: `bot start` (локальний бекенд), `apk` (Android), термінал над rootfs.", .dim)

        case "poweroff", "exit":
            append("Вихід не потрібен: середовище живе в застосунку. `clear` очищає консоль.", .dim)

        default:
            append("\(verb): command not found", .err)
            append("`help` — список команд.", .dim)
        }
    }

    // MARK: Local bot

    /// `notify "Заголовок" "Текст"` — the same local notification as `POST /notify`.
    @MainActor private static func runNotify(_ args: [String]) {
        let parsed = SideBotTerminal.arguments(args.joined(separator: " "))
        let title = parsed.first?.isEmpty == false ? parsed[0] : "SideBot"
        let body = parsed.count > 1 ? parsed.dropFirst().joined(separator: " ") : L10n.t("Готово", "Done")
        BackgroundServices.notify(title: title, body: body, sound: true)
        shared.append("✓ сповіщення: \(title) — \(body)", .ok)
    }

    /// `live "Текст" [%]` — writes the line and optional percentage into the Live Activity.
    @MainActor private static func runLive(_ args: [String]) {
        let parsed = SideBotTerminal.arguments(args.joined(separator: " "))
        guard let text = parsed.first, !text.isEmpty else {
            shared.append("Використання: live \"Текст\" [0-100]", .err)
            return
        }
        guard LiveActivityManager.shared.isEnabled else {
            shared.append("Live Activity вимкнено (Налаштування → Live Activity)", .err)
            return
        }
        let pct = parsed.count > 1 ? Int(parsed[1].replacingOccurrences(of: "%", with: "")) : nil
        LiveActivityManager.shared.updateLive(text: text, pct: pct)
        shared.append("✓ live: \(text)\(pct.map { " · \($0)%" } ?? "")", .ok)
    }

    @MainActor func startBot() async {
        if botRunning && LocalBotServer.shared.ready {
            append("бот уже працює: http://127.0.0.1:\(botPort)", .ok)
            return
        }
        do {
            try LocalBotServer.shared.start(port: LocalBotServer.defaultPort)
            botPort = LocalBotServer.defaultPort
            botRunning = true
            MCPServer.shared.autoStart()
            let address = "http://127.0.0.1:\(botPort)"
            await MainActor.run { SideBotModel.shared.saveServerURL(address) }
            NotificationCenter.default.post(name: .sideBotServerChanged, object: nil)
            append("бот піднято: \(address) · інтерфейс і API віддаються з бандла", .ok)
            append("перша вкладка SideBot тепер працює повністю локально, без зовнішніх серверів", .dim)
            await MainActor.run {
                SideBotModel.shared.statusLine = L10n.t("Локальний бот: \(address)", "Local bot: \(address)", ru: "Локальный бот: \(address)", de: "Lokaler Bot: \(address)")
            }
        } catch {
            append("бот не стартував: \(error.localizedDescription)", .err)
        }
    }

    @MainActor func stopBot() async {
        LocalBotServer.shared.stop()
        botRunning = false
        append("бот зупинено", .dim)
    }

    func noteBotRequest() { botRequests += 1 }

    // MARK: Memory

    @MainActor func refreshMemory() {
        totalMegabytes = Int(KernariumRuntime.physicalMemory() / 1_048_576)
        // What this process can still ask the system for, minus what it already holds. With the
        // increased-memory-limit entitlement the ceiling is above the default jetsam limit.
        let held = Int(KernariumRuntime.footprint() / 1_048_576)
        availableMegabytes = max(0, totalMegabytes - held)
    }

    static func physicalMemory() -> Int64 {
        var size: Int64 = 0
        var length = MemoryLayout<Int64>.size
        if sysctlbyname("hw.memsize", &size, &length, nil, 0) == 0 { return size }
        return ProcessInfo.processInfo.physicalMemory > 0 ? Int64(ProcessInfo.processInfo.physicalMemory) : 0
    }

    static func footprint() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.resident_size) : 0
    }

    // MARK: Paths

    /// Maps a shell path to a URL inside the root file system, refusing anything that escapes it.
    private func resolve(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        let candidate: String
        if raw.hasPrefix("/") {
            candidate = raw
        } else if raw == "~" {
            candidate = "/root"
        } else if raw.hasPrefix("~/") {
            candidate = "/root/" + raw.dropFirst(2)
        } else {
            candidate = (cwd == "/" ? "" : cwd) + "/" + raw
        }
        var parts: [String] = []
        for component in candidate.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(component))
            }
        }
        var url = root
        for part in parts { url.appendPathComponent(part) }
        let normalizedRoot = root.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(normalizedRoot) else { return nil }
        return url
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func relativePath(_ url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let suffix = path.hasPrefix(rootPath) ? String(path.dropFirst(rootPath.count)) : path
        return suffix.isEmpty ? "/" : suffix
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
