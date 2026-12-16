import LocalAuthentication
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What the container tab is showing: the apps of the active ROM, or the ROM profiles themselves. A second tap on
/// the `Контейнер` tab flips between the two, the same rule the first and last tabs use.
enum ContainerMode {
    case apps
    case roms
}

/// The banner / grid switch, saved between launches.
enum ContainerLayout: String, CaseIterable, Identifiable {
    case banners
    case grid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .banners: return L10n.t("Банери", "Banners")
        case .grid: return L10n.t("Сітка", "Grid")
        }
    }

    var symbol: String {
        switch self {
        case .banners: return "rectangle.grid.1x2"
        case .grid: return "square.grid.2x2"
        }
    }
}

enum ContainerSort: String, CaseIterable, Identifiable {
    case name
    case version
    case recent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return L10n.t("За назвою", "By name")
        case .version: return L10n.t("За версією", "By version")
        case .recent: return L10n.t("Нещодавні", "Recent")
        }
    }

    var symbol: String {
        switch self {
        case .name: return "textformat.abc"
        case .version: return "number"
        case .recent: return "clock"
        }
    }
}

@MainActor
final class ContainerState: ObservableObject {
    static let shared = ContainerState()

    @Published var mode: ContainerMode = .apps
    @Published var query = ""
    @Published var sort: ContainerSort = .name
    @Published var hiddenUnlocked = false
    @Published var editingROM = false

    private init() {}

    func toggleMode() {
        mode = mode == .apps ? .roms : .apps
        hiddenUnlocked = false
    }
}

// MARK: - The tab

