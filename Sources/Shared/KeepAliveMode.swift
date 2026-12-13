import Foundation

/// The background keep-alive modes. Shared with the widget (which shows the current one) and with Shortcuts.
enum KeepAliveMode: String, CaseIterable, Identifiable {
    case off
    case audio
    case location
    case both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return L10n.t("Вимкнено", "Off")
        case .audio: return L10n.t("Аудіо-луп", "Audio loop")
        case .location: return L10n.t("Локація", "Location")
        case .both: return L10n.t("Аудіо + локація", "Audio + location")
        }
    }

    var shortTitle: String {
        switch self {
        case .off: return L10n.t("вимк", "off")
        case .audio: return "♪"
        case .location: return "◎"
        case .both: return "♪◎"
        }
    }

    var wantsAudio: Bool { self == .audio || self == .both }
    var wantsLocation: Bool { self == .location || self == .both }
}
