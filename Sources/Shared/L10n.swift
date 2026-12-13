import Foundation

/// Two-language strings: Ukrainian for Oleg (and anyone whose device is not English), English otherwise.
enum L10n {
    private static let prefersEnglish: Bool = {
        (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("en")
    }()

    static func t(_ uk: String, _ en: String) -> String {
        prefersEnglish ? en : uk
    }
}
