import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Panels opened on top of the tabs (settings, the Android/APK screen, LocalDev, the server address).
/// The bottom bar is the five tabs themselves; nothing else competes with them.
enum SideBotSheet: String, Identifiable {
    case settings
    case android
    case localDev
    case server

    var id: String { rawValue }
}

/// Which chrome the bottom of the screen carries. The rule from the brief: exactly one panel at a time. The global
/// bar is up while the user is choosing a tab; picking one hides it so the section's own navigation (sidebot.html's
/// Новини / Джерела / Огляд / Мої додатки / Налаштування) is alone at the bottom; the compact handle brings the
/// global bar back.
@MainActor
final class TabChrome: ObservableObject {
    static let shared = TabChrome()
    @Published var globalBarVisible = true
    private init() {}
}

/// What the first tab shows. A re-tap on the active `SideBot` tab flips it to the project's `sidebyside.html`
/// and back, the same rule the fourth tab uses for Linux ↔ Andarium.
enum HomeSurface: String {
    case sidebot
    case sideBySide

    var title: String {
        switch self {
        case .sidebot: return "SideBot"
        case .sideBySide: return "Side by Side"
        }
    }

    var icon: VectorIcon {
        switch self {
        case .sidebot: return .bot
        case .sideBySide: return .layers
        }
    }

    var page: String {
        switch self {
        case .sidebot: return "sidebot.html"
        case .sideBySide: return "sidebyside.html"
        }
    }
}

@MainActor
final class HomeSurfaceStore: ObservableObject {
    static let shared = HomeSurfaceStore()
    @Published var surface: HomeSurface = .sidebot
    private init() {}

    func toggle() {
        surface = surface == .sidebot ? .sideBySide : .sidebot
    }
}

