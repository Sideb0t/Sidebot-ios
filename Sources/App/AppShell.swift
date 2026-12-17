import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Panels opened on top of the tabs (settings, the Android/APK screen, LocalDev, the server address).
/// The bottom bar is the tabs themselves; nothing else competes with them.
enum SideBotSheet: String, Identifiable {
    case settings
    case android
    case localDev
    case server

    var id: String { rawValue }
}

/// What the first tab shows. A re-tap on the active `SideBot` tab flips it to the project's `sidebyside.html`
/// and back, the same rule the fourth tab uses for Linux ↔ Android.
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

/// What a second tap on an already-selected tab does. `none` leaves the tab alone.
enum PanelPairAction: String, CaseIterable, Identifiable {
    case none
    case sideBySide
    case roms
    case andarium

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return L10n.t("Нічого", "Nothing")
        case .sideBySide: return "Side by Side"
        case .roms: return L10n.t("ROM-профілі", "ROM profiles")
        case .andarium: return "Android"
        }
    }
}

/// The bottom of the screen: one panel at a time, and the state that decides which one.
///
/// * The global bar is up while the user is choosing a tab. Picking one folds it away so the section's own
///   navigation is alone at the bottom (sidebot.html's Новини / Джерела / Огляд / Мої додатки / Налаштування),
///   and the small handle brings it back.
/// * **Pin** keeps the bar up after a tab is picked.
/// * **Collapse** replaces the bar with a draggable bubble, which one tap expands again.
/// * **Edit tabs** adds, removes and reorders the tabs and sets what a second tap on each one opens.
@MainActor
final class TabChrome: ObservableObject {
    static let shared = TabChrome()

    @Published var globalBarVisible = true
    @Published var pinned = false
    @Published var collapsed = false
    @Published var order: [SideBotTab]
    @Published var hiddenTabs: Set<SideBotTab>
    @Published var pairs: [String: String]
    @Published var bubbleCenter = CGPoint(x: 0.82, y: 0.78)
    @Published var showEditor = false

    private let defaults = UserDefaults.standard

    private init() {
        let savedOrder = defaults.stringArray(forKey: "sidebot.panel.order") ?? []
        var ordered = savedOrder.compactMap { SideBotTab(rawValue: $0) }.filter { SideBotTab.bar.contains($0) }
        for tab in SideBotTab.bar where !ordered.contains(tab) { ordered.append(tab) }
        order = ordered
        hiddenTabs = Set((defaults.stringArray(forKey: "sidebot.panel.hidden") ?? []).compactMap { SideBotTab(rawValue: $0) })
        pairs = (defaults.dictionary(forKey: "sidebot.panel.pairs") as? [String: String]) ?? [:]
        pinned = defaults.bool(forKey: "sidebot.panel.pinned")
        collapsed = defaults.bool(forKey: "sidebot.panel.collapsed")
        if let x = defaults.object(forKey: "sidebot.panel.bubbleX") as? Double,
           let y = defaults.object(forKey: "sidebot.panel.bubbleY") as? Double {
            bubbleCenter = CGPoint(x: x, y: y)
        }
        if pairs.isEmpty {
            pairs = [SideBotTab.sidebot.rawValue: PanelPairAction.sideBySide.rawValue,
                     SideBotTab.container.rawValue: PanelPairAction.roms.rawValue,
                     SideBotTab.linux.rawValue: PanelPairAction.andarium.rawValue]
        }
    }

    var visibleTabs: [SideBotTab] {
        order.filter { !hiddenTabs.contains($0) }
    }

    func togglePin() {
        pinned.toggle()
        if pinned {
            globalBarVisible = true
            collapsed = false
        }
        save()
    }

    func setCollapsed(_ value: Bool) {
        collapsed = value
        if value { globalBarVisible = false } else { globalBarVisible = true }
        save()
    }

    func moveBubble(to point: CGPoint) {
        bubbleCenter = CGPoint(x: min(max(point.x, 0.08), 0.92), y: min(max(point.y, 0.08), 0.92))
        save()
    }

    func setVisible(_ tab: SideBotTab, _ visible: Bool) {
        if visible { hiddenTabs.remove(tab) } else { hiddenTabs.insert(tab) }
        if visible && !order.contains(tab) { order.append(tab) }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
        save()
    }

    func move(_ tab: SideBotTab, up: Bool) {
        guard let index = order.firstIndex(of: tab) else { return }
        let target = up ? index - 1 : index + 1
        guard target >= 0, target < order.count else { return }
        order.swapAt(index, target)
        save()
    }

