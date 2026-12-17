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
    @State private var showSwipterm = false
    @State private var showKernelNote = false
    @ObservedObject private var chrome = TabChrome.shared
    @ObservedObject private var paneStore = LinuxPaneStore.shared
    @FocusState private var inputFocused: Bool
    /// Where the ↑ / ↓ buttons are in the command history: -1 is the line being typed (#52945).
    @State private var historyCursor = -1
    /// Brief «Скопійовано» under the copy button (#52954).
    @State private var copiedTranscript = false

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
        .sheet(isPresented: $showSwipterm) {
            SwiptermScreen()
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
            // One tap copies everything the terminal shows, so a report or a bug can be pasted anywhere (#52954).
            Button {
                copyTranscript()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: copiedTranscript ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                    if copiedTranscript {
                        Text(L10n.t("Скопійовано", "Copied", ru: "Скопировано", de: "Kopiert"))
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Capsule().fill(copiedTranscript ? Color.green.opacity(0.18) : Theme.card))
                .overlay(Capsule().stroke(copiedTranscript ? Color.green.opacity(0.45) : Theme.stroke))
                .foregroundStyle(copiedTranscript ? Color.green : Theme.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("Копіювати весь лог", "Copy the whole log"))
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

    /// The whole terminal transcript into the pasteboard, with a short visible confirmation.
    private func copyTranscript() {
        let text = kernarium.transcriptText
        UIPasteboard.general.string = text
        SideBotModel.shared.statusLine = L10n.t("Лог термінала скопійовано (\(text.count) символів)",
                                                "The terminal log is copied (\(text.count) characters)",
                                                ru: "Лог терминала скопирован (\(text.count) символов)",
                                                de: "Das Terminal-Log ist kopiert (\(text.count) Zeichen)")
        copiedTranscript = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedTranscript = false }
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

            // SwiptermKit: a real Linux guest (arm64 kernel/VMM, no JIT) with an OCI rootfs and a noVNC desktop.
            Button {
                showSwipterm = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cpu")
                        .font(.caption)
                    Text(SwiptermBridge.isLinked
                         ? (SwiptermBridge.shared.rootInstalled
                            ? L10n.t("Linux VMM (Swipterm) · root.ext4 і робочий стіл", "Linux VMM (Swipterm) · root.ext4 and desktop")
                            : L10n.t("Linux VMM (Swipterm) · завантажити OCI-образ", "Linux VMM (Swipterm) · download an OCI image"))
                         : L10n.t("Linux VMM (Swipterm) · немає в збірці", "Linux VMM (Swipterm) · not in this build"))
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .padding(.horizontal, 10)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.stroke))
                .foregroundStyle(.white.opacity(0.8))
            }
            .buttonStyle(.plain)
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
                    if !paneStore.inputIsAI && !kernarium.commandHistory.isEmpty {
                        // The last commands in one tap, and ↑ / ↓ walk the same list from the input bar (#52945).
                        Menu {
                            ForEach(kernarium.commandHistory, id: \.self) { command in
                                Button {
                                    run(command)
                                } label: {
                                    Text(command).font(.system(size: 12, design: .monospaced))
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                kernarium.clearHistory()
                                historyCursor = -1
                            } label: {
                                Label(L10n.t("Очистити історію", "Clear the history"), systemImage: "trash")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "clock.arrow.circlepath").font(.system(size: 10, weight: .semibold))
                                Text(L10n.t("Історія", "History", ru: "История", de: "Verlauf"))
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Theme.accent.opacity(0.12)))
                            .overlay(Capsule().stroke(Theme.accent.opacity(0.35)))
                            .foregroundStyle(Theme.accent)
                        }
                    }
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
                if !paneStore.inputIsAI {
                    // ↑ walks back through the commands that were run, ↓ forward again to the empty line.
                    Button {
                        stepHistory(back: true)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 26, height: 26)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
                            .foregroundStyle(kernarium.commandHistory.isEmpty ? Color.white.opacity(0.25) : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(kernarium.commandHistory.isEmpty)
                    .accessibilityLabel(L10n.t("Попередня команда", "The previous command"))
                    Button {
                        stepHistory(back: false)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 26, height: 26)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
                            .foregroundStyle(historyCursor < 0 ? Color.white.opacity(0.25) : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(historyCursor < 0)
                    .accessibilityLabel(L10n.t("Наступна команда", "The next command"))
                }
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

    /// ↑ / ↓ over the remembered commands: the last one first, then older, and ↓ back to the empty line.
    private func stepHistory(back: Bool) {
        let list = kernarium.commandHistory
        guard !list.isEmpty else { return }
        if back {
            historyCursor = min(historyCursor + 1, list.count - 1)
            kernarium.input = list[historyCursor]
        } else {
            historyCursor -= 1
            kernarium.input = historyCursor >= 0 ? list[historyCursor] : ""
        }
    }

    /// One tap on a remembered command runs it again, the way the suggestion chips do.
    private func run(_ command: String) {
        historyCursor = -1
        kernarium.input = ""
        Task { await kernarium.submit(command) }
    }

    /// The input goes to the shell or to the local model, whichever the toggle says.
    private func submit() {
        let value = kernarium.input
        kernarium.input = ""
        historyCursor = -1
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

/// The Android tab: the real Android guest on the Kernarium runtime, its image, and the APKs the container holds.
///
/// What runs here is Android itself: a mainline 6.18 Linux kernel (User-Mode Linux) boots the accepted LineageOS 24
/// image over the runtime's always-available interpreter, and the screen below is the guest's own framebuffer. The
/// runtime is bundled as `Frameworks/KRuntime_Android_6_18_4K.framework` and loaded only when this screen is opened,
/// so the app still installs and launches on iOS 17 — where this screen says plainly that iOS 26 is what it needs.
struct AndariumScreen: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared
    @ObservedObject private var host = KernariumAndroidHost.shared
    @ObservedObject private var image = AndariumImageStore.shared
    @ObservedObject private var chrome = TabChrome.shared
    @State private var showGuest = false
    @State private var showAdvanced = false

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    engineCard
                    imageCard
                    jitCard
                    apkCard
                }
                .padding(14)
                .padding(.bottom, chrome.globalBarVisible ? 90 : 40)
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .onAppear {
            host.refreshAvailability()
            image.refresh()
        }
        .fullScreenCover(isPresented: $showGuest) {
            KernariumGuestScreen(release: image.releaseDirectory, dataDisk: image.dataDisk)
        }
        .sheet(isPresented: $showAdvanced) {
            AndariumDetailsScreen()
                .presentationDetents([.medium, .large])
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VectorIconView(icon: .screen)
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Android")
                    .font(.headline)
                Text("Android 17 · arm64 · ядро 6.18 (UML) · Metal (Vulkan → Metal)")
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

    // MARK: Engine

    private var engineCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle()
                    .fill(engineColor)
                    .frame(width: 9, height: 9)
                Text(L10n.t("Рушій Kernarium", "The Kernarium runtime",
                            ru: "Движок Kernarium", de: "Die Kernarium-Laufzeit"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(host.isAvailable ? L10n.t("вшитий у збірку", "bundled", ru: "вшит в сборку", de: "eingebaut")
                                      : L10n.t("недоступний", "unavailable", ru: "недоступен", de: "nicht verfügbar"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(host.isAvailable ? Theme.accent : .orange)
            }
            Text(host.availabilityText)
                .font(.caption)
                .foregroundStyle(isUnsupported ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Label(host.memoryLabel, systemImage: "memorychip")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Label(host.engineLabel, systemImage: "cpu")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            ForEach(host.notices, id: \.self) { notice in
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if host.isAvailable {
                HStack(spacing: 8) {
                    Button {
                        run()
                    } label: {
                        Label(host.isRunning
                              ? L10n.t("Вимкнути Android", "Power Android off", ru: "Выключить Android", de: "Android ausschalten")
                              : L10n.t("Запустити Android", "Start Android", ru: "Запустить Android", de: "Android starten"),
                              systemImage: host.isRunning ? "power" : "play.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10)
                                .fill(host.isRunning ? Color.orange.opacity(0.18)
                                                     : (image.isReady ? Theme.accent.opacity(0.20) : Color.white.opacity(0.06))))
                            .foregroundStyle(host.isRunning ? Color.orange
                                                            : (image.isReady ? Theme.accent : Color.white.opacity(0.45)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!host.isRunning && !image.isReady)

                    Spacer()
                    Button {
                        showAdvanced = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var isUnsupported: Bool {
        if case .unsupported = host.phase { return true }
        return false
    }

    private var engineColor: Color {
        if case .unsupported = host.phase { return .orange }
        if host.isRunning { return .green }
        return host.isAvailable ? Theme.accent : .orange
    }

    // MARK: Image

    private var imageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("Образ системи", "The system image", ru: "Образ системы", de: "Das Systemabbild"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if image.isBusy {
                    Button(L10n.t("Стоп", "Stop", ru: "Стоп", de: "Stopp")) {
                        image.cancelDownload()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(image.release.task).font(.caption.weight(.semibold))
                Text(image.release.detail).font(.caption2).foregroundStyle(.secondary)
                Text(image.release.directoryName).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            switch image.phase {
            case .downloading(let progress), .expanding(let progress):
                ProgressView(value: max(0.001, progress))
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
            case .ready:
                Label(L10n.t("Образ готовий — гость може завантажуватися.",
                             "The image is ready — the guest can boot.",
                             ru: "Образ готов — гость может загружаться.",
                             de: "Das Image ist bereit — der Gast kann starten."),
                      systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
            case .absent:
                HStack(spacing: 8) {
                    Button {
                        image.download()
                    } label: {
                        Label(L10n.t("Завантажити образ (1,02 ГБ)", "Download the image (1.02 GB)",
                                     ru: "Загрузить образ (1,02 ГБ)", de: "Image laden (1,02 GB)"),
                              systemImage: "arrow.down.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .disabled(image.isBusy)
                    if FileManager.default.fileExists(atPath: image.archive.path) {
                        Button(L10n.t("Розпакувати", "Expand", ru: "Распаковать", de: "Entpacken")) {
                            image.expand()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .buttonStyle(.plain)
                    }
                }
            case .failed(let message):
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.t("Спробувати ще раз", "Try again", ru: "Попробовать снова", de: "Erneut versuchen")) {
                    image.download()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            if !image.status.isEmpty {
                Text(image.status)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(L10n.t("Вільно на диску: \(image.freeSpaceLabel). Образ бере близько 2,3 ГБ під час розпакування, далі 1,1 ГБ; диск гостя росте окремо.",
                        "Free on disk: \(image.freeSpaceLabel). The image needs about 2.3 GB while it expands, 1.1 GB afterwards; the guest's own disk grows separately.",
                        ru: "Свободно на диске: \(image.freeSpaceLabel). Образ занимает около 2,3 ГБ при распаковке, потом 1,1 ГБ; диск гостя растёт отдельно.",
                        de: "Frei auf dem Datenträger: \(image.freeSpaceLabel). Das Image braucht beim Entpacken rund 2,3 GB, danach 1,1 GB; der Gastdatenträger wächst getrennt."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    // MARK: JIT

    private var jitCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("JIT")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Circle().fill(JITStatus.isDebugged ? Theme.accent : .orange)
                    .frame(width: 8, height: 8)
                Text(JITStatus.label)
                    .font(.caption2.monospaced())
                    .foregroundStyle(JITStatus.isDebugged ? Theme.accent : .orange)
            }
            Text(L10n.t("Android тут працює на інтерпретаторі рушія — він є в кожній збірці й не потребує виконуваної пам'яті. JIT дав би швидший гость, але на iOS його відкриває лише дебагер (StikDebug), тож без нього рушій сам іде на інтерпретатор.",
                        "Android runs on the runtime's interpreter here — every build carries it and it needs no executable memory. The JIT would be faster, but on iOS only a debugger (StikDebug) can open it, so without one the runtime falls back to the interpreter by itself.",
                        ru: "Android здесь работает на интерпретаторе движка — он есть в каждой сборке и не требует исполняемой памяти. JIT был бы быстрее, но на iOS его открывает только дебаггер (StikDebug), поэтому без него движок сам переходит на интерпретатор.",
                        de: "Android läuft hier auf dem Interpreter der Laufzeit — er ist in jedem Build und braucht keinen ausführbaren Speicher. Der JIT wäre schneller, aber unter iOS öffnet ihn nur ein Debugger (StikDebug), sonst fällt die Laufzeit von selbst auf den Interpreter zurück."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L10n.t("APK без JIT: у модулі APK виберіть «Запуск без JIT (інтерпретатор DEX)» — класи виконуються вбудованим інтерпретатором Dalvik.",
                        "APK without JIT: in the APK module choose “Run without JIT (DEX interpreter)” — the classes run in the built-in Dalvik interpreter.",
                        ru: "APK без JIT: в модуле APK выберите «Запуск без JIT (интерпретатор DEX)» — классы выполняются встроенным интерпретатором Dalvik.",
                        de: "APK ohne JIT: im APK-Modul „Ohne JIT starten (DEX-Interpreter)“ wählen — die Klassen laufen im eingebauten Dalvik-Interpreter."))
                .font(.caption2)
                .foregroundStyle(Theme.accent)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    // MARK: APK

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
                    Button {
                        android.attemptInterp = true
                        android.attempt = entry
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "cube.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.name).font(.caption.weight(.semibold)).lineLimit(1)
                                Text(entry.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .buttonStyle(.plain)
                }
                Text(L10n.t("Ці .apk запускає інтерпретатор DEX усередині SideBot (без JIT). У самому Android-гості застосунки ставлять зсередини системи — через браузер гостья або через adb; спільної теки між iOS і гостем рушій не дає.",
                            "These .apk files run in SideBot's DEX interpreter (no JIT). Inside the Android guest an app is installed from within the system — through the guest's own browser or adb; the runtime gives no shared folder between iOS and the guest.",
                            ru: "Эти .apk запускает интерпретатор DEX внутри SideBot (без JIT). В самом Android-госте приложения ставят изнутри системы — через браузер гостя или adb; общей папки между iOS и гостем движок не даёт.",
                            de: "Diese .apk startet der DEX-Interpreter in SideBot (ohne JIT). Im Android-Gast wird eine App von innen installiert — über den Browser des Gastes oder adb; einen gemeinsamen Ordner zwischen iOS und Gast gibt es nicht."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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

    // MARK: Actions

    /// One tap on «Запустити» opens the guest's screen and boots it there; once Android is up the same button asks it
    /// to power off, because the run draws into the screen's drawable and ends with it (the runtime allows one guest).
    private func run() {
        if host.isRunning {
            host.syncToDisk()
            host.requestStop()
            return
        }
        guard image.isReady else { return }
        showGuest = true
    }
}

/// The details the Android screen keeps out of the way: what the runtime needs, the release it boots, where the files
/// are, and what to do when a start fails.
struct AndariumDetailsScreen: View {
    @ObservedObject private var host = KernariumAndroidHost.shared
    @ObservedObject private var image = AndariumImageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(L10n.t("Мінімум системи", "Minimum system"), value: "iOS 26")
                    LabeledContent("Metal", value: "Metal 4 · A14+")
                    LabeledContent(L10n.t("Гостьова RAM", "Guest RAM"), value: host.memoryLabel)
                    LabeledContent(L10n.t("Рушій", "Engine"), value: host.engineLabel)
                    LabeledContent(L10n.t("Стан", "State"), value: host.availabilityText)
                } header: {
                    Text(L10n.t("Що потрібно", "What it needs", ru: "Что нужно", de: "Was nötig ist"))
                } footer: {
                    Text(L10n.t("Рушій зібраний під iOS 26.0 і малює через Metal 4. На старішій системі SideBot не падає: цей екран каже, чого не вистачає.",
                                "The runtime is built for iOS 26.0 and draws through Metal 4. On an older system SideBot does not fall over: this screen says what is missing.",
                                ru: "Движок собран под iOS 26.0 и рисует через Metal 4. На старой системе SideBot не падает: этот экран говорит, чего не хватает.",
                                de: "Die Laufzeit ist für iOS 26.0 gebaut und zeichnet über Metal 4. Auf einem älteren System stürzt SideBot nicht ab: dieser Bildschirm sagt, was fehlt."))
                }

                Section {
                    LabeledContent(L10n.t("Реліз", "Release"), value: image.release.directoryName)
                        .font(.caption.monospaced())
                    LabeledContent(L10n.t("Тека", "Folder"), value: image.releaseDirectory.path)
                        .font(.caption2.monospaced())
                    LabeledContent(L10n.t("Диск гостья", "The guest's disk"), value: image.dataDisk.lastPathComponent)
                        .font(.caption2.monospaced())
                    Button {
                        image.refresh()
                    } label: {
                        Label(L10n.t("Перевірити файли", "Check the files", ru: "Проверить файлы", de: "Dateien prüfen"),
                              systemImage: "arrow.clockwise")
                    }
                } header: {
                    Text(L10n.t("Файли", "Files", ru: "Файлы", de: "Dateien"))
                } footer: {
                    Text(L10n.t("AOT рушія прив'язаний до цього релізу: інший реліз тихо працює на самому інтерпретаторі. Диск гостья лежить поза текою релізу, тож нове завантаження образу його не стирає.",
                                "The runtime's AOT is bound to this release: another release quietly runs on the interpreter alone. The guest's disk lives outside the release folder, so a new image download never erases it.",
                                ru: "AOT движка привязан к этому релизу: другой релиз тихо работает на одном интерпретаторе. Диск гостя лежит вне папки релиза, поэтому новая загрузка образа его не стирает.",
                                de: "Das AOT der Laufzeit ist an dieses Release gebunden: ein anderes Release läuft still nur auf dem Interpreter. Der Gastdatenträger liegt außerhalb des Release-Ordners, ein neuer Image-Download löscht ihn nie."))
                }

                Section {
                    Text(L10n.t("Після невдалого запуску рушій тримає гостья за процес: щоб спробувати ще раз, закрийте SideBot повністю (свайп у перемикачі) і відкрийте знову. Після чистого вимкнення гостья запуск працює знову без перезапуску.",
                                "After a failed start the runtime holds its one guest for the process: to try again, close SideBot completely (swipe it away in the app switcher) and open it again. After a clean power-off a start works again without relaunching.",
                                ru: "После неудачного запуска движок держит одного гостя на процесс: чтобы попробовать снова, закройте SideBot полностью (свайп в переключателе) и откройте заново. После чистого выключения гостя запуск работает снова без перезапуска.",
                                de: "Nach einem fehlgeschlagenen Start hält die Laufzeit ihren einen Gast für den Prozess: zum erneuten Versuch SideBot ganz schließen (im App-Umschalter wegwischen) und neu öffnen. Nach einem sauberen Ausschalten des Gastes startet er ohne Neustart wieder."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(L10n.t("Якщо запуск не вдався", "If a start failed", ru: "Если запуск не удался", de: "Wenn ein Start scheitert"))
                }

                Section {
                    Button(role: .destructive) {
                        confirmingRemoval = true
                    } label: {
                        Label(L10n.t("Видалити образ і диск гостья", "Remove the image and the guest's disk",
                                     ru: "Удалить образ и диск гостя", de: "Image und Gastdatenträger löschen"),
                              systemImage: "trash")
                    }
                    .disabled(image.isBusy || host.isRunning)
                }
            }
            .navigationTitle(L10n.t("Android", "Android"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .alert(L10n.t("Видалити образ?", "Remove the image?"),
                   isPresented: $confirmingRemoval) {
                Button(L10n.t("Видалити", "Remove"), role: .destructive) { image.removeImage() }
                Button(L10n.t("Скасувати", "Cancel"), role: .cancel) {}
            } message: {
                Text(L10n.t("Зникне і диск гостья: Android почнеться з чистого образу після нового завантаження 1,02 ГБ.",
                            "The guest's disk goes with it: Android starts from a clean image after a new 1.02 GB download.",
                            ru: "Пропадёт и диск гостя: Android начнётся с чистого образа после новой загрузки 1,02 ГБ.",
                            de: "Der Gastdatenträger verschwindet mit: Android startet nach einem neuen Download von 1,02 GB von einem reinen Image."))
            }
        }
    }
}
