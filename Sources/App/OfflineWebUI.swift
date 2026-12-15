import Foundation

/// The interface that ships inside SideBot.app: the project's own `sidebot.html` (and `agent.html`,
/// `appstore.html`), copied into the bundle root. It is loaded from disk when the local server is not up, so the
/// first tab renders with no server, no Minis and no network at all.
enum OfflineWebUI {
    /// The bundled entry point.
    static var indexURL: URL? {
        if let url = Bundle.main.url(forResource: "sidebot", withExtension: "html") {
            return url
        }
        if let resource = Bundle.main.resourceURL {
            let nested = resource.appendingPathComponent("WebUI/sidebot.html")
            if FileManager.default.fileExists(atPath: nested.path) { return nested }
        }
        return Bundle.main.url(forResource: "index", withExtension: "html")
    }

    static var webRoot: URL? { indexURL?.deletingLastPathComponent() }

    static var isBundled: Bool { indexURL != nil }

    /// A page served next to `sidebot.html`, e.g. `agent.html`.
    static func page(_ name: String) -> URL? {
        if let updated = WebResourceUpdater.downloadedPage(name) { return updated }
        let stem = (name as NSString).deletingPathExtension
        if let url = Bundle.main.url(forResource: stem, withExtension: "html") { return url }
        if let root = webRoot {
            let candidate = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}
