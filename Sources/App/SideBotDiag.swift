import Foundation

/// #128: one-tap diagnostics, a copyable report, download-cache clean-up and the Anisette 401-cooldown reset
/// (parity with Minis #93–#95 + #127).
///
/// Every check reads the real state of this app: the pairing record in `Documents/Pairing`, the current network
/// link, the active Anisette server and its 30-minute 401 cooldown, the Apple ID session flag, free disk space
/// plus the download leftovers `clear_dl_cache` would remove, and the bundle version. The report adds the last
/// 80 lines of `SideBotDiagLog` with anything that reads like a password, token or key redacted; no password,
/// token, `.p12` or Keychain value is ever put into the report, and the clean-up never touches pairing records,
/// certificates, profiles, settings, Keychain or installed apps.
enum SideBotDiag {
    // MARK: Checks

    /// `diag_check`: `{ok, checks: [{id, label, status, detail}], summary, counts, version, storage}`.
    /// `direct` is the VPN-less `lockdownd` probe result when the caller already ran it off the main thread;
    /// without it the check runs the probe itself.
    @MainActor
    static func check(direct: DirectLockdownProbe.Result? = nil) -> [String: Any] {
        let storage = storageCheck()
        let directResult = direct ?? DirectLockdownProbe.probe()
        let rows: [[String: Any]] = [
            pairingCheck(),
            networkCheck(),
            directLockdownCheck(directResult),
            anisetteCheck(),
            appleCheck(),
            storage.row,
            versionCheck(),
        ]
        let ok = rows.filter { ($0["status"] as? String) == "ok" }.count
        let warn = rows.filter { ($0["status"] as? String) == "warn" }.count
        let fail = rows.filter { ($0["status"] as? String) == "fail" }.count
        let summary = L10n.t("\(ok) OK · \(warn) увага · \(fail) помилка",
                             "\(ok) OK · \(warn) warning · \(fail) fail",
                             ru: "\(ok) OK · \(warn) внимание · \(fail) ошибок",
                             de: "\(ok) OK · \(warn) Warnung · \(fail) Fehler")
        return [
            "ok": true,
            "checks": rows,
            "summary": summary,
            "counts": ["ok": ok, "warn": warn, "fail": fail],
            "version": versionLine(),
            "storage": storage.extra,
        ]
    }

    /// `diag_report`: the same checks as `diag_check` plus `report` — plain text ready for the clipboard, with
    /// the last 80 lines of `SideBotDiagLog` redacted.
    @MainActor
    static func report(direct: DirectLockdownProbe.Result? = nil) -> [String: Any] {
        var payload = check(direct: direct)
        let rows = (payload["checks"] as? [[String: Any]]) ?? []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines: [String] = []
        lines.append(versionLine())
        lines.append(formatter.string(from: Date()))
        lines.append((payload["summary"] as? String) ?? "")
        lines.append("")
        for row in rows {
            let status = ((row["status"] as? String) ?? "warn").uppercased()
            let label = (row["label"] as? String) ?? ""
            let detail = (row["detail"] as? String) ?? ""
            lines.append("[\(status)] \(label) — \(detail)")
        }
        lines.append("")
        lines.append("--- SideBotDiagLog (80) ---")
        lines.append(SideBotDiagLog.text(limit: 80))
        payload["report"] = redact(lines.joined(separator: "\n"))
        payload["log_lines"] = min(80, SideBotDiagLog.lines.count)
        return payload
    }

    private static func row(_ id: String, label: String, status: String, detail: String) -> [String: Any] {
        ["id": id, "label": label, "status": status, "detail": detail]
    }

