import Foundation

/// Updates the interface pages without reinstalling the .ipa.
///
/// The bundled `sidebot.html`, `agent.html`, `appstore.html` and `sidebyside.html` are the fallback; a downloaded copy
/// in `Documents/SideBotWebUI` is served instead, so a new page reaches the iPhone as soon as it is published —
/// without rebuilding the .ipa. The pages come from the project's own Cloudflare Worker
/// (`sidebot-dl.sidebot.workers.dev/webui/`, backed by Workers KV), not from GitHub: `Sideb0t/Sidebot-ios` is
/// private, so a raw URL there answers 404 for everyone. A page is written only when the server answered 200 and the
/// whole file arrived; `webui/manifest.json` lists the size and sha256 of each published page.
@MainActor
final class WebResourceUpdater: ObservableObject {
    static let shared = WebResourceUpdater()

    static let defaultBase = "https://sidebot-dl.sidebot.workers.dev/webui/"
    private static let files = ["sidebot.html", "agent.html", "appstore.html", "sidebyside.html"]

    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var installed: [String: String] = [:]   // file → ETag-ish stamp

    private init() {
        refreshInstalled()
    }

    nonisolated static var rootURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SideBotWebUI", isDirectory: true)
    }

    var root: URL { Self.rootURL }

    /// A downloaded page, readable from the server's queue without touching the actor.
    nonisolated static func downloadedPage(_ name: String) -> URL? {
        let url = rootURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var base: String {
        let stored = (UserDefaults.standard.string(forKey: "sidebot.webUpdateBase") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A base saved while the pages lived on raw.githubusercontent answers 404 now that the repository is private;
        // it falls back to the Worker instead of leaving the updater broken.
        if stored.isEmpty || stored.contains("raw.githubusercontent.com") || stored.contains("github.com/Sideb0t") {
            return Self.defaultBase
        }
        return stored
    }

    func refreshInstalled() {
        var map: [String: String] = [:]
        for name in Self.files {
            let url = root.appendingPathComponent(name)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               let date = attributes[.modificationDate] as? Date {
                map[name] = DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
            }
        }
        installed = map
    }

    /// One tap: fetch every page and write the ones that changed. Returns a short human line for the UI.
    @discardableResult
    func update() async -> String {
        guard !running else { return status }
        running = true
        status = L10n.t("Перевіряю оновлення сторінок…", "Checking page updates…",
                        ru: "Проверяю обновления страниц…", de: "Prüfe Seiten-Updates…")
        defer { running = false; refreshInstalled() }

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var updated = 0
        var skipped = 0
        var failures: [String] = []

        for name in Self.files {
            guard let url = URL(string: base + name) else { continue }
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count > 512 else {
                    failures.append(name)
                    continue
                }
                let destination = root.appendingPathComponent(name)
                if let existing = try? Data(contentsOf: destination), existing == data {
                    skipped += 1
                    continue
                }
                try data.write(to: destination, options: .atomic)
                updated += 1
            } catch {
                failures.append(name)
            }
        }

        if failures.isEmpty {
            status = L10n.t("Оновлено \(updated), без змін \(skipped)",
                            "Updated \(updated), unchanged \(skipped)",
                            ru: "Обновлено \(updated), без изменений \(skipped)",
                            de: "Aktualisiert \(updated), unverändert \(skipped)")
        } else {
            status = L10n.t("Оновлено \(updated), не вдалося: \(failures.joined(separator: ", "))",
                            "Updated \(updated), failed: \(failures.joined(separator: ", "))",
                            ru: "Обновлено \(updated), не удалось: \(failures.joined(separator: ", "))",
                            de: "Aktualisiert \(updated), fehlgeschlagen: \(failures.joined(separator: ", "))")
        }
        return status
    }

    /// A downloaded page, when there is one.
    func localPage(_ name: String) -> URL? { Self.downloadedPage(name) }

    func reset() {
        try? FileManager.default.removeItem(at: root)
        refreshInstalled()
        status = L10n.t("Повернуто вбудовані сторінки", "Bundled pages restored",
                        ru: "Возвращены встроенные страницы", de: "Eingebaute Seiten wiederhergestellt")
    }
}
