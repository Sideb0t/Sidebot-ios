import Foundation

/// Small key/value store for the settings the SideBot page changes (language-independent, kept across launches).
enum WebSettings {
    private static let key = "sidebot.web.settings"

    static func all() -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: key) ?? [:]
    }

    static func value(_ name: String) -> Any? { all()[name] }

    static func set(_ name: String, _ value: Any?) {
        var current = all()
        if let value {
            current[name] = value
        } else {
            current.removeValue(forKey: name)
        }
        UserDefaults.standard.set(current, forKey: key)
    }

    static func dictionary(_ name: String) -> [String: Any] {
        (all()[name] as? [String: Any]) ?? [:]
    }

    static func string(_ name: String, default fallback: String = "") -> String {
        (all()[name] as? String) ?? fallback
    }

    static func bool(_ name: String, default fallback: Bool = false) -> Bool {
        if let value = all()[name] as? Bool { return value }
        if let number = all()[name] as? NSNumber { return number.boolValue }
        return fallback
    }
}

/// Per-App-ID facts the page toggles locally: an App ID is the bundle identifier's record, and the "Increased
/// Memory Limit" choice is what «+ Більше RAM» sets. Apple's developer portal is not reachable from the app without
/// an Apple ID session, so the flag is kept here and shown faithfully on the App IDs screen.
enum WebAppIDs {
    private static let ramKey = "sidebot.web.appid.ram"

    static func ramSet() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: ramKey) ?? [])
    }

    static func setRAM(_ bundle: String, _ on: Bool) {
        var current = ramSet()
        if on { current.insert(bundle) } else { current.remove(bundle) }
        UserDefaults.standard.set(Array(current), forKey: ramKey)
    }

    static func isRAM(_ bundle: String) -> Bool {
        ramSet().contains(bundle)
    }
}

/// Long-running actions of the SideBot page (installs, signing, refreshes) with the progress the page polls through
/// `/miniapp-api/status` by job id.
@MainActor
final class MiniappJobs {
    static let shared = MiniappJobs()

    struct Job {
        var status: String = "running"
        var text: String = ""
        var pct: Int = 0
        var logs: [String] = []
        var kind: String = ""
        var createdAt = Date()
        /// What the job is waiting for from the person: `need_2fa`, `need_choice`, `need_revoke`, or empty.
        var need: String = ""
        var options: [[String: String]] = []
        /// The app's name for the progress card / Live Activity when it differs from the status line.
        var display: String = ""
        /// Seconds left and MB/s reported by the streaming download (nil outside the download phase).
        var eta: Double?
        var speed: Double?
        /// #126: an expired / revoked Apple ID session seen in a failed job (`credentials`, `login`, `expired`).
        var reauth: String = ""
        /// #126: one compact mobile-data hint (kind `vpn` / `blocked`, localized text) for a failed job.
        var cellHint: [String: String]?
    }

    private var jobs: [String: Job] = [:]

    private init() {}

    func start(kind: String, label: String, display: String = "",
               work: @escaping @MainActor (@escaping (String, Int?) -> Void) async -> (Bool, String)) -> String {
        begin(kind: kind, label: label, display: display) { _, report in await work(report) }
    }

    /// The same, with the job id handed to the work: a job that waits for a person (an Apple ID's 2FA code) has
    /// to publish its question through `setNeed` under its own id.
    func start(kind: String, label: String, display: String = "",
               work: @escaping @MainActor (String, @escaping (String, Int?) -> Void) async -> (Bool, String)) -> String {
        begin(kind: kind, label: label, display: display, work: work)
    }

    /// Kinds that are an install or an update: the Live Activity shows their progress and returns to the idle
    /// certificate view when they finish.
    static func isInstallKind(_ kind: String) -> Bool {
        ["install_program", "install_siboot", "import", "appstore_install", "ota", "apk", "refresh", "refresh_all"].contains(kind)
    }

