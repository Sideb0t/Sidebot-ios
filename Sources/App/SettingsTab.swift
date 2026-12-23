import AppIntents
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsTab: View {
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss

    @State private var showP12Importer = false
    @State private var showPairingImporter = false
    @State private var showProvisionImporter = false
    @State private var showMobileconfigImporter = false
    @State private var password = ""
    @State private var pendingCertificate: URL?
    @State private var showPasswordSheet = false
    @State private var serverDraft = ""
    @State private var copied: String?
    @State private var provisionInfo: String?
    @State private var otaReflectorDraft = OTAEndpoint.reflectorSetting()
    @State private var telegramTokenDraft = ""

    @ObservedObject private var scheduler = SideBotScheduler.shared
    @ObservedObject private var ota = OTAStore.shared
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var mcp = MCPServer.shared
    @ObservedObject private var telegram = TelegramBotEngine.shared
    @AppStorage("sidebot.floating.backButton") private var floatingBackButton = true
    /// The same idea for a guest that owns the whole screen: one draggable glass «Назад» instead of a bar.
    @AppStorage("sidebot.fullscreen.backButton") private var fullScreenBackButton = true

    var body: some View {
        NavigationStack {
            Form {
                languageSection
                localServerSection
                telegramSection
                webUpdateSection
                signingSection
                AppleIDSettingsView()
                LocalAnisetteSettingsView()
                otaSection
                reminderSection
                keepAliveSection
                deviceApps
                multitaskSection
                tailcatSection
                filesSection
                TweaksView()
                romSection
                loopbackSection
                localDevSection
                liveActivitySection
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        copyLog()
                    } label: {
                        Label(L10n.t("Копіювати лог", "Copy the log"), systemImage: "doc.on.doc")
                    }
                }
            }
            .onAppear {
                serverDraft = model.serverURL
                scheduler.restore()
                otaReflectorDraft = OTAEndpoint.reflectorSetting()
                ota.reload()
            }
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
            .fileImporter(isPresented: $showProvisionImporter,
                          allowedContentTypes: [UTType(filenameExtension: "mobileprovision") ?? .data, .data]) { result in
                if case .success(let url) = result { importProvision(url) }
            }
            .fileImporter(isPresented: $showMobileconfigImporter,
                          allowedContentTypes: [UTType(filenameExtension: "mobileconfig") ?? .data, .data]) { result in
                if case .success(let url) = result { installMobileconfig(url) }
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

    // MARK: Language

    private var languageSection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(L10n.Language.allCases) { language in
                    Button {
                        L10n.setLanguage(language)
                        model.objectWillChange.send()
                        NotificationCenter.default.post(name: .sideBotLanguageChanged, object: nil)
                    } label: {
                        Text(language.short)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10)
                                .fill(L10n.language == language ? Theme.accent.opacity(0.22) : Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(L10n.language == language ? Theme.accent.opacity(0.6) : Color.clear))
                            .foregroundStyle(L10n.language == language ? Theme.accent : Color.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text(L10n.t("Мова інтерфейсу", "Interface language"))
        } footer: {
            Text(L10n.t("Одна мова для нативних вкладок і вшитих сторінок (sidebot.html має власні словники UK/RU/EN/DE).",
                        "One language for the native tabs and the bundled pages (sidebot.html carries its own UK/RU/EN/DE dictionaries)."))
        }
    }

    // MARK: Local server and MCP

    private var localServerSection: some View {
        Section {
            LocalBotControl()
                .padding(.vertical, 4)
            TextField("http://127.0.0.1:8080", text: $serverDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())
            Button(L10n.t("Зберегти адресу", "Save the address")) {
                model.saveServerURL(serverDraft)
                NotificationCenter.default.post(name: .sideBotServerChanged, object: nil)
            }
        } header: {
            Text(L10n.t("Локальний сервер", "Local server"))
        } footer: {
            Text(L10n.t("Локалка піднімається сама при старті застосунку. Кнопка вище запускає або перезапускає її в один тап — команди в терміналі не потрібні.",
                        "The local server comes up with the app. The button above starts or restarts it in one tap — no terminal commands."))
        }
    }

    // MARK: Telegram bot

    private var telegramStatusColor: Color {
        switch telegram.status {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return Color.white.opacity(0.35)
        }
    }

    private var telegramSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(telegramStatusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(telegram.statusLabel)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = telegram.message, !note.isEmpty {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if telegram.checking { ProgressView() }
            }

            Toggle(isOn: Binding(get: { telegram.enabled }, set: { telegram.setEnabled($0) })) {
                Label(L10n.t("Увімкнути Telegram-бота", "Enable the Telegram bot",
                             ru: "Включить Telegram-бота", de: "Telegram-Bot aktivieren"),
                      systemImage: "paperplane.fill")
            }

            SecureField(telegram.hasToken
                        ? L10n.t("BOT_TOKEN збережено — вставте новий, щоб замінити",
                                 "BOT_TOKEN saved — paste a new one to replace it",
                                 ru: "BOT_TOKEN сохранён — вставьте новый, чтобы заменить",
                                 de: "BOT_TOKEN gespeichert — fügen Sie ein neues ein, um es zu ersetzen")
                        : "BOT_TOKEN · 123456:ABC…",
                        text: $telegramTokenDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())

            Button {
                let raw = telegramTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return }
                if telegram.setToken(raw) { telegramTokenDraft = "" }
            } label: {
                Label(L10n.t("Зберегти токен", "Save the token", ru: "Сохранить токен", de: "Token speichern"),
                      systemImage: "key.fill")
            }
            .disabled(telegramTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            TextField("OWNER_ID · 123456789", text: Binding(get: { telegram.ownerID }, set: { telegram.setOwnerID($0) }))
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())

            HStack(spacing: 8) {
                ForEach(TelegramBotLanguage.allCases) { language in
                    Button {
                        telegram.setLanguage(language)
                    } label: {
                        Text(language.short)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10)
                                .fill(telegram.language == language ? Theme.accent.opacity(0.22) : Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(telegram.language == language ? Theme.accent.opacity(0.6) : Color.clear))
                            .foregroundStyle(telegram.language == language ? Theme.accent : Color.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                Task { await telegram.checkToken() }
            } label: {
                Label(L10n.t("Перевірити токен (getMe)", "Check the token (getMe)",
                             ru: "Проверить токен (getMe)", de: "Token prüfen (getMe)"),
                      systemImage: "checkmark.shield")
            }
            .disabled(telegram.checking)

            if telegram.hasToken {
                Button(role: .destructive) {
                    telegram.clearToken()
                } label: {
                    Label(L10n.t("Видалити токен", "Remove the token", ru: "Удалить токен", de: "Token entfernen"),
                          systemImage: "trash")
                }
            }
        } header: {
            Text("Telegram-бот")
        } footer: {
            Text(L10n.t("Створіть бота в @BotFather, вставте його токен і свій числовий Telegram ID (OWNER_ID) — бот відповідає лише вам. Токен лежить у Keychain і не потрапляє в логи. Команди: /start, /menu, /status, /apps, /refresh, /diag. Бот працює, поки запущений SideBot (з увімкненим утриманням фону — і у фоні).",
                        "Create a bot in @BotFather, paste its token and your numeric Telegram ID (OWNER_ID) — the bot answers only you. The token stays in the Keychain and never reaches the logs. Commands: /start, /menu, /status, /apps, /refresh, /diag. The bot runs while SideBot is running (and in the background with keep-alive on).",
                        ru: "Создайте бота в @BotFather, вставьте его токен и свой числовой Telegram ID (OWNER_ID) — бот отвечает только вам. Токен хранится в Keychain и не попадает в логи. Команды: /start, /menu, /status, /apps, /refresh, /diag. Бот работает, пока запущен SideBot (с включённым содержанием фона — и в фоне).",
                        de: "Erstellen Sie einen Bot bei @BotFather, fügen Sie sein Token und Ihre numerische Telegram-ID (OWNER_ID) ein — der Bot antwortet nur Ihnen. Das Token liegt im Schlüsselbund und gelangt nie in die Logs. Befehle: /start, /menu, /status, /apps, /refresh, /diag. Der Bot läuft, solange SideBot läuft (mit aktiviertem Hintergrund auch im Hintergrund)."))
        }
    }

    // MARK: Signing

    /// One-tap update of the interface pages from the project repository, so a new page does not need a new .ipa.
    private var webUpdateSection: some View {
        Section {
            HStack {
                Text(WebResourceUpdater.shared.status.isEmpty
                     ? L10n.t("Сторінки з репозиторію", "Pages from the repository",
                              ru: "Страницы из репозитория", de: "Seiten aus dem Repository")
                     : WebResourceUpdater.shared.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if WebResourceUpdater.shared.running { ProgressView() }
            }
            Button {
                Task { await WebResourceUpdater.shared.update() }
            } label: {
                Label(L10n.t("Оновити веб-інтерфейс", "Update the web interface",
                             ru: "Обновить веб-интерфейс", de: "Web-Oberfläche aktualisieren"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(WebResourceUpdater.shared.running)
            if !WebResourceUpdater.shared.installed.isEmpty {
                ForEach(WebResourceUpdater.shared.installed.keys.sorted(), id: \.self) { name in
                    HStack {
                        Text(name).font(.caption2.monospaced())
                        Spacer()
                        Text(WebResourceUpdater.shared.installed[name] ?? "")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Button(role: .destructive) {
                    WebResourceUpdater.shared.reset()
                } label: {
                    Text(L10n.t("Повернути вбудовані сторінки", "Restore the bundled pages",
                                ru: "Вернуть встроенные страницы", de: "Eingebaute Seiten wiederherstellen"))
                }
            }
        } header: {
            Text(L10n.t("Оновлення сторінок", "Page updates", ru: "Обновления страниц", de: "Seiten-Updates"))
        } footer: {
            Text(L10n.t("Завантажує sidebot.html, agent.html, appstore.html і sidebyside.html у Documents/SideBotWebUI; локальний сервер віддає їх замість вшитих, без перевстановлення .ipa.",
                        "Downloads sidebot.html, agent.html, appstore.html and sidebyside.html into Documents/SideBotWebUI; the local server serves them instead of the bundled copies, with no new .ipa.",
                        ru: "Загружает sidebot.html, agent.html, appstore.html и sidebyside.html в Documents/SideBotWebUI; локальный сервер отдаёт их вместо встроенных, без переустановки .ipa.",
                        de: "Lädt sidebot.html, agent.html, appstore.html und sidebyside.html nach Documents/SideBotWebUI; der lokale Server liefert sie statt der eingebauten, ohne neues .ipa."))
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
                        Text(L10n.t("\(days) дн. до кінця", "\(days) days left", ru: "\(days) дн. до конца", de: "\(days) Tage bis zum Ende"))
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
                    Label(L10n.t("Перевірити сертифікат", "Check the certificate"), systemImage: "checkmark.shield")
                }
                Button {
                    Task { await self.model.refreshAll() }
                } label: {
                    Label(L10n.t("Підписати всі додатки", "Re-sign every app"), systemImage: "signature")
                }
                .disabled(model.busy)

                // Self-refresh: re-sign the app's own copy of its own bundle so a 7-day signature can be renewed
                // from inside SideBot, without Minis or a Mac.
                Button {
                    Task {
                        if let error = await SelfRefresh.run() {
                            model.errorMessage = error
                        } else {
                            model.statusLine = L10n.t("Self-refresh: SideBot перепідписано", "Self-refresh: SideBot re-signed")
                        }
                    }
                } label: {
                    Label(L10n.t("Self-refresh (перепідписати SideBot)", "Self-refresh (re-sign SideBot)"),
                          systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(model.busy)

                Button {
                    exportCertificate()
                } label: {
                    Label(L10n.t("Експорт .p12", "Export the .p12"), systemImage: "square.and.arrow.up")
                }
                Button {
                    UIPasteboard.general.string = CertificateStore.shared.password ?? ""
                    copied = L10n.t("пароль .p12", "the .p12 password")
                } label: {
                    Label(L10n.t("Скопіювати пароль .p12", "Copy the .p12 password"), systemImage: "doc.on.doc")
                }
                Button(role: .destructive) {
                    model.removeCertificate()
                } label: {
                    Label(L10n.t("Прибрати сертифікат", "Remove the certificate"), systemImage: "trash")
                }
            }
        } header: {
            Text(L10n.t("Підпис", "Signing"))
        } footer: {
            Text(L10n.t("Гостьові .ipa підписуються цим .p12 і запускаються в LiveProcess. Візьміть той самий сертифікат, яким підписано SideBot (розділ «Мої додатки»).",
                        "Guest .ipa files are signed with this .p12 and run in LiveProcess. Use the same certificate SideBot itself is signed with (розділ «Мої додатки»)."))
        }
    }

    // MARK: No-VPN install (itms-services)

    /// The HTTPS reflector and the prepared `.ipa` files: iOS only accepts an OTA manifest over HTTPS, so the
    /// reflector serves the plist while the `.ipa` stays on loopback HTTP.
    private var otaSection: some View {
        Section {
            TextField(OTAEndpoint.defaultReflector, text: $otaReflectorDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())
            Button(L10n.t("Зберегти рефлектор", "Save the reflector")) {
                let value = otaReflectorDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                // An empty field means "off": it is stored as an empty value so the built-in default does not
                // come back on its own.
                WebSettings.set("ota_reflector", value)
                otaReflectorDraft = value
                model.statusLine = value.isEmpty
                    ? L10n.t("HTTPS-рефлектор прибрано", "HTTPS reflector cleared")
                    : L10n.t("HTTPS-рефлектор збережено", "HTTPS reflector saved")
            }
            HStack(spacing: 8) {
                Image(systemName: ota.hasReflector ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ota.hasReflector ? Theme.accent : .orange)
                Text(ota.hasReflector
                     ? L10n.t("HTTPS-рефлектор задано — системний інсталятор iOS доступний", "HTTPS reflector is set — iOS's system installer is available")
                     : L10n.t("Без HTTPS-рефлектора iOS не прийме manifest (лише http на 127.0.0.1)", "Without an HTTPS reflector iOS refuses the manifest (only http on 127.0.0.1)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if ota.items.isEmpty {
                Text(L10n.t("Підготовлених .ipa ще немає: вони з'являються після підпису через Apple ID (встановлення на iPhone або ota_install).",
                            "No .ipa is prepared yet: files appear after signing with the Apple ID (install on the iPhone or ota_install)."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ota.items) { item in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.subheadline.weight(.medium))
                            Text("\(item.bundleID) · \(item.version) (\(item.build))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task {
                                if let url = ota.itmsURL(for: item) {
                                    let manifest = ota.manifestURLString(for: item) ?? ""
                                    let host = manifest.components(separatedBy: "://").last?.components(separatedBy: "?").first ?? ""
                                    SideBotDiagLog.log("ota: settings install id=\(item.id) manifest=\(host)")
                                    let opened = await ota.open(url)
                                    SideBotDiagLog.log("ota: settings install result=\(opened) id=\(item.id)")
                                    if !opened {
                                        model.errorMessage = L10n.t("iOS не прийняв itms-services-посилання (перевірте, що рефлектор відкривається в Safari).",
                                                                    "iOS did not accept the itms-services link (check that the reflector opens in Safari).")
                                    }
                                } else {
                                    model.errorMessage = L10n.t("Спочатку задайте HTTPS-рефлектор.", "Set the HTTPS reflector first.")
                                }
                            }
                        } label: {
                            Label(L10n.t("Встановити", "Install"), systemImage: "icloud.and.arrow.down")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        Button(role: .destructive) {
                            ota.remove(item)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text(L10n.t("Встановлення без VPN (itms-services)", "No-VPN install (itms-services)",
                        ru: "Установка без VPN (itms-services)", de: "Installation ohne VPN (itms-services)"))
        } footer: {
            Text(L10n.t("iOS ставить .ipa своїм системним інсталятором через itms-services://. Manifest мусить бути з HTTPS-домену: за замовчуванням уже стоїть https://sidebot-ota.sidebot.workers.dev (скрипт — scripts/ota-reflector-worker.js), іншу адресу можна вписати сюди — рефлектор лише повертає plist із посиланням на http://127.0.0.1:8080/ota/<id>.ipa, сам .ipa з телефона не виходить.",
                        "iOS installs the .ipa with its own system installer through itms-services://. The manifest must come from an HTTPS domain: the built-in default is https://sidebot-ota.sidebot.workers.dev (the script is scripts/ota-reflector-worker.js) and another URL can be pasted here — the reflector only returns the plist pointing at http://127.0.0.1:8080/ota/<id>.ipa, the .ipa itself never leaves the phone.",
                        ru: "iOS ставит .ipa своим системным установщиком через itms-services://. Manifest должен быть с HTTPS-домена: по умолчанию уже стоит https://sidebot-ota.sidebot.workers.dev (скрипт — scripts/ota-reflector-worker.js), другой адрес можно вписать сюда — рефлектор лишь возвращает plist со ссылкой на http://127.0.0.1:8080/ota/<id>.ipa, сам .ipa с телефона не уходит.",
                        de: "iOS installiert die .ipa mit dem eigenen Systeminstallationsprogramm über itms-services://. Das Manifest muss von einer HTTPS-Domain kommen: standardmäßig ist https://sidebot-ota.sidebot.workers.dev eingetragen (das Skript ist scripts/ota-reflector-worker.js), eine andere Adresse lässt sich hier eintragen – der Reflektor liefert nur die Plist mit dem Verweis auf http://127.0.0.1:8080/ota/<id>.ipa, die .ipa selbst verlässt das Telefon nie."))
        }
    }

    private var reminderSection: some View {
        Section {
            Toggle(isOn: $scheduler.enabled) {
                Label(L10n.t("Нагадування за 7 днів", "Remind me 7 days ahead"), systemImage: "bell.badge")
            }
            HStack {
                Image(systemName: "calendar")
                Text(SideBotScheduler.shared.expiryText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Button {
                showProvisionImporter = true
            } label: {
                Label(L10n.t("Імпорт .mobileprovision", "Import a .mobileprovision"), systemImage: "doc.badge.plus")
            }
            if let provisionInfo {
                Text(provisionInfo).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("Профіль і нагадування", "Profile and reminder"))
        } footer: {
            Text(L10n.t("Дата береться з embedded.mobileprovision у самому бандлі, тому працює й у віджеті без App Group. Нагадування — локальні сповіщення за 7, 3 та 1 день і в день кінця.",
                        "The date comes from the embedded.mobileprovision inside the bundle, so the widget sees it without an App Group. Reminders are local notifications 7, 3 and 1 day before, and on the day."))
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
            Text(L10n.t("Аудіо: тихий зациклений трек. Локація: безперервні оновлення. Обидва режими входять у UIBackgroundModes.",
                        "Audio: a silent looping track. Location: continuous updates. Both are declared in UIBackgroundModes."))
        }
    }

    // MARK: Multitasking, games, P2P

    private var multitaskSection: some View {
        Section {
            Toggle(isOn: $floatingBackButton) {
                Label(L10n.t("Плаваюча кнопка Back у гостьовому вікні", "The floating Back button in a guest window"),
                      systemImage: "chevron.backward.circle")
            }
            Toggle(isOn: $fullScreenBackButton) {
                Label(L10n.t("Плаваюча «Назад» у повноекранному запуску", "The floating Back button over a full-screen guest"),
                      systemImage: "hand.draw")
            }
            Text(L10n.t("Подвійний тап двома пальцями будь-де відкриває швидке перемикання між гостьовими додатками. Вікно можна перетягувати та міняти його розмір.",
                        "A double tap with two fingers anywhere opens the quick switcher. The guest window can be dragged and resized."))
            Text(L10n.t("Контейнер і Android-спроба запускаються на весь екран, без верхньої панелі: назад веде скляна кнопка «Назад», яку можна перетягнути будь-куди — вона запам'ятовує місце.",
                        "The container and an Android attempt run full screen with no top bar: the glass «Назад» button leads back and can be dragged anywhere — it remembers where it was left."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L10n.t("Картинка-в-картинці (PiP) потребує AVPlayerLayer: гостьове вікно малює UIKit, тому PiP тут не вдається — це чесно, а не приховано.",
                        "Picture in Picture needs an AVPlayerLayer; a guest window draws with UIKit, so PiP cannot apply here — stated rather than hidden."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        } header: {
            Text(L10n.t("Мультизадачність", "Multitasking"))
        }
    }

    private var tailcatSection: some View {
        Section {
            HStack {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(Theme.accent)
                Text(RemotePairingStore.shared.tailcatStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("DERP relay", text: Binding(
                get: { RemotePairingStore.shared.tailcat.relay },
                set: { value in
                    var config = RemotePairingStore.shared.tailcat
                    config.relay = value
                    RemotePairingStore.shared.tailcat = config
                }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
            TextField(L10n.t("Exit node (проксі ROM)", "Exit node (a ROM's proxy)"), text: Binding(
                get: { RemotePairingStore.shared.tailcat.exitNode },
                set: { value in
                    var config = RemotePairingStore.shared.tailcat
                    config.exitNode = value
                    RemotePairingStore.shared.tailcat = config
                }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
            Button {
                let config = RemotePairingStore.shared.tailcat
                UIPasteboard.general.string = config.shareURL
                if let qr = QRCode.image(for: config.shareURL) {
                    SideBotShare.present(items: [qr, config.shareURL])
                }
            } label: {
                Label(L10n.t("Поділитися QR-рукостисканням", "Share the QR handshake"), systemImage: "qrcode")
            }
        } header: {
            Text(L10n.t("P2P · tailcat", "P2P · tailcat"))
        } footer: {
            Text(L10n.t("Маршрут sidebot://tailcat?relay=…&exit=…&allow=…&on=1 зберігається і відкривається з QR. Сам P2P-рушій — окремий пакет; коли його підключено, тунель піднімається без VPN-профілю та акаунта.",
                        "The sidebot://tailcat?relay=…&exit=…&allow=…&on=1 route is stored and read from the QR. The P2P engine itself is a separate package; once linked, the tunnel comes up with no VPN profile and no account."))
        }
    }

    // MARK: Files

    private var deviceApps: some View {
        DeviceAppsView()
    }

    private var filesSection: some View {
        Section {
            Button {
                showPairingImporter = true
            } label: {
                Label(L10n.t("Імпорт файлу парування", "Import a pairing file"), systemImage: "link.badge.plus")
            }
            ForEach(model.pairingFiles, id: \.self) { name in
                Label(name, systemImage: "doc.text")
                    .font(.caption.monospaced())
            }
            if !model.pairingFiles.isEmpty {
                Button {
                    exportPairing()
                } label: {
                    Label(L10n.t("Експорт парингу", "Export the pairing"), systemImage: "square.and.arrow.up")
                }
            }
            Button {
                showMobileconfigImporter = true
            } label: {
                Label(L10n.t("Встановити .mobileconfig", "Install a .mobileconfig"), systemImage: "doc.badge.gearshape")
            }
            Button {
                exportBackup()
            } label: {
                Label(L10n.t("Бекап налаштувань (Export)", "Back up the settings (Export)"), systemImage: "archivebox")
            }
            if let pending = model.pendingPairingName {
                Text(L10n.t("Отримано: \(pending)", "Received: \(pending)", ru: "Получено: \(pending)", de: "Eingegangen: \(pending)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.t("Файли, паринг, бекап", "Files, pairing, backup"))
        } footer: {
            Text(L10n.t("Export відкриває системне збереження у «Файли» / Share Sheet. Бекап містить паринг, список додатків iPhone, ROM-профілі та налаштування, без самих .ipa.",
                        "Export opens the system «Save to Files» / Share Sheet. The backup carries the pairing, the iPhone app list, ROM profiles and settings — not the .ipa files themselves."))
        }
    }

    private var romSection: some View {
        Section {
            Button {
                model.selectedTab = .container
                ContainerState.shared.mode = .roms
                dismiss()
            } label: {
                HStack {
                    Label(L10n.t("ROM-профілі", "ROM profiles"), systemImage: "square.stack.3d.up")
                    Spacer()
                    Text(roms.current.name).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(L10n.t("\(roms.profiles.count) профілів · активний «\(roms.current.name)»", "\(roms.profiles.count) profiles · active “\(roms.current.name)”", ru: "\(roms.profiles.count) профилей · активный «\(roms.current.name)»", de: "\(roms.profiles.count) Profile · aktiv „\(roms.current.name)“"))
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text(L10n.t("Контейнер", "Container"))
        }
    }

    private var localDevSection: some View {
        Section {
            Button {
                model.sheet = .localDev
            } label: {
                HStack {
                    Label(L10n.t("Локальна мережа без VPN", "Local network without a VPN"),
                          systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text(L10n.t("mDNS/Bonjour: _apple-mobdev2, _remotepairing, _remotepairing-pairable-host, _http, _utm_server, _ssh, _sftp-ssh, _rfb. Пошук стартує при запуску застосунку.",
                        "mDNS/Bonjour: _apple-mobdev2, _remotepairing, _remotepairing-pairable-host, _http, _utm_server, _ssh, _sftp-ssh, _rfb. Browsing starts with the app."))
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
        } header: {
            Text(L10n.t("Loopback VPN · 10.7.0.1", "Loopback VPN · 10.7.0.1"))
        } footer: {
            Text(L10n.t("Тунель вмикається лише тоді, коли локальної адреси не досить: за замовчуванням SideBot ходить у 127.0.0.1.",
                        "The tunnel is only for when the loopback address is not enough: SideBot talks to 127.0.0.1 by default."))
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
            Text(L10n.t("Показує на екрані блокування та в Dynamic Island: під час встановлення чи оновлення — назву додатка, прогрес-бар, відсоток і ETA; під час парування — 6-значний код; у звичайному режимі — скільки днів залишилось сертифікату й кнопку «Оновити всі».",
                        "Shows on the Lock Screen and in the Dynamic Island: while an install or update runs — the app's name, a progress bar, the percentage and the ETA; while pairing — the six-digit code; otherwise — the days left on the certificate and an “Refresh all” button.",
                        ru: "Показывает на экране блокировки и в Dynamic Island: во время установки или обновления — название приложения, прогресс-бар, процент и ETA; во время спаривания — 6-значный код; в обычном режиме — сколько дней осталось сертификату и кнопку «Обновить все».",
                        de: "Zeigt auf dem Sperrbildschirm und in der Dynamic Island: während Installation oder Update — den App-Namen, Fortschrittsbalken, Prozent und ETA; während der Kopplung — den sechsstelligen Code; sonst — die verbleibenden Zertifikatstage und den Knopf „Alle aktualisieren“."))
        }
    }

    private var commandsSection: some View {
        Group {
        Section {
            Text(L10n.t("Готові дії SideBot для застосунку «Команди»: оновити додатки, запустити гру, тримати фон, перевірити сертифікат, встановити .ipa. Один тап нижче відкриває їх у «Командах» — там же створюється автоматизація.",
                        "SideBot's ready actions for the Shortcuts app: refresh apps, launch a game, keep the background alive, check the certificate, install an .ipa. One tap below opens them in Shortcuts, where an automation is created."))
                .font(.caption)
                .foregroundStyle(.secondary)
            ShortcutsLink()
            Button {
                if let url = URL(string: "shortcuts://") {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            } label: {
                Label(L10n.t("Створити автоматизацію в Командах", "Create an automation in Shortcuts"), systemImage: "bolt.horizontal.circle")
            }
        } header: {
            Text(L10n.t("Команди й автоматизації", "Shortcuts & automations"))
        }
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
                 : L10n.t("Скопійовано: \(copied!)", "Copied: \(copied!)", ru: "Скопировано: \(copied!)", de: "Kopiert aus: \(copied!)"))
        }
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("SideBot", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0")
            LabeledContent("Runtime", value: L10n.t("вбудований рушій", "the embedded runtime"))
            LabeledContent("Bundle", value: Bundle.main.bundleIdentifier ?? "—")
            LabeledContent("MCP", value: mcp.statusText)
            LabeledContent(L10n.t("Сервер", "Server"), value: "127.0.0.1:\(kernarium.botPort)")
            Link(destination: URL(string: "https://github.com/Sideb0t/Sidebot-ios")!) {
                Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
            }
        } header: {
            Text(L10n.t("Про додаток", "About"))
        }
    }

    // MARK: Actions

    private func copyLog() {
        var lines: [String] = []
        lines.append("SideBot \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0")")
        lines.append("server: \(kernarium.localStatusText) ready=\(kernarium.localReady)")
        lines.append("mcp: \(mcp.statusText)")
        lines.append("telegram: \(telegram.statusLabel)")
        lines.append("certificate: \(model.certificateDays) d · \(model.certificate?.teamID ?? "—")")
        lines.append("container: \(model.installed.count) apps · ROM \(roms.current.name)")
        lines.append("device apps: \(DeviceAppsStore.shared.sourceLabel)")
        if let provision = ProvisioningProfile.embedded() {
            lines.append("profile: \(provision.name) · \(provision.shortRemaining)")
        }
        lines.append(contentsOf: kernarium.lines.suffix(80).map { $0.text })
        if !model.statusLine.isEmpty { lines.append("status: \(model.statusLine)") }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copied = L10n.t("лог", "the log")
        model.statusLine = L10n.t("Лог скопійовано", "The log is copied")
    }

    private func exportCertificate() {
        guard let data = CertificateStore.shared.p12 else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SideBot-cert.p12")
        try? data.write(to: url)
        SideBotShare.present(items: [url])
    }

    private func exportPairing() {
        let directory = RuntimePaths.documents.appendingPathComponent("Pairing", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }
        SideBotShare.present(items: files)
    }

    private func exportBackup() {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("SideBot-backup-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for name in ["DeviceApps", "Pairing", "Roms", "Profiles"] {
            let source = RuntimePaths.documents.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: source.path) {
                try? fm.copyItem(at: source, to: staging.appendingPathComponent(name, isDirectory: true))
            }
        }
        var settings: [String: Any] = [:]
        settings["language"] = L10n.language.rawValue
        settings["server"] = model.serverURL
        settings["keepAlive"] = model.keeper.mode.rawValue
        settings["remotePairing"] = RemotePairingStore.shared.snapshot
        if let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted]) {
            try? data.write(to: staging.appendingPathComponent("settings.json"))
        }
        let destination = fm.temporaryDirectory.appendingPathComponent("SideBot-backup.zip")
        try? fm.removeItem(at: destination)
        do {
            try fm.zipItem(at: staging, to: destination, shouldKeepParent: false, compressionMethod: .deflate)
            SideBotShare.present(items: [destination])
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func importProvision(_ url: URL) {
        // One implementation, shared with the web page's onboarding step and the bridge picker.
        if let error = model.importProvisioningProfile(fileURL: url) {
            provisionInfo = error
            return
        }
        if let profile = ProvisioningProfile.embedded() {
            provisionInfo = "\(profile.name) · \(profile.teamID) · \(profile.shortRemaining)"
        }
    }

    private func installMobileconfig(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let copy = RuntimePaths.documents.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.copyItem(at: url, to: copy)
        UIApplication.shared.open(copy)
    }

    // MARK: Password sheet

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
                if pendingCertificate == nil { pendingCertificate = model.pendingP12URL }
            }
        }
    }
}

/// Settings → the compact «Локальний Anisette (SwiptermKit)» block: one tap starts the built-in Anisette server
/// inside the SwiptermKit Linux machine, one tap stops it, and the status line shows the honest phase and the
/// error (with the tail of the guest log when the server did not come up).
struct LocalAnisetteSettingsView: View {
    @ObservedObject private var service = LocalAnisetteService.shared
    @ObservedObject private var language = LanguageStore.shared

    private var statusColor: Color {
        if service.healthy { return .green }
        if service.busy { return .orange }
        if service.phase == .failed || !service.error.isEmpty { return .red }
        return Color.white.opacity(0.35)
    }

    private var statusLine: String {
        if service.busy {
            return L10n.t("Виконується…", "Working…", ru: "Выполняется…", de: "Läuft…")
        }
        if service.healthy {
            return L10n.t("Працює на \(LocalAnisetteService.url)", "Running on \(LocalAnisetteService.url)",
                          ru: "Работает на \(LocalAnisetteService.url)", de: "Läuft auf \(LocalAnisetteService.url)")
        }
        if service.running {
            return L10n.t("Запущено, ще не відповідає", "Running, not answering yet",
                          ru: "Запущен, ещё не отвечает", de: "Gestartet, antwortet noch nicht")
        }
        return L10n.t("Зупинено", "Stopped", ru: "Остановлен", de: "Gestoppt")
    }

    private var phaseLine: String {
        switch service.phase {
        case .checking:
            return L10n.t("Перевірка…", "Checking…", ru: "Проверка…", de: "Prüfung…")
        case .packages:
            return L10n.t("Залежності гостя…", "Guest dependencies…", ru: "Зависимости гостя…", de: "Gast-Abhängigkeiten…")
        case .shim:
            return L10n.t("Шим для Alpine…", "Alpine shim…", ru: "Шим для Alpine…", de: "Alpine-Shim…")
        case .download:
            return L10n.t("Завантаження…", "Downloading…", ru: "Загрузка…", de: "Download…")
        case .start:
            return L10n.t("Запуск…", "Starting…", ru: "Запуск…", de: "Start…")
        case .waiting:
            return L10n.t("Чекаю відповідь сервера…", "Waiting for the server…",
                          ru: "Жду ответа сервера…", de: "Warte auf den Server…")
        case .ready:
            return L10n.t("Готово", "Ready", ru: "Готово", de: "Bereit")
        case .failed:
            return L10n.t("Помилка", "Failed", ru: "Ошибка", de: "Fehler")
        case .idle:
            return ""
        }
    }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusLine)
                        .font(.subheadline.weight(.semibold))
                    Text(service.busy && !service.detail.isEmpty ? service.detail
                         : (phaseLine.isEmpty
                            ? L10n.t("Власний сервер Anisette у Linux-машині SwiptermKit",
                                     "Own Anisette server in the SwiptermKit Linux machine",
                                     ru: "Свой Anisette-сервер в Linux-машине SwiptermKit",
                                     de: "Eigener Anisette-Server in der SwiptermKit-Linux-Maschine")
                            : phaseLine))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if service.busy { ProgressView().controlSize(.small) }
            }
            if service.busy {
                ProgressView(value: Double(max(0, min(100, service.progress))), total: 100)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await service.startFromUI() }
                } label: {
                    Label(L10n.t("Запустити", "Start", ru: "Запустить", de: "Starten"),
                          systemImage: "play.fill")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(0.16)))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(service.busy || service.healthy || !LocalAnisetteService.supported)

                Button {
                    Task { await service.stopFromUI() }
                } label: {
                    Label(L10n.t("Зупинити", "Stop", ru: "Остановить", de: "Stoppen"),
                          systemImage: "stop.fill")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(service.busy || !(service.running || service.healthy))
            }
            if !service.error.isEmpty {
                Text(service.error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !service.logTail.isEmpty, !service.healthy {
                Text(service.logTail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !LocalAnisetteService.supported {
                Text(L10n.t("У цій збірці немає SwiptermKit — кнопка недоступна.",
                            "This build has no SwiptermKit — the button is unavailable.",
                            ru: "В этой сборке нет SwiptermKit — кнопка недоступна.",
                            de: "Dieser Build hat kein SwiptermKit – die Schaltfläche ist nicht verfügbar."))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(L10n.t("Локальний Anisette (SwiptermKit)", "Local Anisette (SwiptermKit)",
                        ru: "Локальный Anisette (SwiptermKit)", de: "Lokaler Anisette (SwiptermKit)"))
        } footer: {
            Text(L10n.t("Власний сервер Anisette в Linux-машині SwiptermKit: один тап — SideBot збере root-образ, поставить залежності, завантажить anisette-v3-server з Docker Hub, підніме його на 127.0.0.1:6969 і зробить активним. Перший запуск довгий (root-образ і залежності), далі швидше.",
                        "Own Anisette server in the SwiptermKit Linux machine: one tap — SideBot builds the root image, installs the dependencies, downloads anisette-v3-server from Docker Hub, starts it on 127.0.0.1:6969 and makes it active. The first run is long (root image and packages), later ones are faster.",
                        ru: "Свой Anisette-сервер в Linux-машине SwiptermKit: один тап — SideBot соберёт root-образ, поставит зависимости, скачает anisette-v3-server с Docker Hub, поднимет его на 127.0.0.1:6969 и сделает активным. Первый запуск долгий (root-образ и зависимости), дальше быстрее.",
                        de: "Eigener Anisette-Server in der SwiptermKit-Linux-Maschine: ein Tipp – SideBot baut das Root-Image, installiert die Abhängigkeiten, lädt anisette-v3-server von Docker Hub, startet ihn auf 127.0.0.1:6969 und macht ihn aktiv. Der erste Lauf dauert lange (Root-Image und Pakete), spätere sind schneller."))
        }
        .task { await service.refreshFromUI() }
    }
}