    func pair(for tab: SideBotTab) -> PanelPairAction {
        PanelPairAction(rawValue: pairs[tab.rawValue] ?? "") ?? .none
    }

    func setPair(_ action: PanelPairAction, for tab: SideBotTab) {
        pairs[tab.rawValue] = action.rawValue
        save()
    }

    func title(for tab: SideBotTab) -> String {
        switch tab {
        case .sidebot: return HomeSurfaceStore.shared.surface.title
        case .container: return L10n.t("Контейнер", "Container")
        case .appStore: return "App Store"
        case .autoclicker: return L10n.t("Автоклікер", "Autoclicker")
        case .linux: return LinuxSurfaceStore.shared.surface.title
        case .android: return "Android"
        case .settings: return L10n.t("Налаштування", "Settings")
        }
    }

    func icon(for tab: SideBotTab) -> VectorIcon {
        switch tab {
        case .sidebot: return HomeSurfaceStore.shared.surface.icon
        case .container: return .box
        case .appStore: return .bag
        case .autoclicker: return .cursor
        case .linux: return LinuxSurfaceStore.shared.surface.icon
        case .android, .settings: return .gear
        }
    }

    /// Runs the second-tap action of a tab. Returns true when it did something, so the caller knows the tap was
    /// a mode switch rather than a tab selection.
    @discardableResult
    func performPair(for tab: SideBotTab) -> Bool {
        switch pair(for: tab) {
        case .none:
            return false
        case .sideBySide:
            HomeSurfaceStore.shared.toggle()
            return true
        case .roms:
            ContainerState.shared.toggleMode()
            return true
        case .andarium:
            LinuxSurfaceStore.shared.toggle()
            return true
        }
    }

    private func save() {
        defaults.set(order.map { $0.rawValue }, forKey: "sidebot.panel.order")
        defaults.set(hiddenTabs.map { $0.rawValue }, forKey: "sidebot.panel.hidden")
        defaults.set(pairs, forKey: "sidebot.panel.pairs")
        defaults.set(pinned, forKey: "sidebot.panel.pinned")
        defaults.set(collapsed, forKey: "sidebot.panel.collapsed")
        defaults.set(Double(bubbleCenter.x), forKey: "sidebot.panel.bubbleX")
        defaults.set(Double(bubbleCenter.y), forKey: "sidebot.panel.bubbleY")
    }
}

/// The whole screen: the native tabs, the dark-glass panel the mockup draws, and a panel layer on top.
struct SideBotRootView: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var chrome = TabChrome.shared
    @ObservedObject private var home = HomeSurfaceStore.shared
    @ObservedObject private var container = ContainerState.shared
    @ObservedObject private var multitask = MultitaskStore.shared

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

            BottomPanel(selected: $model.selectedTab)

            // Multitasking layer: a guest in a floating window, its Back button, and the quick switcher.
            if let guest = multitask.floating {
                FloatingGuestWindow(guest: guest)
                    .ignoresSafeArea(.keyboard)
                FloatingBackButton()
            }
            if multitask.showSwitcher {
                GuestSwitcher()
                    .environmentObject(model)
            }
        }
        .modifier(QuickSwitcherGesture())
        .sheet(item: $model.sheet) { sheet in
            sheetView(sheet)
                .environmentObject(model)
        }
        .sheet(isPresented: $chrome.showEditor) {
            TabEditorSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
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
            AndroidAttemptView(entry: entry, interpOnly: android.attemptInterp)
        }
        .fullScreenCover(item: $model.gameBrowser) { request in
            GameBrowser(startURL: request.url)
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
        case .provision: return [UTType(filenameExtension: "mobileprovision") ?? .data, .data]
        case .none: return [.data]
        }
    }
}

// MARK: - The bottom panel

