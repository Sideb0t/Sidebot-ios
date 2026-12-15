import SwiftUI
import UIKit

/// A guest running in a window over SideBot instead of taking the whole screen: the dock's floating app.
struct FloatingGuest: Identifiable, Equatable {
    let app: GuestApp
    let jit: Bool
    var id: String { app.bundleID }
}

/// The floating window, the quick switcher and the back button. One guest at a time — the embedded runtime runs a
/// guest in its own extension process, so a second simultaneous window would need a second process, which an
/// unsigned build cannot ask for. The window can be dragged, resized between two presets, and carries a Back button
/// that returns to SideBot.
@MainActor
final class MultitaskStore: ObservableObject {
    static let shared = MultitaskStore()

    @Published var floating: FloatingGuest?
    @Published var showSwitcher = false
    @Published var recent: [GuestApp] = []
    @Published var windowSize = CGSize(width: 330, height: 600)
    @Published var windowOffset = CGSize(width: 0, height: 40)

    private init() {}

    func open(_ app: GuestApp, jit: Bool = false) {
        if let index = recent.firstIndex(where: { $0.bundleID == app.bundleID }) {
            recent.remove(at: index)
        }
        recent.insert(app, at: 0)
        if recent.count > 8 { recent.removeLast() }
        floating = FloatingGuest(app: app, jit: jit)
        showSwitcher = false
    }

    func close() {
        floating = nil
    }

    func toggleSwitcher() {
        showSwitcher.toggle()
    }
}

/// The floating window itself.
struct FloatingGuestWindow: View {
    let guest: FloatingGuest
    @ObservedObject private var store = MultitaskStore.shared
    @ObservedObject private var model = SideBotModel.shared
    @AppStorage("sidebot.floating.backButton") private var backButton = true
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { geometry in
            let width = min(store.windowSize.width, geometry.size.width - 16)
            let height = min(store.windowSize.height, geometry.size.height - 90)
            VStack(spacing: 0) {
                header
                GuestHostView(app: guest.app,
                              onStart: { pid in model.guestStarted(pid: pid) },
                              onError: { message in
                                  model.guestExited(error: message)
                                  store.close()
                              },
                              onExit: {
                                  model.guestExited()
                                  store.close()
                              })
                .background(Color.black)
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.accent.opacity(0.45)))
            .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
            .position(x: geometry.size.width / 2 + store.windowOffset.width,
                      y: geometry.size.height / 2 + store.windowOffset.height)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        store.windowOffset = CGSize(width: value.translation.width,
                                                    height: value.translation.height + 40)
                    }
            )
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.accent)
            Text(guest.app.displayName)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
            if guest.jit {
                Text("JIT")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.25)))
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button {
                store.windowSize = store.windowSize.height > 500
                    ? CGSize(width: 320, height: 380)
                    : CGSize(width: 340, height: 640)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.plain)
            Button {
                store.close()
                model.guestExited()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
    }
}

/// The floating Back button: one tap returns to SideBot, and a long press offers the switcher.
struct FloatingBackButton: View {
    @ObservedObject private var store = MultitaskStore.shared
    @ObservedObject private var model = SideBotModel.shared
    @AppStorage("sidebot.floating.backButton") private var enabled = true

