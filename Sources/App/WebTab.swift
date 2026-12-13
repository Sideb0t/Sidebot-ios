import SwiftUI
import WebKit

/// One WKWebView plus the navigation state the toolbar shows.
@MainActor
final class WebController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    let bridge = SideBotWebBridge()
    weak var model: SideBotModel?
    private var observations: [NSKeyValueObservation] = []

    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var title = ""
    @Published var currentURL = ""
    @Published var canGoBack = false
    @Published var canGoForward = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // JS bridge: window.webkit.messageHandlers.sidebot + window.sidebotReceive(state).
        configuration.userContentController.addUserScript(
            WKUserScript(source: SideBotBridgeScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(bridge, name: SideBotWebBridge.handlerName)
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black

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

    func load(_ address: String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let url = URL(string: normalized) else { return }
        webView.load(URLRequest(url: url))
    }

    func reload() {
        if webView.url == nil {
            return
        }
        webView.reload()
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func stop() { webView.stopLoading() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        currentURL = webView.url?.absoluteString ?? ""
        pushState()
    }

    /// Hands the current SideBot state to the page.
    func pushState() {
        guard let json = model?.bridgeStateJSON() else { return }
        webView.evaluateJavaScript("window.sidebotReceive(\(json));")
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
    @State private var address = ""
    @State private var showServerSheet = false

    private var addressPlaceholder: String { model.serverURL }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                Theme.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    HStack {
                        LoopbackVPNButton()
                        Spacer()
                        if model.keeper.isEnabled {
                            Text(model.keeper.mode.shortTitle)
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    addressBar
                    ZStack(alignment: .top) {
                        WebViewContainer(controller: controller)
                        if controller.isLoading {
                            ProgressView(value: controller.progress)
                                .progressViewStyle(.linear)
                                .tint(Theme.accent)
                        }
                    }
                }
            }
            .navigationTitle(controller.title.isEmpty ? "SideBot" : controller.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!controller.canGoBack)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            controller.goForward()
                        } label: {
                            Image(systemName: "chevron.forward")
                        }
                        .disabled(!controller.canGoForward)
                        Button {
                            controller.reload()
                        } label: {
                            Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                        }
                        Button {
                            showServerSheet = true
                        } label: {
                            Image(systemName: "server.rack")
                        }
                    }
                }
            }
            .sheet(isPresented: $showServerSheet) {
                ServerSheet()
                    .environmentObject(model)
                    .presentationDetents([.medium])
            }
            .onAppear {
                address = model.serverURL
                controller.model = model
                controller.bridge.model = model
                if controller.webView.url == nil {
                    controller.load(model.serverURL)
                }
            }
            .onChange(of: model.certificateDays) { _, _ in controller.pushState() }
            .onChange(of: model.keeper.mode) { _, _ in controller.pushState() }
            .onChange(of: model.serverURL) { _, newValue in
                address = newValue
                controller.load(newValue)
            }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                TextField(addressPlaceholder, text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                    .submitLabel(.go)
                    .onSubmit { open(address) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.stroke))

            Button {
                open(address)
            } label: {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.background)
    }

    private func open(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.load(trimmed)
        model.saveServerURL(trimmed.contains("://") ? trimmed : "http://\(trimmed)")
    }
}

struct ServerSheet: View {
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""

    private let presets = ["http://127.0.0.1:8080", "http://localhost:8080"]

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
                    Text(L10n.t("Адреса зберігається у налаштуваннях і відкривається при старті. Локальний SideBot зазвичай слухає 127.0.0.1:8080, віддалений sidehost — свою адресу.",
                                "The address is saved and opened at launch. A local SideBot usually listens on 127.0.0.1:8080; a remote sidehost has its own address."))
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
                    }
                }
            }
            .onAppear { value = model.serverURL }
        }
    }
}
