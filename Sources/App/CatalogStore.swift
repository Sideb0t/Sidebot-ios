import Foundation

/// Native fetch for the app catalog. WKWebView pages cannot read a remote repo.json directly because the
/// sources do not send CORS headers; the host fetches them with URLSession and hands the parsed list to the page.
struct CatalogSource: Equatable {
    let url: String
    var name: String
}

struct CatalogEntry: Identifiable {
    let id: String
    let name: String
    let developer: String
    let bundleID: String
    let version: String
    let size: Int64
    let icon: String
    let downloadURL: String
    let description: String
    let sourceName: String
    let sourceURL: String
    let date: String
    let category: String
    let shots: [String]
    let whatsNew: String

    var payload: [String: Any] {
        [
            "id": id,
            "name": name,
            "dev": developer,
            "bundle": bundleID,
            "version": version,
            "size": size,
            "icon": icon,
            "url": downloadURL,
            "desc": description,
            "sourceName": sourceName,
            "sourceURL": sourceURL,
        ]
    }

    /// The card shape the SideBot page reads (the same keys Minis' `_miniapp_app_card` gives): `bundle`, `name`,
    /// `version`, `icon` (the local proxy path when the icon is remote — COEP blocks a plain cross-origin image),
    /// `date`, `size` as a formatted string, `source`, `desc`, `shots`, `cat`.
    var card: [String: Any] {
        let format = ByteCountFormatter()
        format.countStyle = .file
        var row: [String: Any] = [
            "id": id,
            "name": name,
            "dev": developer,
            "bundle": bundleID,
            "version": version,
            "icon": icon,
            "url": downloadURL,
            "desc": description,
            "source": sourceName,
            "sourceName": sourceName,
            "sourceURL": sourceURL,
            "date": date,
            "cat": category,
            "shots": shots,
            "whats_new": whatsNew,
            "size": size > 0 ? format.string(fromByteCount: size) : "",
            "bytes": size,
            "first": String(name.prefix(1)).uppercased(),
        ]
        if WebAppIDs.isRAM(bundleID) { row["ram"] = true }
        return row
    }
}

struct CatalogNews {
    let title: String
    let caption: String
    let date: String
}

/// One source as the SideBot page lists it: enabled sources feed the catalog, disabled ones stay in the list until
/// the user turns them on again.
struct WebSourceRow {
    let id: String
    let name: String
    let url: String
    let enabled: Bool
    let builtin: Bool
}

struct CatalogLoadResult {
    var apps: [CatalogEntry] = []
    var sources: [CatalogSource] = []
    var errors: [(url: String, message: String)] = []
    var news: [CatalogNews] = []
}

/// Loads the AltStore-format `source.json` / `repo.json` feeds the catalog page browses.
final class CatalogStore {
    static let shared = CatalogStore()

    private let defaultsKey = "catalog.sources"
    private let disabledKey = "catalog.disabledSources"
    private let namesKey = "catalog.sourceNames"

    /// The last catalog loaded from the enabled sources, so an install request can resolve a bundle id to its URL.
    private(set) var cachedEntries: [CatalogEntry] = []
    /// News entries from the last loaded feeds, shown on the page's News screen.
    private(set) var cachedNews: [CatalogNews] = []
    private(set) var hasLoaded = false
    /// The default sources, in the same order as Open Minis: the SideBot source first, then the popular repo
    /// catalogs (POPULAR_DEFAULT_SOURCES in builds/testrepo62/src/telegram_iloader_bot.py).
    private let builtins: [CatalogSource] = [
        // #84: our own source first — SideBot Lite and SideBot (Full) straight from sidebot-dl.
        CatalogSource(url: "https://sidebot-dl.sidebot.workers.dev/repo.json", name: "SideBot"),
        CatalogSource(url: "https://itslevii.dev/repo.json", name: "itslevii.dev"),
        CatalogSource(url: "https://apps.blackpaw.studio/source.json", name: "Blackpaw Studio"),
        CatalogSource(url: "https://ipa.cypwn.xyz/cypwn.json", name: "CyPwn IPA Library"),
        CatalogSource(url: "https://community-apps.sidestore.io/sidecommunity.json", name: "SideStore Community"),
        CatalogSource(url: "https://apps.altstore.io", name: "Official AltStore"),
        CatalogSource(url: "https://wuxu1.github.io/wuxu-complete-plus.json", name: "WuXu's Library++"),
        CatalogSource(url: "https://quarksources.github.io/quantumsource++.json", name: "Quantum Source++"),
        CatalogSource(url: "https://raw.githubusercontent.com/Sami-Wali/ryP0-repository/main/repo.json", name: "ryP0 Repository"),
        CatalogSource(url: "https://raw.githubusercontent.com/kolbicz/WQFiles/main/source.json", name: "WQ Files"),
        CatalogSource(url: "https://alt.getutm.app", name: "UTM Repository"),
        CatalogSource(url: "https://provenance-emu.com/apps.json", name: "Provenance EMU"),
        CatalogSource(url: "https://altstore.oatmealdome.me", name: "OatmealDome (DolphiniOS)"),
        CatalogSource(url: "https://randomblock1.com/altstore/apps.json", name: "RandomBlock"),
    ]

