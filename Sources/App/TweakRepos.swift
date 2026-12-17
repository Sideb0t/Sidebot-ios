import CryptoKit
import Foundation
import ZIPFoundation

/// The tweak side of the «Параметри підпису» sheet of `sidebot.html`: the repositories the sheet can browse, the
/// presets it toggles, and the `.dylib` list handed to the signer.
///
/// Everything here is a real file operation on this app's own folders (`Documents/dylibs`): a repo is a GitHub
/// repository (its Releases and its file tree) or an https JSON list, a tweak is the `.dylib` inside the `.deb`,
/// `.zip` or the file itself, and a preset is one pinned upstream release whose SHA-256 is checked before it is
/// used. The one thing this refuses is the blocklist the project keeps everywhere: a binary whose name promises a
/// purchase or DRM bypass is not downloaded, and the answer says why.
@MainActor
enum TweakRepos {

    // MARK: Limits and the line the project keeps

    static let maxRepos = 6
    static let maxItems = 400
    static let maxBytes = 200 * 1024 * 1024
    static let cacheTTL: TimeInterval = 900

    /// Names that promise an in-app-purchase or DRM bypass. Nothing on this list is fetched: SideBot signs, installs
    /// and runs apps, and it does not unlock what their authors sell.
    private static let blockedWords = [
        "satella", "iapcracker", "iap-cracker", "iap cracker", "freeiap", "free iap", "iapfree", "iap free",
        "localiapstore", "iapstore", "iap unlock", "iapunlock", "purchase bypass", "purchasebypass",
        "iap bypass", "iapbypass", "iap_unlock", "iap-unlock", "free_iap", "free-iap",
    ]

    private static func blocked(_ name: String) -> Bool {
        let lower = name.lowercased()
        return blockedWords.contains { lower.contains($0) }
    }

    // MARK: Folders

