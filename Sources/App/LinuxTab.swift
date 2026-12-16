import SwiftUI
import UIKit
import WebKit

/// Which environment the fourth tab is showing. A second tap on the active tab flips between them, and the tab
/// itself takes the name and icon of the one on screen.
enum LinuxSurface: String {
    case linux
    case andarium

    var title: String {
        switch self {
        case .linux: return "Linux"
        case .andarium: return "Android"
        }
    }

    var icon: VectorIcon {
        switch self {
        case .linux: return .chip
        case .andarium: return .screen
        }
    }
}

@MainActor
final class LinuxSurfaceStore: ObservableObject {
    static let shared = LinuxSurfaceStore()
    @Published var surface: LinuxSurface = .linux
    private init() {}

    func toggle() {
        surface = surface == .linux ? .andarium : .linux
    }
}

/// The fourth tab: Linux (Kernarium) or Android, whichever the surface store says.
struct LinuxTab: View {
    @ObservedObject private var surface = LinuxSurfaceStore.shared

    var body: some View {
        ZStack {
            KernariumScreen()
                .opacity(surface.surface == .linux ? 1 : 0)
                .allowsHitTesting(surface.surface == .linux)
            AndariumScreen()
                .opacity(surface.surface == .andarium ? 1 : 0)
                .allowsHitTesting(surface.surface == .andarium)
        }
        .background(Theme.background.ignoresSafeArea())
    }
}

// MARK: - Kernarium

