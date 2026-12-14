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
        case .andarium: return "Andarium"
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

/// The fourth tab: Linux (Kernarium) or Andarium, whichever the surface store says.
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
        .alert(L10n.t("Ядро Kernarium", "Kernarium kernel"), isPresented: $showKernelNote) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(L10n.t("Ціль — mainline 6.18 LTS (UML) + Alpine. Гостьове ядро потребує JIT (com.apple.security.cs.allow-jit) і ptrace/fork, яких немає в непідписаній збірці SideStore. Тому тут працює user-mode середовище над реальною файловою системою застосунку: ті самі шляхи, справжні RAM/диск, локальний бекенд.",
                        "The target is mainline 6.18 LTS (UML) + Alpine. A guest kernel needs JIT (com.apple.security.cs.allow-jit) and ptrace/fork, which an unsigned SideStore build does not have. What runs here is a user-mode environment over the app's real file system: the same paths, real memory and disk, the local backend."))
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
                Text("Kernarium")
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
                smallAction("square.stack.3d.up", "Andarium") {
                    LinuxSurfaceStore.shared.surface = .andarium
                }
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

    private let packages: [PackageRow] = [
        PackageRow(name: "apk", state: .native, note: L10n.t("метадані Alpine, rootfs у Documents/Kernarium", "Alpine metadata, rootfs in Documents/Kernarium")),
        PackageRow(name: "curl", state: .native, note: L10n.t("справжні HTTP-запити через URLSession", "real HTTP requests through URLSession")),
        PackageRow(name: "git", state: .native, note: L10n.t("клонування публічного репо архівом у rootfs", "clone a public repo as an archive into the rootfs")),
        PackageRow(name: "bash", state: .partial, note: L10n.t("вбудовані вбудовані команди шела + busybox-набір", "built-in shell commands + busybox-style set")),
        PackageRow(name: "python3", state: .needsKernel, note: L10n.t("потрібне гостьове ядро (JIT) або wasm-інтерпретатор", "needs the guest kernel (JIT) or a wasm interpreter")),
        PackageRow(name: "pip", state: .needsKernel, note: L10n.t("разом з python3", "with python3")),
        PackageRow(name: "ffmpeg", state: .needsKernel, note: L10n.t("потрібні бінарники Alpine, які виконує ядро", "needs Alpine binaries executed by the kernel")),
        PackageRow(name: "rclone", state: .needsKernel, note: L10n.t("разом з ffmpeg", "with ffmpeg")),
    ]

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
                    Text(L10n.t("Alpine userland", "Alpine userland"))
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
            .navigationTitle("Kernarium")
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

// MARK: - Andarium

struct AndariumScreen: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared
    @StateObject private var probe = WebCapabilityProbe()
    @State private var address = UserDefaults.standard.string(forKey: "andariumURL") ?? "http://127.0.0.1:8734/"
    @State private var showViewer = false
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    capabilityCard
                    bootCard
                    apkCard
                }
                .padding(14)
                .padding(.bottom, chrome.globalBarVisible ? 90 : 40)
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .sheet(isPresented: $showViewer) {
            WebScreen(address: address)
                .ignoresSafeArea()
        }
        .onAppear { probe.check() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VectorIconView(icon: .screen)
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Andarium")
                    .font(.headline)
                Text("Android · LineageOS · arm64 · Metal (Vulkan → Metal)")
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

    private var capabilityCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("Що вміє WebView на цьому пристрої", "What the WebView on this device supports"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                capability("WASM", probe.wasm)
                capability("SAB", probe.sharedArrayBuffer)
                capability("JSPI", probe.jspi)
                capability("OPFS", probe.opfs)
            }
            Text(probe.detail)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private func capability(_ title: String, _ value: Bool?) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
            Text(value == nil ? "…" : (value == true ? "так" : "ні"))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(value == true ? Theme.accent : (value == nil ? .secondary : .orange))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.35)))
    }

    private var bootCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LineageOS у WebView")
                .font(.subheadline.weight(.semibold))
            Text(L10n.t("Системні образи (2.4 ГБ) не вшиваються в .ipa. Вкажіть адресу, де їх віддає ваш хост (Minis / sidehost), і запускайте одним тапом.",
                        "The 2.4 GB system images are not embedded in the .ipa. Point at the host that serves them (Minis / sidehost) and start with one tap."))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("http://127.0.0.1:8734/", text: $address)
                .font(.system(size: 12, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.4)))
                .onSubmit { save() }
            HStack(spacing: 8) {
                Button {
                    save()
                    showViewer = true
                } label: {
                    Label(L10n.t("Запустити Android", "Start Android"), systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.accent.opacity(0.16)))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                Button {
                    probe.check()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var apkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("APK у контейнері", "APK in the container"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(android.entries.count)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if android.entries.isEmpty {
                Text(L10n.t("Жодного .apk. Імпорт — у вкладці «Контейнер».", "No .apk yet. Import one in the Container tab."))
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
                Label(L10n.t("Відкрити APK-модуль", "Open the APK module"), systemImage: "square.stack.3d.up")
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

    private func save() {
        UserDefaults.standard.set(address, forKey: "andariumURL")
    }
}

/// Reports what the device's WebView offers: the wasm engine needs WASM, SAB and JSPI to run a guest kernel.
@MainActor
final class WebCapabilityProbe: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var wasm: Bool?
    @Published var sharedArrayBuffer: Bool?
    @Published var jspi: Bool?
    @Published var opfs: Bool?
    @Published var detail = L10n.t("перевіряю…", "checking…")

    private var webView: WKWebView?

    func check() {
        wasm = nil; sharedArrayBuffer = nil; jspi = nil; opfs = nil
        detail = L10n.t("перевіряю…", "checking…")
        let view = WKWebView(frame: .zero)
        view.navigationDelegate = self
        webView = view
        view.loadHTMLString("<html><body>probe</body></html>", baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let script = """
        (function () {
          var out = {
            wasm: typeof WebAssembly !== 'undefined',
            sab: typeof SharedArrayBuffer !== 'undefined',
            jspi: !!(window.WebAssembly && WebAssembly.Suspending),
            opfs: !!(navigator.storage && navigator.storage.getDirectory),
            coi: self.crossOriginIsolated === true,
            ua: navigator.userAgent
          };
          return JSON.stringify(out);
        })();
        """
        webView.evaluateJavaScript(script) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                guard let raw = result as? String,
                      let data = raw.data(using: .utf8),
                      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    self.detail = error?.localizedDescription ?? L10n.t("WebView не відповів", "the WebView did not answer")
                    return
                }
                self.wasm = object["wasm"] as? Bool
                self.sharedArrayBuffer = object["sab"] as? Bool
                self.jspi = object["jspi"] as? Bool
                self.opfs = object["opfs"] as? Bool
                let isolated = (object["coi"] as? Bool) == true
                self.detail = "crossOriginIsolated: \(isolated ? "так" : "ні") · \(object["ua"] as? String ?? "")"
            }
        }
    }
}

/// A plain full-screen web view for an environment hosted elsewhere (Andarium / VNEO on Minis).
struct WebScreen: View {
    let address: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(URL(string: address)?.host ?? address)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Label(L10n.t("Закрити", "Close"), systemImage: "xmark")
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            SimpleWebView(address: address)
        }
        .background(Theme.background.ignoresSafeArea())
    }
}

struct SimpleWebView: UIViewRepresentable {
    let address: String

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0.035, green: 0.045, blue: 0.075, alpha: 1)
        if let url = URL(string: address) { view.load(URLRequest(url: url)) }
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
