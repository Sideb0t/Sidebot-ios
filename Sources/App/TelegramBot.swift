import Combine
import Foundation
import Security

/// The four languages the Telegram bot answers in (`uk` / `ru` / `de` / `en`).
enum TelegramBotLanguage: String, CaseIterable, Identifiable {
    case uk
    case ru
    case de
    case en

    var id: String { rawValue }

    var short: String { rawValue.uppercased() }

    var title: String {
        switch self {
        case .uk: return "Українська"
        case .ru: return "Русский"
        case .de: return "Deutsch"
        case .en: return "English"
        }
    }
}

/// A Telegram user as `getMe` / an update hands it over.
private struct TGUser: Decodable {
    let id: Int64
    let is_bot: Bool?
    let first_name: String?
    let username: String?
}

private struct TGChat: Decodable {
    let id: Int64
    let type: String?
    let title: String?
}

private struct TGMessage: Decodable {
    let message_id: Int
    let from: TGUser?
    let chat: TGChat
    let date: Int?
    let text: String?
}

private struct TGCallbackQuery: Decodable {
    let id: String
    let from: TGUser
    let message: TGMessage?
    let data: String?
}

private struct TGUpdate: Decodable {
    let update_id: Int
    let message: TGMessage?
    let callback_query: TGCallbackQuery?
}

/// One inline-keyboard button: the label the person sees and the callback data the bot gets back.
private struct TGButton {
    let text: String
    let data: String
}

/// The Bot API envelope: `{"ok": true, "result": …}` or `{"ok": false, "error_code": …, "description": …}`.
private struct TGEnvelope<T: Decodable>: Decodable {
    let ok: Bool?
    let result: T?
    let description: String?
    let error_code: Int?
}

/// Swallows whatever `result` the Bot API sends for methods whose answer the bot does not need
/// (`editMessageText` returns a Message or `true`, `answerCallbackQuery` returns `true`).
private struct TGIgnore: Decodable {
    init(from decoder: Decoder) throws {}
}

private enum TelegramBotError: LocalizedError {
    case invalidURL
    case invalidPayload
    case api(code: Int, description: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "invalid URL"
        case .invalidPayload: return "invalid payload"
        case .api(let code, let description): return "\(code): \(description)"
        }
    }

    var code: Int {
        if case .api(let code, _) = self { return code }
        return 0
    }
}

/// The small Bot API client the engine talks through. Every method is a POST with a JSON body to
/// `https://api.telegram.org/bot<token>/<method>`. The token lives only in the URL, so neither the API nor the
/// engine ever logs a request: errors are redacted before they reach `SideBotDiagLog` or the UI.
private struct TelegramAPI {
    let token: String

    private var base: String { "https://api.telegram.org/bot\(token)/" }

    private func call<T: Decodable>(_ method: String,
                                    payload: [String: Any],
                                    timeout: TimeInterval) async throws -> TGEnvelope<T> {
        guard let url = URL(string: base + method) else { throw TelegramBotError.invalidURL }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw TelegramBotError.invalidPayload
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let envelope = try? JSONDecoder().decode(TGEnvelope<T>.self, from: data) else {
            throw TelegramBotError.api(code: status, description: "HTTP \(status)")
        }
        if envelope.ok == true { return envelope }
        throw TelegramBotError.api(code: envelope.error_code ?? status,
                                   description: envelope.description ?? "HTTP \(status)")
    }

    private func callVoid(_ method: String, payload: [String: Any], timeout: TimeInterval) async throws {
        let _: TGEnvelope<TGIgnore> = try await call(method, payload: payload, timeout: timeout)
    }

    func getMe() async throws -> TGUser {
        let envelope: TGEnvelope<TGUser> = try await call("getMe", payload: [:], timeout: 15)
        guard let user = envelope.result else {
            throw TelegramBotError.api(code: 0, description: "empty getMe result")
        }
        return user
    }

    func getUpdates(offset: Int, timeout: Int) async throws -> [TGUpdate] {
        var payload: [String: Any] = [
            "timeout": timeout,
            "allowed_updates": ["message", "callback_query"],
        ]
        if offset > 0 { payload["offset"] = offset }
        let envelope: TGEnvelope<[TGUpdate]> = try await call("getUpdates",
                                                              payload: payload,
                                                              timeout: Double(timeout) + 15)
        return envelope.result ?? []
    }

    @discardableResult
    func sendMessage(chatID: Int64, text: String, keyboard: [[TGButton]]? = nil) async throws -> TGMessage? {
        var payload: [String: Any] = [
            "chat_id": chatID,
            "text": text,
            "disable_web_page_preview": true,
        ]
        if let keyboard {
            payload["reply_markup"] = [
                "inline_keyboard": keyboard.map { row in
                    row.map { button in ["text": button.text, "callback_data": button.data] }
                },
            ]
        }
        let envelope: TGEnvelope<TGMessage> = try await call("sendMessage", payload: payload, timeout: 20)
        return envelope.result
    }

    func editMessageText(chatID: Int64, messageID: Int, text: String, keyboard: [[TGButton]]? = nil) async throws {
        var payload: [String: Any] = [
            "chat_id": chatID,
            "message_id": messageID,
            "text": text,
            "disable_web_page_preview": true,
        ]
        if let keyboard {
            payload["reply_markup"] = [
                "inline_keyboard": keyboard.map { row in
                    row.map { button in ["text": button.text, "callback_data": button.data] }
                },
            ]
        }
        try await callVoid("editMessageText", payload: payload, timeout: 20)
    }