    static var dylibsFolder: URL {
        let url = RuntimePaths.documents.appendingPathComponent("dylibs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var presetsFolder: URL {
        let url = dylibsFolder.appendingPathComponent("presets", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var cacheFile: URL {
        RuntimePaths.documents.appendingPathComponent("Tweaks/repo-cache.json")
    }

    // MARK: The dylibs the signer gets

    /// `[{name, path}]` for every dylib in `sign_opts.dylibs` that is still on disk — what the sheet's list shows.
    static func dylibsInfo() -> [[String: Any]] {
        dylibPaths().map { path in
            ["name": (path as NSString).lastPathComponent, "path": path]
        }
    }

    private static func dylibPaths() -> [String] {
        let fm = FileManager.default
        let raw = (WebSettings.dictionary("sign_opts")["dylibs"] as? [String]) ?? []
        var seen = Set<String>()
        var kept: [String] = []
        for path in raw where fm.fileExists(atPath: path) {
            if seen.insert(path).inserted { kept.append(path) }
        }
        return kept
    }

    private static func setDylibs(_ paths: [String]) -> [String: Any] {
        var options = WebSettings.dictionary("sign_opts")
        options["dylibs"] = paths
        WebSettings.set("sign_opts", options)
        return ["ok": true, "dylibs_info": dylibsInfo()]
    }

    /// Adds one dylib at `url` to the signer's list (a copy stays where it is).
    private static func addDylibPath(_ url: URL) -> [String: Any] {
        var paths = dylibPaths()
        if !paths.contains(url.path) { paths.append(url.path) }
        return setDylibs(paths)
    }

    static func removeDylib(path: String) -> [String: Any] {
        let name = (path as NSString).lastPathComponent
        var paths = dylibPaths()
        paths.removeAll { $0 == path || ($0 as NSString).lastPathComponent == name }
        var reply = setDylibs(paths)
        reply["text"] = L10n.t("Прибрано зі списку: \(name)", "Removed from the list: \(name)",
                               ru: "Убрано из списка: \(name)", de: "Aus der Liste entfernt: \(name)")
        return reply
    }

    /// A `.dylib` the person picked in the sheet: it is copied into the app's own folder and added to the list.
    static func addDylib(data: Data, name: String) -> [String: Any] {
        let clean = sanitize(name.isEmpty ? "tweak.dylib" : name)
        guard clean.lowercased().hasSuffix(".dylib") else {
            return ["ok": false,
                    "text": L10n.t("Це не .dylib.", "That is not a .dylib.",
                                   ru: "Это не .dylib.", de: "Das ist keine .dylib.")]
        }
        guard !blocked(clean) else { return blockedReply }
        let target = dylibsFolder.appendingPathComponent(clean)
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            return ["ok": false, "text": error.localizedDescription]
        }
        var reply = addDylibPath(target)
        reply["text"] = L10n.t("Додано: \(clean)", "Added: \(clean)", ru: "Добавлено: \(clean)", de: "Hinzugefügt: \(clean)")
        return reply
    }

    private static var blockedReply: [String: Any] {
        ["ok": false,
         "text": L10n.t("Цей твік обіцяє обхід покупок або DRM — SideBot його не завантажує й не підписує.",
                        "This tweak promises a purchase or DRM bypass — SideBot does not download or sign it.",
                        ru: "Этот твик обещает обход покупок или DRM — SideBot его не скачивает и не подписывает.",
                        de: "Dieser Tweak verspricht eine Kauf- oder DRM-Umgehung — SideBot lädt und signiert ihn nicht.")]
    }

    // MARK: Presets

    private struct Preset {
        let id: String
        let label: String
        let kind: String
        let member: String
        let url: String
        let sha256: String
        let bytes: Int
        let upstream: String
    }

    /// One pinned upstream release per preset: the bytes are checked against `sha256` before the switch can claim
    /// the tweak is on.
    private static let allPresets: [Preset] = [
        Preset(id: "immortalizer", label: "ImmortalizerJailed", kind: "dylib", member: "ImmortalizerJailed.dylib",
               url: "https://github.com/sergealagon/ImmortalizerJailed/releases/download/v3/ImmortalizerJailed.dylib",
               sha256: "8f04e3e073ffe4d632821d6cf3b2d38a9d9153ef72ce372a7dd1abd81e48a9d9",
               bytes: 156032, upstream: "sergealagon/ImmortalizerJailed v3"),
        Preset(id: "adblock", label: "NetworkBlocker", kind: "dylib", member: "NetworkBlocker.dylib",
               url: "https://raw.githubusercontent.com/thanhbinh-ic/iOS-IPA-Tweaks-Collection/main/Privacy%20%26%20Clean%20UI/NetworkBlocker(adblocker).dylib",
               sha256: "ed45cd35cf97d1aa69cd975e6dfe49c69e03e1eeaaee2215d19ea422f2070a6d",
               bytes: 136704, upstream: "thanhbinh-ic/iOS-IPA-Tweaks-Collection · NetworkBlocker"),
        Preset(id: "autoclicker", label: "AutoTap", kind: "dylib", member: "AutoTap.dylib",
               url: "https://github.com/Gladimore/TouchSynth/releases/download/v1.0.0/AutoTap.dylib",
               sha256: "8b708cb06ddc4ad7e6ec6b05f879faf41f212462b0eddf9e6e59407bb53c7822",
               bytes: 212144, upstream: "Gladimore/TouchSynth v1.0.0 · AutoTap"),
        Preset(id: "speedhack", label: "LuckySpeeder", kind: "zip", member: "arm64-apple-ios/LuckySpeeder.dylib",
               url: "https://github.com/kekeimiku/LuckySpeeder/releases/download/v1.0.3/arm64-apple-ios-v1.0.3.zip",
               sha256: "d07dd2ace7585ef3088d555a5a71e386f20c07e6866475ced5ab771dcd9e8306",
               bytes: 88464, upstream: "kekeimiku/LuckySpeeder v1.0.3"),
        Preset(id: "fpsoverlay", label: "FPSOverlay", kind: "dylib", member: "FPSOverlay.dylib",
               url: "https://github.com/fzfalcon/FPSOverlay/releases/download/v2.0.51/FPSOverlay.dylib",
               sha256: "6258a53c0429a533433dedfaf12fb27e0b4d0fb32f9186a27a3bd2cedf70cb31",
               bytes: 128336, upstream: "fzfalcon/FPSOverlay v2.0.51"),
        Preset(id: "h5gg", label: "H5GG", kind: "deb", member: "H5GG.dylib",
               url: "https://github.com/Mods-Center-iOS/H5GG-Revamped/releases/download/8.0/com.test.h5gg_8.0.0_iphoneos-arm.deb",
               sha256: "5984bcaca03fb71e9cebde25792ed49aed7ac5afc2db540ba8d611cd19f89d55",
               bytes: 776368, upstream: "Mods-Center-iOS/H5GG-Revamped 8.0"),
    ]

    private static func presetFile(_ preset: Preset) -> URL {
        presetsFolder.appendingPathComponent(preset.id, isDirectory: true)
            .appendingPathComponent((preset.member as NSString).lastPathComponent)
    }

    /// `[{id, label, upstream, bytes, cached, enabled}]` — what the sheet's switches are drawn from.
    static func presetsState() -> [[String: Any]] {
        let current = Set(dylibPaths().map { $0 })
        return allPresets.map { preset in
            let file = presetFile(preset)
            return ["id": preset.id,
                    "label": preset.label,
                    "upstream": preset.upstream,
                    "bytes": preset.bytes,
                    "cached": FileManager.default.fileExists(atPath: file.path),
                    "enabled": current.contains(file.path)]
        }
    }

    static func togglePreset(id: String, on: Bool) async -> [String: Any] {
        guard let preset = allPresets.first(where: { $0.id == id }) else {
            return ["ok": false,
                    "text": L10n.t("Невідомий пресет «\(id)».", "Unknown preset “\(id)”.",
                                   ru: "Неизвестный пресет «\(id)».", de: "Unbekanntes Preset „\(id)“.")]
        }
        let file = presetFile(preset)
        if !on {
            var paths = dylibPaths()
            paths.removeAll { $0 == file.path }
            var reply = setDylibs(paths)
            reply["presets"] = presetsState()
            reply["text"] = L10n.t("\(preset.label) вимкнено.", "\(preset.label) is off.",
                                   ru: "\(preset.label) выключено.", de: "\(preset.label) ist aus.")
            return reply
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            let loaded = await ensurePreset(preset)
            if let error = loaded {
                return ["ok": false, "text": error, "presets": presetsState()]
            }
        }
        var reply = addDylibPath(file)
        reply["presets"] = presetsState()
        reply["text"] = L10n.t("\(preset.label) увімкнено.", "\(preset.label) is on.",
                               ru: "\(preset.label) включено.", de: "\(preset.label) ist an.")
        return reply
    }

    /// Downloads the preset's pinned release, checks its SHA-256 and unpacks the member dylib. Returns the error
    /// text, or `nil` when the file is in place.
    private static func ensurePreset(_ preset: Preset) async -> String? {
        guard let data = await fetch(preset.url) else {
            return L10n.t("Не вдалося завантажити \(preset.label) з \(preset.upstream).",
                          "Could not download \(preset.label) from \(preset.upstream).",
                          ru: "Не удалось скачать \(preset.label) из \(preset.upstream).",
                          de: "\(preset.label) ließ sich nicht von \(preset.upstream) laden.")
        }
        guard sha256(data).lowercased() == preset.sha256.lowercased() else {
            return L10n.t("SHA-256 \(preset.label) не збігається з закріпленим — файл не використано.",
                          "\(preset.label)'s SHA-256 does not match the pinned one — the file was not used.",
                          ru: "SHA-256 \(preset.label) не совпадает с закреплённым — файл не использован.",
                          de: "Der SHA-256 von \(preset.label) passt nicht zum festgelegten — die Datei wurde nicht verwendet.")
        }
        let entries: [(name: String, data: Data)]
        do {
            entries = try unpack(data, name: preset.url)
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        guard let wanted = entries.first(where: { $0.name == (preset.member as NSString).lastPathComponent })
                ?? entries.first else {
            return L10n.t("У \(preset.label) не знайшлося жодного .dylib.", "\(preset.label) holds no .dylib.",
                          ru: "В \(preset.label) не нашлось ни одного .dylib.", de: "\(preset.label) enthält keine .dylib.")
        }
        let target = presetFile(preset)
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wanted.data.write(to: target, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Repositories

    /// `owner/repo`, a github.com link, or any https JSON list.
    private static func repoSpec(_ raw: String) -> (kind: String, owner: String, repo: String, url: String)? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil {
            let parts = value.split(separator: "/")
            guard parts.count == 2 else { return nil }
            return ("github", String(parts[0]), String(parts[1]), "")
        }
        guard let url = URL(string: value), url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            return nil
        }
        if host == "github.com" || host == "www.github.com" {
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return nil }
            var repo = parts[1]
            if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }
            guard repo.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil,
                  parts[0].range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else { return nil }
            return ("github", parts[0], repo, "")
        }
        if url.path.lowercased().hasSuffix(".json") { return ("json", "", "", value) }
        return nil
    }

    private static func repoKey(_ raw: String) -> String {
        guard let spec = repoSpec(raw) else { return "" }
        return spec.kind == "github" ? "https://github.com/\(spec.owner)/\(spec.repo)" : spec.url
    }

    static func storedRepos() -> [String] {
        ((WebSettings.value("tweak_repos") as? [String]) ?? []).prefix(maxRepos).map { $0 }
    }

    private static func saveRepos(_ list: [String]) {
        WebSettings.set("tweak_repos", Array(list.prefix(maxRepos)))
    }

    static func addRepo(_ raw: String) -> [String: Any] {
        guard let spec = repoSpec(raw) else {
            return ["ok": false,
                    "text": L10n.t("Це не схоже на репозиторій: дайте owner/repo, посилання github.com або https-адресу .json.",
                                   "That is not a repository: give owner/repo, a github.com link or an https .json address.",
                                   ru: "Это не похоже на репозиторий: нужен owner/repo, ссылка github.com или https-адрес .json.",
                                   de: "Das ist kein Repository: owner/repo, einen github.com-Link oder eine https-.json-Adresse angeben.")]
        }
        let key = spec.kind == "github" ? "https://github.com/\(spec.owner)/\(spec.repo)" : spec.url
        var list = storedRepos()
        if list.contains(key) {
            var reply = reposPayload()
            reply["text"] = L10n.t("Цей репозиторій уже додано.", "That repository is already added.",
                                   ru: "Этот репозиторий уже добавлен.", de: "Dieses Repository ist bereits hinzugefügt.")
            return reply
        }
        guard list.count < maxRepos else {
            return ["ok": false,
                    "text": L10n.t("Уже \(maxRepos) репозиторіїв — більше не буде. Приберіть один.",
                                   "There are already \(maxRepos) repositories — remove one first.",
                                   ru: "Уже \(maxRepos) репозиториев — больше не будет. Уберите один.",
                                   de: "Es sind schon \(maxRepos) Repositories — zuerst eines entfernen.")]
        }
        list.append(key)
        saveRepos(list)
        var reply = reposPayload()
        reply["text"] = L10n.t("Репозиторій додано: \(key)", "Repository added: \(key)",
                               ru: "Репозиторий добавлен: \(key)", de: "Repository hinzugefügt: \(key)")
        return reply
    }

    static func removeRepo(_ key: String) -> [String: Any] {
        var list = storedRepos()
        if let index = list.firstIndex(of: key) { list.remove(at: index) }
        saveRepos(list)
        var reply = reposPayload()
        reply["text"] = L10n.t("Репозиторій прибрано.", "Repository removed.",
                               ru: "Репозиторий убран.", de: "Repository entfernt.")
        return reply
    }

    /// `{ok, repos, presets, dylibs_info}` — the whole sheet state in one answer.
    static func reposPayload() -> [String: Any] {
        let cache = loadCache()
        let repos: [[String: Any]] = storedRepos().map { key in
            let hit = cache[key]
            return ["repo": key,
                    "key": key,
                    "count": ((hit?["items"] as? [[String: Any]]) ?? []).count,
                    "error": (hit?["error"] as? String) ?? ""]
        }
        return ["ok": true,
                "repos": repos,
                "presets": presetsState(),
                "dylibs_info": dylibsInfo()]
    }

    // MARK: A repository's contents

    static func items(repo key: String, force: Bool) async -> [String: Any] {
        if !force, let hit = loadCache()[key], let at = hit["at"] as? Double,
           Date().timeIntervalSince1970 - at < cacheTTL {
            let items = (hit["items"] as? [[String: Any]]) ?? []
            let error = (hit["error"] as? String) ?? ""
            return ["ok": !items.isEmpty, "items": items, "error": error]
        }
        guard let spec = repoSpec(key) else {
            return ["ok": false,
                    "text": L10n.t("Некоректна адреса репозиторію.", "The repository address is invalid.",
                                   ru: "Некорректный адрес репозитория.", de: "Die Repository-Adresse ist ungültig.")]
        }
        var items: [[String: Any]] = []
        var error = ""
        if spec.kind == "github" {
            let answer = await githubItems(owner: spec.owner, repo: spec.repo)
            items = answer.items
            error = answer.error
        } else {
            items = await jsonItems(spec.url)
            if items.isEmpty {
                error = L10n.t("У цьому JSON немає списку твіків.", "This JSON holds no tweak list.",
                               ru: "В этом JSON нет списка твиков.", de: "Diese JSON enthält keine Tweak-Liste.")
            }
        }
        var seen = Set<String>()
        items = items.filter { row in
            let key = (String(describing: row["name"] ?? "").lowercased()) + "|" + String(describing: row["url"] ?? "")
            return seen.insert(key).inserted
        }
        if items.count > maxItems { items = Array(items.prefix(maxItems)) }
        var cache = loadCache()
        cache[key] = ["at": Date().timeIntervalSince1970, "items": items, "error": error]
        saveCache(cache)
        return ["ok": items.isEmpty ? false : true, "items": items, "error": error]
    }

    private static func githubItems(owner: String, repo: String) async -> (items: [[String: Any]], error: String) {
        let base = "https://api.github.com/repos/\(owner)/\(repo)"
        var branch = ""
        if let meta = await fetchObject(base) as? [String: Any] {
            branch = (meta["default_branch"] as? String) ?? ""
        }
        var items = await releaseItems(owner: owner, repo: repo)
        if branch.isEmpty {
            branch = (await fetchObject("\(base)/git/trees/main") != nil) ? "main" : "master"
        }
        items += await treeItems(owner: owner, repo: repo, branch: branch)
        if items.isEmpty {
            // api.github.com allows 60 anonymous calls an hour; jsDelivr's data API has no such quota and answers with
            // the same file list, so an exhausted limit is not an empty repository.
            items = await jsDelivrItems(owner: owner, repo: repo, branch: branch)
        }
        let error = items.isEmpty
            ? L10n.t("У репозиторії не знайдено .dylib, .deb або .zip.", "The repository has no .dylib, .deb or .zip.",
                     ru: "В репозитории не найдено .dylib, .deb или .zip.", de: "Im Repository gibt es keine .dylib, .deb oder .zip.")
            : ""
        return (items, error)
    }

    private static func releaseItems(owner: String, repo: String) async -> [[String: Any]] {
        guard let releases = await fetchObject("https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=30")
                as? [[String: Any]] else { return [] }
        var items: [[String: Any]] = []
        for release in releases {
            let tag = (release["tag_name"] as? String) ?? ""
            for asset in (release["assets"] as? [[String: Any]]) ?? [] {
                let name = (asset["name"] as? String) ?? ""
                guard let kind = kindOf(name), !blocked(name) else { continue }
                guard let url = asset["browser_download_url"] as? String, url.hasPrefix("https://") else { continue }
                items.append(["name": name, "kind": kind, "size": intValue(asset["size"]) ?? 0,
                              "url": url, "source": tag.isEmpty ? "release" : "release \(tag)"])
            }
        }
        return items
    }

    private static func treeItems(owner: String, repo: String, branch: String) async -> [[String: Any]] {
        let raw = "https://api.github.com/repos/\(owner)/\(repo)/git/trees/\(branch)?recursive=1"
        guard let object = await fetchObject(raw) as? [String: Any],
              let tree = object["tree"] as? [[String: Any]] else { return [] }
        var items: [[String: Any]] = []
        for entry in tree {
            guard (entry["type"] as? String) == "blob" else { continue }
            let path = (entry["path"] as? String) ?? ""
            guard let kind = kindOf(path), !blocked((path as NSString).lastPathComponent) else { continue }
            let name = (path as NSString).lastPathComponent
            let encoded = path.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
            }.joined(separator: "/")
            items.append(["name": name, "kind": kind, "size": intValue(entry["size"]) ?? 0,
                          "url": "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encoded)",
                          "source": "tree"])
            if items.count >= maxItems { break }
        }
        return items
    }

