import Foundation

/// The web interface that ships inside SideBot.app. It is loaded from disk, so the first tab renders with no
/// server, no Minis and no network at all; the JS bridge in WebBridge.swift is what makes it live.
enum OfflineWebUI {
    /// The bundled entry point. The files are copied into the bundle root by project.yml, and a folder
    /// reference (`WebUI/index.html`) is accepted too so either layout works.
    static var indexURL: URL? {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            return url
        }
        if let resource = Bundle.main.resourceURL {
            let nested = resource.appendingPathComponent("WebUI/index.html")
            if FileManager.default.fileExists(atPath: nested.path) { return nested }
        }
        return nil
    }

    static var isBundled: Bool { indexURL != nil }
}