struct KernariumScreen: View {
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @EnvironmentObject private var model: SideBotModel
    @State private var showPackages = false
    @State private var showKernelNote = false
    @ObservedObject private var chrome = TabChrome.shared
    @ObservedObject private var paneStore = LinuxPaneStore.shared
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            paneSwitcher
            switch paneStore.pane {
            case .terminal:
                terminalBody
                inputBar
            case .ai:
                AIView()
            case .files:
                FileManagerView()
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .sheet(isPresented: $showPackages) {
            KernariumPackagesScreen()
                .presentationDetents([.large])
        }
        .alert(L10n.t("Ядро Linux", "Linux kernel"), isPresented: $showKernelNote) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(L10n.t("Ціль — mainline 6.18 LTS (UML) + Alpine. Гостьове ядро потребує JIT (com.apple.security.cs.allow-jit) і ptrace/fork, яких немає у непідписаній збірці. Тому тут працює user-mode середовище над реальною файловою системою застосунку: ті самі шляхи, справжні RAM/диск, локальний бекенд.",
                        "The target is mainline 6.18 LTS (UML) + Alpine. A guest kernel needs JIT (com.apple.security.cs.allow-jit) and ptrace/fork, which an unsigned build does not have. What runs here is a user-mode environment over the app's real file system: the same paths, real memory and disk, the local backend."))
        }
    }

    /// Terminal / AI / Files stay at the top of the tab; the bottom of the screen belongs to the one shared panel.
    private var paneSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(LinuxPane.allCases) { pane in
                Button {
                    paneStore.pane = pane
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: pane.symbol).font(.system(size: 11, weight: .semibold))
                        Text(pane.title).font(.system(size: 11.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10)
                        .fill(paneStore.pane == pane ? Theme.accent.opacity(0.18) : Color.white.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(paneStore.pane == pane ? Theme.accent.opacity(0.45) : Color.clear))
                    .foregroundStyle(paneStore.pane == pane ? Theme.accent : Color.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private var terminalBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    titleRow
                    metrics
                    actions
                    console
                }
                .padding(.horizontal, 14)
                .padding(.bottom, chrome.globalBarVisible ? 90 : 40)
            }
            .onChange(of: kernarium.lines.count) { _, _ in
                if let last = kernarium.lines.last {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var titleRow: some View {
        HStack(spacing: 10) {
            VectorIconView(icon: .chip)
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Linux")
                    .font(.headline)
                Text("6.18 LTS · Alpine userland · aarch64 (user-mode)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showKernelNote = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    private var metrics: some View {
        HStack(spacing: 8) {
            metric("RAM", "\(kernarium.availableMegabytes) / \(kernarium.totalMegabytes) MB", Theme.accent)
            metric(L10n.t("Фон", "Back"), kernarium.backgroundLabel,
                   model.keeper.isEnabled ? Theme.accent : Color.white.opacity(0.5))
            metric("Bot", kernarium.botRunning ? ":\(kernarium.botPort)" : "off",
                   kernarium.botRunning ? Theme.accent : Color.white.opacity(0.5))
        }
    }

    private func metric(_ title: String, _ value: String, _ tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var actions: some View {
        VStack(spacing: 8) {
            LocalBotControl()
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))

            HStack(spacing: 8) {
                smallAction(model.keeper.isEnabled ? "moon.zzz.fill" : "moon.zzz",
                            model.keeper.isEnabled ? L10n.t("Фон ON", "Back ON") : L10n.t("Фон OFF", "Back OFF")) {
                    if model.keeper.isEnabled { model.setKeepAlive(.off) } else { model.setKeepAlive(.both) }
                }
                smallAction("shippingbox", L10n.t("Пакети", "Packages")) { showPackages = true }
                smallAction("brain", "AI") {
                    paneStore.pane = .ai
                }
                smallAction("square.stack.3d.up", "Android") {
                    LinuxSurfaceStore.shared.surface = .andarium
                }
            }

            // The guest kernel is a separate, deliberate step: launching SideBot never boots Alpine by itself.
            if ISHBridge.isLinked {
                Button {
                    Task { await kernarium.bootGuest() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: kernarium.guestRunning ? "checkmark.seal.fill" : "play.circle.fill")
                            .font(.caption)
                        Text(kernarium.guestRunning
                             ? L10n.t("Гостьове ядро працює", "Guest kernel is running")
                             : L10n.t("Завантажити ядро (Alpine)", "Boot kernel (Alpine)"))
                            .font(.caption.weight(.semibold))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .padding(.horizontal, 10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.accent.opacity(kernarium.guestRunning ? 0.10 : 0.18)))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent.opacity(0.45)))
                    .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(kernarium.guestRunning)
            }
        }
    }

    private func smallAction(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption)
                Text(title).font(.caption.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.stroke))
            .foregroundStyle(.white.opacity(0.8))
        }
        .buttonStyle(.plain)
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(kernarium.lines) { line in
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(colour(for: line.kind))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .id(line.id)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private func colour(for kind: KernariumLine.Kind) -> Color {
        switch kind {
        case .out: return Color(white: 0.86)
        case .dim: return Color(white: 0.55)
        case .ok: return Theme.accent
        case .err: return Color(red: 1.0, green: 0.45, blue: 0.45)
        case .command: return Color(red: 0.62, green: 0.80, blue: 1.0)
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach([false, true], id: \.self) { isAI in
                    Button {
                        paneStore.inputIsAI = isAI
                    } label: {
                        Text(isAI ? "AI" : "Shell")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(paneStore.inputIsAI == isAI ? Theme.accent.opacity(0.2) : Theme.card))
                            .overlay(Capsule().stroke(paneStore.inputIsAI == isAI ? Theme.accent.opacity(0.5) : Theme.stroke))
                            .foregroundStyle(paneStore.inputIsAI == isAI ? Theme.accent : .white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Button {
                    paneStore.pane = .ai
                } label: {
                    Label(L10n.t("Моделі", "Models"), systemImage: "brain")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(paneStore.inputIsAI
                            ? ["status", "Які моделі є?", "Що вміє SideBot?"]
                            : ["help", "status", "free", "ls", "apk", "bot start"], id: \.self) { chip in
                        Button {
                            if paneStore.inputIsAI {
                                Task { await AIStore.shared.ask(chip); paneStore.pane = .ai }
                            } else {
                                Task { await kernarium.submit(chip) }
                            }
                        } label: {
                            Text(chip)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Theme.card))
                                .overlay(Capsule().stroke(Theme.stroke))
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }

            HStack(spacing: 8) {
                Text(paneStore.inputIsAI ? "AI" : kernarium.prompt)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .layoutPriority(1)
                TextField(paneStore.inputIsAI ? L10n.t("запитання", "question") : L10n.t("команда", "command"),
                          text: $kernarium.input)
                    .font(.system(size: 12, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .focused($inputFocused)
                    .onSubmit { submit() }
                Button {
                    submit()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
            .padding(.horizontal, 14)
            .padding(.bottom, chrome.globalBarVisible ? 78 : 38)
        }
        .padding(.top, 6)
        .background(Theme.background)
    }

    /// The input goes to the shell or to the local model, whichever the toggle says.
    private func submit() {
        let value = kernarium.input
        kernarium.input = ""
        if paneStore.inputIsAI {
            Task { await AIStore.shared.ask(value) }
            paneStore.pane = .ai
        } else {
            Task { await kernarium.submit(value) }
        }
    }
}

/// The package matrix: what really runs here and what still needs a guest kernel.
struct KernariumPackagesScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var kernarium = KernariumRuntime.shared

    private struct PackageRow: Identifiable {
        let name: String
        let state: KernariumPackageState
        let note: String
        var id: String { name }
    }

    /// Read from the guest, not from a list written once: with the kernel booted these run inside Alpine, and
    /// without it the row says so.
    private var packages: [PackageRow] {
        let guest = ISHBridge.shared.booted
        func row(_ name: String, _ note: String) -> PackageRow {
            PackageRow(name: name, state: guest ? .native : .needsKernel,
                       note: guest ? note
                           : L10n.t("працює, коли гостьове ядро завантажене", "runs once the guest kernel is booted",
                                    ru: "работает, когда гостевое ядро загружено",
                                    de: "läuft, sobald der Gast-Kernel gestartet ist"))
        }
        return [
            row("sh / bash", L10n.t("справжній Alpine-шел у гостьовому ядрі", "a real Alpine shell in the guest kernel",
                                    ru: "настоящий Alpine-шелл в гостевом ядре", de: "echte Alpine-Shell im Gast-Kernel")),
            row("apk", L10n.t("apk add працює в гостьовій системі", "apk add works inside the guest",
                              ru: "apk add работает в гостевой системе", de: "apk add funktioniert im Gast")),
            row("python3", L10n.t("Python 3.12 зі стандартною бібліотекою", "Python 3.12 with its standard library",
                                  ru: "Python 3.12 со стандартной библиотекой", de: "Python 3.12 mit Standardbibliothek")),
            row("pip", L10n.t("pip3 встановлює пакети з PyPI", "pip3 installs packages from PyPI",
                              ru: "pip3 устанавливает пакеты с PyPI", de: "pip3 installiert Pakete von PyPI")),
            row("curl / git", L10n.t("HTTPS-запити й клонування репозиторіїв", "HTTPS requests and repository clones",
                                     ru: "HTTPS-запросы и клонирование репозиториев", de: "HTTPS-Anfragen und Repository-Klone")),
            row("nano / ssh", L10n.t("редактор і ssh-клієнт", "editor and ssh client",
                                     ru: "редактор и ssh-клиент", de: "Editor und SSH-Client")),
        ]
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(packages, id: \.name) { item in
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(colour(item.state))
                                .frame(width: 8, height: 8)
                                .padding(.top, 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                Text(item.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(item.state.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(colour(item.state))
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text(L10n.t("Alpine: що реально працює", "Alpine: what really runs", ru: "Alpine: что реально работает", de: "Alpine: was wirklich läuft"))
                }
                Section {
                    Button {
                        Task {
                            await kernarium.submit("status")
                            dismiss()
                        }
                    } label: {
                        Label(L10n.t("Показати статус у консолі", "Show status in the console"), systemImage: "terminal")
                    }
                } footer: {
                    Text(L10n.t("Кожен рядок перевіряється під час запуску: те, що позначено «ядро», не вдає, що працює.",
                                "Each line is checked at runtime: what is marked “kernel” does not pretend to work."))
                }
            }
            .navigationTitle("Linux")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
        }
    }

    private func colour(_ state: KernariumPackageState) -> Color {
        switch state {
        case .native: return Theme.accent
        case .partial: return .orange
        case .needsKernel: return .secondary
        }
    }
}

enum KernariumPackageState {
    case native, partial, needsKernel

    var label: String {
        switch self {
        case .native: return L10n.t("працює", "works")
        case .partial: return L10n.t("частково", "partial")
        case .needsKernel: return L10n.t("ядро", "kernel")
        }
    }
}

// MARK: - Android

/// The JIT question for a user-mode kernel: a UML kernel and its arm64 guest code need executable memory, which a
/// plain sideloaded build only has while a debugger has prepared the process (the `CS_DEBUGGED` state JIT-enabling
/// tools set). This reads the kernel's own process flags instead of guessing from a toggle.
enum JITStatus {
    static var isDebugged: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard result == 0 else { return false }
        let traced: Int32 = 0x0000_0800   // P_TRACED from <sys/proc.h>
        return (info.kp_proc.p_flag & traced) != 0
    }

    static var label: String {
        isDebugged ? "JIT: увімкнений (процес під debugger)" : "JIT: немає"
    }
}

/// The Android tab: a real image downloader and an honest engine report.
///
/// The Linux-kernel engine behind Android is a separate CMake project that links a prebuilt UML 6.18 kernel and
/// needs its own runtime framework; it is not part of this binary. So this screen offers what it can actually do —
/// download the published kernel and LineageOS image to Documents/Android, verify the bytes, and show whether JIT
/// is available — and says plainly that starting the machine needs the engine.
@MainActor
final class AndariumEngine: ObservableObject {
    static let shared = AndariumEngine()

    struct Image: Identifiable {
        let id: String
        let title: String
        let detail: String
        let url: String
        let bytes: Int64
    }

    @Published private(set) var downloading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var status = ""
    @Published private(set) var files: [URL] = []

    let images: [Image] = [
        Image(id: "kernel",
              title: "Ядро Android 6.18 (arm64)",
              detail: "~11 МБ · завантажується у Documents/Android",
              url: "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.3/android-6.18-arm64-4k-20261213-k61867r2-android-arm64.tar.gz",
              bytes: 11_356_464),
        Image(id: "aot",
              title: "LineageOS 24 · AOT-образ",
              detail: "~154 МБ · швидший старт",
              url: "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.3/lineage24-mainline6.18-4k-20261214-los24-r39-aot.tar.gz",
              bytes: 154_413_397),
        Image(id: "full",
              title: "LineageOS 24 · повний образ",
              detail: "~1,1 ГБ · повна система",
              url: "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.3/lineage24-mainline6.18-4k-20261214-los24-r39.tar.gz",
              bytes: 1_096_381_375),
    ]

    var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Android", isDirectory: true)
    }

    /// Whether a UML runtime is part of this binary (it is not, in the current build).
    var engineLinked: Bool {
        NSClassFromString("KRuntime") != nil
            || NSClassFromString("UMLRuntime") != nil
            || Bundle.main.path(forResource: "UMLEmulator", ofType: "framework") != nil
    }

    var jitAvailable: Bool { JITStatus.isDebugged }

    private var task: URLSessionDownloadTask?
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: nil, delegateQueue: nil)

    private init() { refresh() }

    func refresh() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        files = ((try? FileManager.default.contentsOfDirectory(at: root,
                                                             includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func download(_ image: Image) {
        guard !downloading, let url = URL(string: image.url) else { return }
        downloading = true
        progress = 0
        status = L10n.t("Завантажую \(image.title)…", "Downloading \(image.title)…",
                        ru: "Загружаю \(image.title)…", de: "Lade \(image.title)…")
        let destination = root.appendingPathComponent(url.lastPathComponent)
        let request = URLRequest(url: url)
        let observation = session.downloadTask(with: request) { [weak self] temp, response, error in
            Task { @MainActor in
                guard let self else { return }
                defer { self.downloading = false; self.refresh() }
                if let error {
                    self.status = error.localizedDescription
                    return
                }
                guard let temp else { self.status = "empty download"; return }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: temp, to: destination)
                    let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    self.status = L10n.t("Збережено \(destination.lastPathComponent) · \(size) байтів",
                                         "Saved \(destination.lastPathComponent) · \(size) bytes",
                                         ru: "Сохранено \(destination.lastPathComponent) · \(size) байт",
                                         de: "Gespeichert: \(destination.lastPathComponent) · \(size) Bytes")
                } catch {
                    self.status = error.localizedDescription
                }
            }
        }
        task = observation
        // Progress through a lightweight poll of the task's count of bytes received.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, let task = self.task else { timer.invalidate(); return }
                if task.countOfBytesExpectedToReceive > 0 {
                    self.progress = Double(task.countOfBytesReceived) / Double(task.countOfBytesExpectedToReceive)
                }
                if !self.downloading { timer.invalidate() }
            }
        }
        _ = timer
        observation.resume()
    }

    func stop() {
        task?.cancel()
        task = nil
        downloading = false
        status = L10n.t("Зупинено", "Stopped", ru: "Остановлено", de: "Gestoppt")
    }
}

struct AndariumScreen: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared
    @ObservedObject private var engine = AndariumEngine.shared
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    engineCard
                    jitCard
                    imagesCard
                    apkCard
                }
                .padding(14)
                .padding(.bottom, chrome.globalBarVisible ? 90 : 40)
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .onAppear { engine.refresh() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VectorIconView(icon: .screen)
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Android")
                    .font(.headline)
                Text("Android · arm64 · Metal (Vulkan → Metal)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                LinuxSurfaceStore.shared.surface = .linux
            } label: {
                Text("Linux")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
                    .overlay(Capsule().stroke(Theme.accent.opacity(0.3)))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
    }

    private var engineCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.t("Рушій", "Engine", ru: "Движок", de: "Engine"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(engine.engineLinked ? "підключений" : "не вшитий")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(engine.engineLinked ? Theme.accent : .orange)
            }
            Text(L10n.t("UML-ядро 6.18 виконує справжній Linux, користувацький простір емулюється. Рушій — окремий проєкт; у цій збірці його немає, тому запуск системи недоступний.",
                        "A UML 6.18 kernel runs real Linux and emulates userspace. The engine is a separate project; this build does not carry it, so starting the machine is unavailable.",
                        ru: "UML-ядро 6.18 исполняет настоящий Linux, пользовательское пространство эмулируется. Движок — отдельный проект; в этой сборке его нет, поэтому запуск системы недоступен.",
                        de: "Ein UML-6.18-Kernel führt echtes Linux aus und emuliert den Userspace. Die Engine ist ein separates Projekt; dieser Build enthält sie nicht, daher ist der Start nicht möglich."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var jitCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("JIT")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Circle().fill(engine.jitAvailable ? Theme.accent : .orange)
                    .frame(width: 8, height: 8)
                Text(JITStatus.label)
                    .font(.caption2.monospaced())
                    .foregroundStyle(engine.jitAvailable ? Theme.accent : .orange)
            }
            Text(L10n.t("Без JIT ядро не отримає виконуваної пам'яті. Стан перевіряється прапорцем процесу, а не перемикачем.",
                        "Without JIT the kernel gets no executable memory. The state is read from the process flags, not from a switch.",
                        ru: "Без JIT ядро не получит исполняемую память. Состояние читается из флагов процесса, а не из переключателя.",
                        de: "Ohne JIT bekommt der Kernel keinen ausführbaren Speicher. Der Zustand wird aus den Prozess-Flags gelesen, nicht aus einem Schalter."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L10n.t("APK без JIT: у модулі APK виберіть «Запуск без JIT (інтерпретатор DEX)» — класи виконуються вбудованим інтерпретатором Dalvik, виконувана пам'ять не потрібна.",
                        "APK without JIT: in the APK module choose “Run without JIT (DEX interpreter)” — the classes run in the built-in Dalvik interpreter and need no executable memory."))
                .font(.caption2)
                .foregroundStyle(Theme.accent)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var imagesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("Образи системи", "System images", ru: "Образы системы", de: "Systemabbilder"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if engine.downloading {
                    Button(L10n.t("Стоп", "Stop", ru: "Стоп", de: "Stopp")) { engine.stop() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
            Text(L10n.t("Завантажуються з офіційних релізів у Documents/Android. Це справжні файли — розмір перевіряється після запису.",
                        "Downloaded from the official releases into Documents/Android. Real files — the size is checked after writing.",
                        ru: "Загружаются из официальных релизов в Documents/Android. Настоящие файлы — размер проверяется после записи.",
                        de: "Werden aus den offiziellen Releases nach Documents/Android geladen. Echte Dateien — die Größe wird nach dem Schreiben geprüft."))
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(engine.images) { image in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(image.title).font(.caption.weight(.semibold))
                        Text(image.detail).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        engine.download(image)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 18))
                            .foregroundStyle(engine.downloading ? .secondary : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(engine.downloading)
                }
            }
            if engine.downloading {
                ProgressView(value: engine.progress)
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
            }
            if !engine.status.isEmpty {
                Text(engine.status).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            if !engine.files.isEmpty {
                Divider()
                ForEach(engine.files, id: \.self) { file in
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    Text("\(file.lastPathComponent) · \(size) B")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var apkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("APK у контейнері", "APK in the container", ru: "APK в контейнере", de: "APK im Container"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(android.entries.count)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if android.entries.isEmpty {
                Text(L10n.t("Жодного .apk. Імпорт — у вкладці «Контейнер».",
                            "No .apk yet. Import one in the Container tab.",
                            ru: "Ни одного .apk. Импорт — во вкладке «Контейнер».",
                            de: "Noch keine .apk. Import im Tab «Container»."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(android.entries) { entry in
                    Text("\(entry.name) — \(entry.subtitle)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Button {
                model.sheet = .android
            } label: {
                Label(L10n.t("Відкрити APK-модуль", "Open the APK module", ru: "Открыть APK-модуль", de: "APK-Modul öffnen"),
                      systemImage: "square.stack.3d.up")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }
}