    func answerCallbackQuery(id: String, text: String? = nil) async {
        var payload: [String: Any] = ["callback_query_id": id]
        if let text, !text.isEmpty { payload["text"] = text }
        _ = try? await callVoid("answerCallbackQuery", payload: payload, timeout: 10)
    }

    func deleteWebhook() async throws {
        try await callVoid("deleteWebhook", payload: ["drop_pending_updates": false], timeout: 15)
    }

    func setMyCommands(_ commands: [[String: String]]) async throws {
        try await callVoid("setMyCommands", payload: ["commands": commands], timeout: 15)
    }
}

/// The optional Telegram bot inside SideBot.ipa.
///
/// The bot long-polls `getUpdates` over `URLSession` and answers only its configured `OWNER_ID` (a numeric
/// Telegram user id). The `BOT_TOKEN` lives in the Keychain and never enters `SideBotDiagLog`, `UserDefaults`,
/// the local server's state or the repository. Settings (owner, language, on/off) are kept in `UserDefaults`;
/// the poll loop backs off when the network is gone and resumes on its own once it is back.
@MainActor
final class TelegramBotEngine: ObservableObject {
    static let shared = TelegramBotEngine()

    enum Status: Equatable {
        case stopped
        case starting
        case running(username: String)
        case error(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var enabled: Bool
    @Published private(set) var ownerID: String
    @Published private(set) var language: TelegramBotLanguage
    @Published private(set) var hasToken: Bool
    @Published private(set) var botUsername: String?
    @Published private(set) var checking = false
    /// The last line shown under the status in Settings: the result of «Перевірити токен», «Токен збережено»…
    @Published private(set) var message: String?

    private static let ownerKey = "sidebot.telegram.owner"
    private static let languageKey = "sidebot.telegram.language"
    private static let enabledKey = "sidebot.telegram.enabled"
    private static let offsetKey = "sidebot.telegram.offset"

    private static let keychainService = "com.sidebot.ios.telegram"
    private static let tokenAccount = "bot.token"

    private var token: String?
    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private var offset: Int
    private var handledCount = 0

    private init() {
        let defaults = UserDefaults.standard
        ownerID = defaults.string(forKey: Self.ownerKey) ?? ""
        let savedLanguage = defaults.string(forKey: Self.languageKey).flatMap { TelegramBotLanguage(rawValue: $0) }
        language = savedLanguage ?? TelegramBotLanguage(rawValue: L10n.language.rawValue) ?? .uk
        enabled = defaults.bool(forKey: Self.enabledKey)
        offset = defaults.integer(forKey: Self.offsetKey)
        let stored = Self.readToken()
        token = stored
        hasToken = !(stored ?? "").isEmpty
    }

    // MARK: Settings

    /// Writes the token to the Keychain (never to UserDefaults) and restarts the poller when the bot is on.
    @discardableResult
    func setToken(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        guard Self.saveToken(value) else {
            message = L10n.t("Не вдалося зберегти токен у Keychain.", "Could not save the token to the Keychain.",
                             ru: "Не удалось сохранить токен в Keychain.", de: "Token konnte nicht im Schlüsselbund gespeichert werden.")
            return false
        }
        token = value
        hasToken = true
        message = L10n.t("Токен збережено в Keychain", "Token saved to the Keychain",
                         ru: "Токен сохранён в Keychain", de: "Token im Schlüsselbund gespeichert")
        SideBotDiagLog.log("telegram: token saved to Keychain")
        if enabled { start() }
        return true
    }

    func clearToken() {
        stop()
        enabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        _ = Self.deleteToken()
        token = nil
        hasToken = false
        botUsername = nil
        message = L10n.t("Токен видалено", "Token removed", ru: "Токен удалён", de: "Token entfernt")
        SideBotDiagLog.log("telegram: token removed from Keychain")
    }

    func setOwnerID(_ raw: String) {
        let digits = String(raw.filter { $0.isNumber })
        guard digits != ownerID else { return }
        ownerID = digits
        UserDefaults.standard.set(digits, forKey: Self.ownerKey)
    }

    func setLanguage(_ value: TelegramBotLanguage) {
        guard value != language else { return }
        language = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.languageKey)
        if status.isRunning, let token, !token.isEmpty {
            let api = TelegramAPI(token: token)
            Task { await self.registerCommands(api: api) }
        }
    }

    func setEnabled(_ on: Bool) {
        if on == enabled {
            if on && !status.isRunning && pollTask == nil { start() }
            return
        }
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on { start() } else { stop() }
    }

    private var ownerIDValue: Int64? {
        let digits = ownerID.filter { $0.isNumber }
        guard !digits.isEmpty, let value = Int64(digits), value > 0 else { return nil }
        return value
    }

    // MARK: Lifecycle

    /// Called once at launch after the rest of the app is up: the bot comes back on its own when it was left on.
    func autoStart() {
        guard enabled else { return }
        guard let token, !token.isEmpty else {
            status = .error(L10n.t("Токен не задано", "BOT_TOKEN is not set",
                                   ru: "Токен не задан", de: "BOT_TOKEN ist nicht gesetzt"))
            return
        }
        start()
    }

    /// Called when the app returns to the foreground: a task that the system suspended gets restarted.
    func didBecomeActive() {
        guard enabled, hasToken else { return }
        if pollTask == nil { start() }
    }