    static func normalize(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if !value.lowercased().hasPrefix("http://") && !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let url = URL(string: value), url.host != nil else { return nil }
        return url.absoluteString
    }

    /// Built-ins first, then whatever the user added; a disabled source stays off until it is added again.
    var sources: [CatalogSource] {
        let disabled = Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? [])
        let custom = (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
            .compactMap(Self.normalize)
        var seen = Set<String>()
        var result: [CatalogSource] = []
        for source in builtins + custom.map({ CatalogSource(url: $0, name: Self.hostName($0)) }) {
            guard !disabled.contains(source.url) else { continue }
            if seen.insert(source.url).inserted { result.append(source) }
        }
        return result
    }

    func addSource(_ url: String, name: String? = nil) {
        guard let normalized = Self.normalize(url) else { return }
        var disabled = UserDefaults.standard.stringArray(forKey: disabledKey) ?? []
        disabled.removeAll { $0 == normalized }
        UserDefaults.standard.set(disabled, forKey: disabledKey)
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var names = (UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String]) ?? [:]
            names[normalized] = name.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(names, forKey: namesKey)
        }
        guard !builtins.contains(where: { $0.url == normalized }) else { return }
        var custom = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        guard !custom.contains(normalized) else { return }
        custom.append(normalized)
        UserDefaults.standard.set(custom, forKey: defaultsKey)
    }

    /// Every source, enabled or not, in the order the page shows them.
    func allSources() -> [WebSourceRow] {
        let disabled = Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? [])
        let names = (UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String]) ?? [:]
        let custom = (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []).compactMap(Self.normalize)
        var seen = Set<String>()
        var rows: [WebSourceRow] = []
        let builtinURLs = Set(builtins.map { $0.url })
        for source in builtins + custom.map({ CatalogSource(url: $0, name: Self.hostName($0)) }) {
            guard seen.insert(source.url).inserted else { continue }
            let name = names[source.url] ?? (builtinURLs.contains(source.url) ? source.name : Self.hostName(source.url))
            rows.append(WebSourceRow(id: source.url, name: name, url: source.url,
                                     enabled: !disabled.contains(source.url),
                                     builtin: builtinURLs.contains(source.url)))
        }
        return rows
    }

    /// Turns a source on or off without removing a custom one.
    func toggleSource(_ raw: String) {
        guard let normalized = Self.normalize(raw) else { return }
        var disabled = UserDefaults.standard.stringArray(forKey: disabledKey) ?? []
        if disabled.contains(normalized) {
            disabled.removeAll { $0 == normalized }
        } else {
            disabled.append(normalized)
        }
        UserDefaults.standard.set(disabled, forKey: disabledKey)
    }

    /// The display name of one source URL (for the page's rows).
    func sourceName(_ raw: String) -> String {
        allSources().first { $0.url == raw }?.name ?? Self.hostName(raw)
    }

    func entry(forBundle bundle: String) -> CatalogEntry? {
        cachedEntries.first { $0.bundleID == bundle }
    }

    func removeSource(_ url: String) {
        guard let normalized = Self.normalize(url) else { return }
        var custom = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        custom.removeAll { Self.normalize($0) == normalized }
        UserDefaults.standard.set(custom, forKey: defaultsKey)
        if builtins.contains(where: { $0.url == normalized }) {
            var disabled = UserDefaults.standard.stringArray(forKey: disabledKey) ?? []
            if !disabled.contains(normalized) {
                disabled.append(normalized)
                UserDefaults.standard.set(disabled, forKey: disabledKey)
            }
        }
    }

    static func hostName(_ url: String) -> String {
        URL(string: url)?.host ?? url
    }

    /// The first load at launch: a no-op once the feeds have been read.
    func loadIfNeeded() async {
        if hasLoaded { return }
        _ = await load()
    }

    /// The latest dated entries, newest first — the «Свіжі оновлення» hero and list on the News tab.
    func recentUpdates(limit: Int = 15) -> [[String: Any]] {
        var dated: [(String, CatalogEntry)] = []
        for entry in cachedEntries where !entry.date.isEmpty { dated.append((entry.date, entry)) }
        dated.sort { $0.0 > $1.0 }
        var seen = Set<String>()
        var rows: [[String: Any]] = []
        for (_, entry) in dated {
            let key = entry.bundleID.isEmpty ? entry.name.lowercased() : entry.bundleID
            guard seen.insert(key).inserted else { continue }
            var card = entry.card
            card["desc"] = entry.description
            rows.append(card)
            if rows.count >= limit { break }
        }
        return rows
    }

    /// Fetches every source concurrently and returns one deduplicated, name-sorted list.
    func load() async -> CatalogLoadResult {
        let sources = self.sources
        var result = CatalogLoadResult(sources: sources)
        var collected: [CatalogEntry] = []
        var collectedNews: [CatalogNews] = []
        var errors: [(url: String, message: String)] = []

        await withTaskGroup(of: (CatalogSource, [CatalogEntry], [CatalogNews], String?).self) { group in
            for source in sources {
                group.addTask { await Self.fetch(source: source) }
            }
            for await (source, apps, news, error) in group {
                collected.append(contentsOf: apps)
                collectedNews.append(contentsOf: news)
                if let error {
                    errors.append((url: source.url, message: error))
                } else if !apps.isEmpty {
                    // The feed's own title is a better chip label than the host name.
                    if let name = await Self.feedName(source.url) {
                        if let index = result.sources.firstIndex(where: { $0.url == source.url }) {
                            result.sources[index].name = name
                        }
                    }
                }
            }
        }

        var seen = Set<String>()
        result.apps = collected
            .filter { seen.insert("\($0.bundleID)|\($0.version)|\($0.downloadURL)").inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        result.errors = errors
        result.news = collectedNews
        cachedEntries = result.apps
        cachedNews = collectedNews
        hasLoaded = true
        return result
    }

    private static func fetch(source: CatalogSource) async -> (CatalogSource, [CatalogEntry], [CatalogNews], String?) {
        guard let url = URL(string: source.url) else { return (source, [], [], "invalid URL") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                return (source, [], [], "HTTP \(http.statusCode)")
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (source, [], [], "not a repo.json")
            }
            let feedName = (object["name"] as? String) ?? source.name
            let apps = (object["apps"] as? [[String: Any]] ?? []).compactMap { app -> CatalogEntry? in
                return entry(from: app, source: source, feedName: feedName)
            }
            let news = (object["news"] as? [[String: Any]] ?? []).compactMap { item -> CatalogNews? in
                let title = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
                guard !title.isEmpty else { return nil }
                let caption = (item["caption"] as? String) ?? (item["content"] as? String)
                    ?? (item["body"] as? String) ?? (item["description"] as? String) ?? ""
                let date = (item["date"] as? String) ?? (item["published"] as? String)
                    ?? (item["date"] as? String) ?? ""
                return CatalogNews(title: title, caption: caption, date: date)
            }
            return (source, apps, news, nil)
        } catch {
            return (source, [], [], error.localizedDescription)
        }
    }

    private static func feedName(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String, !name.isEmpty
        else { return nil }
        return name
    }

    private static func entry(from app: [String: Any], source: CatalogSource, feedName: String) -> CatalogEntry? {
        guard let name = app["name"] as? String else { return nil }
        let versions = app["versions"] as? [[String: Any]] ?? []
        guard let latest = versions.first,
              let download = latest["downloadURL"] as? String,
              let downloadURL = resolve(download, against: source.url)
        else { return nil }
        // Patreon-hosted beta builds need a browser session; they would fail the native download.
        if downloadURL.lowercased().contains("patreon.com") { return nil }

        let bundle = (app["bundleIdentifier"] as? String) ?? ""
        let version = (latest["version"] as? String) ?? (app["version"] as? String) ?? ""
        let size = (latest["size"] as? NSNumber)?.int64Value ?? (app["size"] as? NSNumber)?.int64Value ?? 0
        var icon = ""
        if let raw = app["iconURL"] as? String, let resolved = resolve(raw, against: source.url) {
            icon = iconProxy(resolved)
        }
        let date = (latest["date"] as? String) ?? (app["versionDate"] as? String) ?? ""
        let category = (app["category"] as? String) ?? ""
        let whatsNew = (latest["localizedDescription"] as? String) ?? (latest["notes"] as? String) ?? ""
        var shots: [String] = []
        let rawShots: [Any] = (app["screenshotURLs"] as? [Any]) ?? (app["screenshots"] as? [Any]) ?? []
        for item in rawShots {
            let raw = (item as? String) ?? ((item as? [String: Any])?["imageURL"] as? String) ?? ""
            if !raw.isEmpty, let resolved = resolve(raw, against: source.url) { shots.append(resolved) }
            if shots.count >= 6 { break }
        }
        let description = (app["subtitle"] as? String)
            ?? (latest["localizedDescription"] as? String)
            ?? (app["localizedDescription"] as? String)
            ?? ""
        let developer = (app["developerName"] as? String) ?? ""
        return CatalogEntry(id: "\(bundle)|\(version)|\(downloadURL)",
                            name: name,
                            developer: developer,
                            bundleID: bundle,
                            version: version,
                            size: size,
                            icon: icon,
                            downloadURL: downloadURL,
                            description: description,
                            sourceName: feedName,
                            sourceURL: source.url,
                            date: date,
                            category: category,
                            shots: shots,
                            whatsNew: whatsNew)
    }

    /// A remote icon goes through the local server's `/miniapp-icon` proxy: the page's responses carry
    /// `Cross-Origin-Embedder-Policy: require-corp` (for WebAssembly guests), which blocks a plain cross-origin
    /// image in WKWebView. Same-origin proxy requests load every catalog icon (in Browse, News and Search).
    private static func iconProxy(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("/") { return trimmed }
        guard trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") else { return "" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
        return "/miniapp-icon?u=\(encoded)"
    }

    private static func resolve(_ raw: String, against base: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url.absoluteString }
        return URL(string: trimmed, relativeTo: URL(string: base))?.absoluteString
    }
}