    private func begin(kind: String, label: String, display: String = "",
                       work: @escaping @MainActor (String, @escaping (String, Int?) -> Void) async -> (Bool, String)) -> String {
        let id = "j-" + String(UUID().uuidString.prefix(8)).lowercased()
        jobs[id] = Job(status: "running", text: label, pct: 0, logs: [], kind: kind,
                       createdAt: Date(), display: display)
        SideBotDiagLog.log("job \(id) start [\(kind)]: \(label)")
        if Self.isInstallKind(kind) {
            LiveActivityManager.shared.updateInstall(name: display.isEmpty ? label : display, pct: 0, eta: nil)
        }
        prune()
        Task { @MainActor in
            let report: (String, Int?) -> Void = { [weak self] text, pct in
                Task { @MainActor in
                    guard let self, var job = self.jobs[id] else { return }
                    let changed = job.text != text
                    job.text = text
                    if let pct { job.pct = max(0, min(100, pct)) }
                    job.logs.append(text)
                    if job.logs.count > 80 { job.logs.removeFirst(job.logs.count - 80) }
                    if changed {
                        let suffix = pct.map { " · \($0)%" } ?? ""
                        SideBotDiagLog.log("job \(id) [\(job.kind)]: \(text)\(suffix)")
                    }
                    self.jobs[id] = job
                    if Self.isInstallKind(job.kind) {
                        LiveActivityManager.shared.updateInstall(name: job.display.isEmpty ? job.text : job.display,
                                                                  pct: job.pct, eta: job.eta.map { Int($0.rounded()) })
                    }
                }
            }
            let result = await work(id, report)
            await MainActor.run {
                guard let job = self.jobs[id] else { return }
                var finished = job
                finished.status = result.0 ? "done" : "failed"
                finished.text = result.1
                finished.pct = result.0 ? 100 : finished.pct
                finished.need = ""
                finished.options = []
                finished.eta = nil
                finished.speed = nil
                finished.logs.append(result.1)
                // #126: a failed job is where an expired Apple ID session and a mobile-data tunnel
                // failure are recognised. The persisted flag is never set by a fresh profile-add
                // (kind `provision`): a mistyped password there stays the form's own error.
                if !result.0, let current = self.jobs[id] {
                    let full = result.1.isEmpty ? (current.logs.last ?? "") : result.1
                    let why = appleReauthReason(for: full)
                    if !why.isEmpty {
                        finished.reauth = why
                        AppleReauth.note(full, profile: String((SideBotApple.savedEmail ?? "").prefix(30)),
                                         sourceKind: finished.kind)
                    }
                    let hint = AppleReauth.cellGuidance(for: full)
                    if !hint.isEmpty { finished.cellHint = hint }
                }
                self.jobs[id] = finished
                if Self.isInstallKind(finished.kind) {
                    LiveActivityManager.shared.clearInstall()
                }
                let outcome = result.0 ? "done" : "FAILED"
                SideBotDiagLog.log("job \(id) \(outcome) [\(finished.kind)]: \(result.1)")
            }
        }
        return id
    }

    /// ETA seconds / MB/s from the streaming download; part of `/miniapp-api/status` so the page's progress card
    /// shows the same estimate the Live Activity does.
    func setMetrics(_ id: String, eta: Double?, speed: Double?) {
        guard var job = jobs[id] else { return }
        if let eta { job.eta = max(0, eta) }
        if let speed { job.speed = max(0, speed) }
        jobs[id] = job
        if Self.isInstallKind(job.kind) {
            LiveActivityManager.shared.updateInstall(name: job.display.isEmpty ? job.text : job.display,
                                                      pct: job.pct, eta: job.eta.map { Int($0.rounded()) })
        }
    }

    func statusPayload(_ id: String) -> [String: Any]? {
        guard let job = jobs[id] else { return nil }
        var payload: [String: Any] = ["ok": true, "status": job.status, "text": job.text, "pct": job.pct,
                                      "logs": job.logs, "kind": job.kind, "need": job.need, "options": job.options,
                                      "display": job.display]
        if let eta = job.eta { payload["eta"] = eta }
        if let speed = job.speed { payload["speed"] = speed }
        // #126: the page's progress card shows the reauth / mobile-data hint rows from these two fields.
        if !job.reauth.isEmpty { payload["reauth"] = job.reauth }
        if let hint = job.cellHint { payload["cell_hint"] = hint }
        return payload
    }

