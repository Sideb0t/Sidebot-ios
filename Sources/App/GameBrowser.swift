import SwiftUI
import UIKit
import WebKit

/// The full-screen game browser behind «Ігри в браузері»: no address bar, no tab strip, the whole screen for the
/// page, the app's Game Mode plist keys already asking iOS for the performance profile, and one tap out to Reynard
/// when that browser is installed.
struct GameBrowser: View {
    let startURL: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var web = GameWebController()
    @State private var hudVisible = true
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @AppStorage("sidebot.gamepad.layout") private var layoutRaw = GamepadLayout.off.rawValue
    @AppStorage("sidebot.gameBrowser.desktopUA") private var desktopUA = false
    @AppStorage("sidebot.gameBrowser.orientation") private var orientationRaw = GameOrientation.auto.rawValue
    @AppStorage("sidebot.gameBrowser.noAds") private var noAds = false
    @StateObject private var input = GameInputHub.shared
    @State private var showCheat = false
    @State private var cheatText = ""
    @State private var cheatPresets: [String] = (UserDefaults.standard.stringArray(forKey: "sidebot.cheats") ?? [])

    private struct QuickLink: Identifiable {
        let name: String
        let url: String
        var id: String { url }
    }

    private let quickLinks: [QuickLink] = [
    ]

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            GameWebView(controller: web)
                .ignoresSafeArea()
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { hudVisible.toggle() } }

            if web.loading {
                ProgressView(value: web.progress)
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                    .padding(.top, 2)
            }

            if hudVisible {
                hud
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onAppear {
            if address.isEmpty { address = startURL.absoluteString }
            web.load(startURL)
            web.applyDesktopUserAgent(desktopUA)
            applyLayout()
            input.web = web
            input.startController()
            GameOrientationLock.apply(GameOrientation(rawValue: orientationRaw) ?? .auto)
            if noAds { applyNoAds(true) }
        }
        .onDisappear {
            input.stopController()
            input.stopGyroscope()
            input.web = nil
            GameOrientationLock.apply(.auto)
        }
        .onChange(of: layoutRaw) { _, _ in applyLayout() }
        .onChange(of: orientationRaw) { _, newValue in
            GameOrientationLock.apply(GameOrientation(rawValue: newValue) ?? .auto)
        }
        .onChange(of: noAds) { _, newValue in applyNoAds(newValue) }
        .onChange(of: desktopUA) { _, newValue in
            web.applyDesktopUserAgent(newValue)
            web.reload()
        }
        .sheet(isPresented: $showCheat) {
            cheatSheet
                .presentationDetents([.height(260)])
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    private var hud: some View {
        VStack(spacing: 6) {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .padding(8)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)

            Text(web.title.isEmpty ? " \(startURL.host ?? "")" : web.title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(.white.opacity(0.85))

            Spacer()

            Button {
                web.reload()
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold))
                    .padding(8)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(GamepadLayout.allCases) { layout in
                    Button {
                        layoutRaw = layout.rawValue
                    } label: {
                        Label(layout.title, systemImage: layoutRaw == layout.rawValue ? "checkmark" : "gamecontroller")
                    }
                }
                Divider()
                Toggle(isOn: $desktopUA) {
                    Label(L10n.t("Desktop UA", "Desktop UA", ru: "Desktop UA", de: "Desktop UA"), systemImage: "desktopcomputer")
                }
                Button {
                    showCheat = true
                } label: {
                    Label(L10n.t("Чіт-код", "Cheat code", ru: "Чит-код", de: "Cheat-Code"), systemImage: "keyboard")
                }
                Divider()
                // Bluetooth controller: the buttons arrive as the keys the page already listens for.
                if let name = input.controllerName {
                    Label(L10n.t("Контролер: \(name)", "Controller: \(name)", ru: "Контроллер: \(name)", de: "Controller: \(name)"),
                          systemImage: "gamecontroller.fill")
                } else {
                    Label(L10n.t("Контролер не підключений", "No controller connected", ru: "Контроллер не подключён", de: "Kein Controller"),
                          systemImage: "gamecontroller")
                }
                Button {
                    input.toggleGyroscope()
                } label: {
                    Label(input.gyroscopeOn
                          ? L10n.t("Гіроскоп як миша: ON", "Gyro as mouse: ON", ru: "Гироскоп как мышь: ON", de: "Gyro als Maus: ON")
                          : L10n.t("Гіроскоп як миша", "Gyro as mouse", ru: "Гироскоп как мышь", de: "Gyro als Maus"),
                          systemImage: input.gyroscopeOn ? "gyroscope" : "location.circle")
                }
                Menu {
                    ForEach(GameOrientation.allCases) { orientation in
                        Button {
                            orientationRaw = orientation.rawValue
                        } label: {
                            Label(orientation.title, systemImage: orientationRaw == orientation.rawValue ? "checkmark" : "rectangle.on.rectangle")
                        }
                    }
                } label: {
                    Label(L10n.t("Поворот екрана", "Screen orientation", ru: "Поворот экрана", de: "Bildschirmausrichtung"),
                          systemImage: "rotate.right")
                }
                Toggle(isOn: $noAds) {
                    Label(L10n.t("Тільки гра (без реклами)", "Game only (no ads)", ru: "Только игра (без рекламы)", de: "Nur Spiel (keine Werbung)"),
                          systemImage: "shield.lefthalf.filled")
                }
                ForEach(quickLinks) { link in
                    Button(link.name) {
                        if let url = URL(string: link.url) { web.load(url) }
                    }
                }
                if Reynard.isInstalled {
                    Button {
                        Reynard.open(startURL)
                    } label: {
                        Label(L10n.t("Відкрити в ігровому браузері", "Open in the game browser"), systemImage: "arrow.up.forward.app")
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold))
                    .padding(8)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
        }

        // Any address, not only the preset tiles: type a site and press Go.
        HStack(spacing: 6) {
            TextField("https://", text: $address)
                .focused($addressFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.12)))
                .onSubmit { openAddress() }
            Button {
                openAddress()
            } label: {
                Text("Go")
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.35)))
            }
            .buttonStyle(.plain)
        }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private func applyLayout() {
        let layout = GamepadLayout(rawValue: layoutRaw) ?? .off
        guard layout != .off else {
            // .off has to take the pad away, not run an empty script: the old overlay stayed on the page.
            web.overlayJS = ""
            web.run(GameOverlay.removeJS)
            return
        }
        web.overlayJS = GameOverlay.javascript(layout: layout)
        web.run(web.overlayJS)
    }

    /// Ad and pop-up hosts are blocked by a content rule list and the ad boxes are hidden; the largest canvas or
    /// iframe is then stretched over the screen, so what is left is the game.
    private func applyNoAds(_ enabled: Bool) {
        guard enabled else {
            web.run(GameInputJS.restorePage)
            return
        }
        Task { @MainActor in
            if let list = await GameAdFilter.ruleList(), !web.contentRulesAdded {
                web.webView.configuration.userContentController.add(list)
                web.contentRulesAdded = true
            }
            web.reload()
            web.run(GameInputJS.focusGame)
        }
    }

    private var cheatSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextField(L10n.t("Текст чіт-коду", "Cheat code text", ru: "Текст чит-кода", de: "Cheat-Code-Text"),
                          text: $cheatText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                HStack {
                    Button(L10n.t("Ввести", "Send", ru: "Ввести", de: "Senden")) {
                        let text = cheatText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        if !cheatPresets.contains(text) {
                            cheatPresets.insert(text, at: 0)
                            UserDefaults.standard.set(Array(cheatPresets.prefix(12)), forKey: "sidebot.cheats")
                        }
                        web.run(GameOverlay.cheatJS(text))
                        showCheat = false
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                    Button(L10n.t("Закрити", "Close", ru: "Закрыть", de: "Schließen")) { showCheat = false }
                }
                if !cheatPresets.isEmpty {
                    Text(L10n.t("Збережені", "Saved", ru: "Сохранённые", de: "Gespeichert"))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(cheatPresets, id: \.self) { preset in
                        Button {
                            cheatText = preset
                            web.run(GameOverlay.cheatJS(preset))
                            showCheat = false
                        } label: {
                            Text(preset).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer()
            }
            .padding(16)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(L10n.t("Чіт-код", "Cheat code", ru: "Чит-код", de: "Cheat-Code"))
        }
    }

    private func openAddress() {
        var raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return }
        if !raw.lowercased().hasPrefix("http://") && !raw.lowercased().hasPrefix("https://") {
            raw = "https://" + raw
        }
        guard let url = URL(string: raw) else { return }
        address = url.absoluteString
        web.load(url)
        addressFocused = false
    }
}

