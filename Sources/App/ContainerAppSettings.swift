import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Everything the container tab can change about one guest: its launch flags, its data folder for the active ROM,
/// backups, the identity its apps report, its proxy and location, and whether it is hidden or locked.
///
/// Each switch is written into the app's own `LCAppInfo.plist` (the file the embedded runtime reads) or into the
/// ROM's `LCContainerInfo.plist`. The two identity switches are honest about their reach: the iOS version reaches
/// the runtime's `spoofSDKVersion` dyld hook, while the device model is recorded for the runtime and shown here,
/// because the machine-model hook is not part of the vendored runtime.
struct ContainerAppSettings: View {
    let app: GuestApp

    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var roms = RomStore.shared

    @State private var info: [String: Any] = [:]
    @State private var remark = ""
    @State private var showTweakPicker = false
    @State private var showSnapshotImporter = false
    @State private var snapshotURL: URL?
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var locationLabel = ""
    @State private var showMap = false
    @State private var phoneBusy = false
    @State private var phoneMessage = ""
    @State private var tweakBusy = false
    @State private var tweakMessage = ""

    private var activeROM: RomProfile { roms.current }

    var body: some View {
        NavigationStack {
            Form {
                launchSection
                phoneSection
                identitySection
                locationSection
                dataSection
                privacySection
                if let report = IPAInspector.cachedReport(for: app.appURL) {
                    inspectSection(report)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(app.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Готово", "Done")) { dismiss() }
                }
            }
            .onAppear(perform: load)
            .fileImporter(isPresented: $showTweakPicker,
                          // A tweak can arrive as the `.deb` package or as the bare `.dylib` out of it.
                          allowedContentTypes: [UTType(filenameExtension: "deb") ?? .data,
                                                UTType(filenameExtension: "dylib") ?? .data,
                                                .data]) { result in
                if case .success(let url) = result { prepareTweaks(from: url) }
            }
            .fileImporter(isPresented: $showSnapshotImporter,
                          allowedContentTypes: [UTType(filenameExtension: "zip") ?? .data, .data]) { result in
                if case .success(let url) = result { snapshotURL = url }
            }
            .sheet(isPresented: $showMap) {
                LocationPicker(initial: currentLocation) { picked in
                    latitude = String(format: "%.6f", picked.latitude)
                    longitude = String(format: "%.6f", picked.longitude)
                    locationLabel = picked.label
                    saveLocation()
                    showMap = false
                }
                .presentationDetents([.large])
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

    // MARK: Sections

    /// «Встановити на iPhone»: ZSign signs the container's .app with the imported certificate and the in-process
    /// sideloader uploads it to installation_proxy — the same path the SideBot page uses for a phone install.
    private var phoneSection: some View {
        Section {
            Button {
                phoneBusy = true
                phoneMessage = L10n.t("Підписую ZSign і встановлюю на iPhone…", "Signing with ZSign and installing on the iPhone…")
                Task { @MainActor in
                    let result = await PhoneInstaller.installToPhone(app) { line in
                        Task { @MainActor in phoneMessage = line }
                    }
                    phoneBusy = false
                    switch result {
                    case .success(let text):
                        phoneMessage = L10n.t("Встановлено на iPhone: \(app.displayName)", "Installed on the iPhone: \(app.displayName)")
                        model.statusLine = text
                    case .failure(let failure):
                        phoneMessage = failure.message
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if phoneBusy { ProgressView().controlSize(.small) }
                    Label(L10n.t("Встановити на iPhone", "Install on the iPhone"), systemImage: "iphone.and.arrow.forward")
                }
            }
            .disabled(phoneBusy)
            if !phoneMessage.isEmpty {
                Text(phoneMessage).font(.caption2).foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("На iPhone", "On the iPhone"))
        } footer: {
            Text(L10n.t("Підписує цей .app сертифікатом із Keychain (ZSign) і встановлює через вбудований sideloader (через LocalDevVPN).",
                        "Signs this .app with the Keychain certificate (ZSign) and installs it through the built-in sideloader (via LocalDevVPN)."))
        }
    }

    private var launchSection: some View {
        Section {
            Toggle(isOn: binding("isJITNeeded")) {
                Label(L10n.t("Потрібен JIT", "Needs JIT"), systemImage: "bolt.fill")
            }
            Toggle(isOn: binding("helperProcessesSupport")) {
                Label(L10n.t("Допоміжні процеси", "Helper processes"), systemImage: "square.stack.3d.down.right")
            }
            Toggle(isOn: binding("fixFilePickerNew")) {
                Label(L10n.t("Виправити вибір файлів", "Fix the file picker"), systemImage: "folder.badge.gearshape")
            }
            Toggle(isOn: binding("fixLocalNotification")) {
                Label(L10n.t("Виправити локальні сповіщення", "Fix local notifications"), systemImage: "bell.badge")
            }
            Toggle(isOn: binding("fixBackgroundTaskIdentifiers")) {
                Label(L10n.t("Фонові задачі", "Background tasks"), systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                model.sheet = nil
                Task { await model.launch(app, jit: AppInfoStore.flag("isJITNeeded", in: info)) }
                dismiss()
            } label: {
                Label(L10n.t("Запустити зараз", "Launch now"), systemImage: "play.fill")
            }
        } header: {
            Text(L10n.t("Запуск", "Launch"))
        } footer: {
            Text(L10n.t("Прапорці зберігаються в LCAppInfo.plist цього додатка — те саме місце, звідки їх читає вбудований рушій.",
                        "The flags are stored in this app's LCAppInfo.plist — the same file the embedded runtime reads."))
        }
    }

    private var identitySection: some View {
        Section {
            Picker(selection: bindingString("SBDeviceModel")) {
                Text(L10n.t("Як на пристрої", "As on the device")).tag("")
                ForEach(DeviceModelCatalog.models) { device in
                    Text(device.title).tag(device.id)
                }
            } label: {
                Label(L10n.t("Модель iPhone", "iPhone model"), systemImage: "iphone")
            }

            Picker(selection: bindingString("SBIOSVersion")) {
                Text(L10n.t("Як на пристрої", "As on the device")).tag("")
                ForEach(["16.7", "17.0", "17.4", "18.0", "18.4", "26.0"], id: \.self) { version in
                    Text("iOS \(version)").tag(version)
                }
            } label: {
                Label(L10n.t("Версія iOS", "iOS version"), systemImage: "number")
            }
            .onChange(of: AppInfoStore.string("SBIOSVersion", in: info)) { _, value in
                if let sdk = AppInfoStore.sdkVersion(from: value) {
                    AppInfoStore.set("spoofSDKVersion", NSNumber(value: sdk), appURL: app.appURL)
                } else {
                    AppInfoStore.set("spoofSDKVersion", nil, appURL: app.appURL)
                }
                info = AppInfoStore.read(app.appURL)
            }

            TextField(L10n.t("Проксі цього ROM", "This ROM's proxy"), text: bindingString("SBProxy"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())

            TextField(L10n.t("Примітка", "Remark"), text: $remark)
                .onSubmit { AppInfoStore.set("remark", remark.isEmpty ? nil : remark, appURL: app.appURL) }
        } header: {
            Text(L10n.t("Оточення", "Identity"))
        } footer: {
            Text(L10n.t("Версія iOS доходить до рушія як spoofSDKVersion (dyld-хук уже є у вбудованому контейнері). Модель iPhone і проксі записуються для ROM і показуються тут; їхні хуки в цій збірці не ввімкнені — це чесно позначено, а не видано за робоче.",
                        "The iOS version reaches the runtime as spoofSDKVersion (that dyld hook ships with the embedded container). The iPhone model and the proxy are recorded for the ROM and shown here; their hooks are not enabled in this build, which is stated rather than implied."))
        }
    }

    private var locationSection: some View {
        Section {
            if let location = currentLocation {
                HStack(spacing: 8) {
                    Image(systemName: "mappin.and.ellipse").foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(location.label.isEmpty ? L10n.t("Обрана точка", "Picked point") : location.label)
                            .font(.footnote.weight(.medium))
                        Text(String(format: "%.5f, %.5f", location.latitude, location.longitude))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            } else {
                Text(L10n.t("Геолокація не задана — нейтральний дефолт, без прив'язки до міста.",
                            "No location is set — the neutral default, tied to no city."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                showMap = true
            } label: {
                Label(L10n.t("Обрати на карті", "Pick on the map"), systemImage: "map")
            }
            if currentLocation != nil {
                Button(role: .destructive) {
                    AppInfoStore.set("SBLocation", nil, appURL: app.appURL)
                    applyLocationToROM(nil)
                    info = AppInfoStore.read(app.appURL)
                } label: {
                    Label(L10n.t("Прибрати геолокацію", "Clear the location"), systemImage: "mappin.slash")
                }
            }
        } header: {
            Text(L10n.t("Геолокація", "Location"))
        } footer: {
            Text(L10n.t("Точка зберігається для цього додатка в активному ROM. Підміна CLLocationManager у цій збірці не ввімкнена.",
                        "The point is stored for this app in the active ROM. CLLocationManager spoofing is not enabled in this build."))
        }
    }

    private var dataSection: some View {
        Section {
            HStack {
                Label(L10n.t("Тека даних", "Data folder"), systemImage: "folder")
                Spacer()
                Text(app.dataUUID.isEmpty ? "—" : String(app.dataUUID.prefix(8)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Button {
                UIPasteboard.general.string = RuntimePaths.data.appendingPathComponent(app.dataUUID).path
            } label: {
                Label(L10n.t("Скопіювати шлях", "Copy the path"), systemImage: "doc.on.doc")
            }
            Button {
                if let url = roms.snapshot(app: app) {
                    SideBotShare.present(items: [url])
                }
            } label: {
                Label(L10n.t("Зробити знімок даних", "Snapshot the data"), systemImage: "camera.aperture")
            }
            let saved = roms.snapshots(for: app)
            if !saved.isEmpty {
                Menu {
                    ForEach(saved, id: \.self) { url in
                        Button {
                            if let error = roms.restore(app: app, from: url) { model.errorMessage = error }
                        } label: {
                            Label(url.lastPathComponent, systemImage: "clock.arrow.circlepath")
                        }
                    }
                } label: {
                    Label(L10n.t("Відновити зі знімка (\(saved.count))", "Restore a snapshot (\(saved.count))", ru: "Восстановить со снимка (\(saved.count))", de: "Aus Snapshot wiederherstellen (\(saved.count))"),
                          systemImage: "arrow.uturn.backward")
                }
            }
            Button {
                showTweakPicker = true
            } label: {
                Label(L10n.t("Імпорт твіка (.deb / .dylib)", "Import a tweak (.deb / .dylib)"), systemImage: "shippingbox.and.arrow.backward")
            }
            let tweakFolder = AppInfoStore.string("LCTweakFolder", in: info)
            if !tweakFolder.isEmpty {
                Text(tweakFolder).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }

            tweakListRows
            if tweaksActive {
                Button(role: .destructive) {
                    disableTweaks()
                } label: {
                    Label(L10n.t("Вимкнути твіки для цього додатка", "Turn tweaks off for this app"), systemImage: "xmark.circle")
                }
                .disabled(tweakBusy)
            }
            if !tweakMessage.isEmpty {
                Text(tweakMessage).font(.caption2).foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("Дані та твіки", "Data and tweaks"))
        } footer: {
            Text(L10n.t("Знімок — це .zip теки даних у цьому ROM; відновлення зберігає попередню теку як .before-restore. Твік — це .deb або сирий .dylib: обидва лягають у теку твіків цього додатка, а .dylib ще й у спільну теку, звідки його бере лоадер. Увімкнення твіка автоматично підписує .dylib вашим сертифікатом і перепідписує додаток; поки твіки не вибрані, TweakLoader у додаток не вшивається. Усі твіки й репозиторії — на сторінці SideBot → Налаштування → Репозиторії твіків.",
                        "A snapshot is a .zip of the app's data folder in this ROM; restoring keeps the previous folder as .before-restore. A tweak is a .deb or a bare .dylib: both land in this app's tweak folder, and the .dylib also in the shared folder the loader reads. Enabling a tweak signs the .dylib with your certificate and re-signs the app; while no tweak is selected, TweakLoader is not injected into the app. All tweaks and repositories are on the SideBot page → Settings → Tweak repositories."))
        }
    }

    // MARK: Tweaks list (dylibs in Documents/Tweaks and the app's tweak folders)

    private var tweaksActive: Bool {
        !AppInfoStore.flag("dontInjectTweakLoader", in: info) && !AppInfoStore.flag("dontLoadTweakLoader", in: info)
    }

    private var rootDylibNames: [String] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: RuntimePaths.tweaks, includingPropertiesForKeys: nil)) ?? []
        return items.map(\.lastPathComponent)
            .filter { $0.hasSuffix(".dylib") && $0 != "TweakLoader.dylib" }
            .sorted()
    }

    private var attachedTweakFolder: String {
        AppInfoStore.string("LCTweakFolder", in: info)
    }

    @ViewBuilder
    private var tweakListRows: some View {
        let packages = TweaksInstaller.installed().filter { $0.folder == app.bundleID || $0.folder == "shared" }
        if rootDylibNames.isEmpty && packages.isEmpty {
            Text(L10n.t("У теці твіків поки немає .dylib — імпортуйте .deb/.dylib або додайте твік із Репозиторіїв твіків на сторінці SideBot.",
                        "No .dylib in the tweaks folder yet — import a .deb/.dylib or add one from Tweak repositories on the SideBot page."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if !rootDylibNames.isEmpty {
            Text(L10n.t("Доступні .dylib (Documents/Tweaks)", "Available .dylib (Documents/Tweaks)"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(rootDylibNames, id: \.self) { name in
                Button {
                    enableTweaks(folder: nil)
                } label: {
                    HStack {
                        Image(systemName: tweaksActive ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(tweaksActive ? .green : .secondary)
                        Text(name).font(.callout.monospaced())
                        Spacer()
                        if name == "SideBotAgent.dylib" {
                            Text(L10n.t("вбудований", "built-in")).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(tweakBusy || !TweaksInstaller.loaderAvailable)
            }
        }
        if !packages.isEmpty {
            Text(L10n.t("Твіки цього додатка та спільні", "This app's and shared tweaks"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(packages, id: \.id) { item in
                let relative = "\(item.folder)/\(item.package)"
                let attached = attachedTweakFolder == relative
                Button {
                    enableTweaks(folder: attached ? nil : relative)
                } label: {
                    HStack {
                        Image(systemName: attached ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(attached ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.package).font(.callout)
                            Text(item.folder == "shared" ? L10n.t("спільний", "shared") : item.folder)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !item.dylibs.isEmpty {
                            Text(item.dylibs.joined(separator: ", "))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .disabled(tweakBusy || !TweaksInstaller.loaderAvailable)
            }
        }
        if !TweaksInstaller.loaderAvailable {
            Text(L10n.t("TweakLoader.dylib відсутній у Documents/Tweaks — перевстановіть SideBot.ipa.",
                        "TweakLoader.dylib is missing from Documents/Tweaks — reinstall SideBot.ipa."))
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    private func enableTweaks(folder: String?) {
        guard !tweakBusy else { return }
        tweakBusy = true
        tweakMessage = L10n.t("Підписую твік і додаток…", "Signing the tweak and the app…")
        AppInfoStore.mutate(app.appURL) { stored in
            if let folder { stored["LCTweakFolder"] = folder } else { stored.removeValue(forKey: "LCTweakFolder") }
            stored["SBTweaksEnabled"] = true
            stored["dontInjectTweakLoader"] = false
            stored["dontLoadTweakLoader"] = false
            stored["LCPatchRevision"] = 0
        }
        info = AppInfoStore.read(app.appURL)
        Task { @MainActor in
            let error = await GuestLibrary.shared.sign(path: app.appURL.path, force: true)
            info = AppInfoStore.read(app.appURL)
            tweakBusy = false
            if let error {
                tweakMessage = L10n.t("Не вдалося підписати: \(error)", "Signing failed: \(error)")
                model.errorMessage = error
            } else {
                tweakMessage = L10n.t("Твіки ввімкнено, додаток перепідписано.", "Tweaks are on and the app was re-signed.")
            }
        }
    }

    private func disableTweaks() {
        guard !tweakBusy else { return }
        tweakBusy = true
        tweakMessage = L10n.t("Вимикаю твіки й перепідписую…", "Turning tweaks off and re-signing…")
        AppInfoStore.mutate(app.appURL) { stored in
            stored.removeValue(forKey: "LCTweakFolder")
            stored["SBTweaksEnabled"] = false
            stored["dontInjectTweakLoader"] = true
            stored["dontLoadTweakLoader"] = true
            stored["LCPatchRevision"] = 0
        }
        info = AppInfoStore.read(app.appURL)
        Task { @MainActor in
            let error = await GuestLibrary.shared.sign(path: app.appURL.path, force: true)
            info = AppInfoStore.read(app.appURL)
            tweakBusy = false
            if let error {
                tweakMessage = L10n.t("Не вдалося перепідписати: \(error)", "Re-signing failed: \(error)")
            } else {
                tweakMessage = L10n.t("Твіки вимкнено, додаток перепідписано.", "Tweaks are off and the app was re-signed.")
            }
        }
    }

    private var privacySection: some View {
        Section {
            Toggle(isOn: binding("isHidden")) {
                Label(L10n.t("Приховати додаток", "Hide the app"), systemImage: "eye.slash")
            }
            Toggle(isOn: binding("isLocked")) {
                Label(L10n.t("Замок під Face ID", "Lock behind Face ID"), systemImage: "faceid")
            }
            Toggle(isOn: binding("dontSign")) {
                Label(L10n.t("Не перепідписувати", "Do not re-sign"), systemImage: "signature")
            }
            Button(role: .destructive) {
                model.remove(app)
                dismiss()
            } label: {
                Label(L10n.t("Видалити додаток", "Uninstall"), systemImage: "trash")
            }
        } header: {
            Text(L10n.t("Приватність", "Privacy"))
        }
    }

    private func inspectSection(_ report: IPAInspector.Report) -> some View {
        Section {
            LabeledContent(L10n.t("Розмір", "Size"), value: report.sizeLabel)
            LabeledContent(L10n.t(".dylib", "Dylibs"), value: "\(report.dylibs.count)")
            if !report.appex.isEmpty {
                LabeledContent("PlugIns", value: report.appex.joined(separator: ", "))
            }
            if !report.entitlements.isEmpty {
                NavigationLink {
                    ScrollView {
                        Text(report.entitlements).font(.caption.monospaced()).padding()
                    }
                    .navigationTitle("Entitlements")
                } label: {
                    Label(L10n.t("Entitlements", "Entitlements"), systemImage: "checkmark.shield")
                }
            }
            if !report.appex.isEmpty {
                Button {
                    if let error = IPAInspector.cutExtensions(of: app) { model.errorMessage = error }
                } label: {
                    Label(L10n.t("Вирізати .appex", "Cut the .appex"), systemImage: "scissors")
                }
            }
        } header: {
            Text(L10n.t("Інспектор .ipa", "The .ipa inspector"))
        }
    }

    // MARK: Binding helpers

    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { AppInfoStore.flag(key, in: info) },
                set: { value in
                    AppInfoStore.set(key, value, appURL: app.appURL)
                    info = AppInfoStore.read(app.appURL)
                    if key == "isHidden" { GuestLibraryPublisher.shared.reload() }
                })
    }

    private func bindingString(_ key: String) -> Binding<String> {
        Binding(get: { AppInfoStore.string(key, in: info) },
                set: { value in
                    AppInfoStore.set(key, value.isEmpty ? nil : value, appURL: app.appURL)
                    info = AppInfoStore.read(app.appURL)
                    if key == "SBProxy" {
                        var profile = activeROM
                        profile.proxy = value
                        roms.update(profile)
                    }
                })
    }

    private var currentLocation: RomLocation? {
        guard let raw = info["SBLocation"] as? [String: Any],
              let lat = raw["lat"] as? Double, let lon = raw["lon"] as? Double else {
            return nil
        }
        return RomLocation(latitude: lat, longitude: lon, label: (raw["label"] as? String) ?? "")
    }

    // MARK: Loading and writing

    private func load() {
        info = AppInfoStore.read(app.appURL)
        remark = AppInfoStore.string("remark", in: info)
        if let report = IPAInspector.buildReport(for: app.appURL, bundleID: app.bundleID) {
            IPAInspector.storeReport(report, for: app.appURL)
        }
    }

    private func saveLocation() {
        guard let lat = Double(latitude), let lon = Double(longitude) else { return }
        let location: [String: Any] = ["lat": lat, "lon": lon, "label": locationLabel]
        AppInfoStore.set("SBLocation", location, appURL: app.appURL)
        applyLocationToROM(RomLocation(latitude: lat, longitude: lon, label: locationLabel))
    }

    private func applyLocationToROM(_ location: RomLocation?) {
        let url = RuntimePaths.data.appendingPathComponent(app.dataUUID, isDirectory: true)
            .appendingPathComponent("LCContainerInfo.plist")
        var container: [String: Any] = (NSDictionary(contentsOf: url) as? [String: Any]) ?? [:]
        if let location {
            container["sbLocation"] = ["lat": location.latitude, "lon": location.longitude, "label": location.label]
        } else {
            container.removeValue(forKey: "sbLocation")
        }
        if let data = try? PropertyListSerialization.data(fromPropertyList: container, format: .binary, options: 0) {
            try? data.write(to: url)
        }
    }

    private func prepareTweaks(from url: URL) {
        // Unpacking reads the whole package and writes every file into Documents: off the main actor, so the screen
        // stays live while it runs.
        Task {
            let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                do { return .success(try TweaksInstaller.install(picked: url, for: app)) }
                catch { return .failure(error) }
            }.value
            switch outcome {
            case .success(let folder):
                AppInfoStore.mutate(app.appURL) { info in
                    // TweakLoader resolves LCTweakFolder relative to Documents/Tweaks, so the folder is stored as
                    // `<bundle id or shared>/<package>`, the layout TweaksInstaller wrote.
                    let parent = folder.deletingLastPathComponent().lastPathComponent
                    info["LCTweakFolder"] = parent.isEmpty ? folder.lastPathComponent : "\(parent)/\(folder.lastPathComponent)"
                    info["SBTweaksEnabled"] = true
                    info["dontInjectTweakLoader"] = false
                    info["dontLoadTweakLoader"] = false
                    info["LCPatchRevision"] = 0
                }
                info = AppInfoStore.read(app.appURL)
                let signError = await GuestLibrary.shared.sign(path: app.appURL.path, force: true)
                model.statusLine = L10n.t("Твік встановлено у \(folder.lastPathComponent)", "The tweak is installed in \(folder.lastPathComponent)", ru: "Твик установлен в \(folder.lastPathComponent)", de: "Tweak-Set in \(folder.lastPathComponent)")
                if let signError {
                    model.errorMessage = signError
                    tweakMessage = L10n.t("Твік встановлено, але підпис не вдався: \(signError)", "The tweak is installed, but signing failed: \(signError)")
                } else {
                    tweakMessage = L10n.t("Твік встановлено, .dylib підписано сертифікатом, додаток перепідписано.", "The tweak is installed, the .dylib is signed with the certificate, and the app was re-signed.")
                }
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Map picker

/// A map the user pans to the point they want; the crosshair in the middle is the selection.
struct LocationPicker: View {
    let initial: RomLocation?
    let onPick: (RomLocation) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var coordinate: CLLocationCoordinate2D
    @State private var label = ""

    init(initial: RomLocation?, onPick: @escaping (RomLocation) -> Void) {
        self.initial = initial
        self.onPick = onPick
        let start = initial.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            ?? CLLocationCoordinate2D(latitude: 0, longitude: 0)
        _coordinate = State(initialValue: start)
        _label = State(initialValue: initial?.label ?? "")
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MapView(coordinate: $coordinate)
                    .ignoresSafeArea(edges: .bottom)
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .shadow(radius: 3)
                    .allowsHitTesting(false)
                VStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Text(String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
                            .font(.caption.monospaced())
                            .foregroundStyle(.white)
                        TextField(L10n.t("Назва точки (необов'язково)", "Point name (optional)"), text: $label)
                            .textFieldStyle(.roundedBorder)
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding()
                }
            }
            .navigationTitle(L10n.t("Точка на карті", "A point on the map"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Скасувати", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Обрати", "Pick")) {
                        onPick(RomLocation(latitude: coordinate.latitude,
                                           longitude: coordinate.longitude,
                                           label: label))
                        dismiss()
                    }
                }
            }
        }
    }
}

/// MKMapView wrapped so the camera centre is the selection: panning moves the point under the crosshair.
struct MapView: UIViewRepresentable {
    @Binding var coordinate: CLLocationCoordinate2D

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = false
        map.pointOfInterestFilter = .excludingAll
        let span = MKCoordinateSpan(latitudeDelta: 0.15, longitudeDelta: 0.15)
        map.setRegion(MKCoordinateRegion(center: coordinate, span: span), animated: false)
        context.coordinator.attach(to: map)
        return map
    }

    func updateUIView(_ uiView: MKMapView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(coordinate: $coordinate)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        private let coordinate: Binding<CLLocationCoordinate2D>
        private weak var map: MKMapView?

        init(coordinate: Binding<CLLocationCoordinate2D>) {
            self.coordinate = coordinate
        }

        func attach(to map: MKMapView) {
            self.map = map
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(moved(_:)))
            recognizer.numberOfTapsRequired = 1
            map.addGestureRecognizer(recognizer)
            NotificationCenter.default.addObserver(self, selector: #selector(moved(_:)),
                                                   name: NSNotification.Name("MKMapViewRegionDidChange"),
                                                   object: map)
        }

        @objc private func moved(_ sender: Any) {
            guard let map else { return }
            coordinate.wrappedValue = map.centerCoordinate
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            coordinate.wrappedValue = mapView.centerCoordinate
        }
    }
}