    func start() {
        stopTaskOnly()
        guard let token, !token.isEmpty else {
            status = .error(L10n.t("Токен не задано", "BOT_TOKEN is not set",
                                   ru: "Токен не задан", de: "BOT_TOKEN ist nicht gesetzt"))
            return
        }
        status = .starting
        pollGeneration += 1
        let generation = pollGeneration
        SideBotDiagLog.log("telegram: starting polling")
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.poll(token: token, generation: generation)
        }
    }

    func stop() {
        stopTaskOnly()
        if status != .stopped { status = .stopped }
        SideBotDiagLog.log("telegram: stopped")
    }

    private func stopTaskOnly() {
        pollTask?.cancel()
        pollTask = nil
        pollGeneration += 1
    }

    /// The live status line for Settings.
    var statusLabel: String {
        switch status {
        case .stopped:
            return L10n.t("Зупинено", "Stopped", ru: "Остановлен", de: "Gestoppt")
        case .starting:
            return L10n.t("Запуск…", "Starting…", ru: "Запуск…", de: "Startet…")
        case .running(let username):
            if username.isEmpty {
                return L10n.t("Працює", "Running", ru: "Работает", de: "Läuft")
            }
            return L10n.t("Працює @\(username)", "Running @\(username)",
                          ru: "Работает @\(username)", de: "Läuft @\(username)")
        case .error(let reason):
            return L10n.t("Помилка: \(reason)", "Error: \(reason)", ru: "Ошибка: \(reason)", de: "Fehler: \(reason)")
        }
    }

    // MARK: Check token (getMe)

    func checkToken() async {
        guard let token, !token.isEmpty else {
            message = L10n.t("Спочатку збережіть BOT_TOKEN.", "Save BOT_TOKEN first.",
                             ru: "Сначала сохраните BOT_TOKEN.", de: "Speichern Sie zuerst BOT_TOKEN.")
            return
        }
        checking = true
        defer { checking = false }
        let api = TelegramAPI(token: token)
        do {
            let me = try await api.getMe()
            let username = me.username ?? ""
            botUsername = username
            if username.isEmpty {
                message = L10n.t("Токен дійсний (нік бота не вказано)", "Token is valid (no bot username)",
                                 ru: "Токен действителен (имя бота не указано)", de: "Token ist gültig (kein Bot-Benutzername)")
            } else {
                message = L10n.t("Токен дійсний: @\(username)", "Token is valid: @\(username)",
                                 ru: "Токен действителен: @\(username)", de: "Token ist gültig: @\(username)")
            }
            SideBotDiagLog.log("telegram: getMe ok\(username.isEmpty ? "" : " @\(username)")")
            if status.isRunning {
                status = .running(username: username)
                await registerCommands(api: api)
            }
        } catch {
            let safe = Self.redact(error.localizedDescription, token: token)
            if let apiError = error as? TelegramBotError, apiError.code == 401 {
                message = L10n.t("Токен недійсний (401 Unauthorized)", "Token is invalid (401 Unauthorized)",
                                 ru: "Токен недействителен (401 Unauthorized)", de: "Token ist ungültig (401 Unauthorized)")
            } else {
                message = L10n.t("Помилка перевірки: \(safe)", "Check failed: \(safe)",
                                 ru: "Ошибка проверки: \(safe)", de: "Prüfung fehlgeschlagen: \(safe)")
            }
            SideBotDiagLog.log("telegram: getMe failed: \(safe)")
        }
    }

    // MARK: Long polling