    /// The job is waiting for the person: the page polls this as `status` and draws the code field or the choice
    /// buttons. An empty `need` puts the job back to running while the call carries on.
    func setNeed(_ id: String, _ need: String, text: String = "", options: [[String: String]] = []) {
        guard var job = jobs[id] else { return }
        job.need = need
        job.options = options
        if !need.isEmpty {
            job.status = need
            SideBotDiagLog.log("job \(id) needs \(need): \(text)")
            if !text.isEmpty, job.text != text {
                job.text = text
                job.logs.append(text)
                if job.logs.count > 80 { job.logs.removeFirst(job.logs.count - 80) }
            }
        } else if job.status != "running", job.status != "done", job.status != "failed" {
            job.status = "running"
            job.text = L10n.t("Продовжую…", "Continuing…")
            SideBotDiagLog.log("job \(id) answer received, continuing")
        }
        jobs[id] = job
    }

    /// Whether a job is still running (the page polls it until it is not).
    func isRunning(_ id: String) -> Bool {
        guard let job = jobs[id] else { return false }
        return job.status == "running" || job.need != ""
    }

    private func prune() {
        guard jobs.count > 24 else { return }
        let finished = jobs.filter { $0.value.status != "running" }.sorted { $0.value.createdAt < $1.value.createdAt }
        for item in finished.prefix(jobs.count - 16) { jobs.removeValue(forKey: item.key) }
    }
}

/// A `multipart/form-data` request body: the upload of an .ipa/.apk from the page's file picker.
struct MultipartForm {
    struct Part {
        let name: String
        let fileName: String?
        let data: Data
    }

    let parts: [Part]

    init?(body: Data, contentType: String) {
        guard let boundaryRange = contentType.range(of: "boundary=") else { return nil }
        var boundary = String(contentType[boundaryRange.upperBound...])
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !boundary.isEmpty else { return nil }
        let delimiter = Array(("--" + boundary).utf8)
        let bytes = [UInt8](body)
        var positions: [Int] = []
        if bytes.count >= delimiter.count {
            var i = 0
            while i + delimiter.count <= bytes.count {
                var matches = true
                for j in 0..<delimiter.count where bytes[i + j] != delimiter[j] {
                    matches = false
                    break
                }
                if matches {
                    positions.append(i)
                    i += delimiter.count
                } else {
                    i += 1
                }
            }
        }
        guard positions.count >= 2 else { return nil }
        var parsed: [Part] = []
        for index in 0..<(positions.count - 1) {
            var start = positions[index] + delimiter.count
            if start + 1 < bytes.count && bytes[start] == 13 && bytes[start + 1] == 10 {
                start += 2
            } else if start < bytes.count && bytes[start] == 10 {
                start += 1
            }
            var end = positions[index + 1]
            if end >= 2 && bytes[end - 2] == 13 && bytes[end - 1] == 10 {
                end -= 2
            } else if end >= 1 && bytes[end - 1] == 10 {
                end -= 1
            }
            guard end > start else { continue }
            let chunk = Array(bytes[start..<end])
            guard let separator = MultipartForm.find(chunk, [13, 10, 13, 10]) else { continue }
            let headerBytes = Array(chunk[0..<separator])
            let content = Data(chunk[(separator + 4)..<chunk.count])
            let headerText = String(decoding: headerBytes, as: UTF8.self)
            var name = ""
            var fileName: String?
            for line in headerText.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("content-disposition:") {
                    name = MultipartForm.parameter(line, "name") ?? ""
                    fileName = MultipartForm.parameter(line, "filename")
                }
            }
            if !name.isEmpty {
                parsed.append(Part(name: name, fileName: fileName, data: content))
            }
        }
        self.parts = parsed
    }

    func text(_ name: String) -> String? {
        parts.first { $0.name == name && $0.fileName == nil }
            .flatMap { String(data: $0.data, encoding: .utf8) }
    }

    func file() -> Part? {
        parts.first { $0.fileName != nil && !$0.data.isEmpty }
    }

    private static func find(_ bytes: [UInt8], _ needle: [UInt8]) -> Int? {
        guard !needle.isEmpty, bytes.count >= needle.count else { return nil }
        var i = 0
        while i + needle.count <= bytes.count {
            var matches = true
            for j in 0..<needle.count where bytes[i + j] != needle[j] {
                matches = false
                break
            }
            if matches { return i }
            i += 1
        }
        return nil
    }

    private static func parameter(_ header: String, _ key: String) -> String? {
        guard let range = header.range(of: key + "=") else { return nil }
        var rest = header[range.upperBound...]
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            if let quote = rest.firstIndex(of: "\"") {
                return String(rest[..<quote])
            }
        }
        if let semi = rest.firstIndex(of: ";") { rest = rest[..<semi] }
        let value = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
