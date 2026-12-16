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
    /// The interface language the injected script was built with.
    private var loadedLanguage = L10n.language.rawValue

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
        // The native tabs are the bottom bar: the page's own bottom navigation is replaced by a compact top row
        // (see `NativeChromeScript`), so the screen never carries two bars one above the other.
        configuration.userContentController.addUserScript(
            WKUserScript(source: NativeChromeScript.source(language: L10n.language.rawValue),
                         injectionTime: .atDocumentStart, forMainFrameOnly: true))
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
        applyNativeChrome()
    }

    /// One bar at a time. While the native tab bar is on screen, the page hides its own `nav.tabbar` and offers the
    /// same five sections in a compact row under the header (`#sbNativeSections`); when the bar folds away, the
    /// page's own bottom navigation is the only navigation again. The page's language follows the app's.
    func applyNativeChrome() {
        let chrome = TabChrome.shared
        let oneBar = chrome.globalBarVisible || chrome.pinned
        webView.evaluateJavaScript("window.__sbNativeChrome && window.__sbNativeChrome(\(oneBar), '\(L10n.language.rawValue)')")
        // The script is baked with the language of the moment it was injected; a later change of the app's language
        // reloads the page once, so the pinned script picks the new value up.
        if loadedLanguage != L10n.language.rawValue {
            loadedLanguage = L10n.language.rawValue
            webView.evaluateJavaScript("try{localStorage.setItem('sidebot_lang','\(L10n.language.rawValue)')}catch(e){}; location.reload();")
        }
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

/// Injected into `sidebot.html` when it runs inside SideBot.ipa.
///
/// The page was written for a browser tab and carries its own bottom navigation (`nav.tabbar`). The native app has
/// the same job in its own bottom bar, so with both up the screen carries two bars one above the other (IMG_3224).
/// The script hides the page's bar while the native one is on screen and puts the same five sections into a compact
/// row under the header, built from the page's own buttons so the icons, labels and translations stay the page's.
/// It also carries the app's interface language into the page, so a Russian app never shows a Ukrainian nav.
///
/// Nothing here exists outside the app: a browser or the Minis Web Clip gets the page exactly as written.
enum NativeChromeScript {
    /// The script, with the app's interface language baked in: the page reads `sidebot_lang` from its own
    /// `localStorage` while it starts, so writing it here (before any page script runs) is what makes the first
    /// paint come up in the app's language instead of the page's default.
    static func source(language: String) -> String {
        body.replacingOccurrences(of: "__SB_LANG__", with: language)
    }

    private static let body: String = #"""
(function () {
  window.__sbNativeHost = true;
  var APP_LANG = '__SB_LANG__';
  try { localStorage.setItem('sidebot_lang', APP_LANG); } catch (e) {}

  var CSS = [
    'html.sb-one-bar nav.tabbar{display:none!important}',
    'html.sb-one-bar #uiScaleInner{padding-bottom:calc(14px + env(safe-area-inset-bottom))!important}',
    '#sbNativeSections{display:none;gap:6px;overflow-x:auto;-webkit-overflow-scrolling:touch;padding:2px 1px 10px;margin:0;scrollbar-width:none}',
    'html.sb-one-bar #sbNativeSections{display:flex}',
    '#sbNativeSections::-webkit-scrollbar{display:none}',
    '#sbNativeSections button{flex:0 0 auto;display:inline-flex;align-items:center;gap:7px;min-height:38px;padding:0 13px;border-radius:999px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.12);color:#cbd5e1;font-size:12.5px;font-weight:700;white-space:nowrap;cursor:pointer}',
    '#sbNativeSections button.on{background:linear-gradient(180deg,rgba(59,130,246,.95),rgba(37,99,235,.95));border-color:rgba(147,197,253,.5);color:#fff;box-shadow:0 6px 16px rgba(37,99,235,.32)}',
    '#sbNativeSections button .ic{display:flex;align-items:center;justify-content:center;width:18px;height:18px;flex:0 0 18px}',
    '#sbNativeSections button .ic svg{width:16px;height:16px;display:block}'
  ].join('\n');

  function ensureStyle() {
    if (document.getElementById('sbNativeChromeStyle')) return;
    var style = document.createElement('style');
    style.id = 'sbNativeChromeStyle';
    style.textContent = CSS;
    (document.head || document.documentElement).appendChild(style);
  }

  function nav() { return document.querySelector('nav.tabbar'); }

  function currentTab() {
    var active = document.querySelector('nav.tabbar button[data-tab].active');
    return (active && active.getAttribute('data-tab')) || window._curTab || 'apps';
  }

  function sync() {
    var row = document.getElementById('sbNativeSections');
    if (!row) return;
    var now = currentTab();
    Array.prototype.forEach.call(row.querySelectorAll('button[data-tab]'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-tab') === now);
    });
  }

  /* The page's navigation lives inside its own closure, so `showTab` is not on `window`: the row clicks the page's
     real button, which runs exactly the handler the page wired for itself. */
  function build() {
    var row = document.getElementById('sbNativeSections');
    var bar = nav();
    if (!row || !bar) return;
    if (row.getAttribute('data-built') === '1' && row.querySelectorAll('button[data-tab]').length) { sync(); return; }
    row.innerHTML = '';
    Array.prototype.forEach.call(bar.querySelectorAll('button[data-tab]'), function (src) {
      var b = document.createElement('button');
      b.type = 'button';
      b.setAttribute('role', 'tab');
      b.setAttribute('data-tab', src.getAttribute('data-tab'));
      b.innerHTML = src.innerHTML;
      // A section the page hides through its own tab settings stays hidden in this row too.
      try { if (getComputedStyle(src).display === 'none') b.style.display = 'none'; } catch (e) {}
      b.addEventListener('click', function () {
        var original = document.querySelector('nav.tabbar button[data-tab="' + b.getAttribute('data-tab') + '"]');
        if (original) original.click();
        sync();
      });
      row.appendChild(b);
    });
    row.setAttribute('data-built', '1');
    sync();
  }

  function mount() {
    if (document.getElementById('sbNativeSections')) return;
    var host = document.getElementById('uiScaleInner') || document.querySelector('.wrap') || document.body;
    if (!host) return;
    var row = document.createElement('div');
    row.id = 'sbNativeSections';
    row.setAttribute('role', 'tablist');
    host.insertBefore(row, host.firstChild);
    build();
  }

  function pageLanguage() {
    var declared = (document.documentElement.getAttribute('lang') || '').toLowerCase();
    if (declared) return declared.slice(0, 2);
    var selected = document.querySelector('#langRow .chip.sel');
    return selected ? (selected.getAttribute('data-l') || '') : '';
  }

  /* The page's own language row is the switch the page listens to: one click re-renders every string through its
     `setLang`, which also persists the choice and (with the local bot up) tells the native side. */
  function applyLanguage(tag) {
    if (!tag || pageLanguage() === tag) return;
    var chip = document.querySelector('#langRow .chip[data-l="' + tag + '"]');
    if (chip) { try { chip.click(); } catch (e) {} }
  }

  window.__sbNativeChrome = function (oneBar, language) {
    ensureStyle();
    var root = document.documentElement;
    if (oneBar) {
      root.classList.add('sb-one-bar');
      if (document.body) mount(); else document.addEventListener('DOMContentLoaded', mount, { once: true });
    } else {
      root.classList.remove('sb-one-bar');
    }
    if (language) applyLanguage(language);
    sync();
  };

  document.addEventListener('DOMContentLoaded', function () {
    if (document.documentElement.classList.contains('sb-one-bar')) build();
    sync();
  }, { once: true });
})();
"""#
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
        .onChange(of: chrome.globalBarVisible) { _, _ in controller.applyNativeChrome() }
        .onChange(of: chrome.pinned) { _, _ in controller.applyNativeChrome() }
        .onReceive(NotificationCenter.default.publisher(for: .sideBotLanguageChanged)) { _ in
            controller.applyNativeChrome()
        }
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