    private func poll(token: String, generation: Int) async {
        let api = TelegramAPI(token: token)
        var backoff: TimeInterval = 0
        var announced = false
        while !Task.isCancelled && generation == pollGeneration {
            do {
                let updates = try await api.getUpdates(offset: offset, timeout: 25)
                if Task.isCancelled || generation != pollGeneration { return }
                backoff = 0
                if botUsername == nil || botUsername?.isEmpty == true {
                    if let me = try? await api.getMe() { botUsername = me.username }
                }
                if Task.isCancelled || generation != pollGeneration { return }
                let running = Status.running(username: botUsername ?? "")
                if status != running { status = running }
                if !announced {
                    announced = true
                    if let name = botUsername, !name.isEmpty {
                        SideBotDiagLog.log("telegram: polling started @\(name)")
                    } else {
                        SideBotDiagLog.log("telegram: polling started")
                    }
                    await registerCommands(api: api)
                }
                for update in updates {
                    if Task.isCancelled || generation != pollGeneration { return }
                    offset = max(offset, update.update_id + 1)
                    UserDefaults.standard.set(offset, forKey: Self.offsetKey)
                    await handle(update: update, token: token)
                }
            } catch {
                if Task.isCancelled || generation != pollGeneration { return }
                let safe = Self.redact(error.localizedDescription, token: token)
                let short = String(safe.prefix(140))
                if let apiError = error as? TelegramBotError, apiError.code == 401 {
                    SideBotDiagLog.log("telegram: getUpdates 401 — token rejected")
                    enabled = false
                    UserDefaults.standard.set(false, forKey: Self.enabledKey)
                    status = .error(L10n.t("Недійсний токен бота (401)", "Invalid bot token (401)",
                                           ru: "Недействительный токен бота (401)", de: "Ungültiges Bot-Token (401)"))
                    pollTask = nil
                    return
                }
                if let apiError = error as? TelegramBotError, apiError.code == 409,
                   apiError.localizedDescription.lowercased().contains("webhook") {
                    SideBotDiagLog.log("telegram: getUpdates 409 — removing webhook")
                    _ = try? await api.deleteWebhook()
                    backoff = 1
                } else {
                    backoff = min(max(backoff * 2, 1), 30)
                    SideBotDiagLog.log("telegram: poll error: \(short)")
                }
                if generation == pollGeneration {
                    status = .error(L10n.t("Мережа: \(short). Повтор через \(Int(backoff)) с",
                                           "Network: \(short). Retry in \(Int(backoff)) s",
                                           ru: "Сеть: \(short). Повтор через \(Int(backoff)) с",
                                           de: "Netzwerk: \(short). Neuer Versuch in \(Int(backoff)) s"))
                }
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    private func registerCommands(api: TelegramAPI) async {
        let commands: [[String: String]] = [
            ["command": "menu", "description": bt("Меню та статус", "Меню и статус", "Menü und Status", "Menu and status")],
            ["command": "status", "description": bt("Паринг, VPN, Apple ID, сертифікат", "Спаривание, VPN, Apple ID, сертификат", "Pairing, VPN, Apple ID, Zertifikat", "Pairing, VPN, Apple ID, certificate")],
            ["command": "apps", "description": bt("Активні додатки й термін підпису", "Активные приложения и срок подписи", "Aktive Apps und Signaturdauer", "Active apps and signature expiry")],
            ["command": "refresh", "description": bt("Перепідписати активні додатки", "Переподписать активные приложения", "Aktive Apps neu signieren", "Re-sign active apps")],
            ["command": "diag", "description": bt("Короткий звіт діагностики", "Краткий отчёт диагностики", "Kurzer Diagnosebericht", "Short diagnostics report")],
            ["command": "start", "description": bt("Привітання", "Приветствие", "Begrüßung", "Greeting")],
            ["command": "id", "description": bt("Мій Telegram ID", "Мой Telegram ID", "Meine Telegram-ID", "My Telegram ID")],
        ]
        _ = try? await api.setMyCommands(commands)
    }

    // MARK: Updates

    private func handle(update: TGUpdate, token: String) async {
        let api = TelegramAPI(token: token)
        if let message = update.message, let text = message.text, let user = message.from {
            let chatID = message.chat.id
            let command = Self.parseCommand(text)
            guard let owner = ownerIDValue else {
                // No owner configured yet: answer only the setup hint, with the sender's own id, and run nothing.
                if command == "start" || command == "menu" || command == "id" {
                    await editOrSend(api, chatID: chatID, messageID: nil, text: ownerMissingHint(userID: user.id))
                }
                return
            }
            guard owner == user.id else {
                SideBotDiagLog.log("telegram: ignored a message from an unauthorized user")
                return
            }
            handledCount += 1
            switch command {
            case "start", "menu":
                await editOrSend(api, chatID: chatID, messageID: nil, text: menuText(), keyboard: menuKeyboard())
            case "status":
                let statusAnswer = await statusText()
                await editOrSend(api, chatID: chatID, messageID: nil, text: statusAnswer, keyboard: menuKeyboard())
            case "apps":
                let appsAnswer = appsText()
                await editOrSend(api, chatID: chatID, messageID: nil, text: appsAnswer, keyboard: menuKeyboard())
            case "refresh":
                await runRefresh(api, chatID: chatID, messageID: nil)
            case "diag":
                let diagAnswer = await diagText()
                await editOrSend(api, chatID: chatID, messageID: nil, text: diagAnswer, keyboard: menuKeyboard())
            case "id":
                await editOrSend(api, chatID: chatID, messageID: nil, text: "ID: \(user.id)")
            case "":
                break
            default:
                await editOrSend(api, chatID: chatID, messageID: nil, text: unknownCommandText())
            }
            return
        }

        if let callback = update.callback_query {
            guard let owner = ownerIDValue, owner == callback.from.id else {
                await api.answerCallbackQuery(id: callback.id, text: nil)
                return
            }
            handledCount += 1
            await api.answerCallbackQuery(id: callback.id, text: nil)
            let data = (callback.data ?? "").lowercased()
            let action = data.hasPrefix("cmd:") ? String(data.dropFirst(4)) : data
            let chatID = callback.message?.chat.id ?? callback.from.id
            let messageID = callback.message?.message_id
            switch action {
            case "menu":
                await editOrSend(api, chatID: chatID, messageID: messageID, text: menuText(), keyboard: menuKeyboard())
            case "status":
                let statusAnswer = await statusText()
                await editOrSend(api, chatID: chatID, messageID: messageID, text: statusAnswer, keyboard: menuKeyboard())
            case "apps":
                let appsAnswer = appsText()
                await editOrSend(api, chatID: chatID, messageID: messageID, text: appsAnswer, keyboard: menuKeyboard())
            case "refresh":
                await runRefresh(api, chatID: chatID, messageID: messageID)
            case "diag":
                let diagAnswer = await diagText()
                await editOrSend(api, chatID: chatID, messageID: messageID, text: diagAnswer, keyboard: menuKeyboard())
            default:
                break
            }
        }
    }

    private static func parseCommand(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return "" }
        let first = trimmed.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).first.map(String.init) ?? ""
        var name = String(first.dropFirst())
        if let at = name.firstIndex(of: "@") { name = String(name[..<at]) }
        return name.lowercased()
    }

    // MARK: Bot texts (in the bot's own language)

    /// Ukrainian / Russian / German / English text, picked by the bot language chosen in Settings.
    private func bt(_ uk: String, _ ru: String, _ de: String, _ en: String) -> String {
        switch language {
        case .uk: return uk
        case .ru: return ru
        case .de: return de
        case .en: return en
        }
    }

    private func menuKeyboard() -> [[TGButton]] {
        [
            [TGButton(text: bt("Статус", "Статус", "Status", "Status"), data: "cmd:status"),
             TGButton(text: bt("Додатки", "Приложения", "Apps", "Apps"), data: "cmd:apps")],
            [TGButton(text: bt("Оновити", "Обновить", "Aktualisieren", "Refresh"), data: "cmd:refresh"),
             TGButton(text: bt("Діагностика", "Диагностика", "Diagnose", "Diagnostics"), data: "cmd:diag")],
        ]
    }

    private func ownerMissingHint(userID: Int64) -> String {
        bt("OWNER_ID не налаштовано. Ваш Telegram ID: \(userID). Впишіть його в Налаштуваннях SideBot → Telegram-бот.",
           "OWNER_ID не настроен. Ваш Telegram ID: \(userID). Укажите его в Настройках SideBot → Telegram-бот.",
           "OWNER_ID ist nicht gesetzt. Ihre Telegram-ID: \(userID). Tragen Sie sie in SideBot → Einstellungen → Telegram-Bot ein.",
           "OWNER_ID is not set. Your Telegram ID: \(userID). Add it in SideBot → Settings → Telegram bot.")
    }

    private func unknownCommandText() -> String {
        bt("Невідома команда. Доступні: /menu, /status, /apps, /refresh, /diag",
           "Неизвестная команда. Доступны: /menu, /status, /apps, /refresh, /diag",
           "Unbekannter Befehl. Verfügbar: /menu, /status, /apps, /refresh, /diag",
           "Unknown command. Available: /menu, /status, /apps, /refresh, /diag")
    }

    private func menuText() -> String {
        let model = SideBotModel.shared
        var lines: [String] = [bt("SideBot на зв'язку.", "SideBot на связи.", "SideBot ist verbunden.", "SideBot is online."), ""]
        lines.append(certificateLine())
        lines.append(bt("Контейнер: \(model.installed.count) дод.",
                        "Контейнер: \(model.installed.count) прил.",
                        "Container: \(model.installed.count) Apps",
                        "Container: \(model.installed.count) apps"))
        if let first = model.pairingFiles.first {
            let extra = model.pairingFiles.count > 1 ? " (+\(model.pairingFiles.count - 1))" : ""
            lines.append(bt("Паринг: є · \(first)\(extra)",
                            "Спаривание: есть · \(first)\(extra)",
                            "Pairing: vorhanden · \(first)\(extra)",
                            "Pairing: present · \(first)\(extra)"))
        } else {
            lines.append(bt("Паринг: файлу немає", "Спаривание: файла нет", "Pairing: keine Datei", "Pairing: no file"))
        }
        lines.append(bt("Локальний сервер: \(serverStateText())",
                        "Локальный сервер: \(serverStateText())",
                        "Lokaler Server: \(serverStateText())",
                        "Local server: \(serverStateText())"))
        lines.append("")
        lines.append(bt("Оберіть дію:", "Выберите действие:", "Aktion wählen:", "Choose an action:"))
        return clamped(lines.joined(separator: "\n"))
    }

    private func serverStateText() -> String {
        let kern = KernariumRuntime.shared
        if kern.botRunning && kern.localReady { return bt("працює", "работает", "läuft", "running") }
        if kern.botRunning { return bt("піднімається", "поднимается", "startet", "starting") }
        return bt("зупинено", "остановлен", "gestoppt", "stopped")
    }

    private func vpnStatusLine() async -> String {
        let result: LoopbackVPN.ProbeResult = await withCheckedContinuation { (continuation: CheckedContinuation<LoopbackVPN.ProbeResult, Never>) in
            LoopbackVPN.probe { continuation.resume(returning: $0) }
        }
        switch result {
        case .up(let port):
            return bt("VPN 10.7.0.1: відповідає (порт \(port))",
                      "VPN 10.7.0.1: отвечает (порт \(port))",
                      "VPN 10.7.0.1: antwortet (Port \(port))",
                      "VPN 10.7.0.1: responding (port \(port))")
        case .down:
            return bt("VPN 10.7.0.1: не відповідає", "VPN 10.7.0.1: не отвечает",
                      "VPN 10.7.0.1: antwortet nicht", "VPN 10.7.0.1: not responding")
        case .unknown:
            return bt("VPN 10.7.0.1: невідомо", "VPN 10.7.0.1: неизвестно",
                      "VPN 10.7.0.1: unbekannt", "VPN 10.7.0.1: unknown")
        }
    }

    private func appleIDLine() -> String {
        let account = SideBotApple.state()
        if account.signedIn {
            let team = account.team.isEmpty ? account.teamID : account.team
            var line: String
            if team.isEmpty {
                line = bt("Apple ID: \(account.appleID) · підключено",
                          "Apple ID: \(account.appleID) · подключено",
                          "Apple ID: \(account.appleID) · verbunden",
                          "Apple ID: \(account.appleID) · connected")
            } else {
                line = bt("Apple ID: \(account.appleID) · \(team) · підключено",
                          "Apple ID: \(account.appleID) · \(team) · подключено",
                          "Apple ID: \(account.appleID) · \(team) · verbunden",
                          "Apple ID: \(account.appleID) · \(team) · connected")
            }
            if let expires = account.expires {
                let days = Calendar.current.dateComponents([.day], from: Date(), to: expires).day ?? 0
                line += bt(" · до \(dayString(expires)) (\(days) дн.)",
                           " · до \(dayString(expires)) (\(days) дн.)",
                           " · bis \(dayString(expires)) (\(days) Tage)",
                           " · until \(dayString(expires)) (\(days) d)")
            }
            return line
        }
        let email = SideBotApple.savedEmail ?? ""
        if !email.isEmpty {
            return bt("Apple ID: \(email) · сесія спливла — потрібен вхід",
                      "Apple ID: \(email) · сессия истекла — нужен вход",
                      "Apple ID: \(email) · Sitzung abgelaufen — Anmeldung nötig",
                      "Apple ID: \(email) · session expired — sign-in needed")
        }
        return bt("Apple ID: не підключено", "Apple ID: не подключено",
                  "Apple ID: nicht verbunden", "Apple ID: not connected")
    }

    private func certificateLine() -> String {
        let cert = SideBotModel.shared.certificate ?? CertificateStore.shared.info
        guard CertificateStore.shared.isConfigured, let cert else {
            return bt("Сертифікат: не імпортовано", "Сертификат: не импортирован",
                      "Zertifikat: nicht importiert", "Certificate: not imported")
        }
        let team = (cert.teamID?.isEmpty == false) ? (cert.teamID ?? "—") : "—"
        if let expires = cert.expiresAt {
            let days = cert.daysRemaining ?? 0
            return bt("Сертифікат: \(team) · \(days) дн. (до \(dayString(expires)))",
                      "Сертификат: \(team) · \(days) дн. (до \(dayString(expires)))",
                      "Zertifikat: \(team) · \(days) Tage (bis \(dayString(expires)))",
                      "Certificate: \(team) · \(days) d (until \(dayString(expires)))")
        }
        return bt("Сертифікат: \(team) · термін невідомий",
                  "Сертификат: \(team) · срок неизвестен",
                  "Zertifikat: \(team) · Ablauf unbekannt",
                  "Certificate: \(team) · expiry unknown")
    }

    // MARK: Command answers

    private func statusText() async -> String {
        let model = SideBotModel.shared
        var lines: [String] = [bt("SideBot · статус", "SideBot · статус", "SideBot · Status", "SideBot · status"), ""]
        if let first = model.pairingFiles.first {
            let extra = model.pairingFiles.count > 1 ? " (+\(model.pairingFiles.count - 1))" : ""
            lines.append(bt("Паринг: є · \(first)\(extra)",
                            "Спаривание: есть · \(first)\(extra)",
                            "Pairing: vorhanden · \(first)\(extra)",
                            "Pairing: present · \(first)\(extra)"))
        } else {
            lines.append(bt("Паринг: файлу немає", "Спаривание: файла нет", "Pairing: keine Datei", "Pairing: no file"))
        }
        let kern = KernariumRuntime.shared
        lines.append(bt("Локальний сервер 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Локальный сервер 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Lokaler Server 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Local server 127.0.0.1:\(kern.botPort): \(serverStateText())"))
        lines.append(await vpnStatusLine())
        lines.append(appleIDLine())
        lines.append(certificateLine())
        if let profile = ProvisioningProfile.embedded() {
            lines.append(bt("Профіль підпису: \(profile.name) · \(profile.daysRemaining) дн.",
                            "Профиль подписи: \(profile.name) · \(profile.daysRemaining) дн.",
                            "Signaturprofil: \(profile.name) · \(profile.daysRemaining) Tage",
                            "Signing profile: \(profile.name) · \(profile.daysRemaining) d"))
        } else {
            lines.append(bt("Профіль підпису не знайдено в бандлі",
                            "Профиль подписи не найден в бандле",
                            "Signaturprofil nicht im Bundle gefunden",
                            "Signing profile not found in the bundle"))
        }
        return clamped(lines.joined(separator: "\n"))
    }

    private func signatureLine(expiresAt: Date?, days: Int?) -> String {
        guard let expiresAt, let days else {
            return bt("термін підпису невідомий", "срок подписи неизвестен",
                      "Signaturdauer unbekannt", "signature expiry unknown")
        }
        return bt("підпис ще \(days) дн. (до \(dayString(expiresAt)))",
                  "подпись ещё \(days) дн. (до \(dayString(expiresAt)))",
                  "Signatur noch \(days) Tage (bis \(dayString(expiresAt)))",
                  "signature \(days) days left (until \(dayString(expiresAt)))")
    }

    private func appsText() -> String {
        let model = SideBotModel.shared
        DeviceAppsStore.shared.reload()
        let cert = model.certificate ?? CertificateStore.shared.info
        let certExpiry = cert?.expiresAt
        let certDays = cert?.daysRemaining
        var lines: [String] = [bt("Активні додатки", "Активные приложения", "Aktive Apps", "Active apps")]
        if model.installed.isEmpty {
            lines.append(bt("Контейнер: порожній", "Контейнер: пуст", "Container: leer", "Container: empty"))
        } else {
            lines.append(bt("Контейнер (\(model.installed.count)):",
                            "Контейнер (\(model.installed.count)):",
                            "Container (\(model.installed.count)):",
                            "Container (\(model.installed.count)):"))
            for app in model.installed.prefix(25) {
                lines.append("• \(app.displayName) — \(app.bundleID) · v\(app.version)")
                lines.append("  " + signatureLine(expiresAt: certExpiry, days: certDays))
            }
            if model.installed.count > 25 {
                lines.append(bt("…і ще \(model.installed.count - 25)",
                                "…и ещё \(model.installed.count - 25)",
                                "…und noch \(model.installed.count - 25)",
                                "…and \(model.installed.count - 25) more"))
            }
        }
        let device = DeviceAppsStore.shared.apps
        if !device.isEmpty {
            lines.append("")
            lines.append(bt("На iPhone (\(device.count)):",
                            "На iPhone (\(device.count)):",
                            "Auf dem iPhone (\(device.count)):",
                            "On the iPhone (\(device.count)):"))
            for app in device.prefix(25) {
                lines.append("• \(app.name) — \(app.bundleID) · v\(app.version)")
                if let expires = app.expiresAt {
                    let days = Calendar.current.dateComponents([.day], from: Date(), to: expires).day ?? 0
                    lines.append("  " + signatureLine(expiresAt: expires, days: days))
                } else {
                    lines.append("  " + bt("термін підпису невідомий", "срок подписи неизвестен",
                                           "Signaturdauer unbekannt", "signature expiry unknown"))
                }
            }
            if device.count > 25 {
                lines.append(bt("…і ще \(device.count - 25)",
                                "…и ещё \(device.count - 25)",
                                "…und noch \(device.count - 25)",
                                "…and \(device.count - 25) more"))
            }
        }
        return clamped(lines.joined(separator: "\n"))
    }

    private func runRefresh(_ api: TelegramAPI, chatID: Int64, messageID: Int?) async {
        let model = SideBotModel.shared
        let progress = bt("Перепідписую додатки…", "Переподписываю приложения…",
                          "Signiere Apps neu…", "Re-signing apps…")
        var targetMessageID: Int? = messageID
        if let messageID {
            do {
                try await api.editMessageText(chatID: chatID, messageID: messageID, text: progress, keyboard: nil)
            } catch {
                let description = Self.redact(error.localizedDescription, token: token).lowercased()
                if !description.contains("message is not modified") { targetMessageID = nil }
            }
        } else {
            do {
                let sent = try await api.sendMessage(chatID: chatID, text: progress)
                targetMessageID = sent?.message_id
            } catch {
                targetMessageID = nil
            }
        }
        guard CertificateStore.shared.isConfigured else {
            let text = bt("Сертифікат не імпортовано — оновлення неможливе. Імпортуйте .p12 у Налаштуваннях SideBot.",
                          "Сертификат не импортирован — обновление невозможно. Импортируйте .p12 в Настройках SideBot.",
                          "Kein Zertifikat importiert — Aktualisierung nicht möglich. Importieren Sie die .p12 in den SideBot-Einstellungen.",
                          "No certificate imported — cannot refresh. Import the .p12 in SideBot Settings.")
            await editOrSend(api, chatID: chatID, messageID: targetMessageID, text: text, keyboard: menuKeyboard())
            return
        }
        if model.busy {
            let text = bt("Вже виконується інша операція — спробуйте трохи згодом.",
                          "Уже выполняется другая операция — попробуйте позже.",
                          "Eine andere Operation läuft bereits — bitte später erneut versuchen.",
                          "Another operation is already running — try again shortly.")
            await editOrSend(api, chatID: chatID, messageID: targetMessageID, text: text, keyboard: menuKeyboard())
            return
        }
        SideBotDiagLog.log("telegram: /refresh started")
        let outcome = await model.refreshAll()
        let text = refreshReport(outcome)
        await editOrSend(api, chatID: chatID, messageID: targetMessageID, text: text, keyboard: menuKeyboard())
        SideBotDiagLog.log("telegram: /refresh finished signed=\(outcome.signed) failed=\(outcome.failures.count)")
    }

    private func refreshReport(_ outcome: RefreshOutcome) -> String {
        if outcome.noCertificate {
            return bt("Сертифікат не імпортовано — оновлення неможливе.",
                      "Сертификат не импортирован — обновление невозможно.",
                      "Kein Zertifikat importiert — Aktualisierung nicht möglich.",
                      "No certificate imported — cannot refresh.")
        }
        var lines: [String] = []
        if outcome.failures.isEmpty {
            if outcome.signed == 0 {
                lines.append(bt("Додатків у контейнері немає — нічого оновлювати.",
                                "Приложений в контейнере нет — обновлять нечего.",
                                "Keine Apps im Container — nichts zu aktualisieren.",
                                "No apps in the container — nothing to refresh."))
            } else {
                lines.append(bt("Оновлено \(outcome.signed) дод.",
                                "Обновлено \(outcome.signed) прил.",
                                "\(outcome.signed) Apps aktualisiert",
                                "Refreshed \(outcome.signed) app(s)"))
            }
        } else {
            lines.append(bt("Оновлено \(outcome.signed), з помилками \(outcome.failures.count):",
                            "Обновлено \(outcome.signed), с ошибками \(outcome.failures.count):",
                            "\(outcome.signed) aktualisiert, \(outcome.failures.count) fehlgeschlagen:",
                            "Refreshed \(outcome.signed), \(outcome.failures.count) failed:"))
            for (name, error) in outcome.failures.prefix(8) {
                lines.append("• \(name): \(String(error.prefix(200)))")
            }
            if outcome.failures.count > 8 {
                lines.append(bt("…і ще \(outcome.failures.count - 8)",
                                "…и ещё \(outcome.failures.count - 8)",
                                "…und noch \(outcome.failures.count - 8)",
                                "…and \(outcome.failures.count - 8) more"))
            }
        }
        return clamped(lines.joined(separator: "\n"))
    }

    private func diagText() async -> String {
        let model = SideBotModel.shared
        let kern = KernariumRuntime.shared
        kern.refreshMemory()
        let mcp = MCPServer.shared
        let keepWord: String
        switch model.keeper.mode {
        case .off: keepWord = bt("вимкнено", "выключено", "aus", "off")
        case .audio: keepWord = bt("аудіо", "аудио", "Audio", "audio")
        case .location: keepWord = bt("локація", "локация", "Standort", "location")
        case .both: keepWord = bt("аудіо + локація", "аудио + локация", "Audio + Standort", "audio + location")
        }
        let mcpState = mcp.running ? bt("працює", "работает", "läuft", "running")
                                   : bt("вимкнено", "выключено", "aus", "off")
        var lines: [String] = [bt("Діагностика SideBot", "Диагностика SideBot", "SideBot-Diagnose", "SideBot diagnostics")]
        lines.append(bt("Версія: \(LocalBotServer.versionLine())",
                        "Версия: \(LocalBotServer.versionLine())",
                        "Version: \(LocalBotServer.versionLine())",
                        "Version: \(LocalBotServer.versionLine())"))
        lines.append(bt("Локальний сервер 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Локальный сервер 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Lokaler Server 127.0.0.1:\(kern.botPort): \(serverStateText())",
                        "Local server 127.0.0.1:\(kern.botPort): \(serverStateText())"))
        lines.append("MCP: \(mcpState)")
        lines.append(bt("Паринг: \(model.pairingFiles.count) файл(ів)",
                        "Спаривание: \(model.pairingFiles.count) файл(ов)",
                        "Pairing: \(model.pairingFiles.count) Datei(en)",
                        "Pairing: \(model.pairingFiles.count) file(s)"))
        lines.append(certificateLine())
        lines.append(appleIDLine())
        lines.append(await vpnStatusLine())
        lines.append(bt("Контейнер: \(model.installed.count) дод. · ROM \(RomStore.shared.current.name)",
                        "Контейнер: \(model.installed.count) прил. · ROM \(RomStore.shared.current.name)",
                        "Container: \(model.installed.count) Apps · ROM \(RomStore.shared.current.name)",
                        "Container: \(model.installed.count) apps · ROM \(RomStore.shared.current.name)"))
        lines.append(bt("Пам'ять: \(kern.availableMegabytes) / \(kern.totalMegabytes) МБ",
                        "Память: \(kern.availableMegabytes) / \(kern.totalMegabytes) МБ",
                        "Speicher: \(kern.availableMegabytes) / \(kern.totalMegabytes) MB",
                        "Memory: \(kern.availableMegabytes) / \(kern.totalMegabytes) MB"))
        lines.append(bt("Утримання фону: \(keepWord)", "Содержание фона: \(keepWord)",
                        "Hintergrund: \(keepWord)", "Background keep-alive: \(keepWord)"))
        lines.append(bt("Telegram: @\(botUsername ?? "—") · команд: \(handledCount)",
                        "Telegram: @\(botUsername ?? "—") · команд: \(handledCount)",
                        "Telegram: @\(botUsername ?? "—") · Befehle: \(handledCount)",
                        "Telegram: @\(botUsername ?? "—") · commands: \(handledCount)"))
        let log = Self.redact(SideBotDiagLog.text(limit: 6), token: token)
        if !log.isEmpty {
            lines.append("")
            lines.append(bt("Останні рядки журналу:", "Последние строки журнала:",
                            "Letzte Logzeilen:", "Last log lines:"))
            lines.append(log)
        }
        return clamped(lines.joined(separator: "\n"))
    }

    // MARK: Sending

    private func editOrSend(_ api: TelegramAPI, chatID: Int64, messageID: Int?, text: String, keyboard: [[TGButton]]? = nil) async {
        let body = clamped(text)
        if let messageID {
            do {
                try await api.editMessageText(chatID: chatID, messageID: messageID, text: body, keyboard: keyboard)
                return
            } catch {
                let description = Self.redact(error.localizedDescription, token: token).lowercased()
                if description.contains("message is not modified") { return }
            }
        }
        do {
            _ = try await api.sendMessage(chatID: chatID, text: body, keyboard: keyboard)
        } catch {
            SideBotDiagLog.log("telegram: send failed: \(Self.redact(error.localizedDescription, token: token))")
        }
    }

    // MARK: Helpers

    private func clamped(_ text: String, limit: Int = 3900) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }

    private func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Removes anything shaped like a bot token from a message that is about to be logged or shown.
    static func redact(_ text: String, token: String?) -> String {
        var out = text
        if let token, !token.isEmpty { out = out.replacingOccurrences(of: token, with: "***") }
        if let regex = try? NSRegularExpression(pattern: "[0-9]{5,}:[A-Za-z0-9_-]{20,}") {
            let range = NSRange(out.startIndex ..< out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "***")
        }
        return out
    }

    // MARK: Keychain

    private static func readToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveToken(_ token: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: tokenAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = Data(token.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private static func deleteToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: tokenAccount,
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }
}