    var body: some View {
        if enabled {
            VStack {
                HStack {
                    Button {
                        store.close()
                        model.guestExited()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                            Text("SideBot").font(.system(size: 10, weight: .bold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(.ultraThinMaterial))
                        .overlay(Capsule().stroke(Theme.accent.opacity(0.5)))
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.top, 8)
                .padding(.leading, 10)
                Spacer()
            }
        }
    }
}

/// The quick switcher: a double tap with two fingers anywhere brings it up.
struct GuestSwitcher: View {
    @ObservedObject private var store = MultitaskStore.shared
    @ObservedObject private var library = GuestLibraryPublisher.shared
    @EnvironmentObject private var model: SideBotModel

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { store.showSwitcher = false }
            VStack(spacing: 12) {
                HStack {
                    Text(L10n.t("Швидке перемикання", "Quick switcher"))
                        .font(.system(size: 13, weight: .bold))
                    Spacer()
                    Button { store.showSwitcher = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(library.apps) { app in
                            Button {
                                store.open(app)
                                Task { await model.launch(app, jit: false) }
                            } label: {
                                HStack(spacing: 10) {
                                    Group {
                                        if let icon = app.icon {
                                            Image(uiImage: icon).resizable().scaledToFill()
                                        } else {
                                            Image(systemName: "shippingbox")
                                        }
                                    }
                                    .frame(width: 34, height: 34)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(app.displayName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                        Text(app.bundleID).font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.up.forward.app").font(.system(size: 11))
                                        .foregroundStyle(Theme.accent)
                                }
                                .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
            .padding(16)
            .frame(maxWidth: 420)
            .background(RoundedRectangle(cornerRadius: 22).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Theme.stroke))
            .padding(24)
        }
    }
}

/// Installs the two-finger double tap on the key window once, without eating the app's own gestures.
struct QuickSwitcherGesture: ViewModifier {
    func body(content: Content) -> some View {
        content.onAppear {
            guard let window = QuickSwitcherGesture.keyWindow else { return }
            guard !(window.gestureRecognizers ?? []).contains(where: { $0.name == "sidebot.quickSwitcher" }) else { return }
            let recognizer = UITapGestureRecognizer(target: QuickTarget.shared,
                                                    action: #selector(QuickTarget.fire))
            recognizer.numberOfTouchesRequired = 2
            recognizer.numberOfTapsRequired = 2
            recognizer.cancelsTouchesInView = false
            recognizer.name = "sidebot.quickSwitcher"
            window.addGestureRecognizer(recognizer)
        }
    }

    static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
    }
}

private final class QuickTarget: NSObject {
    static let shared = QuickTarget()

    @objc func fire() {
        Task { @MainActor in
            MultitaskStore.shared.toggleSwitcher()
        }
    }
}

/// «Add to the Home Screen» for a guest app: a Web Clip profile that opens `sidebot://launch?guest=…` and carries
/// the app's own icon. Installing a profile is the one way an app without MDM can put a working icon on the home
/// screen; iOS shows its usual profile sheet, and the icon appears once it is installed.
enum WebClip {
    static func profile(for app: GuestApp, label: String? = nil) -> Data? {
        let icon = app.icon?.pngData() ?? Data()
        let title = label ?? app.displayName
        let identifier = "com.sidebot.webclip." + app.bundleID
        let payload: [String: Any] = [
            "PayloadType": "com.apple.webClip.managed",
            "PayloadIdentifier": identifier,
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "Label": title,
            "URL": "sidebot://launch?guest=\(app.bundleID)",
            "IsRemovable": true,
            "FullScreen": true,
            "Icon": icon,
        ]
        let profile: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadIdentifier": identifier + ".profile",
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "PayloadDisplayName": title,
            "PayloadOrganization": "SideBot",
            "PayloadDescription": L10n.t("Ярлик \(title) на домашньому екрані: відкриває додаток у SideBot.", "A \(title) shortcut on the Home Screen: opens the app inside SideBot.", ru: "Ярлык \(title) на домашнем экране: открывает приложение в SideBot.", de: "Verknüpfung \(title) auf dem Startbildschirm: Öffnet die Anwendung in SideBot."),
            "PayloadContent": [payload],
        ]
        return try? PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
    }

    /// Writes the profile and hands it to iOS, which shows its own install sheet.
    @MainActor
    @discardableResult
    static func install(for app: GuestApp) -> URL? {
        guard let data = profile(for: app) else { return nil }
        let directory = RuntimePaths.documents.appendingPathComponent("WebClips", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(app.bundleID).mobileconfig")
        guard (try? data.write(to: url)) != nil else { return nil }
        UIApplication.shared.open(url)
        return url
    }
}