struct ContainerTab: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var state = ContainerState.shared
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var android = AndroidStore.shared
    @ObservedObject private var runtime = GuestRuntimeState.shared
    @ObservedObject private var notices = GuestNoticeStore.shared
    @ObservedObject private var libraryRefresh = GuestLibraryPublisher.shared

    @AppStorage("sidebot.container.layout") private var layoutRaw = ContainerLayout.banners.rawValue
    @State private var showIPAImporter = false
    @State private var showAPKImporter = false
    @State private var showURLPrompt = false
    @State private var urlDraft = ""
    @State private var pendingDelete: GuestApp?
    @State private var settingsApp: GuestApp?
    @State private var working: Set<String> = []
    @State private var message: String?

    private var layout: ContainerLayout {
        get { ContainerLayout(rawValue: layoutRaw) ?? .banners }
        nonmutating set { layoutRaw = newValue.rawValue }
    }

    private var activeROM: RomProfile { roms.current }

    private var ipaApps: [GuestApp] {
        let all = libraryRefresh.apps
        let needle = state.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = needle.isEmpty ? all : all.filter {
            $0.displayName.lowercased().contains(needle) || $0.bundleID.lowercased().contains(needle)
        }
        switch state.sort {
        case .name:
            return filtered.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        case .version:
            return filtered.sorted { $0.version.localizedStandardCompare($1.version) == .orderedDescending }
        case .recent:
            return filtered.sorted { lastLaunch($0) > lastLaunch($1) }
        }
    }

    private var apkApps: [AndroidStore.Entry] {
        let needle = state.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = android.entries
        return needle.isEmpty ? all : all.filter { $0.name.lowercased().contains(needle) }
    }

    private var visibleIPAApps: [GuestApp] {
        ipaApps.filter { state.hiddenUnlocked || !isHidden($0) }
    }

    private var hiddenIPAApps: [GuestApp] {
        ipaApps.filter { isHidden($0) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                content
            }
            .navigationTitle(state.mode == .apps ? L10n.t("Мої додатки", "My apps") : L10n.t("ROM-профілі", "ROM profiles"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .searchable(text: $state.query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: L10n.t("Пошук", "Search"))
            .fileImporter(isPresented: $showIPAImporter,
                          allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, .data],
                          allowsMultipleSelection: false) { result in
                handleImport(result, isAPK: false)
            }
            .fileImporter(isPresented: $showAPKImporter,
                          allowedContentTypes: [UTType(filenameExtension: "apk") ?? .data, .data],
                          allowsMultipleSelection: false) { result in
                handleImport(result, isAPK: true)
            }
            .alert(L10n.t("Адреса .ipa", "The .ipa address"), isPresented: $showURLPrompt) {
                TextField("https://…/App.ipa", text: $urlDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(L10n.t("Установити", "Install")) {
                    let raw = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let url = URL(string: raw) else { return }
                    Task {
                        if let error = await model.install(remoteURL: url) { model.errorMessage = error }
                    }
                }
                Button(L10n.t("Скасувати", "Cancel"), role: .cancel) {}
            }
            .confirmationDialog(L10n.t("Видалити \(pendingDelete?.displayName ?? "")?",
                                       "Remove \(pendingDelete?.displayName ?? "")?"),
                                isPresented: Binding(get: { pendingDelete != nil },
                                                     set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button(L10n.t("Видалити", "Remove"), role: .destructive) {
                    if let app = pendingDelete { model.remove(app) }
                    pendingDelete = nil
                }
                Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { pendingDelete = nil }
            } message: {
                Text(L10n.t("Дані додатка (тека ROM-профілю) залишаться.",
                            "The app's data (its ROM profile folder) is kept."))
            }
            .sheet(item: $settingsApp) { app in
                ContainerAppSettings(app: app)
                    .environmentObject(model)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            // Tapping an APK card opens its scan and mode choice; its «Запустити» starts the attempt right away.
            .sheet(item: $android.detail) { entry in
                NavigationStack {
                    AndroidDetailView(entry: entry)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(L10n.t("Закрити", "Close")) { android.detail = nil }
                            }
                        }
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
            .alert(L10n.t("Помилка", "Error"),
                   isPresented: Binding(get: { model.errorMessage != nil },
                                        set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if model.busy || android.busy {
                ProgressView().controlSize(.small)
            } else {
                Menu {
                    Button {
                        showIPAImporter = true
                    } label: {
                        Label(L10n.t("Імпорт .ipa", "Import .ipa"), systemImage: "doc.badge.plus")
                    }
                    Button {
                        showAPKImporter = true
                    } label: {
                        Label(L10n.t("Імпорт .apk", "Import .apk"), systemImage: "square.and.arrow.down")
                    }
                    Button {
                        urlDraft = ""
                        showURLPrompt = true
                    } label: {
                        Label(L10n.t("За адресою (URL)", "From a URL"), systemImage: "link.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(L10n.t("Додати додаток", "Add an app"))
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker(L10n.t("Сортування", "Sort"), selection: $state.sort) {
                    ForEach(ContainerSort.allCases) { sort in
                        Label(sort.title, systemImage: sort.symbol).tag(sort)
                    }
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel(L10n.t("Сортування", "Sort"))
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                layout = layout == .banners ? .grid : .banners
            } label: {
                Image(systemName: layout.symbol)
            }
            .accessibilityLabel(layout == .banners ? L10n.t("Показати сіткою", "Show as a grid")
                                                   : L10n.t("Показати банерами", "Show as banners"))
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                state.toggleMode()
            } label: {
                Image(systemName: state.mode == .apps ? "square.stack.3d.up" : "app.badge.checkmark")
            }
            .accessibilityLabel(L10n.t("ROM-профілі", "ROM profiles"))
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if state.mode == .roms {
            RomProfilesView()
        } else {
            appList
        }
    }

    private var appList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if visibleIPAApps.isEmpty && apkApps.isEmpty {
                    emptyCard
                } else {
                    if layout == .banners {
                        ForEach(visibleIPAApps) { app in
                            banner(for: app)
                        }
                        ForEach(apkApps) { entry in
                            apkBanner(entry)
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 18) {
                            ForEach(visibleIPAApps) { app in
                                gridCell(for: app)
                            }
                            ForEach(apkApps) { entry in
                                apkGridCell(entry)
                            }
                        }
                        .padding(.top, 4)
                    }
                }

                if !hiddenIPAApps.isEmpty {
                    hiddenSection
                }

                footer
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var emptyCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(state.query.isEmpty ? L10n.t("Порожньо", "Nothing here") : L10n.t("Нічого не знайдено", "No matches"))
                .font(.headline)
            Text(L10n.t("Натисніть «+», щоб додати .ipa або .apk. Гостьові додатки живуть лише тут, у Контейнері.",
                        "Tap “+” to add an .ipa or an .apk. Guest apps live here, in the container, and nowhere else."))
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.card))
        .padding(.top, 30)
    }

    private var hiddenSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text(L10n.t("Приховані додатки", "Hidden apps"))
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Button {
                    Task { await unlockHidden() }
                } label: {
                    Text(state.hiddenUnlocked ? L10n.t("Заблоковано", "Locked")
                                              : L10n.t("Розблокувати", "Unlock"))
                        .font(.system(size: 12, weight: .semibold))
                }
            }
            .foregroundStyle(.white.opacity(0.85))
            .padding(.top, 14)

            if state.hiddenUnlocked {
                ForEach(hiddenIPAApps) { app in
                    banner(for: app)
                }
            } else {
                ForEach(hiddenIPAApps) { _ in
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .frame(height: 88)
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(Color.white.opacity(0.08))
                        )
                        .onTapGesture { Task { await unlockHidden() } }
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 4) {
            Text(L10n.t("\(visibleIPAApps.count + apkApps.count) додатків · ROM «\(activeROM.displayName)»", "\(visibleIPAApps.count + apkApps.count) apps · ROM “\(activeROM.displayName)”", ru: "\(visibleIPAApps.count + apkApps.count) приложений · ROM «\(activeROM.displayName)»", de: "\(visibleIPAApps.count + apkApps.count) der Bewerbungen · ROM „\(activeROM.displayName)“"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if !activeROM.subtitle.isEmpty {
                Text(activeROM.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            if let message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accent)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 12)
    }

    // MARK: Rows

    private func banner(for app: GuestApp) -> some View {
        GuestAppBanner(app: app,
                       tint: IconTint.color(for: app.icon, key: app.bundleID),
                       romName: roms.romName(forApp: app) ?? activeROM.displayName,
                       isJIT: isJIT(app),
                       isRunning: runtime.isRunning(app.bundleID),
                       notices: notices.count(app.bundleID),
                       isWorking: working.contains(app.bundleID),
                       onRun: { run(app) },
                       onSettings: { settingsApp = app })
        .contextMenu {
            appMenu(app)
        }
    }

    private func apkBanner(_ entry: AndroidStore.Entry) -> some View {
        AndroidAppBanner(entry: entry,
                         romName: activeROM.displayName,
                         onRun: { android.attemptInterp = false; android.attempt = entry })
        .contentShape(Rectangle())
        .onTapGesture { android.detail = entry }
        .contextMenu {
            Button {
                android.attemptInterp = false
                android.attempt = entry
            } label: {
                Label(L10n.t("Запустити", "Launch"), systemImage: "play.fill")
            }
            Button {
                android.detail = entry
            } label: {
                Label(L10n.t("Налаштування й режим", "Settings and mode"), systemImage: "slider.horizontal.3")
            }
            Button {
                _ = android.rescan(entry)
            } label: {
                Label(L10n.t("Пересканувати", "Rescan"), systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) {
                android.remove(entry)
            } label: {
                Label(L10n.t("Видалити", "Remove"), systemImage: "trash")
            }
        }
    }

    private func gridCell(for app: GuestApp) -> some View {
        Button {
            settingsApp = app
        } label: {
            VStack(spacing: 6) {
                iconView(app, size: 68, corner: 16)
                Text(app.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                if runtime.isRunning(app.bundleID) {
                    Text(L10n.t("працює", "running"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .contextMenu { appMenu(app) }
    }

    private func apkGridCell(_ entry: AndroidStore.Entry) -> some View {
        Button {
            // A tap on the card is the scan/mode screen; «Запустити» lives on the card's menu and in the banner.
            android.detail = entry
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.green.opacity(0.22))
                    Image(systemName: "shippingbox")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .frame(width: 68, height: 68)
                Text(entry.name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                Text("APK")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.green)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func iconView(_ app: GuestApp, size: CGFloat, corner: CGFloat) -> some View {
        Group {
            if let image = app.icon {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Color.white.opacity(0.12))
                    Image(systemName: "shippingbox").foregroundStyle(.white.opacity(0.8))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(Color.white.opacity(0.12)))
    }

    @ViewBuilder
    private func appMenu(_ app: GuestApp) -> some View {
        let map = roms.appsMap(for: activeROM)
        let bundles = Set(roms.profiles.compactMap { roms.appsMap(for: $0)[app.bundleID] }).sorted()
        if bundles.count > 1 {
            Menu {
                ForEach(bundles, id: \.self) { uuid in
                    Button {
                        switchDataFolder(app, to: uuid)
                    } label: {
                        Label(romLabel(for: uuid) ?? uuid, systemImage: uuid == app.dataUUID ? "checkmark" : "folder")
                    }
                }
            } label: {
                Label(L10n.t("Контейнери", "Containers"), systemImage: "folder")
            }
        }
        Button {
            let url = RuntimePaths.data.appendingPathComponent(app.dataUUID, isDirectory: true)
            UIPasteboard.general.string = url.path
        } label: {
            Label(L10n.t("Скопіювати шлях даних", "Copy the data folder path"), systemImage: "doc.on.doc")
        }
        Button {
            run(app)
        } label: {
            Label(runtime.isRunning(app.bundleID) ? L10n.t("Відкрити вікно", "Open the window")
                                                  : L10n.t("Запустити", "Launch"),
                  systemImage: "play.fill")
        }
        Button {
            working.insert(app.bundleID)
            message = L10n.t("Підписую ZSign і встановлюю на iPhone…", "Signing with ZSign and installing on the iPhone…")
            Task { @MainActor in
                let result = await PhoneInstaller.installToPhone(app) { line in
                    Task { @MainActor in message = line }
                }
                working.remove(app.bundleID)
                switch result {
                case .success(let text):
                    message = L10n.t("Встановлено на iPhone: \(app.displayName)", "Installed on the iPhone: \(app.displayName)")
                    model.statusLine = text
                case .failure(let failure):
                    message = nil
                    model.errorMessage = failure.message
                }
            }
        } label: {
            Label(L10n.t("Встановити на iPhone", "Install on the iPhone"), systemImage: "iphone.and.arrow.forward")
        }
        if !SideloaderClient.isReal {
            Text(L10n.t("Встановлення на iPhone потребує вбудованого sideloader-а.", "Installing on the iPhone needs the built-in sideloader."))
                .font(.caption2)
        }
        Button {
            MultitaskStore.shared.open(app, jit: isJIT(app))
            Task { await model.launch(app, jit: isJIT(app), present: false) }
        } label: {
            Label(L10n.t("Відкрити у вікні", "Open in a window"), systemImage: "rectangle.on.rectangle")
        }
        Menu {
            Button {
                CopyHome.shortcut(app)
            } label: {
                Label(L10n.t("Скопіювати URL запуску", "Copy the launch URL"), systemImage: "link")
            }
            Button {
                if let icon = app.icon { UIImageWriteToSavedPhotosAlbum(icon, nil, nil, nil) }
            } label: {
                Label(L10n.t("Зберегти іконку", "Save the icon"), systemImage: "square.and.arrow.down")
            }
            Button {
                if WebClip.install(for: app) == nil {
                    message = L10n.t("Не вдалося зібрати Web Clip", "Could not build the Web Clip")
                }
            } label: {
                Label(L10n.t("Додати на домашній екран", "Add to the Home Screen"), systemImage: "plus.app")
            }
        } label: {
            Label(L10n.t("Додати на домашній екран", "Add to the Home Screen"), systemImage: "plus.app")
        }
        Button {
            settingsApp = app
        } label: {
            Label(L10n.t("Налаштування", "Settings"), systemImage: "slider.horizontal.3")
        }
        Button(role: .destructive) {
            pendingDelete = app
        } label: {
            Label(L10n.t("Видалити", "Uninstall"), systemImage: "trash")
        }
        Text("\(app.bundleID)\n\(map[app.bundleID] ?? app.dataUUID)")
    }

    // MARK: Actions

    private func run(_ app: GuestApp) {
        if isLocked(app) && !state.hiddenUnlocked {
            Task {
                guard await authenticate() else { return }
                await start(app)
            }
            return
        }
        Task { await start(app) }
    }

    private func start(_ app: GuestApp) async {
        working.insert(app.bundleID)
        await model.launch(app, jit: isJIT(app))
        working.remove(app.bundleID)
        if model.launchedApp != nil {
            notices.clear(bundle: app.bundleID)
        }
    }

    private func unlockHidden() async {
        guard await authenticate() else { return }
        state.hiddenUnlocked = true
    }

    private func authenticate() async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication,
                                   localizedReason: L10n.t("Розблокувати приховані додатки",
                                                           "Unlock the hidden apps")) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    private func switchDataFolder(_ app: GuestApp, to uuid: String) {
        AppInfoStore.mutate(app.appURL) { info in
            info["LCDataUUID"] = uuid
            info["LCContainers"] = [[ "folderName": uuid, "name": romLabel(for: uuid) ?? uuid ]]
        }
        GuestLibraryPublisher.shared.reload()
        message = L10n.t("Тека даних: \(uuid.prefix(8))…", "Data folder: \(uuid.prefix(8))…", ru: "Папка данных: \(uuid.prefix(8))…", de: "Datenordner: \(uuid.prefix(8))…")
    }

    private func romLabel(for uuid: String) -> String? {
        for profile in roms.profiles where roms.appsMap(for: profile)[uuid] != nil || roms.appsMap(for: profile).values.contains(uuid) {
            return profile.name
        }
        return nil
    }

    private func lastLaunch(_ app: GuestApp) -> Date {
        let info = AppInfoStore.read(app.appURL)
        return (info["lastLaunched"] as? Date) ?? .distantPast
    }

    private func isHidden(_ app: GuestApp) -> Bool {
        AppInfoStore.flag("isHidden", in: AppInfoStore.read(app.appURL))
    }

    private func isLocked(_ app: GuestApp) -> Bool {
        AppInfoStore.flag("isLocked", in: AppInfoStore.read(app.appURL))
    }

    private func isJIT(_ app: GuestApp) -> Bool {
        AppInfoStore.flag("isJITNeeded", in: AppInfoStore.read(app.appURL))
    }

    private func handleImport(_ result: Result<[URL], Error>, isAPK: Bool) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if isAPK {
                Task { await android.importAPK(from: url) }
            } else {
                Task {
                    if let error = await model.install(fileURL: url) { model.errorMessage = error }
                }
            }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                model.errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Banners

private struct Badge: View {
    let symbol: String
    var text: String?
    var color: Color

    var body: some View {
        Group {
            if let text {
                Text(text).font(.system(size: 8, weight: .bold))
            } else {
                Image(systemName: symbol).font(.system(size: 8, weight: .bold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: 16, height: 16)
        .background(Circle().fill(color))
    }
}

struct GuestAppBanner: View {
    let app: GuestApp
    let tint: UIColor
    let romName: String
    let isJIT: Bool
    let isRunning: Bool
    let notices: Int
    let isWorking: Bool
    let onRun: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(app.displayName)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(1)
                    Badge(symbol: "", text: "IPA", color: Color.white.opacity(0.22))
                    if isJIT {
                        Badge(symbol: "bolt.fill", color: .purple)
                    }
                    if notices > 0 {
                        Badge(symbol: "bell.fill", color: .orange)
                    }
                    if isRunning {
                        Badge(symbol: "play.fill", color: Theme.accent)
                    }
                    Spacer(minLength: 0)
                }
                Text("\(app.version) · \(app.bundleID)")
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .opacity(0.85)
                Text(romName)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .opacity(0.7)
            }
            Spacer(minLength: 4)
            Button(action: onRun) {
                Group {
                    if isWorking {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        // The pill is sized by its text plus a real inset: «Запустить» used to touch the green edge.
                        Text(L10n.t("Запустити", "Run"))
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 14)
                    }
                }
                .foregroundStyle(.white)
                .frame(minWidth: 78, minHeight: 32)
                .background(Capsule().fill(Color(tint).opacity(0.95)))
            }
            .buttonStyle(.plain)
            .disabled(isWorking)
        }
        .padding(.horizontal, 14)
        .frame(height: 88)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(tint).opacity(0.46))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(LinearGradient(colors: [Color.black.opacity(0.05), Color.black.opacity(0.28)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.white.opacity(0.10)))
        )
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onSettings)
    }

    private var icon: some View {
        Group {
            if let image = app.icon {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.14))
                    Image(systemName: "shippingbox").font(.system(size: 26)).foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: 60, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.16)))
    }
}

struct AndroidAppBanner: View {
    let entry: AndroidStore.Entry
    let romName: String
    let onRun: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.green.opacity(0.28))
                Image(systemName: "shippingbox").font(.system(size: 26, weight: .semibold)).foregroundStyle(.green)
            }
            .frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.name).font(.system(size: 16, weight: .bold)).lineLimit(1)
                    Badge(symbol: "", text: "APK", color: .green.opacity(0.85))
                    Spacer(minLength: 0)
                }
                Text(entry.subtitle).font(.system(size: 11)).lineLimit(2).opacity(0.85)
                Text(romName).font(.system(size: 10)).opacity(0.7)
            }
            Spacer(minLength: 4)
            Button(action: onRun) {
                Text(L10n.t("Запустити", "Run"))
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 14)
                    .foregroundStyle(.white)
                    .frame(minWidth: 78, minHeight: 32)
                    .background(Capsule().fill(Color.green.opacity(0.85)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(height: 88)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.green.opacity(0.20))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.white.opacity(0.10)))
        )
        .foregroundStyle(.white)
    }
}