/// The whole screen: five native tabs, the dark-glass bar the mockup draws, and a panel layer on top.
struct SideBotRootView: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var chrome = TabChrome.shared
    @ObservedObject private var home = HomeSurfaceStore.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.background.ignoresSafeArea()

            // Every tab stays mounted: switching back must not reload the html interface or the container list.
            ZStack {
                WebTab()
                    .opacity(model.selectedTab == .sidebot && home.surface == .sidebot ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .sidebot && home.surface == .sidebot)
                ProjectPageTab(page: "sidebyside.html", fallbackTitle: "Side by Side")
                    .opacity(model.selectedTab == .sidebot && home.surface == .sideBySide ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .sidebot && home.surface == .sideBySide)
                ContainerTab()
                    .opacity(model.selectedTab == .container ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .container)
                AppStoreTab()
                    .opacity(model.selectedTab == .appStore ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .appStore)
                AutoclickerTab()
                    .opacity(model.selectedTab == .autoclicker ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .autoclicker)
                LinuxTab()
                    .opacity(model.selectedTab == .linux ? 1 : 0)
                    .allowsHitTesting(model.selectedTab == .linux)
            }

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if chrome.globalBarVisible {
                    SideBotTabBar(selected: model.selectedTab) { tab in
                        // Two tabs are switches: a tap on the active SideBot flips it to Side by Side, and a tap
                        // on the active Linux flips it to Andarium; the tab takes the name and icon of what is
                        // on screen.
                        if tab == .linux, model.selectedTab == .linux {
                            LinuxSurfaceStore.shared.toggle()
                        } else if tab == .sidebot, model.selectedTab == .sidebot {
                            HomeSurfaceStore.shared.toggle()
                        } else {
                            model.selectedTab = tab
                        }
                        // One panel at a time: choosing a tab folds the global bar away and leaves the section
                        // alone at the bottom.
                        withAnimation(.easeOut(duration: 0.2)) { chrome.globalBarVisible = false }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    CompactTabHandle(selected: model.selectedTab) {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                            chrome.globalBarVisible = true
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .sheet(item: $model.sheet) { sheet in
            sheetView(sheet)
                .environmentObject(model)
        }
        .fileImporter(isPresented: Binding(get: { model.picker != nil },
                                          set: { if !$0 { model.cancelPicker() } }),
                      allowedContentTypes: allowedTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { model.handlePickedFile(url) } else { model.cancelPicker() }
            case .failure(let error):
                model.cancelPicker()
                if (error as NSError).code != NSUserCancelledError {
                    model.errorMessage = error.localizedDescription
                }
            }
        }
        .fullScreenCover(item: $model.launchedApp) { app in
            GuestScreen(app: app, jit: model.launchedWithJIT)
                .environmentObject(model)
        }
        .fullScreenCover(item: $android.attempt) { entry in
            AndroidAttemptView(entry: entry)
        }
        .alert(L10n.t("Помилка", "Error"),
               isPresented: Binding(get: { model.errorMessage != nil },
                                    set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task {
            kernarium.bootIfNeeded()
        }
    }

    @ViewBuilder
    private func sheetView(_ sheet: SideBotSheet) -> some View {
        switch sheet {
        case .settings:
            SettingsTab()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .android:
            AndroidTab()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .localDev:
            LocalNetworkScreen()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .server:
            ServerSheet()
                .presentationDetents([.medium])
        }
    }

    private var allowedTypes: [UTType] {
        switch model.picker {
        case .ipa: return [UTType(filenameExtension: "ipa") ?? .data, .data]
        case .p12: return [UTType(filenameExtension: "p12") ?? .data, .data]
        case .pairing: return [UTType(filenameExtension: "mobiledevicepairing") ?? .data, .data]
        case .apk: return [UTType(filenameExtension: "apk") ?? .data, .data]
        case .none: return [.data]
        }
    }
}

/// The four bottom tabs, drawn like the mockup: dark glass, the active one cyan with its label under the icon
/// and a short glowing bar beneath it.
struct SideBotTabBar: View {
    let selected: SideBotTab
    let onTap: (SideBotTab) -> Void
    @ObservedObject private var surface = LinuxSurfaceStore.shared
    @ObservedObject private var home = HomeSurfaceStore.shared

    private struct Item {
        let tab: SideBotTab
        let title: String
        let icon: VectorIcon
    }

    private var items: [Item] {
        [Item(tab: .sidebot, title: home.surface.title, icon: home.surface.icon),
         Item(tab: .container, title: L10n.t("Контейнер", "Container"), icon: .box),
         Item(tab: .appStore, title: "App Store", icon: .bag),
         Item(tab: .autoclicker, title: L10n.t("Автоклікер", "Autoclicker"), icon: .cursor),
         Item(tab: .linux, title: surface.surface.title, icon: surface.surface.icon)]
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.tab.rawValue) { item in
                let active = item.tab == selected
                Button {
                    onTap(item.tab)
                } label: {
                    VStack(spacing: 4) {
                        VectorIconView(icon: item.icon)
                            .frame(width: 22, height: 22)
                        Text(item.title)
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        RoundedRectangle(cornerRadius: 1.5)
                            .frame(width: active ? 28 : 0, height: 3)
                            .foregroundStyle(Theme.accent)
                            .shadow(color: Theme.accent.opacity(active ? 0.85 : 0), radius: 6)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(active ? Theme.accent : Color.white.opacity(0.5))
                    .background(
                        RoundedRectangle(cornerRadius: 16)
                            .fill(active ? Theme.accent.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 7)
        .padding(.bottom, 3)
        .background(
            RoundedRectangle(cornerRadius: 26)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.08)))
                .shadow(color: .black.opacity(0.5), radius: 18, y: -4)
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }
}

/// The compact handle that replaces the global bar while a section is open: a small pill with the section's icon
/// and a chevron. One tap returns to the global `SideBot | Контейнер | App Store | Автоклікер | Linux` bar.
struct CompactTabHandle: View {
    let selected: SideBotTab
    let onTap: () -> Void
    @ObservedObject private var surface = LinuxSurfaceStore.shared
    @ObservedObject private var home = HomeSurfaceStore.shared

    private var title: String {
        switch selected {
        case .sidebot: return home.surface.title
        case .container: return L10n.t("Контейнер", "Container")
        case .appStore: return "App Store"
        case .autoclicker: return L10n.t("Автоклікер", "Autoclicker")
        case .linux: return surface.surface.title
        case .android: return "Android"
        case .settings: return L10n.t("Налаштування", "Settings")
        }
    }

    private var icon: VectorIcon {
        switch selected {
        case .sidebot: return home.surface.icon
        case .container: return .box
        case .appStore: return .bag
        case .autoclicker: return .cursor
        case .linux: return surface.surface.icon
        case .android, .settings: return .gear
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                VectorIconView(icon: icon)
                    .frame(width: 15, height: 15)
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .bold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Theme.accent.opacity(0.35)))
            .foregroundStyle(Theme.accent)
            .shadow(color: .black.opacity(0.45), radius: 10, y: -2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.t("Показати меню розділів", "Show the section menu"))
    }
}

/// The strip above every tab: environment pills on the left, the wordmark on the right.
struct AppHeader: View {
    // Read the model directly: the header is used inside panels and sheets as well as the five tabs, and it must
    // never depend on an environment object being present to draw.
    @ObservedObject private var model = SideBotModel.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared

    var body: some View {
        HStack(spacing: 7) {
            Button {
                model.selectedTab = .linux
            } label: {
                pill("Linux \(kernarium.memoryLabel)", tint: Theme.accent)
            }
            .buttonStyle(.plain)

            Button {
                if model.keeper.isEnabled { model.setKeepAlive(.off) } else { model.setKeepAlive(.both) }
            } label: {
                pill(L10n.t("Фон", "Back") + " \(model.keeper.isEnabled ? "ON" : "OFF")",
                     tint: model.keeper.isEnabled ? Theme.accent : Color.white.opacity(0.5))
            }
            .buttonStyle(.plain)

            Button {
                model.sheet = .android
            } label: {
                pill("JIT", tint: Color.white.opacity(0.6))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                VectorIconView(icon: .logo)
                    .frame(width: 22, height: 22)
                    .foregroundStyle(Theme.accent)
                Text("SIDEBOT")
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .kerning(1.2)
                    .foregroundStyle(.white)
            }

            // One tap to the native settings from every tab: background, notifications, .p12, LocalDev/Bonjour.
            Button {
                model.sheet = .settings
            } label: {
                VectorIconView(icon: .gear)
                    .frame(width: 20, height: 20)
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(6)
                    .background(Circle().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("Налаштування", "Settings"))
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .background(Theme.background)
    }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(tint.opacity(0.12)))
            .overlay(Capsule().stroke(tint.opacity(0.3)))
            .foregroundStyle(tint)
    }
}