    @MainActor
    private static func pairingCheck() -> [String: Any] {
        let label = L10n.t("Pairing", "Pairing", ru: "Pairing", de: "Pairing")
        if let path = SideloaderClient.pairingFile, FileManager.default.fileExists(atPath: path) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let detail = L10n.t("Файл парування є: \(name)", "Pairing file present: \(name)",
                                ru: "Файл спаривания есть: \(name)",
                                de: "Pairing-Datei vorhanden: \(name)")
            return row("pairing", label: label, status: "ok", detail: detail)
        }
        let detail = L10n.t("Немає файлу парування (Documents/Pairing)",
                            "No pairing file (Documents/Pairing)",
                            ru: "Нет файла спаривания (Documents/Pairing)",
                            de: "Keine Pairing-Datei (Documents/Pairing)")
        return row("pairing", label: label, status: "fail", detail: detail)
    }

    private static func networkCheck() -> [String: Any] {
        let label = L10n.t("Мережа", "Network", ru: "Сеть", de: "Netzwerk")
        let kind = AppleReauth.networkKind()
        if kind == "wifi" {
            let ip = MCPServer.wifiIPv4() ?? ""
            let detail = ip.isEmpty
                ? L10n.t("Wi-Fi", "Wi-Fi", ru: "Wi-Fi", de: "WLAN")
                : L10n.t("Wi-Fi · IP \(ip)", "Wi-Fi · IP \(ip)", ru: "Wi-Fi · IP \(ip)", de: "WLAN · IP \(ip)")
            return row("network", label: label, status: "ok", detail: detail)
        }
        if kind == "cell" {
            let detail = L10n.t("Мобільні дані (LTE/5G) — через LocalDevVPN",
                                "Mobile data (LTE/5G) — through LocalDevVPN",
                                ru: "Мобильные данные (LTE/5G) — через LocalDevVPN",
                                de: "Mobilfunk (LTE/5G) — über LocalDevVPN")
            return row("network", label: label, status: "warn", detail: detail)
        }
        let detail = L10n.t("Мережа не визначена", "Network not detected",
                            ru: "Сеть не определена", de: "Netzwerk nicht erkannt")
        return row("network", label: label, status: "warn", detail: detail)
    }

    /// VPN-less `lockdownd` reachability: the direct probe that needs no loopback VPN on iOS 26.4+. A clean answer
    /// means the phone can talk to its own `lockdownd` on Wi-Fi or Personal Hotspot; a miss explains why the
    /// existing VPN path is still the one in use.
    private static func directLockdownCheck(_ result: DirectLockdownProbe.Result) -> [String: Any] {
        let label = L10n.t("lockdownd напряму", "Direct lockdownd",
                            ru: "lockdownd напрямую", de: "lockdownd direkt")
        let iface = result.interface ?? "?"
        let ip = result.ip ?? "?"
        if result.available {
            let type = result.responseType ?? "com.apple.mobile.lockdown"
            let detail = L10n.t("Без VPN: \(iface) \(ip):62078 → \(type)",
                                "No VPN: \(iface) \(ip):62078 → \(type)",
                                ru: "Без VPN: \(iface) \(ip):62078 → \(type)",
                                de: "Ohne VPN: \(iface) \(ip):62078 → \(type)")
            return row("direct_lockdown", label: label, status: "ok", detail: detail)
        }
        let detail: String
        switch result.reason ?? .handshake {
        case .noInterface:
            detail = L10n.t("Немає IPv4 на Wi-Fi (en0) або Personal Hotspot (bridge100) — потрібен VPN",
                            "No IPv4 on Wi-Fi (en0) or Personal Hotspot (bridge100) — VPN needed",
                            ru: "Нет IPv4 на Wi-Fi (en0) или Personal Hotspot (bridge100) — нужен VPN",
                            de: "Kein IPv4 auf WLAN (en0) oder Persönlichem Hotspot (bridge100) — VPN nötig")
        case .refused:
            detail = L10n.t("Відмовлено на \(iface) \(ip):62078 — потрібен VPN",
                            "Refused on \(iface) \(ip):62078 — VPN needed",
                            ru: "Отказ на \(iface) \(ip):62078 — нужен VPN",
                            de: "Abgelehnt auf \(iface) \(ip):62078 — VPN nötig")
        case .timeout:
            detail = L10n.t("Таймаут на \(iface) \(ip):62078 — потрібен VPN",
                            "Timeout on \(iface) \(ip):62078 — VPN needed",
                            ru: "Таймаут на \(iface) \(ip):62078 — нужен VPN",
                            de: "Timeout auf \(iface) \(ip):62078 — VPN nötig")
        case .socket, .handshake, .unexpectedType:
            detail = L10n.t("Не відповів як lockdownd на \(iface) \(ip):62078 — працює VPN-фолбек",
                            "No lockdownd answer on \(iface) \(ip):62078 — VPN fallback in use",
                            ru: "Не ответил как lockdownd на \(iface) \(ip):62078 — работает VPN-фолбэк",
                            de: "Keine lockdownd-Antwort auf \(iface) \(ip):62078 — VPN-Fallback aktiv")
        }
        return row("direct_lockdown", label: label, status: "warn", detail: detail)
    }

    @MainActor
    private static func anisetteCheck() -> [String: Any] {
        let label = L10n.t("Anisette", "Anisette", ru: "Anisette", de: "Anisette")
        let active = SideBotApple.anisetteURL
        let effective = SideBotApple.effectiveAnisetteURL
        let cooldown = SideBotApple.cooldownSnapshot()
        let cooled = Set(cooldown.keys)
        let activeKey = SideBotApple.normalizeAnisetteKey(active)
        let effectiveKey = SideBotApple.normalizeAnisetteKey(effective)
        let totalPresets = SideBotApple.anisettePresets.count
        let presetsCooled = SideBotApple.anisettePresets
            .filter { cooled.contains(SideBotApple.normalizeAnisetteKey($0.url)) }.count
        let cooledCount = cooldown.count
        let effectiveHost = host(effective)
        let macTag = SideBotApple.isMacADI(effectiveKey)
            ? " · Mac-ADI"
            : (LocalAnisetteService.isLocalURL(effectiveKey) ? " · local" : "")
        if totalPresets > 0, presetsCooled >= totalPresets {
            let detail = L10n.t("Усі сервери Anisette в 401-паузі (\(cooledCount))",
                                "All Anisette servers are in a 401 cooldown (\(cooledCount))",
                                ru: "Все серверы Anisette в 401-паузе (\(cooledCount))",
                                de: "Alle Anisette-Server sind im 401-Cooldown (\(cooledCount))")
            return row("anisette", label: label, status: "fail", detail: detail)
        }
        if cooled.contains(activeKey) {
            let detail = L10n.t("Активний \(host(active)) у 401-паузі → \(effectiveHost)\(macTag) · у кулдауні \(cooledCount)",
                                "Active \(host(active)) is in a 401 cooldown → \(effectiveHost)\(macTag) · \(cooledCount) cooling down",
                                ru: "Активный \(host(active)) в 401-паузе → \(effectiveHost)\(macTag) · в кулдауне \(cooledCount)",
                                de: "Aktiver \(host(active)) im 401-Cooldown → \(effectiveHost)\(macTag) · \(cooledCount) im Cooldown")
            return row("anisette", label: label, status: "warn", detail: detail)
        }
        if cooledCount > 0 {
            let detail = L10n.t("\(effectiveHost)\(macTag) · у кулдауні \(cooledCount)",
                                "\(effectiveHost)\(macTag) · \(cooledCount) cooling down",
                                ru: "\(effectiveHost)\(macTag) · в кулдауне \(cooledCount)",
                                de: "\(effectiveHost)\(macTag) · \(cooledCount) im Cooldown")
            return row("anisette", label: label, status: "warn", detail: detail)
        }
        let detail = L10n.t("\(effectiveHost)\(macTag) · 401-пауз немає",
                            "\(effectiveHost)\(macTag) · no 401 cooldowns",
                            ru: "\(effectiveHost)\(macTag) · 401-пауз нет",
                            de: "\(effectiveHost)\(macTag) · keine 401-Cooldowns")
        return row("anisette", label: label, status: "ok", detail: detail)
    }

    @MainActor
    private static func appleCheck() -> [String: Any] {
        let label = L10n.t("Apple ID", "Apple ID", ru: "Apple ID", de: "Apple ID")
        let reauth = AppleReauth.load()
        if reauth.needed {
            let reason = reauth.reason.isEmpty ? "expired" : reauth.reason
            let detail = L10n.t("Потрібен повторний вхід (\(reason))",
                                "Sign in again needed (\(reason))",
                                ru: "Нужен повторный вход (\(reason))",
                                de: "Erneute Anmeldung nötig (\(reason))")
            return row("apple", label: label, status: "fail", detail: detail)
        }
        let account = SideBotApple.state()
        if !account.signedIn {
            let detail = L10n.t("Apple ID не підключено", "No Apple ID connected",
                                ru: "Apple ID не подключён", de: "Apple ID nicht verbunden")
            return row("apple", label: label, status: "warn", detail: detail)
        }
        if account.expired {
            let detail = L10n.t("Сесія Apple ID спливла", "Apple ID session expired",
                                ru: "Сессия Apple ID истекла", de: "Apple-ID-Sitzung abgelaufen")
            return row("apple", label: label, status: "fail", detail: detail)
        }
        let team = account.team.isEmpty ? account.teamID : account.team
        let suffix = team.isEmpty ? "" : " · \(team)"
        if SideBotApple.savedPassword == nil {
            let detail = L10n.t("Вхід виконано\(suffix) · пароль не збережено",
                                "Signed in\(suffix) · no saved password",
                                ru: "Вход выполнен\(suffix) · пароль не сохранён",
                                de: "Angemeldet\(suffix) · kein Passwort gespeichert")
            return row("apple", label: label, status: "warn", detail: detail)
        }
        let detail = L10n.t("Вхід виконано\(suffix)", "Signed in\(suffix)",
                            ru: "Вход выполнен\(suffix)", de: "Angemeldet\(suffix)")
        return row("apple", label: label, status: "ok", detail: detail)
    }

    @MainActor
    private static func storageCheck() -> (row: [String: Any], extra: [String: Any]) {
        let label = L10n.t("Памʼять", "Storage", ru: "Память", de: "Speicher")
        let free = freeBytes()
        let scan = scanCache()
        let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        let cacheText = ByteCountFormatter.string(fromByteCount: scan.bytes, countStyle: .file)
        let detail = L10n.t("Вільно \(freeText) · кеш \(cacheText) (\(scan.files))",
                            "Free \(freeText) · cache \(cacheText) (\(scan.files))",
                            ru: "Свободно \(freeText) · кеш \(cacheText) (\(scan.files))",
                            de: "Frei \(freeText) · Cache \(cacheText) (\(scan.files))")
        let status: String
        let gigabyte: Int64 = 1024 * 1024 * 1024
        if free >= gigabyte { status = "ok" }
        else if free >= 200 * 1024 * 1024 { status = "warn" }
        else { status = "fail" }
        return (row("storage", label: label, status: status, detail: detail),
                ["free_bytes": free, "cache_bytes": scan.bytes, "cache_files": scan.files])
    }

    private static func versionCheck() -> [String: Any] {
        let label = L10n.t("Версія", "Version", ru: "Версия", de: "Version")
        return row("version", label: label, status: "ok", detail: versionLine())
    }

    static func versionLine() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "SideBot.ipa \(version) (\(build))"
    }

    private static func host(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = URL(string: trimmed), let name = parsed.host, !name.isEmpty {
            if let port = parsed.port { return "\(name):\(port)" }
            return name
        }
        return trimmed
    }

    @MainActor
    private static func freeBytes() -> Int64 {
        if let values = try? RuntimePaths.documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage, available > 0 {
            return available
        }
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: RuntimePaths.documents.path),
           let size = attributes[.systemFreeSize] as? NSNumber {
            return size.int64Value
        }
        return 0
    }

    // MARK: Download-cache clean-up

    /// Leftover suffixes the clean-up removes in `Documents/Downloads/AppStore`, `Documents/Imports` and `OTA`:
    /// an unfinished download fragment, never a finished `.ipa`.
    private static let staleExtensions: Set<String> = ["part", "tmp", "download", "crdownload"]
    /// Old temporary entries (and inactive `.stage-` build folders) are cleared after one hour; anything newer
    /// may belong to a download that is still running and is left alone.
    private static let staleAge: TimeInterval = 3600

    private struct CacheScan {
        var files = 0
        var bytes: Int64 = 0
        var urls: [URL] = []
    }

    private static func itemSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true else { return 0 }
        if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey], options: []) {
            while let item = enumerator.nextObject() {
                guard let child = item as? URL,
                      let childValues = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]),
                      childValues.isSymbolicLink != true else { continue }
                total += Int64(childValues.fileSize ?? 0)
            }
        }
        return total
    }

    @MainActor
    private static func scanCache() -> CacheScan {
        let fm = FileManager.default
        let now = Date()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        var scan = CacheScan()
        var seen = Set<String>()

        func add(_ url: URL) {
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            scan.urls.append(url)
            scan.bytes += itemSize(url)
            scan.files += 1
        }

        let roots: [URL] = [
            RuntimePaths.documents.appendingPathComponent("Downloads/AppStore", isDirectory: true),
            RuntimePaths.imports,
            OTAStore.shared.root,
        ]
        for root in roots where fm.fileExists(atPath: root.path) {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: []) else { continue }
            while let item = enumerator.nextObject() {
                guard let url = item as? URL else { continue }
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                let name = url.lastPathComponent
                if values?.isDirectory == true {
                    if name.hasPrefix(".stage-") {
                        let modified = values?.contentModificationDate ?? now
                        if now.timeIntervalSince(modified) >= staleAge { add(url) }
                        enumerator.skipDescendants()
                    }
                    continue
                }
                let ext = url.pathExtension.lowercased()
                let lower = name.lowercased()
                if staleExtensions.contains(ext) || lower.hasPrefix(".part") {
                    add(url)
                }
            }
        }

        // Old entries in the app's own temp directory; a fresh folder may be an active download and stays untouched.
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: Array(keys), options: []) {
            for url in items {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isSymbolicLink != true else { continue }
                let modified = values.contentModificationDate ?? now
                if now.timeIntervalSince(modified) >= staleAge { add(url) }
            }
        }
        return scan
    }

    /// `clear_dl_cache`: removes only leftover fragments and old temporary entries (see `scanCache`), never an
    /// active download, pairing record, certificate, profile, Keychain item, setting or installed app.
    /// Answers `{ok, removed, freed_bytes, freed_mb, text}`; the caller adds `state`.
    @MainActor
    static func clearDownloadCache() -> [String: Any] {
        let fm = FileManager.default
        let scan = scanCache()
        var removed = 0
        var freed: Int64 = 0
        for url in scan.urls {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true else { continue }
            let bytes = itemSize(url)
            do {
                try fm.removeItem(at: url)
                removed += 1
                freed += bytes
            } catch {
                continue
            }
        }
        let freedMB = (Double(freed) / 1_048_576.0 * 10).rounded() / 10
        SideBotDiagLog.log("diag: clear_dl_cache removed \(removed) item(s), \(freed) bytes")
        return ["ok": true,
                "removed": removed,
                "freed_bytes": freed,
                "freed_mb": freedMB,
                "text": cacheText(removed: removed, freedMB: freedMB)]
    }

    private static func cacheText(removed: Int, freedMB: Double) -> String {
        let mb = String(format: "%.1f", freedMB)
        if removed > 0 {
            return L10n.t("Кеш очищено: \(removed) файл(ів), \(mb) МБ",
                          "Cache cleared: \(removed) file(s), \(mb) MB",
                          ru: "Кеш очищен: \(removed) файл(ов), \(mb) МБ",
                          de: "Cache geleert: \(removed) Datei(en), \(mb) MB")
        }
        return L10n.t("Кеш уже чистий", "Cache is already clean",
                      ru: "Кеш уже чист", de: "Cache ist bereits leer")
    }

    // MARK: Report redaction

    /// Removes anything that reads like a password, token, API key, GitHub PAT or long base64 blob (a `.p12` or
    /// key) from the diagnostic log before it reaches the clipboard.
    static func redact(_ text: String) -> String {
        var out = text
        let rules: [(String, String)] = [
            ("(?i)authorization\\s*[:=]\\s*(?:basic|bearer|token)?\\s*[A-Za-z0-9._~+/=-]+", "Authorization=[redacted]"),
            ("(?i)bearer\\s+[A-Za-z0-9._~+/=-]+", "Bearer [redacted]"),
            ("(?i)(password|passwd|pwd|token|secret|api[_-]?key)\\s*[=:]\\s*[^\\s,;\"}]+", "$1=[redacted]"),
            ("\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{10,}", "[redacted]"),
            ("\\bgithub_pat_[A-Za-z0-9_]{10,}", "[redacted]"),
            ("[A-Za-z0-9+/]{120,}={0,2}", "[redacted]"),
        ]
        for (pattern, replacement) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: replacement)
        }
        return out
    }
}