// MARK: - Live guest screens

struct GuestScreen: View {
    let app: GuestApp
    let jit: Bool
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss
    @State private var failing: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GuestHostView(app: app,
                          onStart: { pid in model.guestStarted(pid: pid) },
                          onError: { message in
                              failing = message
                              model.guestExited(error: message)
                              dismiss()
                          },
                          onExit: {
                              model.guestExited()
                              dismiss()
                          })
            .ignoresSafeArea()
            // No bar over the guest (IMG_3234): the app owns the whole screen and the way back is one small glass
            // button the user can drag out of the way.
            FullScreenBackButton {
                model.guestExited()
                dismiss()
            }
        }
        .statusBarHidden(true)
    }
}

/// The only control over a full-screen guest: a thumb-sized glass «Назад» pill. It can be dragged anywhere and
/// remembers where it was left, so it never sits on top of the app's own buttons. Turned off in Settings when the
/// guest should have the entire screen to itself.
struct FullScreenBackButton: View {
    var onBack: () -> Void
    @AppStorage("sidebot.fullscreen.backButton") private var enabled = true
    @AppStorage("sidebot.fullscreen.backX") private var storedX = 0.14
    @AppStorage("sidebot.fullscreen.backY") private var storedY = 0.88

    @State private var position: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            if enabled {
                let size = geometry.size
                let point = clamp(position ?? CGPoint(x: storedX * size.width, y: storedY * size.height), in: size)
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .bold))
                    Text(L10n.t("Назад", "Back")).font(.system(size: 13, weight: .bold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(Color.white.opacity(0.22)))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                .contentShape(Capsule())
                .position(point)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in position = clamp(value.location, in: size) }
                        .onEnded { value in
                            let moved = abs(value.translation.width) + abs(value.translation.height)
                            if moved < 8 { onBack(); return }
                            let landed = clamp(value.location, in: size)
                            position = landed
                            storedX = min(1, max(0, landed.x / max(1, size.width)))
                            storedY = min(1, max(0, landed.y / max(1, size.height)))
                        }
                )
                .accessibilityLabel(L10n.t("Назад", "Back"))
            }
        }
        .ignoresSafeArea()
    }

    private func clamp(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let margin: CGFloat = 46
        return CGPoint(x: min(max(point.x, margin), max(margin, size.width - margin)),
                       y: min(max(point.y, margin), max(margin, size.height - margin)))
    }
}