/// Bubble, compact handle or the tab bar — exactly one of them at a time.
struct BottomPanel: View {
    @Binding var selected: SideBotTab
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        Group {
            if chrome.collapsed {
                FloatingBubble()
            } else if chrome.globalBarVisible || chrome.pinned {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    SideBotTabBar(selected: selected) { tab in
                        select(tab)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    CompactTabHandle(selected: selected) {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                            chrome.globalBarVisible = true
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func select(_ tab: SideBotTab) {
        if tab == selected {
            // A second tap on the active tab runs the pair the user set for it (Side by Side, ROM profiles, Android).
            if chrome.performPair(for: tab) { return }
        }
        selected = tab
        if !chrome.pinned {
            withAnimation(.easeOut(duration: 0.2)) { chrome.globalBarVisible = false }
        }
    }
}

/// The collapsed form: a small draggable bubble that expands the bar when tapped and offers the panel's menu on a
/// long press.
struct FloatingBubble: View {
    @ObservedObject private var chrome = TabChrome.shared
    @GestureState private var dragging = false
    @State private var start: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let x = chrome.bubbleCenter.x * size.width
            let y = chrome.bubbleCenter.y * size.height
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(Theme.accent.opacity(0.5), lineWidth: 1))
                    .overlay(
                        VectorIconView(icon: .bot)
                            .frame(width: 22, height: 22)
                            .foregroundStyle(Theme.accent)
                    )
                    .frame(width: 56, height: 56)
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
                    .scaleEffect(dragging ? 1.08 : 1)
                    .position(x: x, y: y)
                    .onTapGesture {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            chrome.setCollapsed(false)
                        }
                    }
                    .contextMenu {
                        panelMenu
                    }
                    .gesture(sideBotDrag(in: size))
            }
        }
        .allowsHitTesting(true)
    }

    private func sideBotDrag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                let base = start ?? chrome.bubbleCenter
                if start == nil { start = base }
                let point = CGPoint(x: base.x + value.translation.width / max(size.width, 1),
                                    y: base.y + value.translation.height / max(size.height, 1))
                chrome.moveBubble(to: point)
            }
            .onEnded { _ in
                start = nil
            }
    }

    @ViewBuilder
    private var panelMenu: some View {
        Button {
            chrome.togglePin()
        } label: {
            Label(chrome.pinned ? L10n.t("Відкріпити панель", "Unpin the panel")
                                : L10n.t("Закріпити панель", "Pin the panel"),
                  systemImage: chrome.pinned ? "pin.slash" : "pin")
        }
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { chrome.setCollapsed(false) }
        } label: {
            Label(L10n.t("Розгорнути панель", "Expand the panel"), systemImage: "rectangle.bottomthird.inset.filled")
        }
        Button {
            chrome.showEditor = true
        } label: {
            Label(L10n.t("Редагувати вкладки", "Edit the tabs"), systemImage: "slider.horizontal.3")
        }
    }
}

/// The bar itself: the floating glass capsule of `sidebot.html` — one `Capsule` of `ultraThinMaterial` with a soft
/// white outline, a glass pill that slides under the active tab, and margins all round, so it floats over the page
/// instead of docking to the edge. A long press anywhere on it opens the same panel menu the bubble carries.
struct SideBotTabBar: View {
    let selected: SideBotTab
    let onTap: (SideBotTab) -> Void
    @ObservedObject private var chrome = TabChrome.shared
    @Namespace private var activePill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(chrome.visibleTabs, id: \.rawValue) { tab in
                let active = tab == selected
                Button {
                    onTap(tab)
                } label: {
                    VStack(spacing: 3) {
                        VectorIconView(icon: chrome.icon(for: tab))
                            .frame(width: 22, height: 22)
                        Text(chrome.title(for: tab))
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .foregroundStyle(active ? Theme.accent : Color.white.opacity(0.62))
                    .background {
                        if active {
                            Capsule(style: .continuous)
                                .fill(LinearGradient(colors: [Color.white.opacity(0.16),
                                                              Color.white.opacity(0.03),
                                                              Color.white.opacity(0.09)],
                                                     startPoint: .top, endPoint: .bottom))
                                .overlay(Capsule(style: .continuous)
                                    .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.5),
                                                                          Color.white.opacity(0.16)],
                                                                 startPoint: .top, endPoint: .bottom),
                                                  lineWidth: 1))
                                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                                .matchedGeometryEffect(id: "active-pill", in: activePill)
                        }
                    }
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: selected)
        .padding(6)
        .background(capsule)
        .overlay(alignment: .topTrailing) {
            if chrome.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .padding(7)
            }
        }
        .contextMenu {
            Button {
                chrome.togglePin()
            } label: {
                Label(chrome.pinned ? L10n.t("Відкріпити панель", "Unpin the panel")
                                    : L10n.t("Закріпити панель", "Pin the panel"),
                      systemImage: chrome.pinned ? "pin.slash" : "pin")
            }
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { chrome.setCollapsed(true) }
            } label: {
                Label(L10n.t("Згорнути в бульбашку", "Collapse to a bubble"), systemImage: "circle.dashed")
            }
            Button {
                chrome.showEditor = true
            } label: {
                Label(L10n.t("Редагувати вкладки", "Edit the tabs"), systemImage: "slider.horizontal.3")
            }
        }
        .frame(maxWidth: 480)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    /// The glass itself: the material, the sheen the page's `linear-gradient` draws over it, the soft white outline
    /// (0.18 at the edge, brighter along the top rim) and the drop shadow that lifts it off the page.
    private var capsule: some View {
        Capsule(style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(Capsule(style: .continuous)
                .fill(LinearGradient(colors: [Color.white.opacity(0.07),
                                              Color.white.opacity(0.015),
                                              Color.white.opacity(0.05)],
                                     startPoint: .top, endPoint: .bottom)))
            .overlay(Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .overlay(Capsule(style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.34), Color.white.opacity(0)],
                                             startPoint: .top, endPoint: .center),
                              lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 18, y: 8)
    }
}

