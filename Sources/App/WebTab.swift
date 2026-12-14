import SwiftUI
import UIKit
import WebKit

/// One WKWebView plus the navigation state the toolbar shows. The first thing it shows is always the interface
/// bundled in the app; a live server replaces it only after it has answered.
@MainActor
final class WebController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    let bridge = SideBotWebBridge()
    weak var model: SideBotModel?
    private var observations: [NSKeyValueObservation] = []
    private var probedThisLaunch = false
    /// Set while the top document came from the configured server, so a failed load can fall back to the bundle.
    private var showingServer = false
    /// Loopback retries after a failed provisional load, so a listener that is a moment late is not read as down.
    private var localRetries = 0

    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var title = ""
    @Published var currentURL = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var showingOffline = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        // JS bridge: window.webkit.messageHandlers.sidebot + window.sidebotReceive(state).
        configuration.userContentController.addUserScript(
            WKUserScript(source: SideBotBridgeScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(bridge, name: SideBotWebBridge.handlerName)
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.024, green: 0.031, blue: 0.075, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        observations = [
            webView.observe(\.estimatedProgress) { [weak self] view, _ in
                Task { @MainActor in self?.progress = view.estimatedProgress }
            },
            webView.observe(\.isLoading) { [weak self] view, _ in
                Task { @MainActor in self?.isLoading = view.isLoading }
            },
            webView.observe(\.title) { [weak self] view, _ in
                Task { @MainActor in self?.title = view.title ?? "" }
            },
            webView.observe(\.url) { [weak self] view, _ in
                Task { @MainActor in self?.currentURL = view.url?.absoluteString ?? "" }
            },
            webView.observe(\.canGoBack) { [weak self] view, _ in
                Task { @MainActor in self?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward) { [weak self] view, _ in
                Task { @MainActor in self?.canGoForward = view.canGoForward }
            },
        ]
    }

    // MARK: Loading

    /// The embedded UI: no server, no network, no black screen.
    func loadOffline() {
        guard let index = OfflineWebUI.indexURL else { return }
        showingServer = false
        showingOffline = true
        model?.serverMode = "offline"
        let directory = index.deletingLastPathComponent()
        webView.loadFileURL(index, allowingReadAccessTo: directory)
    }

    @discardableResult
    func load(_ address: String, asServer: Bool = true) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let url = URL(string: normalized) else { return false }
        showingServer = asServer
        showingOffline = false
        webView.load(URLRequest(url: url))
        return true
    }

    /// Called by the page's «Підключити сервер» and by the address bar: ask, then open or stay offline.
    func connect(to raw: String, model: SideBotModel) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        model.saveServerURL(normalized)
        model.serverMode = "checking"
        Task {
            let alive = await ServerProbe.check(normalized, timeout: 2.0)
            if alive {
                model.serverMode = "server"
                self.load(normalized)
            } else {
                model.serverMode = "offline"
                self.bridge.event(model, ["event": "server", "alive": false, "url": normalized])
                if !self.showingOffline { self.loadOffline() }
            }
        }
    }

    /// Loads the bundled UI immediately, then quietly asks the saved server whether it is up.
    func start(model: SideBotModel) {
        self.model = model
        bridge.model = model
        bridge.web = self
        guard webView.url == nil else { return }
        // The real sidebot.html is served by the app's own backend, so its absolute icon and config paths
        // resolve. The listener is brought up before this load and the load waits for it to accept connections:
        // that wait is what stops the live test's `file://` fallback.
        KernariumRuntime.shared.autoStart()
        if KernariumRuntime.shared.botRunning {
            model.serverMode = "local"
            showingServer = true
            showingOffline = false
            loadLocal(model: model, attempt: 0)
            return
        }
        if OfflineWebUI.indexURL != nil {
            loadOffline()
        } else {
            // The bundle is the point of this screen; if it were ever missing, fall back to the server.
            model.serverMode = "checking"
            load(model.serverURL)
        }
        guard !probedThisLaunch else { return }
        probedThisLaunch = true
        let address = model.serverURL
        model.serverMode = "checking"
        Task {
            let alive = await ServerProbe.check(address, timeout: 1.6)
            if alive {
                model.serverMode = "server"
                self.load(address)
            } else {
                model.serverMode = "offline"
                self.bridge.event(model, ["event": "server", "alive": false, "url": address])
            }
        }
    }

    /// Waits for the loopback listener to be ready (up to ~2 s) and only then loads it. If it never becomes ready,
    /// the server is restarted once and the bundled interface is the honest fallback.
    private func loadLocal(model: SideBotModel, attempt: Int) {
        guard let local = URL(string: "http://127.0.0.1:\(LocalBotServer.defaultPort)/sidebot.html") else {
            loadOffline()
            return
        }
        if LocalBotServer.shared.ready {
            webView.load(URLRequest(url: local))
            return
        }
        if attempt == 8 {
            KernariumRuntime.shared.restartLocal()
        }
        if attempt >= 16 {
            model.serverMode = "offline"
            loadOffline()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.loadLocal(model: model, attempt: attempt + 1)
        }
    }

    func reload() {
        if webView.url == nil {
            loadOffline()
            return
        }
        webView.reload()
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func stop() { webView.stopLoading() }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        currentURL = webView.url?.absoluteString ?? ""
        if webView.url?.isFileURL == true {
            showingOffline = true
            model?.serverMode = "offline"
        }
        pushState()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard showingServer else { return }
        // The loopback listener can be up but not yet accepting for a moment after launch; a short retry beats
        // dropping to file:// while the server is alive.
        if let failing = (error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
           failing.contains("127.0.0.1:\(LocalBotServer.defaultPort)"),
           let retry = URL(string: failing),
           localRetries < 3 {
            localRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.webView.load(URLRequest(url: retry))
            }
            return
        }
        showingServer = false
        model?.serverMode = "offline"
        if let model {
            bridge.event(model, ["event": "server", "alive": false, "url": model.serverURL])
        }
        loadOffline()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
        if let scheme = url.scheme?.lowercased(), !["http", "https", "file", "about", "data", "blob"].contains(scheme) {
            // The page itself only ever posts these through the bridge; an in-page link to another app goes out.
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// Hands the current SideBot state to the page.
    func pushState() {
        guard let model else { return }
        bridge.pushState(model)
        webView.evaluateJavaScript("window.dispatchEvent(new Event('sidebot-host-ready'));")
    }
}

struct WebViewContainer: UIViewRepresentable {
    let controller: WebController

    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct WebTab: View {
    @EnvironmentObject private var model: SideBotModel
    @StateObject private var controller = WebController()
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            ZStack(alignment: .top) {
                WebViewContainer(controller: controller)
                if controller.isLoading {
                    ProgressView(value: controller.progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                }
                if controller.showingOffline {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Theme.accent)
                            .frame(width: 6, height: 6)
                        Text(model.serverMode == "local"
                             ? L10n.t("Локальний бот · 127.0.0.1:8080", "Local bot · 127.0.0.1:8080")
                             : L10n.t("Автономний інтерфейс", "Embedded interface"))
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Theme.background.opacity(0.85)))
                    .overlay(Capsule().stroke(Theme.stroke))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 6)
                    .allowsHitTesting(false)
                }
            }
            .padding(.bottom, chrome.globalBarVisible ? 74 : 34)
        }
        .ignoresSafeArea(.keyboard)
        .background(Theme.background.ignoresSafeArea())
        .onAppear {
            model.attach(web: controller)
            controller.start(model: model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sideBotServerChanged)) { _ in
            controller.connect(to: model.serverURL, model: model)
        }
        .onChange(of: model.certificateDays) { _, _ in controller.pushState() }
        .onChange(of: model.keeper.mode) { _, _ in controller.pushState() }
    }
}

extension Notification.Name {
    static let sideBotServerChanged = Notification.Name("SideBotServerChanged")
}

struct ServerSheet: View {
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""

    private let presets = ["http://127.0.0.1:8080", "http://localhost:8080", "http://10.7.0.1:8080"]

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.t("Адреса SideBot", "SideBot address")) {
                    TextField("http://127.0.0.1:8080", text: $value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())
                }
                Section(L10n.t("Швидкий вибір", "Presets")) {
                    ForEach(presets, id: \.self) { preset in
                        Button(preset) { value = preset }
                    }
                }
                Section {
                    Text(L10n.t("Адреса зберігається у налаштуваннях. Якщо сервер не відповідає, SideBot показує вшитий автономний інтерфейс — без чорного екрана й помилок з'єднання.",
                                "The address is saved. When the server does not answer, SideBot shows its embedded offline interface — no black screen, no connection errors."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(L10n.t("Сервер", "Server"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Зберегти", "Save")) {
                        model.saveServerURL(value)
                        dismiss()
                        NotificationCenter.default.post(name: .sideBotServerChanged, object: nil)
                    }
                }
            }
            .onAppear { value = model.serverURL }
        }
    }
}
