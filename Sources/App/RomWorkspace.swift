import SwiftUI
import UIKit
import CryptoKit

/// The wallpapers a ROM can wear. A wallpaper is a gradient, not an image file: it survives export, costs nothing in
/// the IPA, and gives each virtual iPhone its own look.
struct RomWallpaper: Identifiable, Hashable {
    let id: String
    let title: String
    let colors: [Color]

    static let all: [RomWallpaper] = [
        RomWallpaper(id: "midnight", title: "Midnight", colors: [Color(red: 0.05, green: 0.07, blue: 0.16),
                                                                 Color(red: 0.15, green: 0.23, blue: 0.45)]),
        RomWallpaper(id: "sunset", title: "Sunset", colors: [Color(red: 0.36, green: 0.12, blue: 0.30),
                                                             Color(red: 0.92, green: 0.45, blue: 0.28)]),
        RomWallpaper(id: "ocean", title: "Ocean", colors: [Color(red: 0.02, green: 0.25, blue: 0.33),
                                                           Color(red: 0.10, green: 0.62, blue: 0.62)]),
        RomWallpaper(id: "forest", title: "Forest", colors: [Color(red: 0.06, green: 0.18, blue: 0.12),
                                                             Color(red: 0.29, green: 0.55, blue: 0.30)]),
        RomWallpaper(id: "graphite", title: "Graphite", colors: [Color(red: 0.10, green: 0.10, blue: 0.12),
                                                                 Color(red: 0.35, green: 0.36, blue: 0.40)]),
        RomWallpaper(id: "violet", title: "Violet", colors: [Color(red: 0.20, green: 0.08, blue: 0.35),
                                                             Color(red: 0.55, green: 0.30, blue: 0.85)]),
    ]

    static func named(_ id: String?) -> RomWallpaper {
        all.first { $0.id == id } ?? all[0]
    }
}

/// A virtual iPhone for one ROM profile: its wallpaper, the apps installed into that ROM and a dock that reaches the
/// app list, the files and the ROM's own settings. Nothing here is a mock: the icons are the guest apps really
/// installed in the container, the dock opens the real file browser, and every setting writes the profile the
/// container passes to its guests.
struct RomWorkspaceView: View {
    let profileID: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var library = GuestLibraryPublisher.shared
    @EnvironmentObject private var model: SideBotModel

    @State private var showSettings = false
    @State private var showFiles = false
    @State private var showApps = false
    @State private var unlocked = false
    @State private var passcode = ""
    @State private var passcodeError = false

    private var profile: RomProfile {
        roms.profiles.first { $0.id == profileID } ?? roms.current
    }

    private var wallpaper: RomWallpaper { RomWallpaper.named(profile.wallpaper) }

