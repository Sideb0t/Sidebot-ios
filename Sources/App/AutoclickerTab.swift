import SwiftUI
import UIKit
import WebKit

/// A tab that is one of the project's own pages (`agent.html`, `appstore.html`), served by the app's local backend
/// when it is up so the page's `/miniapp-api` calls reach this device, and loaded from the bundle otherwise.
struct ProjectPageTab: View {
    let page: String
    let fallbackTitle: String
    @StateObject private var web = PageWebController()
    @State private var note: String?
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var chrome = TabChrome.shared
    @ObservedObject private var remote = RemotePairingStore.shared

    var body: some View {
        VStack(spacing: 0) {
            AppHeader()
            statusStrip
            ZStack(alignment: .top) {
                PageWebView(controller: web)
                if web.loading {
                    ProgressView(value: web.progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                }
            }
            .padding(.bottom, chrome.globalBarVisible ? 74 : 34)
        }
        .background(Theme.background.ignoresSafeArea())
        .onAppear {
            if web.webView.url == nil { load() }
        }
    }

    private var statusStrip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(kernarium.botRunning ? Theme.accent : Color.orange)
                    .frame(width: 7, height: 7)
                Text(kernarium.botRunning ? "\(page) · 127.0.0.1:\(kernarium.botPort)" : "\(page) · бандл")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer()
            // Side by Side and the Автоклікер's Пульт drive another iPhone from here: one tap picks it.
            RemoteDeviceChip { _ in load() }
            if let note {
                Text(note)
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button {
                load()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
        .background(Theme.background)
    }

    private func load() {
        // A selected remote device wins: the page then talks to that iPhone, not to this one.
        if let address = remote.controlURL(page: page), let url = URL(string: address) {
            note = remote.current?.name
            web.load(url)
            return
        }
        if kernarium.botRunning, let url = URL(string: "http://127.0.0.1:\(kernarium.botPort)/\(page)") {
            note = nil
            web.load(url)
            return
        }
        if let file = OfflineWebUI.page(page) {
            note = L10n.t("локальний файл", "local file")
            web.loadFile(file)
            return
        }
        note = L10n.t("\(page) не знайдено", "\(page) not found", ru: "\(page) не найдено", de: "\(page) nicht gefunden")
    }
}

/// The third tab: `agent.html` — the AI agent and the tap scenarios.
struct AutoclickerTab: View {
    var body: some View {
        ProjectPageTab(page: "agent.html", fallbackTitle: "AI Автоклікер")
    }
}

/// The App Store tab: `appstore.html` — search, download and the version history, the project's own page.
struct AppStoreTab: View {
    var body: some View {
        ProjectPageTab(page: "appstore.html", fallbackTitle: "App Store")
    }
}

/// A small web view controller for a bundled page.
@MainActor
final class PageWebController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var progress: Double = 0
    @Published var loading = false
    private var observations: [NSKeyValueObservation] = []

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.024, green: 0.031, blue: 0.075, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        observations = [
            webView.observe(\.estimatedProgress) { [weak self] view, _ in
                Task { @MainActor in self?.progress = view.estimatedProgress }
            },
            webView.observe(\.isLoading) { [weak self] view, _ in
                Task { @MainActor in self?.loading = view.isLoading }
            },
        ]
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    func loadFile(_ url: URL) {
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
}

struct PageWebView: UIViewRepresentable {
    let controller: PageWebController

    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// A bundled project page shown as a panel (kept for panels opened from the container tab).
struct BundledPageScreen: View {
    let page: String
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ProjectPageTab(page: page, fallbackTitle: title)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.t("Закрити", "Close")) { dismiss() }
                    }
                }
        }
    }
}
