import Foundation
import ZIPFoundation

/// The App Store tab's own backend: the `/appstore-api/<action>` endpoints `appstore.html` posts to.
///
/// There are two kinds of answer here, and the page shows both of them as they are:
///
/// * What this app can really do: Apple's public catalogue (search, charts, the current version and the device /
///   cutoff facts), the phone's installed list, the `.ipa` library with the folders it lives in, installing a file
///   from that library through Apple ID signing and the sideloader, the Apple ID session itself (sign-in, 2FA,
///   sign-out, the saved credential), and the app's own log.
/// * What it cannot: anything that needs an App Store *store* session — downloading a store `.ipa`, the purchase
///   list and TestFlight — needs Apple's store client (`ipatool`) driving the storefront, which SideBot.ipa does not
///   ship. Those answers say so in all four languages and point at the route that does work: import the `.ipa` and
///   sign it with the Apple ID.
///
/// Every string here carries `uk`, `en`, `ru` and `de`, so the page reads correctly in all four languages.
@MainActor
enum AppStoreBackend {

    // MARK: One call

    static func handle(action: String, body: [String: Any]) async -> [String: Any] {
        switch action {
        case "search":
            return await search(body)
        case "charts":
            return await charts(body)
        case "versions":
            return await versions(body)
        case "installed":
            return await installed(body)
        case "download":
            return await download(body)
        case "downloads":
            return downloads()
        case "delete":
            return delete(body)
        case "folder_list":
            return folderList(body)
        case "folder_delete":
            return folderDelete(body)
        case "install":
            return install(body)
        case "log":
            return log()
        case "accounts":
            return accounts()
        case "account-switch":
            return profileSelect(body)
        case "account-delete":
            return profileDelete(body)
        case "auth":
            return await auth(body)
        case "purchases":
            return needsStoreSession(
                L10n.t("Список покупок — це дані сесії магазину. SideBot.ipa не має клієнта App Store (ipatool), тому покупки не читаються; куплені .ipa встановлюйте через «+ Імпорт IPA» з підписом Apple ID.",
                       "The purchase list belongs to a store session. SideBot.ipa has no App Store client (ipatool), so purchases cannot be read; install bought .ipa files through “+ Import IPA” with Apple ID signing.",
                       ru: "Список покупок — это данные сессии магазина. В SideBot.ipa нет клиента App Store (ipatool), поэтому покупки не читаются; купленные .ipa устанавливайте через «+ Импорт IPA» с подписью Apple ID.",
                       de: "Die Kaufliste gehört zu einer Store-Sitzung. SideBot.ipa hat keinen App-Store-Client (ipatool), deshalb sind Käufe nicht lesbar; gekaufte .ipa mit „+ IPA importieren“ und Apple-ID-Signatur installieren."))
        case "tf":
            return needsStoreSession(
                L10n.t("TestFlight — це API Apple с сесією TestFlight, якої в SideBot.ipa немає. Бета-додаток можна поставити з його .ipa через «+ Імпорт IPA».",
                       "TestFlight is Apple's own API with a TestFlight session, which SideBot.ipa does not have. A beta app can be installed from its .ipa through “+ Import IPA”.",
                       ru: "TestFlight — это API Apple с сессией TestFlight, которой в SideBot.ipa нет. Бета-приложение можно установить из его .ipa через «+ Импорт IPA».",
                       de: "TestFlight ist Apples eigene API mit einer TestFlight-Sitzung, die SideBot.ipa nicht hat. Eine Beta-App lässt sich aus ihrer .ipa über „+ IPA importieren“ installieren."))
        case "sap-prepare":
            // The page's “fast” sign-in warms a WASM storefront runtime of Minis (SAP). This build has no such
            // runtime: it signs in to the Apple ID itself, so the answer stops the page's warm-up loop.
            return ["ok": true, "ready": false, "state": "error", "percent": 0,
                    "error": L10n.t("швидкого входу (SAP-рантайм) у цій збірці немає — вхід іде через Apple ID",
                                    "this build has no fast sign-in (the SAP runtime) — the sign-in goes through the Apple ID",
                                    ru: "быстрого входа (SAP-рантайма) в этой сборке нет — вход идёт через Apple ID",
                                    de: "in diesem Build gibt es keinen schnellen Login (SAP-Runtime) — die Anmeldung läuft über die Apple-ID")]
        case "sap-result":
            return ["ok": false,
                    "text": L10n.t("SAP-рантайм не працює в цій збірці — відповідь нікуди не йде.",
                                   "The SAP runtime does not run in this build — there is nothing to answer.",
                                   ru: "SAP-рантайм не работает в этой сборке — ответу некуда идти.",
                                   de: "Die SAP-Runtime läuft in diesem Build nicht — es gibt nichts zu beantworten.")]
        case "job":
            let id = text(body["job"])
            if let payload = MiniappJobs.shared.statusPayload(id) { return payload }
            return ["ok": false, "text": L10n.t("Невідоме завдання", "Unknown job",
                                                ru: "Неизвестная задача", de: "Unbekannte Aufgabe")]
        default:
            return ["ok": false,
                    "text": L10n.t("App Store-бекенд не вміє дію «\(action)».",
                                   "The App Store backend does not implement “\(action)”.",
                                   ru: "Бекенд App Store не умеет действие «\(action)».",
                                   de: "Das App-Store-Backend kennt „\(action)“ nicht.")]
        }
    }

    // MARK: Apple's public catalogue