struct GuestHostView: UIViewControllerRepresentable {
    let app: GuestApp
    let onStart: (Int32) -> Void
    let onError: (String) -> Void
    let onExit: () -> Void

    func makeUIViewController(context: Context) -> SideBotGuestHostController {
        SideBotGuestHostController(folderName: app.folderName,
                                   dataUUID: app.dataUUID,
                                   onStart: { pid in onStart(pid) },
                                   onFirstScene: {},
                                   onError: { message in onError(message) },
                                   onExit: { onExit() })
    }

    func updateUIViewController(_ uiViewController: SideBotGuestHostController, context: Context) {}
}

/// Re-publishes the guest list when something outside the view changes it (an install, a removed app, a data
/// folder switch), so the tab and the rest of the app stay in step without polling.
@MainActor
final class GuestLibraryPublisher: ObservableObject {
    static let shared = GuestLibraryPublisher()

    @Published private(set) var apps: [GuestApp] = []

    private init() {
        apps = GuestLibrary.shared.installedApps()
    }

    func reload() {
        apps = GuestLibrary.shared.installedApps()
    }
}

/// The launch URL LiveContainer uses for a guest, put on the pasteboard from the banner's menu.
enum CopyHome {
    static func shortcut(_ app: GuestApp) {
        UIPasteboard.general.string = "sidebot://launch?guest=\(app.bundleID)"
    }
}