    private var apps: [GuestApp] {
        let map = roms.appsMap(for: profile)
        let matched = library.apps.filter { app in
            map.values.contains(app.dataUUID) || map[app.bundleID] != nil
        }
        return matched.isEmpty ? library.apps : matched
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: wallpaper.colors, startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            if let hash = profile.faceIDPasscode, !hash.isEmpty, !unlocked {
                lockScreen
            } else {
                desktop
            }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showSettings) {
            RomSettingsView(profileID: profileID)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showFiles) {
            NavigationStack { FileManagerView() }
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showApps) {
            NavigationStack { RomAppsSheet(profileID: profileID, onLaunch: launch) }
                .presentationDetents([.large])
        }
        .onAppear { library.reload() }
    }

    // MARK: Desktop

    private var desktop: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.deviceName?.isEmpty == false ? profile.deviceName! : profile.name)
                        .font(.system(size: 13, weight: .semibold))
                    Text("\(profile.deviceModel.isEmpty ? "iPhone" : profile.deviceModel) · iOS \(profile.iosVersion.isEmpty ? "17.4" : profile.iosVersion)")
                        .font(.system(size: 10, design: .monospaced))
                        .opacity(0.7)
                }
                .foregroundStyle(.white)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .padding(8)
                        .background(Circle().fill(Color.black.opacity(0.25)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 4), spacing: 22) {
                    ForEach(apps) { app in
                        Button { launch(app) } label: {
                            VStack(spacing: 6) {
                                Group {
                                    if let icon = app.icon {
                                        Image(uiImage: icon).resizable().scaledToFill()
                                    } else {
                                        RoundedRectangle(cornerRadius: 14)
                                            .fill(Color.white.opacity(0.18))
                                            .overlay(Text(String(app.displayName.prefix(1)))
                                                .font(.system(size: 20, weight: .bold))
                                                .foregroundStyle(.white))
                                    }
                                }
                                .frame(width: 58, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(Color.white.opacity(0.18)))
                                Text(app.displayName)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .frame(width: 66)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if apps.isEmpty {
                        Text(L10n.t("У цьому ROM ще немає додатків", "No apps in this ROM yet",
                                    ru: "В этом ROM ещё нет приложений", de: "Noch keine Apps in diesem ROM"))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 26)
                .padding(.bottom, 40)
            }

            dock
        }
    }

    private var dock: some View {
        HStack(spacing: 30) {
            dockButton("square.grid.2x2.fill", L10n.t("Додатки", "Apps", ru: "Приложения", de: "Apps")) { showApps = true }
            dockButton("folder.fill", L10n.t("Файли", "Files", ru: "Файлы", de: "Dateien")) { showFiles = true }
            dockButton("gearshape.fill", L10n.t("Налаштування ROM", "ROM Settings", ru: "Настройки ROM", de: "ROM-Einstellungen")) {
                showSettings = true
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 22)
        .padding(.bottom, 18)
    }

    private func dockButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
                Text(title).font(.system(size: 9))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    private var lockScreen: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.system(size: 34)).foregroundStyle(.white)
            Text(profile.name).font(.headline).foregroundStyle(.white)
            SecureField(L10n.t("Код-пароль ROM", "ROM passcode", ru: "Код-пароль ROM", de: "ROM-Code"), text: $passcode)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
                .frame(width: 180)
            Button(L10n.t("Розблокувати", "Unlock", ru: "Разблокировать", de: "Entsperren")) {
                if RomLock.hash(passcode) == profile.faceIDPasscode {
                    unlocked = true
                    passcodeError = false
                } else {
                    passcodeError = true
                }
            }
            .buttonStyle(.borderedProminent)
            if passcodeError {
                Text(L10n.t("Невірний код", "Wrong passcode", ru: "Неверный код", de: "Falscher Code"))
                    .font(.caption).foregroundStyle(.orange)
            }
            Button(L10n.t("Закрити", "Close", ru: "Закрыть", de: "Schließen")) { dismiss() }
                .font(.caption).foregroundStyle(.white.opacity(0.7))
        }
        .padding(30)
    }

    private func launch(_ app: GuestApp) {
        dismiss()
        Task { await model.launch(app, jit: false) }
    }
}

