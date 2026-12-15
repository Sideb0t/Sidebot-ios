import AppIntents
import Foundation

// MARK: - Shared plumbing

private enum IntentSupport {
    @MainActor
    static func model() -> SideBotModel { SideBotModel.shared }
}

struct InstalledGuestOptions: DynamicOptionsProvider {
    func results() async throws -> [String] {
        await MainActor.run {
            GuestLibrary.shared.installedApps().map { $0.bundleID }
        }
    }
}

enum KeepAliveModeAppEnum: String, AppEnum {
    case off
    case audio
    case location
    case both

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Режим фону"
    static var caseDisplayRepresentations: [KeepAliveModeAppEnum: DisplayRepresentation] = [
        .off: DisplayRepresentation(title: "Вимкнено"),
        .audio: DisplayRepresentation(title: "Аудіо-луп"),
        .location: DisplayRepresentation(title: "Локація"),
        .both: DisplayRepresentation(title: "Аудіо + локація"),
    ]

    var mode: KeepAliveMode {
        switch self {
        case .off: return .off
        case .audio: return .audio
        case .location: return .location
        case .both: return .both
        }
    }
}

// MARK: - 1. Refresh every installed app

struct RefreshAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Оновити всі додатки в SideBot"
    static var description = IntentDescription("Перепідписує кожен встановлений .ipa сертифікатом із SideBot.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = await IntentSupport.model()
        await model.refreshAll()
        return .result(dialog: IntentDialog(stringLiteral: await model.statusLine))
    }
}

// MARK: - 2. Launch a guest app (optionally with the JIT flag)

struct LaunchGuestAppIntent: AppIntent {
    static var title: LocalizedStringResource = "Запустити додаток у SideBot"
    static var description = IntentDescription("Відкриває гостьовий .ipa всередині SideBot (LiveProcess). JIT вмикає прапорець JIT для додатка.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Додаток", optionsProvider: InstalledGuestOptions())
    var guest: String

    @Parameter(title: "Увімкнути JIT", default: false)
    var jit: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Запустити \(\.$guest) у SideBot\(\.$jit)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = await IntentSupport.model()
        if let error = await model.launch(argument: guest, jit: jit) {
            return .result(dialog: IntentDialog(stringLiteral: error))
        }
        let name = await model.launchedApp?.displayName ?? guest
        return .result(dialog: IntentDialog(stringLiteral: L10n.t("Запускаю \(name)", "Starting \(name)", ru: "Запускаю \(name)", de: "Ich beginne \(name)")))
    }
}

// MARK: - 3. Background keep-alive

struct KeepAliveModeIntent: AppIntent {
    static var title: LocalizedStringResource = "Тримати фон SideBot"
    static var description = IntentDescription("Перемикає аудіо-луп, локацію або вимикає утримання фону.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Режим")
    var mode: KeepAliveModeAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Утримувати фон: \(\.$mode)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let chosen = mode.mode
        await MainActor.run {
            SideBotModel.shared.setKeepAlive(chosen)
        }
        return .result(dialog: IntentDialog(stringLiteral: L10n.t("Фон: \(chosen.title)", "Background: \(chosen.title)", ru: "Фон: \(chosen.title)", de: "Hintergrund: \(chosen.title)")))
    }
}

// MARK: - 4. Certificate expiry

struct CheckExpiryIntent: AppIntent {
    static var title: LocalizedStringResource = "Перевірити сертифікат SideBot"
    static var description = IntentDescription("Повертає кількість днів до кінця сертифіката, яким підписано додатки.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let days = await CertificateStore.shared.validate()?.daysRemaining ?? -1
        let dialog: String
        if days < 0 {
            dialog = L10n.t("Сертифікат не імпортовано або термін невідомий.", "No certificate imported, or the expiry is unknown.")
        } else {
            dialog = L10n.t("До кінця сертифіката \(days) дн.", "\(days) days until the certificate expires.", ru: "К концу сертификата \(days) дн.", de: "Bis zum Ende des Zertifikats \(days) d.")
        }
        return .result(value: days, dialog: IntentDialog(stringLiteral: dialog))
    }
}

// MARK: - 5. Install an .ipa from a URL

struct InstallIpaFromUrlIntent: AppIntent {
    static var title: LocalizedStringResource = "Встановити .ipa у SideBot"
    static var description = IntentDescription("Завантажує .ipa за посиланням, підписує його та додає в контейнер SideBot.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Посилання на .ipa")
    var url: URL

    @Parameter(title: "Назва", default: "")
    var name: String

    static var parameterSummary: some ParameterSummary {
        Summary("Встановити \(\.$url) у SideBot")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = await IntentSupport.model()
        if let error = await model.install(remoteURL: url, nameHint: name.isEmpty ? nil : name) {
            return .result(dialog: IntentDialog(stringLiteral: error))
        }
        return .result(dialog: IntentDialog(stringLiteral: await model.statusLine))
    }
}

// MARK: - 6. Import a .p12

struct ImportP12Intent: AppIntent {
    static var title: LocalizedStringResource = "Імпортувати сертифікат у SideBot"
    static var description = IntentDescription("Бере .p12 з файлової системи (через Shortcuts) і пароль, перевіряє та зберігає його.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Файл .p12")
    var file: IntentFile

    @Parameter(title: "Пароль .p12")
    var password: String

    static var parameterSummary: some ParameterSummary {
        Summary("Імпортувати \(\.$file) у SideBot")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = await IntentSupport.model()
        let data = file.data
        if let error = await model.importCertificate(p12Data: data, password: password) {
            return .result(dialog: IntentDialog(stringLiteral: error))
        }
        return .result(dialog: IntentDialog(stringLiteral: await model.statusLine))
    }
}

// MARK: - Shortcuts surface

struct SideBotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: ["Онови всі додатки в \(.applicationName)", "Refresh every app in \(.applicationName)"],
                    shortTitle: "Оновити додатки",
                    systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(intent: LaunchGuestAppIntent(),
                    phrases: ["Запусти додаток у \(.applicationName)", "Launch a guest app in \(.applicationName)"],
                    shortTitle: "Запустити додаток",
                    systemImageName: "play.fill")
        AppShortcut(intent: KeepAliveModeIntent(),
                    phrases: ["Тримай фон \(.applicationName)", "Keep \(.applicationName) alive"],
                    shortTitle: "Тримати фон",
                    systemImageName: "waveform")
        AppShortcut(intent: CheckExpiryIntent(),
                    phrases: ["Скільки днів сертифіката \(.applicationName)"],
                    shortTitle: "Дні сертифіката",
                    systemImageName: "checkmark.shield")
        AppShortcut(intent: InstallIpaFromUrlIntent(),
                    phrases: ["Встанови .ipa у \(.applicationName)"],
                    shortTitle: "Встановити .ipa",
                    systemImageName: "arrow.down.app")
        AppShortcut(intent: ImportP12Intent(),
                    phrases: ["Імпортуй сертифікат у \(.applicationName)"],
                    shortTitle: "Імпорт .p12",
                    systemImageName: "key.horizontal")
    }
}