/// Reynard, the project's game browser, is a separate app: the hand-over is a URL, and the button only shows when
/// the app is installed.
enum Reynard {
    static var isInstalled: Bool {
        guard let url = URL(string: "reynard://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    static func open(_ url: URL) {
        var components = URLComponents()
        components.scheme = "reynard"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        if let target = components.url {
            UIApplication.shared.open(target)
        }
    }
}

@MainActor
final class GameWebController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    /// Re-injected after every navigation: a new document loses the overlay otherwise.
    var overlayJS: String = ""
    @Published var progress: Double = 0
    @Published var loading = false
    @Published var title = ""
    /// Whether the ad content rule list is already installed (adding it twice would stack it).
    var contentRulesAdded = false

    private var observations: [NSKeyValueObservation] = []

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.websiteDataStore = .default()
        let pool = WKProcessPool()
        configuration.processPool = pool
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        super.init()
        webView.navigationDelegate = self
        observations = [
            webView.observe(\.estimatedProgress) { [weak self] view, _ in
                Task { @MainActor in self?.progress = view.estimatedProgress }
            },
            webView.observe(\.isLoading) { [weak self] view, _ in
                Task { @MainActor in self?.loading = view.isLoading }
            },
            webView.observe(\.title) { [weak self] view, _ in
                Task { @MainActor in self?.title = view.title ?? "" }
            },
        ]
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            // A new document loses the pad: inject the layout in force now, or take away a pad left by the
            // previous page when the layout is off.
            self.run(self.overlayJS.isEmpty ? GameOverlay.removeJS : self.overlayJS)
        }
    }

    func run(_ javascript: String) {
        webView.evaluateJavaScript(javascript, completionHandler: nil)
    }

    func applyDesktopUserAgent(_ desktop: Bool) {
        webView.customUserAgent = desktop ? GameOverlay.desktopUserAgent : nil
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    func reload() {
        if webView.url == nil { return }
        webView.reload()
    }
}

struct GameWebView: UIViewRepresentable {
    let controller: GameWebController
    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// Which game page the browser opens: a page the SideBot UI names, or the project's own start page.
enum GameBrowserTarget {
    static var defaultURL: URL {
        if let raw = UserDefaults.standard.string(forKey: "sidebot.gameBrowser.url"),
           let url = URL(string: raw) {
            return url
        }
        return URL(string: "https://www.crazygames.com")!
    }
}
