import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsTab: View {
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss

    @State private var showP12Importer = false
    @State private var showPairingImporter = false
    @State private var password = ""
    @State private var pendingCertificate: URL?
    @State private var showPasswordSheet = false
    @State private var serverDraft = ""
    @State private var copied: String?

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                signingSection
                loopbackSection
                localDevSection
                keepAliveSection
                liveActivitySection
                filesSection
                commandsSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(L10n.t("Налаштування", "Settings"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .onAppear { serverDraft = model.serverURL }
            .onChange(of: model.pendingP12URL) { _, url in
                guard let url else { return }
                pendingCertificate = url
                password = ""
                showPasswordSheet = true
            }
            .fileImporter(isPresented: $showP12Importer,
                          allowedContentTypes: [UTType(filenameExtension: "p12") ?? .data, .data]) { result in
                if case .success(let url) = result {
                    pendingCertificate = url
                    password = ""
                    showPasswordSheet = true
                }
            }
            .fileImporter(isPresented: $showPairingImporter,
                          allowedContentTypes: [UTType(filenameExtension: "mobiledevicepairing") ?? .data, .data]) { result in
                if case .success(let url) = result {
                    model.importPairing(fileURL: url)
                }
            }
            .sheet(isPresented: $showPasswordSheet) {
                passwordSheet
                    .presentationDetents([.height(260)])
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

    private var serverSection: some View {
        Section {
            TextField("http://127.0.0.1:8080", text: $serverDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())
            Button(L10n.t("Зберегти адресу", "Save address")) {
                model.saveServerURL(serverDraft)
                NotificationCenter.default.post(name: .sideBotServerChanged, object: nil)
            }
        } header: {
            Text(L10n.t("Сервер SideBot", "SideBot server"))
        } footer: {
            Text(L10n.t("Локальний SideBot слухає 127.0.0.1:8080; sidehost — власна адреса.",
                        "A local SideBot listens on 127.0.0.1:8080; a sidehost has its own address."))
        }
    }

    private var signingSection: some View {
        Section {
            HStack {
                Image(systemName: model.certificate == nil ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .foregroundStyle(model.certificate == nil ? .orange : Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.certificate == nil
                         ? L10n.t("Сертифікат не імпортовано", "No certificate imported")
                         : L10n.t("Team \(model.certificate?.teamID ?? "—")", "Team \(model.certificate?.teamID ?? "—")"))
                        .font(.subheadline.weight(.semibold))
                    if let days = model.certificate?.daysRemaining {
                        Text(L10n.t("\(days) дн. до кінця", "\(days) days left"))
                            .font(.caption)
                            .foregroundStyle(days <= 7 ? .orange : .secondary)
                    } else if model.certificate != nil {
                        Text(L10n.t("Термін дії невідомий", "Expiry unknown")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Button {
                showP12Importer = true
            } label: {
                Label(L10n.t("Імпорт .p12", "Import .p12"), systemImage: "key.horizontal.fill")
            }

            if model.certificate != nil {
                Button {
                    Task { await self.model.validateCertificate() }
                } label: {
                    Label(L10n.t("Перевірити сертифікат", "Check certificate"), systemImage: "checkmark.shield")
                }
                Button {
                    Task { await self.model.refreshAll() }
                } label: {
                    Label(L10n.t("Підписати всі додатки", "Re-sign every app"), systemImage: "signature")
                }
                .disabled(model.busy)
                Button(role: .destructive) {
                    model.removeCertificate()
                } label: {
                    Label(L10n.t("Прибрати сертифікат", "Remove certificate"), systemImage: "trash")
                }
            }
        } header: {
            Text(L10n.t("Підпис", "Signing"))
        } footer: {
            Text(L10n.t("Гостьові .ipa підписуються цим .p12 і запускаються в LiveProcess. Візьміть той самий сертифікат, яким підписано SideBot (SideStore → My Apps), інакше гостьові бібліотеки не завантажаться.",
                        "Guest .ipa files are signed with this .p12 and run in LiveProcess. Use the same certificate SideBot itself is signed with (SideStore → My Apps), or the guest libraries will not load."))
        }
    }

    private var localDevSection: some View {
        Section {
            Button {
                model.sheet = .localDev
            } label: {
                HStack {
                    Label(L10n.t("Локальна мережа без VPN", "Local network without a VPN"), systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text(L10n.t("mDNS/Bonjour: _apple-mobdev2, _remotepairing, _http. Паринг і керування в тій самій Wi-Fi, без тунелю.",
                        "mDNS/Bonjour: _apple-mobdev2, _remotepairing, _http. Pairing and control on the same Wi-Fi, no tunnel."))
        }
    }

    private var keepAliveSection: some View {
        Section {
            Picker(L10n.t("Режим", "Mode"), selection: Binding(get: { model.keeper.mode },
                                                              set: { model.setKeepAlive($0) })) {
                ForEach(KeepAliveMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Toggle(isOn: Binding(get: { model.keeper.mode.wantsAudio },
                                 set: { on in
                                     let mode = model.keeper.mode
                                     model.setKeepAlive(on ? (mode == .location ? .both : .audio)
                                                           : (mode == .both ? .location : .off))
                                 })) {
                Label(L10n.t("Тримати фон (Аудіо)", "Keep alive (Audio)"), systemImage: "waveform")
            }
            Toggle(isOn: Binding(get: { model.keeper.mode.wantsLocation },
                                 set: { on in
                                     let mode = model.keeper.mode
                                     model.setKeepAlive(on ? (mode == .audio ? .both : .location)
                                                           : (mode == .both ? .audio : .off))
                                 })) {
                Label(L10n.t("Тримати фон (Локація)", "Keep alive (Location)"), systemImage: "location.fill")
            }
            if let message = model.keeper.lastMessage {
                Text(message).font(.caption2).foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("Утримання фону", "Background keep-alive"))
        } footer: {
            Text(L10n.t("Аудіо: AVAudioSession .playback із тихим зацикленим треком нульової гучності. Локація: безперервні оновлення з allowsBackgroundLocationUpdates. Обидва режими входять у UIBackgroundModes (audio, location, fetch).",
                        "Audio: AVAudioSession .playback with a silent looping zero-volume track. Location: continuous updates with allowsBackgroundLocationUpdates. Both are declared in UIBackgroundModes (audio, location, fetch)."))
        }
    }

    private var loopbackSection: some View {
        Section {
            LoopbackVPNButton()
            ForEach(LoopbackVPN.targets) { target in
                HStack(spacing: 8) {
                    Text(target.title).font(.caption.weight(.medium))
                    Text(target.scheme).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if !LoopbackVPN.anyInstalled {
                Text(L10n.t("Жодного з цих застосунків не встановлено — кнопка спробує кожен по черзі.",
                            "None of these apps is installed — the button tries each in turn."))
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(L10n.t("Loopback VPN · 10.7.0.1", "Loopback VPN · 10.7.0.1"))
        } footer: {
            Text(L10n.t("Один тап відкриває тунель через localdevvpn://enable?scheme=sidebot, далі wireguard:// або clashmi://, і повертає вас у SideBot.",
                        "One tap opens the tunnel via localdevvpn://enable?scheme=sidebot, then wireguard:// or clashmi://, and brings you back to SideBot."))
        }
    }

    private var liveActivitySection: some View {
        Section {
            Toggle(isOn: Binding(get: { LiveActivityManager.shared.isEnabled },
                                 set: { on in
                                     LiveActivityManager.shared.isEnabled = on
                                     if on { model.updateLiveActivity() } else { LiveActivityManager.shared.stopAll() }
                                 })) {
                Label(L10n.t("Live Activity / Dynamic Island", "Live Activity / Dynamic Island"), systemImage: "bolt.badge.clock.fill")
            }
        } footer: {
            Text(L10n.t("Показує стан SideBot, запущений додаток і дні сертифіката на екрані блокування та в Dynamic Island.",
                        "Shows SideBot's state, the running app and certificate days on the Lock Screen and in the Dynamic Island."))
        }
    }

    private var filesSection: some View {
        Section {
            Button {
                showPairingImporter = true
            } label: {
                Label(L10n.t("Імпорт файлу парування", "Import pairing file"), systemImage: "link.badge.plus")
            }
            ForEach(model.pairingFiles, id: \.self) { name in
                Label(name, systemImage: "doc.text")
                    .font(.caption.monospaced())
            }
            if let pending = model.pendingPairingName {
                Text(L10n.t("Отримано: \(pending)", "Received: \(pending)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("Файли", "Files"))
        } footer: {
            Text(L10n.t("Відкривайте .ipa, .p12 і .mobiledevicepairing через «Відкрити в SideBot» у Файлах або Share Sheet. Файл парування зберігається в Documents/Pairing (цей рантайм його не використовує).",
                        "Open .ipa, .p12 and .mobiledevicepairing with “Open in SideBot” in Files or the Share Sheet. A pairing file is stored in Documents/Pairing (this runtime does not consume it)."))
        }
    }

    private var commandsSection: some View {
        Section {
            ForEach(DeepLinkCatalog.entries, id: \.scheme) { entry in
                Button {
                    UIPasteboard.general.string = entry.scheme
                    copied = entry.scheme
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.scheme)
                            .font(.caption.monospaced())
                            .foregroundStyle(Theme.accent)
                        Text(entry.purpose)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(L10n.t("Команди та URL-схеми", "Commands and URL schemes"))
        } footer: {
            Text(copied == nil
                 ? L10n.t("Торкніться, щоб скопіювати. Ті самі дії є в застосунку «Команди».",
                          "Tap to copy. The same actions are in the Shortcuts app.")
                 : L10n.t("Скопійовано: \(copied!)", "Copied: \(copied!)"))
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("SideBot", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
            LabeledContent("Runtime", value: "LiveContainer · LiveProcess")
            LabeledContent("Bundle", value: Bundle.main.bundleIdentifier ?? "—")
            Link(destination: URL(string: "https://github.com/Sideb0t/SideBot-iOS")!) {
                Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
            }
        } header: {
            Text(L10n.t("Про додаток", "About"))
        }
    }

    private var passwordSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(pendingCertificate?.lastPathComponent ?? ".p12")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                SecureField(L10n.t("Пароль .p12", ".p12 password"), text: $password)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Spacer()
            }
            .padding()
            .navigationTitle(L10n.t("Пароль сертифіката", "Certificate password"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Скасувати", "Cancel")) { showPasswordSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Імпортувати", "Import")) {
                        guard let url = pendingCertificate else { return }
                        showPasswordSheet = false
                        Task {
                            if let error = await self.model.importCertificate(fileURL: url, password: password) {
                                self.model.errorMessage = error
                            }
                        }
                    }
                }
            }
            .onAppear {
                // A .p12 that arrived through onOpenURL waits here too.
                if pendingCertificate == nil { pendingCertificate = model.pendingP12URL }
            }
        }
    }
}
