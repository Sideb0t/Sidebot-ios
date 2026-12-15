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
}

struct CatalogLoadResult {
    var apps: [CatalogEntry] = []
    var sources: [CatalogSource] = []
    var errors: [(url: String, message: String)] = []
}

/// Loads AltStore / SideStore `source.json` / `apps.json` feeds.
final class CatalogStore {
    static let shared = CatalogStore()

    private let defaultsKey = "catalog.sources"
    private let disabledKey = "catalog.disabledSources"
    private let builtins: [CatalogSource] = [
        CatalogSource(url: "https://apps.sidestore.io/", name: "Official catalog"),
        CatalogSource(url: "https://cdn.altstore.io/file/altstore/apps.json", name: "Second catalog"),
        CatalogSource(url: "https://apps.blackpaw.studio/source.json", name: "Blackpaw Studio"),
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

    func addSource(_ url: String) {
        guard let normalized = Self.normalize(url) else { return }
        var disabled = UserDefaults.standard.stringArray(forKey: disabledKey) ?? []
        disabled.removeAll { $0 == normalized }
        UserDefaults.standard.set(disabled, forKey: disabledKey)
        guard !builtins.contains(where: { $0.url == normalized }) else { return }
        var custom = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        guard !custom.contains(normalized) else { return }
        custom.append(normalized)
        UserDefaults.standard.set(custom, forKey: defaultsKey)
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

    /// Fetches every source concurrently and returns one deduplicated, name-sorted list.
    func load() async -> CatalogLoadResult {
        let sources = self.sources
        var result = CatalogLoadResult(sources: sources)
        var collected: [CatalogEntry] = []
        var errors: [(url: String, message: String)] = []

        await withTaskGroup(of: (CatalogSource, [CatalogEntry], String?).self) { group in
            for source in sources {
                group.addTask { await Self.fetch(source: source) }
            }
            for await (source, apps, error) in group {
                collected.append(contentsOf: apps)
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
        return result
    }

    private static func fetch(source: CatalogSource) async -> (CatalogSource, [CatalogEntry], String?) {
        guard let url = URL(string: source.url) else { return (source, [], "invalid URL") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                return (source, [], "HTTP \(http.statusCode)")
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (source, [], "not a repo.json")
            }
            let feedName = (object["name"] as? String) ?? source.name
            let apps = (object["apps"] as? [[String: Any]] ?? []).compactMap { app -> CatalogEntry? in
                return entry(from: app, source: source, feedName: feedName)
            }
            return (source, apps, nil)
        } catch {
            return (source, [], error.localizedDescription)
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
        let size = (latest["size"] as? NSNumber)?.int64Value ?? 0
        var icon = ""
        if let raw = app["iconURL"] as? String, let resolved = resolve(raw, against: source.url) {
            icon = resolved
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
                            sourceURL: source.url)
    }

    private static func resolve(_ raw: String, against base: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url.absoluteString }
        return URL(string: trimmed, relativeTo: URL(string: base))?.absoluteString
    }
}