    /// Apple answers these with a plain JSON object; a rate limit or an outage is `nil`, and the page shows its own
    /// “no connection” line rather than a made-up list.
    private static func fetchJSON(_ raw: String, timeout: TimeInterval = 25) async -> Any? {
        guard let url = URL(string: raw) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("SideBot/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
    }

    private static func search(_ body: [String: Any]) async -> [String: Any] {
        let query = text(body["query"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return ["ok": false, "text": L10n.t("Порожній запит.", "The query is empty.",
                                                ru: "Пустой запрос.", de: "Die Suche ist leer.")]
        }
        let country = countryCode(body["country"])
        let device = (text(body["device"]).lowercased() == "ipad") ? "ipad" : "iphone"
        let limit = max(1, min(int(body["limit"]) ?? 25, 50))
        let reference = storeReference(query)
        var items: [[String: Any]] = []
        if reference.id != 0 || !reference.bundle.isEmpty {
            items = await lookup(ids: reference.id == 0 ? [] : [reference.id],
                                 bundles: reference.bundle.isEmpty ? [] : [reference.bundle],
                                 country: country)
            return ["ok": true, "items": filter(items, device: device), "resolved": "id"]
        }
        let entity = device == "ipad" ? "iPadSoftware" : "software"
        let raw = "https://itunes.apple.com/search?term=" + urlEncode(query)
            + "&country=" + country + "&entity=" + entity + "&limit=\(limit)"
        guard let object = await fetchJSON(raw) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else {
            return ["ok": false,
                    "text": L10n.t("Apple не відповів на пошук — перевірте мережу.",
                                   "Apple did not answer the search — check the connection.",
                                   ru: "Apple не ответил на поиск — проверьте сеть.",
                                   de: "Apple hat die Suche nicht beantwortet — Verbindung prüfen.")]
        }
        items = results.compactMap { appRow($0) }
        return ["ok": true, "items": filter(items, device: device), "resolved": "text"]
    }

    private static func charts(_ body: [String: Any]) async -> [String: Any] {
        let country = countryCode(body["country"])
        let requested = text(body["kind"]).lowercased()
        let kind = ["free": "top-free", "paid": "top-paid", "grossing": "top-grossing"][requested] ?? "top-free"
        let device = (text(body["device"]).lowercased() == "ipad") ? "ipad" : "iphone"
        let limit = max(1, min(int(body["limit"]) ?? 30, 50))
        let raw = "https://rss.applemarketingtools.com/api/v2/\(country)/apps/\(kind)/\(limit)/apps.json"
        guard let object = await fetchJSON(raw) as? [String: Any],
              let feed = object["feed"] as? [String: Any],
              let results = feed["results"] as? [[String: Any]] else {
            return ["ok": false,
                    "text": L10n.t("Чарти Apple не відповіли — перевірте мережу.",
                                   "Apple's charts did not answer — check the connection.",
                                   ru: "Чарты Apple не ответили — проверьте сеть.",
                                   de: "Apples Charts haben nicht geantwortet — Verbindung prüfen.")]
        }
        var base: [[String: Any]] = []
        var ids: [Int] = []
        for (index, row) in results.enumerated() {
            var record: [String: Any] = [:]
            record["trackId"] = row["id"]
            record["trackName"] = row["name"]
            record["artistName"] = row["artistName"]
            record["artworkUrl100"] = row["artworkUrl100"]
            record["trackViewUrl"] = row["url"]
            if let genres = row["genres"] as? [[String: Any]], let first = genres.first {
                record["primaryGenreName"] = first["name"]
            }
            guard var app = appRow(record, rank: index + 1) else { continue }
            app["rank"] = index + 1
            base.append(app)
            if let id = app["appid"] as? Int, id != 0 { ids.append(id) }
        }
        // The feed carries no size, price or device list: one batched lookup fills those in, and a row without a
        // lookup answer keeps what the feed said instead of a guessed number.
        var byID: [Int: [String: Any]] = [:]
        for row in await lookup(ids: ids, bundles: [], country: country) {
            if let id = row["appid"] as? Int, id != 0 { byID[id] = row }
        }
        var items: [[String: Any]] = []
        for var row in base {
            if let id = row["appid"] as? Int, let full = byID[id] {
                var merged = full
                merged["rank"] = row["rank"]
                if text(merged["category"]).isEmpty { merged["category"] = row["category"] }
                if let icon = row["icon"] as? String, text(merged["icon"]).isEmpty { merged["icon"] = icon }
                row = merged
            }
            items.append(row)
        }
        return ["ok": true, "items": filter(items, device: device),
                "country": country, "kind": requested.isEmpty ? "free" : requested]
    }

    /// `https://itunes.apple.com/lookup` for ids and bundles, in one call per 100 ids / 20 bundles.
    private static func lookup(ids: [Int], bundles: [String], country: String) async -> [[String: Any]] {
        var parts: [String] = []
        let idList = ids.filter { $0 != 0 }
        if !idList.isEmpty {
            parts.append("id=" + idList.prefix(100).map { String($0) }.joined(separator: ","))
        }
        let bundleList = bundles.filter { !$0.isEmpty }
        if !bundleList.isEmpty {
            parts.append("bundleId=" + bundleList.prefix(20).joined(separator: ","))
        }
        guard !parts.isEmpty else { return [] }
        let raw = "https://itunes.apple.com/lookup?" + parts.joined(separator: "&")
            + "&country=" + country + "&entity=software"
        guard let object = await fetchJSON(raw) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { appRow($0) }
    }

    /// One iTunes record as the page's app card reads it.
    private static func appRow(_ record: [String: Any], rank: Int = 0) -> [String: Any]? {
        let appid = int(record["trackId"]) ?? Int(text(record["trackId"])) ?? 0
        let bundle = text(record["bundleId"])
        guard appid != 0 || !bundle.isEmpty else { return nil }
        let size = Int64(int(record["fileSizeBytes"]) ?? Int(text(record["fileSizeBytes"])) ?? 0)
        let devices = (record["supportedDevices"] as? [String]) ?? []
        let iphone = devices.isEmpty || devices.contains { $0.hasPrefix("iPhone") }
        let ipad = devices.contains { $0.hasPrefix("iPad") }
        let price = double(record["price"]) ?? 0
        return [
            "appid": appid,
            "bundle": bundle,
            "name": text(record["trackName"]).isEmpty ? text(record["trackCensoredName"]) : text(record["trackName"]),
            "artist": text(record["artistName"]).isEmpty ? text(record["sellerName"]) : text(record["artistName"]),
            "icon": text(record["artworkUrl512"]).isEmpty ? text(record["artworkUrl100"]) : text(record["artworkUrl512"]),
            "icon100": text(record["artworkUrl100"]),
            "category": text(record["primaryGenreName"]),
            "size": size,
            "sizeText": sizeText(size),
            "price": price,
            "currency": text(record["currency"]),
            "formattedPrice": text(record["formattedPrice"]),
            "version": text(record["version"]),
            "minOs": text(record["minimumOsVersion"]),
            "rating": double(record["averageUserRating"]) ?? 0,
            "ratingCount": int(record["userRatingCount"]) ?? 0,
            "url": text(record["trackViewUrl"]),
            "description": text(record["description"]),
            "releaseNotes": text(record["releaseNotes"]),
            "released": text(record["currentVersionReleaseDate"]).isEmpty
                ? text(record["releaseDate"]) : text(record["currentVersionReleaseDate"]),
            "rank": rank,
            "iphone": iphone,
            "ipad": ipad,
            "devices_known": !devices.isEmpty,
        ]
    }

    /// A device filter only drops rows that positively lack the device: a row whose device list Apple did not return
    /// stays visible instead of disappearing.
    private static func filter(_ items: [[String: Any]], device: String) -> [[String: Any]] {
        items.filter { row in
            guard (row["devices_known"] as? Bool) == true else { return true }
            return (row[device] as? Bool) ?? true
        }
    }

    /// A numeric App ID, an `apps.apple.com` link or a `bundleid=` query is a reference, not a search term.
    private static func storeReference(_ raw: String) -> (id: Int, bundle: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty, value.allSatisfy({ $0.isNumber }) { return (Int(value) ?? 0, "") }
        if value.contains("apps.apple.com") || value.contains("itunes.apple.com") || value.hasPrefix("id"),
           let range = value.range(of: "id[0-9]{5,}", options: .regularExpression) {
            let digits = value[range].dropFirst(2)
            if let id = Int(digits) { return (id, "") }
        }
        if let range = value.range(of: "bundleid=([A-Za-z0-9.\\-]+)", options: [.regularExpression, .caseInsensitive]) {
            let match = value[range]
            if let equals = match.firstIndex(of: "=") {
                return (0, String(match[match.index(after: equals)...]))
            }
        }
        return (0, "")
    }

    private static func versions(_ body: [String: Any]) async -> [String: Any] {
        let country = countryCode(body["country"])
        var appid = int(body["appid"]) ?? 0
        var bundle = text(body["bundle"])
        if appid == 0, bundle.isEmpty {
            let reference = storeReference(text(body["query"]))
            appid = reference.id
            bundle = reference.bundle
        }
        if appid == 0, !bundle.isEmpty {
            appid = (await lookup(ids: [], bundles: [bundle], country: country)).first
                .flatMap { $0["appid"] as? Int } ?? 0
        }
        guard appid != 0 else {
            return ["ok": false,
                    "text": L10n.t("Не вдалося визначити App ID.", "Could not resolve the App ID.",
                                   ru: "Не удалось определить App ID.", de: "Die App-ID ließ sich nicht bestimmen.")]
        }
        let rows = await lookup(ids: [appid], bundles: [], country: country)
        let current = rows.first
        var history: [[String: Any]] = []
        if let current {
            history.append(["version": text(current["version"]),
                            "date": text(current["released"]).prefix(10).description,
                            "notes": text(current["releaseNotes"]),
                            "size": current["size"] ?? 0,
                            "current": true])
        }
        return ["ok": true, "appid": appid, "versions": history,
                "text": L10n.t("Apple віддає лише поточну версію: історії версій у публічному каталозі немає.",
                               "Apple returns only the current version: the public catalogue has no version history.",
                               ru: "Apple отдаёт только текущую версию: истории версий в публичном каталоге нет.",
                               de: "Apple liefert nur die aktuelle Version: einen Versionsverlauf gibt es im öffentlichen Katalog nicht.")]
    }

    /// The phone's own list, joined with the catalogue so every row carries an App ID, icon and version.
    private static func installed(_ body: [String: Any]) async -> [String: Any] {
        let country = countryCode(body["country"])
        DeviceAppsStore.shared.reload()
        var bundles: [String] = []
        var fallback: [String: (name: String, version: String)] = [:]
        for app in DeviceAppsStore.shared.apps where !app.bundleID.hasPrefix("com.apple.") {
            if !bundles.contains(app.bundleID) {
                bundles.append(app.bundleID)
                fallback[app.bundleID] = (app.name, app.version)
            }
        }
        for app in SideBotModel.shared.installed {
            if !bundles.contains(app.bundleID) {
                bundles.append(app.bundleID)
                fallback[app.bundleID] = (app.displayName, app.version)
            }
        }
        guard !bundles.isEmpty else {
            return ["ok": false,
                    "text": L10n.t("Список iPhone порожній: \(DeviceAppsStore.shared.sourceLabel) · \(InstallationProxy.status)",
                                   "The iPhone list is empty: \(DeviceAppsStore.shared.sourceLabel) · \(InstallationProxy.status)",
                                   ru: "Список iPhone пуст: \(DeviceAppsStore.shared.sourceLabel) · \(InstallationProxy.status)",
                                   de: "Die iPhone-Liste ist leer: \(DeviceAppsStore.shared.sourceLabel) · \(InstallationProxy.status)")]
        }
        var found: [String: [String: Any]] = [:]
        var index = 0
        while index < bundles.count {
            let chunk = Array(bundles[index ..< min(index + 20, bundles.count)])
            for row in await lookup(ids: [], bundles: chunk, country: country) {
                let key = text(row["bundle"]).lowercased()
                if !key.isEmpty, found[key] == nil { found[key] = row }
            }
            index += 20
        }
        var items: [[String: Any]] = []
        for bundle in bundles {
            if let row = found[bundle.lowercased()] {
                items.append(row)
            } else {
                let local = fallback[bundle] ?? ("", "")
                items.append(["bundle": bundle, "appid": 0,
                              "name": local.name.isEmpty ? bundle : local.name,
                              "version": local.version, "icon": "", "size": 0, "artist": ""])
            }
        }
        items.sort { text($0["name"]).lowercased() < text($1["name"]).lowercased() }
        return ["ok": true, "items": items]
    }

    // MARK: The .ipa library

    /// `Documents/Downloads/AppStore` is the download folder the page names `appstore_ipas`; `ipas` is the import
    /// folder the «+ Імпорт IPA» button fills, and `ota` is what the system installer streams.
    static var appStoreFolder: URL {
        let url = RuntimePaths.documents.appendingPathComponent("Downloads/AppStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func libraryFolders() -> [(id: String, url: URL)] {
        [("appstore_ipas", appStoreFolder), ("ipas", RuntimePaths.imports), ("ota", OTAStore.shared.root)]
    }

    private static func folder(_ id: String) -> (id: String, url: URL) {
        let folders = libraryFolders()
        return folders.first { $0.id == id } ?? folders[0]
    }

    /// An absolute `.ipa` inside one of the library folders, or `nil` when the name points outside them.
    private static func libraryFile(_ name: String) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let plain = (trimmed as NSString).lastPathComponent
        guard !plain.isEmpty, plain != ".", plain != ".." else { return nil }
        if trimmed.hasPrefix("/") {
            for entry in libraryFolders() where trimmed.hasPrefix(entry.url.path + "/") {
                if FileManager.default.fileExists(atPath: trimmed) { return URL(fileURLWithPath: trimmed) }
            }
            return nil
        }
        for entry in libraryFolders() {
            let candidate = entry.url.appendingPathComponent(plain)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    // MARK: Downloading a library .ipa

    /// What `GET /appstore-api/ipa?file=…` resolved to: a real file inside the library, a name that tries to leave
    /// it (`invalid` → 400), or no such file in it (`missing` → 404).
    enum IPADownloadLookup {
        case file(URL)
        case invalid
        case missing
    }

    /// Resolves a library `.ipa` for the download endpoint. Only a bare `.ipa` name inside one of the library
    /// folders is accepted (`folder` may narrow it to one folder id): slashes, `..`, control characters, an absolute
    /// path and a symlink that resolves outside its folder all answer `invalid`, and a name that is simply not there
    /// answers `missing`.
    static func ipaDownloadURL(name raw: String, folder: String = "") -> IPADownloadLookup {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let badControl = name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        guard !name.isEmpty, name.count <= 255, !name.contains("/"), !name.contains("\\"),
              !name.contains(".."), !badControl, name.lowercased().hasSuffix(".ipa"),
              name.lowercased() != ".ipa" else { return .invalid }
        let folders = libraryFolders()
        let allowed: [(id: String, url: URL)]
        if folder.isEmpty {
            allowed = folders
        } else if let chosen = folders.first(where: { $0.id == folder }) {
            allowed = [chosen]
        } else {
            return .invalid
        }
        let fm = FileManager.default
        for entry in allowed {
            let root = entry.url.standardizedFileURL.resolvingSymlinksInPath()
            let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
            let candidate = entry.url.appendingPathComponent(name).standardizedFileURL
            let resolved = candidate.resolvingSymlinksInPath()
            if !resolved.path.hasPrefix(rootPath) {
                // A symlink (or a path) that leads out of the folder is refused, never followed.
                if fm.fileExists(atPath: candidate.path) || fm.fileExists(atPath: resolved.path) { return .invalid }
                continue
            }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory) else { continue }
            guard !isDirectory.boolValue, resolved.pathExtension.lowercased() == "ipa" else { return .invalid }
            return .file(resolved)
        }
        return .missing
    }

    /// The bundle and version inside an `.ipa`, read from `Payload/*.app/Info.plist` without unpacking the archive.
    private static func ipaFacts(_ url: URL) -> (bundle: String, name: String, version: String, build: String) {
        guard let archive = Archive(url: url, accessMode: .read) else { return ("", "", "", "") }
        for entry in archive {
            let path = entry.path
            guard path.hasPrefix("Payload/"), path.hasSuffix(".app/Info.plist") else { continue }
            var data = Data()
            guard (try? archive.extract(entry) { chunk in data.append(chunk) }) != nil else { return ("", "", "", "") }
            guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let plist = object as? [String: Any] else { return ("", "", "", "") }
            let bundle = (plist["CFBundleIdentifier"] as? String) ?? ""
            let name = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String) ?? bundle
            let version = (plist["CFBundleShortVersionString"] as? String) ?? ""
            let build = (plist["CFBundleVersion"] as? String) ?? ""
            return (bundle, name, version, build)
        }
        return ("", "", "", "")
    }

    private static func downloads() -> [String: Any] {
        var items: [[String: Any]] = []
        let fm = FileManager.default
        for entry in libraryFolders() {
            let files = (try? fm.contentsOfDirectory(at: entry.url,
                                                     includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
            for file in files where file.pathExtension.lowercased() == "ipa" {
                let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                let facts = ipaFacts(file)
                items.append(["key": file.lastPathComponent,
                              "file": file.lastPathComponent,
                              "bundle": facts.bundle,
                              "name": facts.name.isEmpty ? file.deletingPathExtension().lastPathComponent : facts.name,
                              "version": facts.version,
                              "size": size,
                              "sizeText": sizeText(size),
                              "state": "done",
                              "path": file.path,
                              "folder": entry.id])
            }
        }
        items.sort { text($0["name"]).lowercased() < text($1["name"]).lowercased() }
        let saved = SideBotApple.savedEmail ?? ""
        return ["ok": true, "items": items, "ipa_dir": appStoreFolder.path,
                "auth": ["email": saved, "authed": SideBotApple.isSignedIn, "sapTask": false]]
    }

    private static func delete(_ body: [String: Any]) -> [String: Any] {
        let name = text(body["file"])
        let key = text(body["key"])
        let target = libraryFile(name).flatMap { $0.pathExtension.lowercased() == "ipa" ? $0 : nil }
            ?? (!key.isEmpty ? libraryFile(key) : nil)
        guard let target else {
            return ["ok": false,
                    "text": L10n.t("Файл не знайдено в бібліотеці.", "No such file in the library.",
                                   ru: "Файл не найден в библиотеке.", de: "Diese Datei gibt es nicht in der Bibliothek.")]
        }
        do {
            try FileManager.default.removeItem(at: target)
            return ["ok": true,
                    "text": L10n.t("Видалено: \(target.lastPathComponent)", "Deleted: \(target.lastPathComponent)",
                                   ru: "Удалено: \(target.lastPathComponent)", de: "Gelöscht: \(target.lastPathComponent)")]
        } catch {
            return ["ok": false,
                    "text": L10n.t("Не вдалося видалити: \(error.localizedDescription)",
                                   "Could not delete: \(error.localizedDescription)",
                                   ru: "Не удалось удалить: \(error.localizedDescription)",
                                   de: "Löschen fehlgeschlagen: \(error.localizedDescription)")]
        }
    }

    private static func folderList(_ body: [String: Any]) -> [String: Any] {
        let entry = folder(text(body["folder"]).isEmpty ? "appstore_ipas" : text(body["folder"]))
        try? FileManager.default.createDirectory(at: entry.url, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: entry.url,
                                                                  includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let stamp = DateFormatter()
        stamp.dateFormat = "dd.MM HH:mm"
        var rows: [[String: Any]] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            var row: [String: Any] = ["name": file.lastPathComponent, "size": size, "sizeText": sizeText(size)]
            if let date = values?.contentModificationDate { row["mtime"] = stamp.string(from: date) }
            rows.append(row)
        }
        rows.sort { text($0["name"]).lowercased() < text($1["name"]).lowercased() }
        return ["ok": true, "folder": entry.id, "path": entry.url.path,
                "totalText": sizeText(total),
                "folders": libraryFolders().map { ["id": $0.id, "path": $0.url.path] },
                "files": rows]
    }

    private static func folderDelete(_ body: [String: Any]) -> [String: Any] {
        let entry = folder(text(body["folder"]).isEmpty ? "appstore_ipas" : text(body["folder"]))
        let name = (text(body["file"]) as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else {
            return ["ok": false,
                    "text": L10n.t("Невірне ім'я файлу.", "The file name is invalid.",
                                   ru: "Неверное имя файла.", de: "Der Dateiname ist ungültig.")]
        }
        let url = entry.url.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ["ok": false,
                    "text": L10n.t("Файл не знайдено.", "No such file.",
                                   ru: "Файл не найден.", de: "Datei nicht gefunden.")]
        }
        do {
            try FileManager.default.removeItem(at: url)
            return ["ok": true, "text": L10n.t("Видалено", "Deleted", ru: "Удалено", de: "Gelöscht")]
        } catch {
            return ["ok": false, "text": error.localizedDescription]
        }
    }

    /// «Встановити» on a library row: the same signing and installing path the container and the page's «+ Імпорт
    /// IPA» take — Apple ID signing first, then the sideloader, with its progress in a job the page polls.
    private static func install(_ body: [String: Any]) -> [String: Any] {
        guard let file = libraryFile(text(body["file"])) else {
            return ["ok": false,
                    "text": L10n.t("Файл не знайдено в бібліотеці.", "No such file in the library.",
                                   ru: "Файл не найден в библиотеке.", de: "Diese Datei gibt es nicht in der Bibliothek.")]
        }
        let label = file.lastPathComponent
        let start = L10n.t("Встановлюю \(label)…", "Installing \(label)…",
                           ru: "Устанавливаю \(label)…", de: "Installiere \(label)…")
        let job = MiniappJobs.shared.start(kind: "appstore_install", label: start) { report in
            report(start, 5)
            let result = await PhoneInstaller.installIPA(fileURL: file) { line in report(line, nil) }
            switch result {
            case .success(let message):
                return (true, message.isEmpty
                    ? L10n.t("Встановлено: \(label)", "Installed: \(label)",
                             ru: "Установлено: \(label)", de: "Installiert: \(label)")
                    : message)
            case .failure(let failure):
                return (false, failure.message)
            }
        }
        return ["ok": true, "job": job, "status": "started", "text": start]
    }

    // MARK: What only a store session could do

    private static func needsStoreSession(_ why: String) -> [String: Any] {
        ["ok": false, "text": why]
    }

    /// A store `.ipa` download needs Apple's store client, which this build does not carry. The answer is the
    /// truth plus the route that does work, and the app's own App Store page so the person can get it there.
    private static func download(_ body: [String: Any]) async -> [String: Any] {
        let bundle = text(body["bundle"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var appid = int(body["appid"]) ?? 0
        let reference = storeReference(text(body["query"]).isEmpty ? text(body["url"]) : text(body["query"]))
        if appid == 0 { appid = reference.id }
        let wanted = bundle.isEmpty ? reference.bundle : bundle
        var storeURL = ""
        let country = countryCode(body["country"])
        if appid != 0 || !wanted.isEmpty {
            let rows = await lookup(ids: appid == 0 ? [] : [appid],
                                    bundles: wanted.isEmpty ? [] : [wanted], country: country)
            storeURL = rows.first.flatMap { $0["url"] as? String } ?? ""
        }
        if let local = localIPA(bundle: wanted) {
            return ["ok": false, "key": local.lastPathComponent, "open_store_url": storeURL,
                    "text": L10n.t("\(local.lastPathComponent) уже в бібліотеці — установіть його звідти.",
                                   "\(local.lastPathComponent) is already in the library — install it from there.",
                                   ru: "\(local.lastPathComponent) уже в библиотеке — установите его оттуда.",
                                   de: "\(local.lastPathComponent) liegt bereits in der Bibliothek — von dort installieren.")]
        }
        return ["ok": false, "open_store_url": storeURL,
                "text": L10n.t("Завантажити .ipa з App Store може лише клієнт магазину (ipatool) з сесією магазину — у SideBot.ipa його немає. Що працює тут: відкрийте сторінку додатка в App Store, а .ipa додайте через «+ Імпорт IPA»; підпис і встановлення зроблять Apple ID, ZSign і sideloader.",
                               "Only a store client (ipatool) with a store session can download an App Store .ipa, and SideBot.ipa has none. What works here: open the app's page in the App Store and add the .ipa through “+ Import IPA”; Apple ID, ZSign and the sideloader sign and install it.",
                               ru: "Скачать .ipa из App Store может только клиент магазина (ipatool) с сессией магазина — в SideBot.ipa его нет. Что работает здесь: откройте страницу приложения в App Store, а .ipa добавьте через «+ Импорт IPA»; подпись и установку сделают Apple ID, ZSign и sideloader.",
                               de: "Eine App-Store-.ipa kann nur ein Store-Client (ipatool) mit Store-Sitzung laden, und SideBot.ipa hat keinen. Was hier geht: die App-Seite im App Store öffnen und die .ipa über „+ IPA importieren“ hinzufügen; Apple-ID, ZSign und der Sideloader signieren und installieren sie.")]
    }

    /// A library `.ipa` whose bundle matches, so a second tap on «Завантажити» points at the file already there — and
    /// so a re-sign of an iPhone app can find the file it has to sign.
    static func ipaFile(forBundle bundle: String) -> URL? {
        localIPA(bundle: bundle)
    }

    private static func localIPA(bundle: String) -> URL? {
        guard !bundle.isEmpty else { return nil }
        let fm = FileManager.default
        for entry in libraryFolders() {
            let files = (try? fm.contentsOfDirectory(at: entry.url, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension.lowercased() == "ipa" {
                if ipaFacts(file).bundle.caseInsensitiveCompare(bundle) == .orderedSame { return file }
            }
        }
        return nil
    }

    // MARK: The Apple ID session

    private static func authPayload() -> [String: Any] {
        let saved = SideBotApple.savedEmail ?? ""
        let account = SideBotApple.state()
        var profiles: [[String: Any]] = []
        if !saved.isEmpty {
            profiles.append(["id": saved,
                             "label": account.team.isEmpty ? saved : account.team,
                             "apple_id": saved,
                             "has_password": SideBotApple.savedPassword != nil])
        }
        var state: [String: Any] = [
            "stage": AppStoreAuth.shared.stage,
            "email": AppStoreAuth.shared.email.isEmpty ? saved : AppStoreAuth.shared.email,
            "authed": account.signedIn,
            "hint": AppStoreAuth.shared.hint,
            "error": AppStoreAuth.shared.error,
            "profiles": profiles,
            "ipatoolAuthed": false,
            "storefront": "",
        ]
        if let left = AppStoreAuth.shared.codeSecondsLeft { state["codeSecondsLeft"] = left }
        return ["ok": true, "auth": state]
    }

    private static func auth(_ body: [String: Any]) async -> [String: Any] {
        let sub = text(body["action"]).lowercased()
        switch sub {
        case "", "status":
            return authPayload()
        case "login":
            let email = text(body["email"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let password = text(body["password"])
            guard email.contains("@"), email.count <= 160 else {
                return ["ok": false,
                        "text": L10n.t("Це не схоже на Apple ID (потрібна адреса з @).",
                                       "That does not look like an Apple ID (an address with @ is needed).",
                                       ru: "Это не похоже на Apple ID (нужен адрес с @).",
                                       de: "Das sieht nicht nach einer Apple-ID aus (eine Adresse mit @ fehlt).")]
            }
            guard !password.isEmpty else {
                return ["ok": false,
                        "text": L10n.t("Пароль Apple ID порожній.", "The Apple ID password is empty.",
                                       ru: "Пароль Apple ID пуст.", de: "Das Apple-ID-Passwort ist leer.")]
            }
            if AppStoreAuth.shared.stage == "running" || AppStoreAuth.shared.stage == "2fa" {
                return ["ok": false,
                        "text": L10n.t("Вхід уже виконується — зачекайте.", "A sign-in is already running — wait for it.",
                                       ru: "Вход уже выполняется — подождите.", de: "Eine Anmeldung läuft bereits — kurz warten.")]
            }
            AppStoreAuth.shared.signIn(email: email, password: password)
            var started = authPayload()
            started["stage"] = "running"
            return started
        case "logout", "profile_delete":
            AppStoreAuth.shared.reset()
            let result = SideBotApple.signOut()
            SideBotModel.shared.refreshCertificateState()
            var payload = authPayload()
            payload["text"] = L10n.t("Вийшли з Apple ID: \(result)", "Signed out of the Apple ID: \(result)",
                                     ru: "Вышли из Apple ID: \(result)", de: "Von der Apple-ID abgemeldet: \(result)")
            return payload
        case "code":
            let code = text(body["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard code.count == 6, code.allSatisfy({ $0.isNumber }) else {
                return ["ok": false,
                        "text": L10n.t("Код Apple — 6 цифр.", "Apple's code is 6 digits.",
                                       ru: "Код Apple — 6 цифр.", de: "Apples Code hat 6 Ziffern.")]
            }
            guard SideBotApple.answer("code:\(code)") else {
                return ["ok": false,
                        "text": L10n.t("Нічого не чекає на код: вхід не виконується.",
                                       "Nothing is waiting for a code: no sign-in is running.",
                                       ru: "Ничего не ждёт код: вход не выполняется.",
                                       de: "Niemand wartet auf einen Code: keine Anmeldung läuft.")]
            }
            AppStoreAuth.shared.markVerifying()
            return authPayload()
        case "profile":
            return profileSelect(body)
        case "profile_edit":
            let newEmail = text(body["apple_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard newEmail.contains("@") else {
                return ["ok": false,
                        "text": L10n.t("Це не схоже на Apple ID (потрібна адреса з @).",
                                       "That does not look like an Apple ID (an address with @ is needed).",
                                       ru: "Это не похоже на Apple ID (нужен адрес с @).",
                                       de: "Das sieht nicht nach einer Apple-ID aus (eine Adresse mit @ fehlt).")]
            }
            let password = text(body["password"])
            let previous = SideBotApple.savedEmail ?? ""
            if !previous.isEmpty, previous.caseInsensitiveCompare(newEmail) != .orderedSame {
                // Another address means another account: the old session does not belong to it.
                _ = SideBotApple.signOut()
                AppStoreAuth.shared.reset()
            }
            if password.isEmpty {
                if let existing = SideBotApple.savedPassword {
                    SideBotApple.save(appleID: newEmail, password: existing)
                } else {
                    UserDefaults.standard.set(newEmail, forKey: "sidebot.apple.email")
                }
            } else {
                SideBotApple.save(appleID: newEmail, password: password)
            }
            var payload = authPayload()
            payload["text"] = L10n.t("Збережено. Увійдіть, щоб Apple підтвердив сесію.",
                                     "Saved. Sign in so Apple confirms the session.",
                                     ru: "Сохранено. Войдите, чтобы Apple подтвердил сессию.",
                                     de: "Gespeichert. Anmelden, damit Apple die Sitzung bestätigt.")
            return payload
        default:
            return ["ok": false,
                    "text": L10n.t("Невідомий крок входу «\(sub)».", "Unknown sign-in step “\(sub)”.",
                                   ru: "Неизвестный шаг входа «\(sub)».", de: "Unbekannter Anmeldeschritt „\(sub)“.")]
        }
    }

    /// One Apple ID per phone: the session is the account, so “select” only confirms the saved one.
    private static func profileSelect(_ body: [String: Any]) -> [String: Any] {
        let wanted = text(body["id"]).isEmpty ? text(body["email"]) : text(body["id"])
        let saved = SideBotApple.savedEmail ?? ""
        guard !saved.isEmpty, wanted.caseInsensitiveCompare(saved) == .orderedSame else {
            return ["ok": false,
                    "text": L10n.t("SideBot.ipa тримає один Apple ID: збережений — \(saved.isEmpty ? "жодного" : saved). Щоб увійти іншим, увійдіть ним у формі вище.",
                                   "SideBot.ipa keeps one Apple ID: the saved one is \(saved.isEmpty ? "none" : saved). To use another, sign in with it in the form above.",
                                   ru: "SideBot.ipa хранит один Apple ID: сохранён — \(saved.isEmpty ? "ни одного" : saved). Чтобы войти другим, войдите им в форме выше.",
                                   de: "SideBot.ipa hält eine Apple-ID: gespeichert ist \(saved.isEmpty ? "keine" : saved). Für eine andere im Formular oben anmelden.")]
        }
        var payload = authPayload()
        payload["text"] = SideBotApple.statusLine
        return payload
    }

    private static func profileDelete(_ body: [String: Any]) -> [String: Any] {
        let wanted = text(body["id"]).isEmpty ? text(body["email"]) : text(body["id"])
        let saved = SideBotApple.savedEmail ?? ""
        guard !saved.isEmpty, wanted.caseInsensitiveCompare(saved) == .orderedSame else {
            return ["ok": false,
                    "text": L10n.t("Такого Apple ID немає серед збережених.", "No such Apple ID is saved.",
                                   ru: "Такого Apple ID нет среди сохранённых.", de: "Diese Apple-ID ist nicht gespeichert.")]
        }
        AppStoreAuth.shared.reset()
        let result = SideBotApple.signOut()
        SideBotModel.shared.refreshCertificateState()
        var payload = authPayload()
        payload["text"] = L10n.t("Apple ID прибрано: \(result)", "Apple ID removed: \(result)",
                                 ru: "Apple ID удалён: \(result)", de: "Apple-ID entfernt: \(result)")
        return payload
    }

    private static func accounts() -> [String: Any] {
        let saved = SideBotApple.savedEmail ?? ""
        let rows: [[String: Any]] = saved.isEmpty ? [] : [[
            "email": saved,
            "active": SideBotApple.isSignedIn,
            "dsid": "",
            "country": "",
        ]]
        return ["ok": true, "accounts": rows, "active": SideBotApple.isSignedIn ? saved : "", "count": rows.count]
    }

    // MARK: The log

    /// `appstore-api/log`: this app's own state and its tail, the same lines «Копіювати лог» shows in Settings.
    private static func log() -> [String: Any] {
        var lines: [String] = []
        lines.append("--- SideBot.ipa ---")
        lines.append("build: \(LocalBotServer.versionLine())")
        lines.append("lang: \(L10n.language.rawValue)")
        lines.append("apple: \(SideBotApple.statusLine)")
        lines.append("anisette: \(SideBotApple.anisetteURL)")
        lines.append("certificate: \(CertificateStore.shared.isConfigured ? "imported" : "none")")
        lines.append("pairing: \(SideloaderClient.pairingFile == nil ? "none" : "present")")
        lines.append("sideloader: \(SideloaderClient.isReal ? "rust" : "stub")")
        lines.append("library: \(appStoreFolder.path)")
        lines.append("ota: \(OTAStore.shared.hasReflector ? OTAStore.shared.reflector : "off")")
        let items = downloads()
        lines.append("ipa files: \(((items["items"] as? [[String: Any]]) ?? []).count)")
        lines.append("")
        lines.append("--- local server ---")
        lines.append(contentsOf: KernariumRuntime.shared.lines.suffix(120).map { $0.text })
        return ["ok": true, "log": lines.joined(separator: "\n")]
    }

    // MARK: Small helpers

    private static func text(_ value: Any?) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// A two-letter storefront; anything else is the US store Apple falls back to.
    private static func countryCode(_ value: Any?) -> String {
        let raw = text(value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard raw.count == 2, raw.allSatisfy({ $0.isLetter }) else { return "us" }
        return raw
    }

    private static func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func urlEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }
}

/// The App Store page's Apple ID session: one account, signed in through the same `SideBotApple` (GrandSlam, the
/// Anisette server and Apple's 2FA) the signing and installing paths use — so the page's form and the signing button
/// share one session instead of two.
@MainActor
final class AppStoreAuth {
    static let shared = AppStoreAuth()

    private(set) var stage = "idle"
    private(set) var email = ""
    private(set) var error = ""
    private(set) var hint = ""
    var codeSecondsLeft: Int?
    private var work: Task<Void, Never>?
    private var watcher: Task<Void, Never>?

    private init() {}

    var busy: Bool { stage == "running" || stage == "2fa" || stage == "verifying" }

    /// Apple has the code and is checking it: the page shows its “verifying” line until the call returns.
    func markVerifying() {
        stage = "verifying"
        codeSecondsLeft = nil
    }

    func reset() {
        work?.cancel()
        watcher?.cancel()
        work = nil
        watcher = nil
        stage = "idle"
        email = ""
        error = ""
        hint = ""
        codeSecondsLeft = nil
    }

    func signIn(email appleID: String, password: String) {
        reset()
        email = appleID
        stage = "running"
        hint = ""
        let server = SideBotApple.effectiveAnisetteURL
        watcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard let self else { return }
                guard self.stage == "running" || self.stage == "2fa" else { return }
                guard let pending = SideBotApple.pending() else { continue }
                switch pending.need {
                case "2fa":
                    self.stage = "2fa"
                    self.hint = ""
                    self.codeSecondsLeft = nil
                case "choice":
                    self.stage = "2fa"
                    self.hint = pending.text
                case "need_revoke":
                    self.stage = "2fa"
                    self.hint = pending.text
                default:
                    break
                }
            }
        }
        work = Task { @MainActor [weak self] in
            let result = await AppleIDJobs.blocking {
                SideBotApple.signIn(appleID: appleID, password: password, anisetteURL: server)
            }
            guard let self else { return }
            self.watcher?.cancel()
            self.watcher = nil
            self.codeSecondsLeft = nil
            switch result {
            case .failure(let failure):
                self.stage = "failed"
                self.error = failure.message
            case .success(let account):
                SideBotApple.save(appleID: account.appleID, password: password)
                if let p12 = account.p12,
                   let message = await SideBotApple.adoptCertificate(p12, password: account.p12Password ?? "") {
                    self.hint = message
                }
                self.email = account.appleID
                self.stage = "done"
                self.error = ""
                SideBotModel.shared.refreshCertificateState()
            }
        }
    }
}
