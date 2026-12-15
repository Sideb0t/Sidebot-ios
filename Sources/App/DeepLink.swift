import Foundation

enum SideBotTab: String {
    case sidebot
    case container
    case appStore
    case autoclicker
    case linux
    // Kept so links written for the older layout still resolve: they open a panel over the tabs.
    case android
    case settings

    /// The four tabs of the bottom bar, in order.
    static let bar: [SideBotTab] = [.sidebot, .container, .appStore, .autoclicker, .linux]
}

/// `sidebot://` commands. Every route is also reachable from Shortcuts (see SideBotIntents.swift).
enum SideBotDeepLink: Equatable {
    case install(url: URL, bundle: String?, name: String?)
    case launch(guest: String, jit: Bool)
    case refreshAll
    case keepAlive(KeepAliveMode)
    case importCertificate(url: URL, password: String)
    case open(tab: SideBotTab)
    case tailcat(TailcatConfig)
    case rom(String?)
    case localRestart
    case mcp(Bool)
    case games(URL?)

    static func parse(_ url: URL) -> SideBotDeepLink? {
        guard url.scheme?.lowercased() == "sidebot" else { return nil }
        // sidebot://refresh-all has no host and lands in `host`; sidebot://open?tab=… has host "open".
        let route = (url.host ?? url.path.replacingOccurrences(of: "/", with: "")).lowercased()
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value?.removingPercentEncoding
        }
        func flag(_ name: String) -> Bool {
            let raw = value(name)?.lowercased()
            return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
        }

        switch route {
        case "install":
            guard let raw = value("url"), let remote = URL(string: raw) else { return nil }
            return .install(url: remote, bundle: value("bundle"), name: value("name"))
        case "launch":
            guard let guest = value("guest") ?? value("bundle"), !guest.isEmpty else { return nil }
            return .launch(guest: guest, jit: flag("jit"))
        case "refresh-all", "refreshall", "refresh":
            return .refreshAll
        case "keep-alive", "keepalive":
            let mode = KeepAliveMode(rawValue: (value("mode") ?? "off").lowercased()) ?? .off
            return .keepAlive(mode)
        case "import-cert", "importcert":
            guard let raw = value("url"), let remote = URL(string: raw), let password = value("password") else { return nil }
            return .importCertificate(url: remote, password: password)
        case "open":
            let raw = (value("tab") ?? "sidebot").lowercased()
            let tab = SideBotTab(rawValue: raw)
                ?? (raw == "appstore" || raw == "store" ? .appStore : nil)
                ?? .sidebot
            return .open(tab: tab)
        // `sidebot://agent` is what the floating AI menu of the autoclicker dylib opens: the agent.html panel.
        case "agent", "ai":
            return .open(tab: .autoclicker)
        case "tailcat":
            guard let config = TailcatConfig.from(url: url) else { return nil }
            return .tailcat(config)
        case "rom":
            return .rom(value("id") ?? value("name"))
        case "local-restart", "localrestart", "local":
            return .localRestart
        case "mcp":
            return .mcp(flag("on") || value("on") == nil)
        case "games", "browser":
            return .games(value("url").flatMap { URL(string: $0) })
        default:
            return nil
        }
    }
}

/// The shareable descriptions used by the Settings screen and the report.
enum DeepLinkCatalog {
    struct Entry: Identifiable {
        let scheme: String
        let purpose: String
        var id: String { scheme }
    }

    static let entries: [Entry] = [
        Entry(scheme: "sidebot://install?url=<ipa>&bundle=<id>&name=<title>", purpose: L10n.t("Завантажити, підписати й установити .ipa за посиланням", "Download, sign and install an .ipa from a URL")),
        Entry(scheme: "sidebot://launch?guest=<bundle|name>&jit=true", purpose: L10n.t("Запустити гостьовий додаток (з JIT-прапорцем або без)", "Launch a guest app (with or without the JIT flag)")),
        Entry(scheme: "sidebot://refresh-all", purpose: L10n.t("Перепідписати всі встановлені додатки", "Re-sign every installed app")),
        Entry(scheme: "sidebot://keep-alive?mode=audio|location|off", purpose: L10n.t("Перемкнути режим утримання фону", "Switch the background keep-alive mode")),
        Entry(scheme: "sidebot://import-cert?url=<p12>&password=<pass>", purpose: L10n.t("Імпортувати сертифікат .p12", "Import a .p12 certificate")),
        Entry(scheme: "sidebot://open?tab=sidebot|container|appstore|autoclicker|linux|settings", purpose: L10n.t("Відкрити потрібну вкладку", "Open a tab")),
        Entry(scheme: "sidebot://local-restart", purpose: L10n.t("Запустити або перезапустити локалку 127.0.0.1:8080", "Start or restart the local server on 127.0.0.1:8080")),
        Entry(scheme: "sidebot://rom?id=<профіль>", purpose: L10n.t("Перемкнути ROM-профіль контейнера", "Switch the container's ROM profile")),
        Entry(scheme: "sidebot://tailcat?relay=<host>&exit=<node>&allow=<key1,key2>&on=1", purpose: L10n.t("Передати налаштування P2P-транспорту (QR)", "Hand over the P2P transport's settings (QR)")),
        Entry(scheme: "sidebot://mcp?on=1", purpose: L10n.t("Увімкнути або вимкнути локальний MCP-сервер", "Turn the local MCP server on or off")),
        Entry(scheme: "sidebot://games?url=<адреса>", purpose: L10n.t("Відкрити повноекранний ігровий браузер", "Open the full-screen game browser")),
    ]
}
