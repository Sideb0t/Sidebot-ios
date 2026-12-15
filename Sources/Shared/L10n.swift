import Foundation

extension Notification.Name {
    /// Posted when the interface language changes, so every tab redraws in the new language.
    static let sideBotLanguageChanged = Notification.Name("SideBotLanguageChanged")
}

/// Four-language interface: Ukrainian, Russian, English and German, chosen once in Settings and used by the native
/// tabs and by the embedded pages (their `lang` arrives in the local backend's state).
///
/// A string that has no translation for the chosen language falls back to Ukrainian for Russian and to English for
/// German, which keeps every screen readable while the catalog is filled in.
enum L10n {
    enum Language: String, CaseIterable, Identifiable {
        case uk
        case ru
        case en
        case de

        var id: String { rawValue }

        /// The name in the language itself, as a language picker should show it.
        var title: String {
            switch self {
            case .uk: return "Українська"
            case .ru: return "Русский"
            case .en: return "English"
            case .de: return "Deutsch"
            }
        }

        var short: String {
            switch self {
            case .uk: return "UK"
            case .ru: return "RU"
            case .en: return "EN"
            case .de: return "DE"
            }
        }
    }

    private static let defaultsKey = "sidebot.language"
    private static var cached: Language?

    /// The language the interface is drawn in: the one saved in Settings, else the device's own.
    static var language: Language {
        if let cached { return cached }
        let resolved = stored ?? system
        cached = resolved
        return resolved
    }

    static func setLanguage(_ language: Language) {
        UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
        cached = language
        NotificationCenter.default.post(name: .sideBotLanguageChanged, object: nil)
    }

    static var stored: Language? {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey) else { return nil }
        return Language(rawValue: raw)
    }

    private static var system: Language {
        let preferred = (Locale.preferredLanguages.first ?? "en").lowercased()
        if preferred.hasPrefix("uk") { return .uk }
        if preferred.hasPrefix("ru") { return .ru }
        if preferred.hasPrefix("de") { return .de }
        return .en
    }

    /// `t("Українською", "English")`, with optional Russian and German lines. Missing translations fall back:
    /// Russian → Ukrainian, German → English.
    static func t(_ uk: String, _ en: String, ru: String? = nil, de: String? = nil) -> String {
        switch language {
        case .uk: return uk
        case .ru: return ru ?? L10nGenerated.ru[uk] ?? uk
        case .en: return en
        case .de: return de ?? L10nGenerated.de[uk] ?? en
        }
    }
}

/// Bumped when the language changes, so the whole tree is rebuilt: SwiftUI caches the strings a view was built with,
/// and without this only the settings sheet would redraw.
@MainActor
final class LanguageStore: ObservableObject {
    static let shared = LanguageStore()
    @Published private(set) var revision = 0

    private init() {
        NotificationCenter.default.addObserver(forName: .sideBotLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.revision += 1 }
        }
    }
}
