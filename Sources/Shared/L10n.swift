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
        case .ru:
            if let ru { return ru }
            if let exact = L10nGenerated.ru[uk] { return exact }
            return fromTemplate(uk, table: L10nGenerated.ru, name: "ru") ?? uk
        case .en: return en
        case .de:
            if let de { return de }
            if let exact = L10nGenerated.de[uk] { return exact }
            return fromTemplate(uk, table: L10nGenerated.de, name: "de") ?? en
        }
    }

    // MARK: Translations of texts that carry a value

    /// A table key with an interpolation in it is stored as it is written in the call (`… \(port) відповідає`), while
    /// the call hands over the finished string (`… 8080 відповідає`), so an exact lookup can never find it. After the
    /// exact lookup misses, the text is matched against those keys as patterns: every placeholder becomes a capture,
    /// and the captured values are put into the translation's own placeholders in order. The index and the answers are
    /// kept behind a lock because the interface draws on the main thread while jobs and the local server ask too.
    private final class TemplateIndex {
        static let shared = TemplateIndex()
        private let lock = NSLock()
        private var patterns: [String: NSRegularExpression] = [:]
        private var answers: [String: String] = [:]
        private var keyLists: [String: [String]] = [:]

        func keys(for name: String, table: [String: String]) -> [String] {
            lock.lock(); defer { lock.unlock() }
            if let cached = keyLists[name] { return cached }
            let list = table.keys.filter { $0.contains("\\(") }.sorted { $0.count > $1.count }
            keyLists[name] = list
            return list
        }

        func answer(for key: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            return answers[key]
        }

        func store(_ answer: String, for key: String) {
            lock.lock(); defer { lock.unlock() }
            answers[key] = answer
        }

        func pattern(for key: String) -> NSRegularExpression? {
            lock.lock(); defer { lock.unlock() }
            if let cached = patterns[key] { return cached }
            var source = "^"
            var rest = Substring(key)
            while let open = rest.range(of: "\\(") {
                source += NSRegularExpression.escapedPattern(for: String(rest[..<open.lowerBound]))
                guard let close = rest.range(of: ")", range: open.upperBound ..< rest.endIndex) else { break }
                source += "(.*?)"
                rest = rest[close.upperBound...]
            }
            source += NSRegularExpression.escapedPattern(for: String(rest)) + "$"
            guard let expression = try? NSRegularExpression(pattern: source,
                                                           options: [.dotMatchesLineSeparators]) else {
                return nil
            }
            patterns[key] = expression
            return expression
        }
    }

    private static func fromTemplate(_ text: String, table: [String: String], name: String) -> String? {
        let index = TemplateIndex.shared
        let cacheKey = name + "|" + text
        if let known = index.answer(for: cacheKey) { return known }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        for key in index.keys(for: name, table: table) {
            guard let expression = index.pattern(for: key),
                  let match = expression.firstMatch(in: text, range: range) else { continue }
            var values: [String] = []
            for group in 1 ..< match.numberOfRanges {
                if let found = Range(match.range(at: group), in: text) { values.append(String(text[found])) }
            }
            var result = table[key] ?? ""
            for value in values {
                guard let open = result.range(of: "\\("),
                      let close = result.range(of: ")", range: open.upperBound ..< result.endIndex) else { break }
                result.replaceSubrange(open.lowerBound ..< close.upperBound, with: value)
            }
            index.store(result, for: cacheKey)
            return result
        }
        return nil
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