    private static func jsDelivrItems(owner: String, repo: String, branch: String) async -> [[String: Any]] {
        let raw = "https://data.jsdelivr.com/v1/packages/gh/\(owner)/\(repo)@\(branch)?structure=flat"
        guard let object = await fetchObject(raw) as? [String: Any],
              let files = object["files"] as? [[String: Any]] else { return [] }
        var items: [[String: Any]] = []
        for file in files {
            let path = ((file["name"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let kind = kindOf(path), !blocked((path as NSString).lastPathComponent) else { continue }
            let encoded = path.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
            }.joined(separator: "/")
            items.append(["name": (path as NSString).lastPathComponent, "kind": kind,
                          "size": intValue(file["size"]) ?? 0,
                          "url": "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encoded)",
                          "source": "tree"])
            if items.count >= maxItems { break }
        }
        return items
    }

    private static func jsonItems(_ address: String) async -> [[String: Any]] {
        guard let object = await fetchObject(address) else { return [] }
        var list: Any = object
        if let dictionary = object as? [String: Any] {
            for key in ["tweaks", "items", "apps", "packages", "dylibs"] {
                if let value = dictionary[key] { list = value; break }
            }
        }
        guard let rows = list as? [[String: Any]] else { return [] }
        var items: [[String: Any]] = []
        for row in rows.prefix(maxItems) {
            var name = ((row["name"] as? String) ?? (row["title"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let url = ((row["url"] as? String) ?? (row["download"] as? String) ?? (row["downloadURL"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var kind = ((row["kind"] as? String) ?? (row["type"] as? String) ?? "").lowercased()
            if name.isEmpty, let path = URL(string: url)?.lastPathComponent { name = path }
            if kind.isEmpty { kind = kindOf(name) ?? "" }
            guard ["dylib", "deb", "zip"].contains(kind), !blocked(name), url.hasPrefix("https://") else { continue }
            items.append(["name": String(name.prefix(160)), "kind": kind, "size": 0, "url": url, "source": "json"])
        }
        return items
    }

    private static func kindOf(_ name: String) -> String? {
        for kind in ["dylib", "deb", "zip"] where name.lowercased().hasSuffix("." + kind) { return kind }
        return nil
    }

    // MARK: Adding one tweak

    static func addTweak(url raw: String, name: String) async -> [String: Any] {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = name.isEmpty ? ((address as NSString).lastPathComponent) : name
        guard !blocked(shown), !blocked((address as NSString).lastPathComponent) else { return blockedReply }
        guard isTweakHost(address) else {
            return ["ok": false,
                    "text": L10n.t("Завантаження твіків іде лише з https-адрес GitHub (github.com, raw.githubusercontent.com, objects.githubusercontent.com).",
                                   "Tweaks are only downloaded from https GitHub addresses (github.com, raw.githubusercontent.com, objects.githubusercontent.com).",
                                   ru: "Загрузка твиков идёт только с https-адресов GitHub (github.com, raw.githubusercontent.com, objects.githubusercontent.com).",
                                   de: "Tweaks werden nur von https-GitHub-Adressen geladen (github.com, raw.githubusercontent.com, objects.githubusercontent.com).")]
        }
        guard let data = await fetch(address) else {
            return ["ok": false,
                    "text": L10n.t("Не вдалося завантажити \(shown).", "Could not download \(shown).",
                                   ru: "Не удалось скачать \(shown).", de: "\(shown) ließ sich nicht laden.")]
        }
        let entries: [(name: String, data: Data)]
        do {
            entries = try unpack(data, name: address)
        } catch {
            return ["ok": false, "text": (error as? LocalizedError)?.errorDescription ?? error.localizedDescription]
        }
        guard !entries.isEmpty else {
            return ["ok": false,
                    "text": L10n.t("У \(shown) не знайшлося жодного .dylib.", "\(shown) holds no .dylib.",
                                   ru: "В \(shown) не нашлось ни одного .dylib.", de: "\(shown) enthält keine .dylib.")]
        }
        var paths = dylibPaths()
        var added: [String] = []
        for entry in entries {
            let clean = sanitize(entry.name)
            guard clean.lowercased().hasSuffix(".dylib") else { continue }
            let target = dylibsFolder.appendingPathComponent(clean)
            do {
                try entry.data.write(to: target, options: .atomic)
            } catch {
                continue
            }
            if !paths.contains(target.path) { paths.append(target.path) }
            added.append(clean)
        }
        guard !added.isEmpty else {
            return ["ok": false,
                    "text": L10n.t("Не вдалося зберегти жодного .dylib із \(shown).", "No .dylib from \(shown) could be saved.",
                                   ru: "Не удалось сохранить ни одного .dylib из \(shown).", de: "Keine .dylib aus \(shown) konnte gespeichert werden.")]
        }
        _ = setDylibs(paths)
        var reply = setDylibs(paths)
        reply["text"] = L10n.t("Додано: \(added.joined(separator: ", "))", "Added: \(added.joined(separator: ", "))",
                               ru: "Добавлено: \(added.joined(separator: ", "))", de: "Hinzugefügt: \(added.joined(separator: ", "))")
        return reply
    }

    private static func isTweakHost(_ raw: String) -> Bool {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            return false
        }
        let allowed = ["github.com", "raw.githubusercontent.com", "api.github.com", "objects.githubusercontent.com",
                       "codeload.github.com", "release-assets.githubusercontent.com"]
        return allowed.contains(host)
    }

    // MARK: Downloading and unpacking

    private static func fetch(_ raw: String) async -> Data? {
        guard let url = URL(string: raw) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("SideBot/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }
            guard data.count <= maxBytes else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private static func fetchObject(_ raw: String) async -> Any? {
        guard let url = URL(string: raw) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("SideBot/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
    }

    enum UnpackError: LocalizedError {
        case badKind
        case badZip
        case badDeb

        var errorDescription: String? {
            switch self {
            case .badKind:
                return L10n.t("Це не .dylib, .deb або .zip.", "That is not a .dylib, .deb or .zip.",
                              ru: "Это не .dylib, .deb или .zip.", de: "Das ist keine .dylib, .deb oder .zip.")
            case .badZip:
                return L10n.t("Не вдалося прочитати .zip.", "The .zip could not be read.",
                              ru: "Не удалось прочитать .zip.", de: "Die .zip ließ sich nicht lesen.")
            case .badDeb:
                return L10n.t("Не вдалося прочитати .deb.", "The .deb could not be read.",
                              ru: "Не удалось прочитать .deb.", de: "Die .deb ließ sich nicht lesen.")
            }
        }
    }

    /// The `.dylib` files inside a `.dylib`, `.zip` or `.deb` (a Debian package is read by `TweaksInstaller`'s own
    /// ar/tar reader, the same one the container's tweak support uses).
    private static func unpack(_ data: Data, name: String) throws -> [(name: String, data: Data)] {
        let lower = name.lowercased()
        if lower.hasSuffix(".dylib") {
            return [((name as NSString).lastPathComponent, data)]
        }
        if lower.hasSuffix(".deb") {
            guard let payload = try? TweaksInstaller.unpack(data) else { throw UnpackError.badDeb }
            return payload.entries
                .filter { $0.path.lowercased().hasSuffix(".dylib") }
                .map { (( $0.path as NSString).lastPathComponent, $0.data) }
        }
        if lower.hasSuffix(".zip") {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("tweak-\(UUID().uuidString.prefix(6)).zip")
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                try data.write(to: temp)
            } catch {
                throw UnpackError.badZip
            }
            guard let archive = Archive(url: temp, accessMode: .read) else { throw UnpackError.badZip }
            var found: [(name: String, data: Data)] = []
            for entry in archive {
                guard entry.path.lowercased().hasSuffix(".dylib") else { continue }
                var body = Data()
                if (try? archive.extract(entry) { chunk in body.append(chunk) }) == nil { continue }
                found.append(((entry.path as NSString).lastPathComponent, body))
            }
            return found
        }
        throw UnpackError.badKind
    }

    // MARK: Cache

    private static func loadCache() -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: cacheFile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var result: [String: [String: Any]] = [:]
        for (key, value) in object {
            if let row = value as? [String: Any] { result[key] = row }
        }
        return result
    }

    private static func saveCache(_ cache: [String: [String: Any]]) {
        try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: cache) else { return }
        try? data.write(to: cacheFile, options: .atomic)
    }

    // MARK: Small helpers

    private static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let mapped = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let trimmed = String(mapped.prefix(120))
        return trimmed.isEmpty ? "tweak.dylib" : trimmed
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}
