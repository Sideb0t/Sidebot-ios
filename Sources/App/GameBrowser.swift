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
final class GameWebController: ObservableObject {
    let webView: WKWebView
    @Published var progress: Double = 0
    @Published var loading = false
    @Published var title = ""

    private var observations: [NSKeyValueObservation] = []

    init() {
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