/// Hashing for the ROM passcode: the profile stores only this, never the digits.
enum RomLock {
    static func hash(_ code: String) -> String {
        let digest = SHA256.hash(data: Data(code.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The apps of one ROM, with the ones it does not carry offered for a data switch.
struct RomAppsSheet: View {
    let profileID: String
    let onLaunch: (GuestApp) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var library = GuestLibraryPublisher.shared

    var body: some View {
        List {
            ForEach(library.apps) { app in
                Button {
                    dismiss()
                    onLaunch(app)
                } label: {
                    HStack(spacing: 10) {
                        if let icon = app.icon {
                            Image(uiImage: icon).resizable().frame(width: 30, height: 30)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                        } else {
                            RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.1)).frame(width: 30, height: 30)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.displayName).font(.subheadline)
                            Text(app.bundleID).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle(L10n.t("Додатки ROM", "ROM apps", ru: "Приложения ROM", de: "ROM-Apps"))
        .toolbar { ToolbarItem(placement: .cancellationAction) {
            Button(L10n.t("Закрити", "Close", ru: "Закрыть", de: "Schließen")) { dismiss() }
        } }
    }
}

/// iOS-style settings for one ROM. Every field writes the profile the container hands to its guests.
struct RomSettingsView: View {
    let profileID: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roms = RomStore.shared
    @State private var draft: RomProfile?
    @State private var passcode = ""
    @State private var clipboard = ""

    private var profile: RomProfile { draft ?? (roms.profiles.first { $0.id == profileID } ?? roms.current) }

    var body: some View {
        NavigationStack {
            List {
                generalSection
                proxySection
                locationSection
                wallpaperSection
                securitySection
                clipboardSection
                snapshotsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(L10n.t("Налаштування ROM", "ROM Settings", ru: "Настройки ROM", de: "ROM-Einstellungen"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close", ru: "Закрыть", de: "Schließen")) { dismiss() }
                }
            }
            .onAppear { clipboard = profile.clipboard ?? "" }
        }
    }

    @ViewBuilder
    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private var generalSection: some View {
        Section {
            sectionTitle(L10n.t("Загальні", "General", ru: "Общие", de: "Allgemein"))
            HStack {
                Text(L10n.t("Назва ROM", "ROM name", ru: "Название ROM", de: "ROM-Name"))
                Spacer()
                Text(profile.name).foregroundStyle(.secondary)
            }
            HStack {
                Text(L10n.t("Keychain namespace", "Keychain namespace"))
                Spacer()
                Text(profile.keychainNamespace)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.accent)
            }
            TextField("Device Name", text: optionalBinding(\.deviceName))
            TextField(L10n.t("Модель", "Model", ru: "Модель", de: "Modell"), text: stringBinding(\.deviceModel))
            TextField(L10n.t("Версія iOS", "iOS version", ru: "Версия iOS", de: "iOS-Version"), text: stringBinding(\.iosVersion))
            TextField(L10n.t("Мова", "Language", ru: "Язык", de: "Sprache"), text: optionalBinding(\.language))
            TextField(L10n.t("Регіон", "Region", ru: "Регион", de: "Region"), text: optionalBinding(\.region))
            Picker(selection: optionalBinding(\.appearance)) {
                Text(L10n.t("Темне", "Dark", ru: "Тёмное", de: "Dunkel")).tag("dark" as String?)
                Text(L10n.t("Світле", "Light", ru: "Светлое", de: "Hell")).tag("light" as String?)
            } label: {
                Text(L10n.t("Оформлення", "Appearance", ru: "Оформление", de: "Erscheinungsbild"))
            }
        }
    }

    private var proxySection: some View {
        Section {
            sectionTitle(L10n.t("Проксі", "Proxy", ru: "Прокси", de: "Proxy"))
            TextField("http://host:port", text: stringBinding(\.proxy))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Text(L10n.t("HTTP або SOCKS5 для застосунків цього ROM.",
                        "HTTP or SOCKS5 for this ROM's apps.",
                        ru: "HTTP или SOCKS5 для приложений этого ROM.",
                        de: "HTTP oder SOCKS5 für die Apps dieses ROM."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var locationSection: some View {
        Section {
            sectionTitle(L10n.t("Геолокація", "Location Services", ru: "Геолокация", de: "Ortungsdienste"))
            TextField(L10n.t("Широта", "Latitude", ru: "Широта", de: "Breite"), text: latitudeBinding)
                .keyboardType(.numbersAndPunctuation)
            TextField(L10n.t("Довгота", "Longitude", ru: "Долгота", de: "Länge"), text: longitudeBinding)
                .keyboardType(.numbersAndPunctuation)
            TextField(L10n.t("Назва точки", "Place label", ru: "Название точки", de: "Ortsname"), text: labelBinding)
            Button(L10n.t("Без прив'язки до міста", "No pinned place", ru: "Без привязки к городу", de: "Kein Ort")) {
                var next = profile
                next.location = nil
                save(next)
            }
        }
    }

    private var wallpaperSection: some View {
        Section {
            sectionTitle(L10n.t("Шпалери", "Wallpaper", ru: "Обои", de: "Hintergrund"))
            ForEach(RomWallpaper.all) { wallpaper in
                Button {
                    var next = profile
                    next.wallpaper = wallpaper.id
                    save(next)
                } label: {
                    HStack(spacing: 10) {
                        LinearGradient(colors: wallpaper.colors, startPoint: .top, endPoint: .bottom)
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Text(wallpaper.title).foregroundStyle(.primary)
                        Spacer()
                        if (profile.wallpaper ?? "midnight") == wallpaper.id {
                            Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
        }
    }

    private var securitySection: some View {
        Section {
            sectionTitle(L10n.t("Face ID і код-пароль", "Face ID & Passcode", ru: "Face ID и код-пароль", de: "Face ID & Code"))
            SecureField(L10n.t("Новий код (порожньо — вимкнути)", "New code (empty to disable)",
                               ru: "Новый код (пусто — отключить)", de: "Neuer Code (leer zum Ausschalten)"),
                        text: $passcode)
                .keyboardType(.numberPad)
            Button(L10n.t("Зберегти код", "Save passcode", ru: "Сохранить код", de: "Code speichern")) {
                var next = profile
                next.faceIDPasscode = passcode.isEmpty ? nil : RomLock.hash(passcode)
                save(next)
                passcode = ""
            }
        }
    }

    private var clipboardSection: some View {
        Section {
            sectionTitle(L10n.t("Буфер обміну ROM", "ROM clipboard", ru: "Буфер обмена ROM", de: "ROM-Zwischenablage"))
            TextField(L10n.t("Текст цього ROM", "Text for this ROM", ru: "Текст этого ROM", de: "Text für dieses ROM"),
                      text: $clipboard)
            Button(L10n.t("Зберегти", "Save", ru: "Сохранить", de: "Speichern")) {
                var next = profile
                next.clipboard = clipboard
                save(next)
            }
        }
    }

    private var snapshotsSection: some View {
        Section {
            sectionTitle(L10n.t("Знімки даних", "Data snapshots", ru: "Снимки данных", de: "Daten-Schnappschüsse"))
            RomSnapshotsView(profileID: profileID)
        }
    }

    private var latitudeBinding: Binding<String> {
        Binding<String>(get: { () -> String in
            return self.latitudeText
        }, set: { (text: String) in
            let value: Double = Double(text) ?? 0
            self.setLatitude(value)
        })
    }

    private var longitudeBinding: Binding<String> {
        Binding<String>(get: { () -> String in
            return self.longitudeText
        }, set: { (text: String) in
            let value: Double = Double(text) ?? 0
            self.setLongitude(value)
        })
    }

    private var labelBinding: Binding<String> {
        Binding<String>(get: { () -> String in
            return self.labelText
        }, set: { (text: String) in
            self.setPlaceLabel(text)
        })
    }

    private var latitudeText: String {
        guard let value = profile.location?.latitude else { return "" }
        return "\(value)"
    }

    private var longitudeText: String {
        guard let value = profile.location?.longitude else { return "" }
        return "\(value)"
    }

    private var labelText: String {
        guard let value = profile.location?.label else { return "" }
        return value
    }

    private func setLatitude(_ value: Double) {
        var next = profile
        let longitude = next.location?.longitude ?? 0
        let label = next.location?.label ?? ""
        next.location = RomLocation(latitude: value, longitude: longitude, label: label)
        save(next)
    }

    private func setLongitude(_ value: Double) {
        var next = profile
        let latitude = next.location?.latitude ?? 0
        let label = next.location?.label ?? ""
        next.location = RomLocation(latitude: latitude, longitude: value, label: label)
        save(next)
    }

    private func setPlaceLabel(_ value: String) {
        var next = profile
        let latitude = next.location?.latitude ?? 0
        let longitude = next.location?.longitude ?? 0
        next.location = RomLocation(latitude: latitude, longitude: longitude, label: value)
        save(next)
    }

    private func stringBinding(_ key: WritableKeyPath<RomProfile, String>) -> Binding<String> {
        Binding<String>(get: { profile[keyPath: key] },
                set: { value in
                    var next = profile
                    next[keyPath: key] = value
                    save(next)
                })
    }

    private func optionalBinding(_ key: WritableKeyPath<RomProfile, String?>) -> Binding<String> {
        Binding<String>(get: { profile[keyPath: key] ?? "" },
                set: { value in
                    var next = profile
                    next[keyPath: key] = value.isEmpty ? nil : value
                    save(next)
                })
    }

    private func save(_ next: RomProfile) {
        draft = next
        roms.update(next)
    }
}

/// Per-app data snapshots of one ROM: make a zip of the app's data folder in this ROM and restore it later.
/// The same `RomStore.snapshot` / `restore` the container settings use, so both screens share the archive format.
struct RomSnapshotsView: View {
    let profileID: String
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var library = GuestLibraryPublisher.shared
    @State private var reloadToken = UUID()

    private var profile: RomProfile {
        roms.profiles.first { $0.id == profileID } ?? roms.current
    }

    var body: some View {
        Group {
            if library.apps.isEmpty {
                Text(L10n.t("У контейнері немає .ipa для знімків.", "No .ipa apps in the container to snapshot."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(library.apps) { app in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(app.displayName).font(.subheadline.weight(.semibold))
                            Spacer()
                            Button {
                                let previous = roms.currentID
                                if previous != profile.id { roms.activate(profile) }
                                _ = roms.snapshot(app: app)
                                reloadToken = UUID()
                            } label: {
                                Label(L10n.t("Знімок", "Snapshot", ru: "Снимок", de: "Schnappschuss"), systemImage: "camera")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                        }
                        let snapshots = roms.snapshots(for: app)
                        if snapshots.isEmpty {
                            Text(L10n.t("Знімків ще немає", "No snapshots yet"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(snapshots.enumerated()), id: \.offset) { pair in
                                HStack(spacing: 6) {
                                    Text(pair.element.lastPathComponent)
                                        .font(.system(size: 10, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer()
                                    Button(L10n.t("Відновити", "Restore", ru: "Восстановить", de: "Wiederherstellen")) {
                                        let previous = roms.currentID
                                        if previous != profile.id { roms.activate(profile) }
                                        _ = roms.restore(app: app, from: pair.element)
                                        reloadToken = UUID()
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .id("\(app.bundleID)-\(reloadToken.uuidString)")
                }
            }
            if !roms.statusLine.isEmpty {
                Text(roms.statusLine).font(.caption2).foregroundStyle(Theme.accent)
            }
        }
        .onAppear { library.reload() }
    }
}

/// The ROM creation card: name, device identity, language, region, appearance and wallpaper in one screen.
struct RomCreateView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roms = RomStore.shared

    @State private var name = ""
    @State private var deviceName = ""
    @State private var language = "Українська"
    @State private var region = "Україна"
    @State private var appearance = "dark"
    @State private var wallpaper = "midnight"
    @State private var deviceModel = "iPhone15,2"
    @State private var copyData = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(L10n.t("Новий ROM", "New ROM", ru: "Новый ROM", de: "Neues ROM"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField(L10n.t("Назва", "Name", ru: "Название", de: "Name"), text: $name)
                    TextField("Device Name", text: $deviceName)
                    TextField(L10n.t("Модель", "Model", ru: "Модель", de: "Modell"), text: $deviceModel)
                }
                Section {
                    TextField(L10n.t("Мова", "Language", ru: "Язык", de: "Sprache"), text: $language)
                    TextField(L10n.t("Регіон", "Region", ru: "Регион", de: "Region"), text: $region)
                    Picker(selection: $appearance) {
                        Text(L10n.t("Темне", "Dark", ru: "Тёмное", de: "Dunkel")).tag("dark")
                        Text(L10n.t("Світле", "Light", ru: "Светлое", de: "Hell")).tag("light")
                    } label: {
                        Text(L10n.t("Оформлення", "Appearance", ru: "Оформление", de: "Erscheinungsbild"))
                    }
                    Toggle(L10n.t("Скопіювати дані активного", "Copy the active ROM's data", ru: "Скопировать данные активного", de: "Daten des aktiven ROM kopieren"), isOn: $copyData)
                } header: {
                    Text(L10n.t("Система", "System", ru: "Система", de: "System"))
                }
                Section {
                    Text(L10n.t("Шпалери", "Wallpaper", ru: "Обои", de: "Hintergrund"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                        ForEach(RomWallpaper.all) { item in
                            Button { wallpaper = item.id } label: {
                                LinearGradient(colors: item.colors, startPoint: .top, endPoint: .bottom)
                                    .frame(height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10)
                                        .stroke(wallpaper == item.id ? Theme.accent : Color.clear, lineWidth: 2))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(L10n.t("Створити ROM", "Create a ROM", ru: "Создать ROM", de: "ROM erstellen"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Скасувати", "Cancel", ru: "Отмена", de: "Abbrechen")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Створити", "Create", ru: "Создать", de: "Erstellen")) {
                        let created = roms.create(name: name.isEmpty ? "ROM" : name, copying: copyData)
                        var profile = created
                        profile.deviceName = deviceName
                        profile.deviceModel = deviceModel
                        profile.language = language
                        profile.region = region
                        profile.appearance = appearance
                        profile.wallpaper = wallpaper
                        roms.update(profile)
                        roms.activate(profile)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