/// The compact handle that replaces the global bar while a section is open.
struct CompactTabHandle: View {
    let selected: SideBotTab
    let onTap: () -> Void
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                VectorIconView(icon: chrome.icon(for: selected))
                    .frame(width: 15, height: 15)
                Text(chrome.title(for: selected))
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
        .contextMenu {
            Button {
                chrome.togglePin()
            } label: {
                Label(chrome.pinned ? L10n.t("Відкріпити панель", "Unpin the panel")
                                    : L10n.t("Закріпити панель", "Pin the panel"),
                      systemImage: chrome.pinned ? "pin.slash" : "pin")
            }
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { chrome.setCollapsed(true) }
            } label: {
                Label(L10n.t("Згорнути в бульбашку", "Collapse to a bubble"), systemImage: "circle.dashed")
            }
            Button {
                chrome.showEditor = true
            } label: {
                Label(L10n.t("Редагувати вкладки", "Edit the tabs"), systemImage: "slider.horizontal.3")
            }
        }
        .accessibilityLabel(L10n.t("Показати меню розділів", "Show the section menu"))
    }
}

/// Add, remove and reorder the tabs, and choose what a second tap on each one opens.
struct TabEditorSheet: View {
    @ObservedObject private var chrome = TabChrome.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(chrome.order, id: \.rawValue) { tab in
                        HStack(spacing: 10) {
                            VectorIconView(icon: chrome.icon(for: tab))
                                .frame(width: 20, height: 20)
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chrome.title(for: tab)).font(.body)
                                Text(pairLine(tab))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { !chrome.hiddenTabs.contains(tab) },
                                set: { chrome.setVisible(tab, $0) }))
                                .labelsHidden()
                            VStack(spacing: 2) {
                                Button {
                                    chrome.move(tab, up: true)
                                } label: {
                                    Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                Button {
                                    chrome.move(tab, up: false)
                                } label: {
                                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                                }
                                .buttonStyle(.plain)
                            }
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text(L10n.t("Вкладки", "Tabs"))
                } footer: {
                    Text(L10n.t("Вимкнена вкладка зникає з панелі, але її екран лишається і відкривається командою або посиланням.",
                                "A disabled tab leaves the bar; its screen stays and opens through a command or a link."))
                }

                Section {
                    ForEach(chrome.order, id: \.rawValue) { tab in
                        Picker(selection: Binding(get: { chrome.pair(for: tab) },
                                                  set: { chrome.setPair($0, for: tab) })) {
                            ForEach(PanelPairAction.allCases) { action in
                                Text(action.title).tag(action)
                            }
                        } label: {
                            Text(L10n.t("Другий тап: \(chrome.title(for: tab))", "Second tap: \(chrome.title(for: tab))", ru: "Второй тап: \(chrome.title(for: tab))", de: "Zweiter Tipp: \(chrome.title(for: tab))"))
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text(L10n.t("Подвійний тап", "Double tap"))
                } footer: {
                    Text(L10n.t("Повторний тап по вибраній вкладці перемикає її другий екран: SideBot ↔ Side by Side, Контейнер ↔ ROM-профілі, Linux ↔ Android.",
                                "A second tap on the selected tab flips its other screen: SideBot ↔ Side by Side, Container ↔ ROM profiles, Linux ↔ Android."))
                }
            }
            .navigationTitle(L10n.t("Панель", "The panel"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Готово", "Done")) { dismiss() }
                }
            }
        }
    }

    private func pairLine(_ tab: SideBotTab) -> String {
        let action = chrome.pair(for: tab)
        return action == .none ? L10n.t("другий тап: нічого", "second tap: nothing")
                               : L10n.t("другий тап: \(action.title)", "second tap: \(action.title)", ru: "второй тап: \(action.title)", de: "zweites Tippen: \(action.title)")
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
