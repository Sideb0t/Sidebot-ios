import Foundation
import UserNotifications

/// Cellular Refresh through the user's own iOS Personal Automation (the Minis workflow, `TurnOffData` /
/// `TurnOnData`).
///
/// The local link the sideloader talks to (`10.7.0.1:49152` / `lockdownd`) is refused by iOS on pure
/// cellular data, so on the road the phone has to drop mobile data for the install and bring it back after.
/// iOS blocks the radio from an app, so the switch itself is the user's Shortcuts automation: it listens for
/// a SideBot notification whose text contains `TurnOffData` (turns mobile data / Airplane Mode off) and one
/// containing `TurnOnData` (turns it back on). SideBot only has to post those two local notifications around
/// the device-install step.
///
/// The switch is the existing «Cellular Refresh & Install» setting (`cell` in `WebSettings`) — off by
/// default, so a Wi-Fi install never gets surprise notifications — and the trigger names and pauses are the
/// already-stored `cell_names` / `cell_delays` dictionaries (`TurnOffData` / `TurnOnData`, 1 s / 1 s).
enum CellularRefresh {
    enum Phase: String {
        case off
        case on
    }

    struct Config: Equatable {
        let enabled: Bool
        let offName: String
        let onName: String
        let offDelay: TimeInterval
        let onDelay: TimeInterval

        func name(for phase: Phase) -> String { phase == .off ? offName : onName }
        func delay(for phase: Phase) -> TimeInterval { phase == .off ? offDelay : onDelay }
    }

    static let defaultOffName = "TurnOffData"
    static let defaultOnName = "TurnOnData"
    static let defaultDelay: TimeInterval = 1
    static let delayRange: ClosedRange<TimeInterval> = 0.2...30

    // MARK: Settings

    /// The current settings, clamped to something a phone can keep up with: a pause shorter than 0.2 s
    /// would post `TurnOnData` before the automation had time to turn data off; longer than 30 s leaves
    /// the install hanging with no network.
    static func config() -> Config {
        let settings = WebSettings.all()
        let names = (settings["cell_names"] as? [String: Any]) ?? [:]
        let delays = (settings["cell_delays"] as? [String: Any]) ?? [:]
        let off = ((names["off"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let on = ((names["on"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Config(enabled: WebSettings.bool("cell"),
                      offName: off.isEmpty ? defaultOffName : off,
                      onName: on.isEmpty ? defaultOnName : on,
                      offDelay: clampDelay(delays["off"]),
                      onDelay: clampDelay(delays["on"]))
    }

    static func clampDelay(_ raw: Any?) -> TimeInterval {
        let value: Double
        if let number = raw as? NSNumber {
            value = number.doubleValue
        } else if let text = raw as? String, let parsed = Double(text) {
            value = parsed
        } else {
            return defaultDelay
        }
        guard value.isFinite else { return defaultDelay }
        return min(max(value, delayRange.lowerBound), delayRange.upperBound)
    }

    // MARK: Trigger notifications

    /// Posts one trigger notification and returns whether it was handed to the notification centre.
    /// The exact trigger name is in both the title and the start of the body, so an automation matching
    /// “Message contains” finds it whether it looks at the title or the body.
    @discardableResult
    static func sendTrigger(phase: Phase, name: String? = nil, config: Config? = nil) async -> Bool {
        let cfg = config ?? Self.config()
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let triggerName = trimmed.isEmpty ? cfg.name(for: phase) : trimmed
        let center = UNUserNotificationCenter.current()
        let status = await authorizationStatus(center: center)
        guard status == .authorized || status == .provisional || status == .ephemeral else {
            SideBotDiagLog.log("cellular refresh: \(phase.rawValue) trigger “\(triggerName)” not posted — notification permission \(statusLabel(status))")
            return false
        }
        let content = UNMutableNotificationContent()
        content.title = triggerName
        content.body = "\(triggerName) · \(bodyText(phase: phase))"
        content.sound = .default
        content.categoryIdentifier = BackgroundServices.cellTriggerCategory
        content.threadIdentifier = "sidebot.cellrefresh"
        content.userInfo = ["sidebot.cell_trigger": phase.rawValue, "sidebot.trigger": triggerName]
        let request = UNNotificationRequest(identifier: "sidebot.cell.\(phase.rawValue).\(UUID().uuidString)",
                                            content: content,
                                            trigger: nil)
        do {
            try await center.add(request)
            SideBotDiagLog.log("cellular refresh: posted \(phase.rawValue) trigger “\(triggerName)”")
            return true
        } catch {
            SideBotDiagLog.log("cellular refresh: \(phase.rawValue) trigger “\(triggerName)” failed: \(error.localizedDescription)")
            return false
        }
    }

    /// The whole handshake around a device install: `TurnOffData` → pause → work → `TurnOnData` → pause.
    ///
    /// Does nothing (just runs `work`) while «Cellular Refresh & Install» is off, so Wi-Fi and VPN installs
    /// stay exactly as before. The «on» notification is posted in a `defer` as a last resort: the normal path
    /// awaits it right after `work` finishes (success or a failure carried in the result), and if the scope
    /// ever exits another way an unstructured task still posts it — mobile data is never left switched off.
    static func withCellularToggle<T>(enabled: Bool? = nil,
                                      progress: ((String) -> Void)? = nil,
                                      work: () async -> T) async -> T {
        let cfg = config()
        let active = enabled ?? cfg.enabled
        guard active else { return await work() }
        let offPosted = await sendTrigger(phase: .off, config: cfg)
        progress?(triggerLine(phase: .off, name: cfg.offName, posted: offPosted))
        if offPosted {
            SideBotDiagLog.log("cellular refresh: waiting \(formatDelay(cfg.offDelay)) s after \(cfg.offName) before the install")
            await pause(cfg.offDelay)
        }
        var onPosted = false
        defer {
            if !onPosted {
                let onName = cfg.onName
                let delay = cfg.onDelay
                Task.detached {
                    await CellularRefresh.postOnInBackground(name: onName, delay: delay)
                }
            }
        }
        let result = await work()
        onPosted = await sendTrigger(phase: .on, config: cfg)
        progress?(triggerLine(phase: .on, name: cfg.onName, posted: onPosted))
        if onPosted {
            SideBotDiagLog.log("cellular refresh: waiting \(formatDelay(cfg.onDelay)) s after \(cfg.onName) before returning")
            await pause(cfg.onDelay)
        }
        return result
    }

    /// `test_cell_notify`: fires the real pair (`TurnOffData` then `TurnOnData`, with the configured off
    /// pause between them) so the user can prove their Shortcuts automation in one tap.
    static func testSequence() async -> (ok: Bool, text: String) {
        let cfg = config()
        let offPosted = await sendTrigger(phase: .off, config: cfg)
        guard offPosted else {
            return (false, L10n.t("Не вдалося надіслати сповіщення «\(cfg.offName)» — увімкніть сповіщення для SideBot у Налаштуваннях iOS.",
                                  "Could not post the “\(cfg.offName)” notification — enable notifications for SideBot in iOS Settings.",
                                  ru: "Не удалось отправить уведомление «\(cfg.offName)» — включите уведомления для SideBot в настройках iOS.",
                                  de: "Die Mitteilung „\(cfg.offName)“ konnte nicht gesendet werden — Mitteilungen für SideBot in den iOS-Einstellungen aktivieren."))
        }
        await pause(cfg.offDelay)
        let onPosted = await sendTrigger(phase: .on, config: cfg)
        let text = L10n.t("Надіслано сповіщення «\(cfg.offName)» → «\(cfg.onName)»: ваша автоматизація має вимкнути й повернути стільникові дані.",
                          "Posted “\(cfg.offName)” → “\(cfg.onName)”: your automation should turn mobile data off and back on.",
                          ru: "Отправлены уведомления «\(cfg.offName)» → «\(cfg.onName)»: ваша автоматизация должна выключить и вернуть мобильные данные.",
                          de: "„\(cfg.offName)“ → „\(cfg.onName)“ gesendet: Ihre Automation sollte mobile Daten aus- und wieder einschalten.")
        return (onPosted, text)
    }

    /// Manual single trigger for the page's TurnOffData / TurnOnData buttons.
    static func manualTrigger(phase: Phase) async -> (ok: Bool, text: String) {
        let cfg = config()
        let name = cfg.name(for: phase)
        let posted = await sendTrigger(phase: phase, config: cfg)
        if posted {
            let text = L10n.t("Надіслано сповіщення «\(name)».",
                              "Posted the “\(name)” notification.",
                              ru: "Отправлено уведомление «\(name)».",
                              de: "Mitteilung „\(name)“ gesendet.")
            return (true, text)
        }
        return (false, L10n.t("Не вдалося надіслати сповіщення «\(name)» — увімкніть сповіщення для SideBot у Налаштуваннях iOS.",
                              "Could not post the “\(name)” notification — enable notifications for SideBot in iOS Settings.",
                              ru: "Не удалось отправить уведомление «\(name)» — включите уведомления для SideBot в настройках iOS.",
                              de: "Die Mitteilung „\(name)“ konnte nicht gesendet werden — Mitteilungen für SideBot in den iOS-Einstellungen aktivieren."))
    }

    // MARK: Helpers

    private static func postOnInBackground(name: String, delay: TimeInterval) async {
        let posted = await sendTrigger(phase: .on, name: name)
        if posted, delay > 0 { await pause(delay) }
    }

    private static func authorizationStatus(center: UNUserNotificationCenter) async -> UNAuthorizationStatus {
        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            settings = await center.notificationSettings()
        }
        return settings.authorizationStatus
    }

    private static func pause(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func formatDelay(_ value: TimeInterval) -> String {
        String(format: "%.1f", value)
    }

    private static func statusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    private static func triggerLine(phase: Phase, name: String, posted: Bool) -> String {
        switch (phase, posted) {
        case (.off, true):
            return L10n.t("Мобільні дані: сповіщення «\(name)» надіслано — чекаю на вимкнення…",
                          "Mobile data: “\(name)” notification posted — waiting for it to go off…",
                          ru: "Мобильные данные: уведомление «\(name)» отправлено — жду выключения…",
                          de: "Mobilfunk: Mitteilung „\(name)“ gesendet — warte auf das Ausschalten…")
        case (.off, false):
            return L10n.t("Мобільні дані: сповіщення «\(name)» не надіслано (немає дозволу) — встановлюю без паузи.",
                          "Mobile data: “\(name)” notification not posted (no permission) — installing without the pause.",
                          ru: "Мобильные данные: уведомление «\(name)» не отправлено (нет разрешения) — устанавливаю без паузы.",
                          de: "Mobilfunk: Mitteilung „\(name)“ nicht gesendet (keine Berechtigung) — Installation ohne Pause.")
        case (.on, true):
            return L10n.t("Мобільні дані: сповіщення «\(name)» надіслано — повертаю звʼязок…",
                          "Mobile data: “\(name)” notification posted — turning the connection back on…",
                          ru: "Мобильные данные: уведомление «\(name)» отправлено — возвращаю связь…",
                          de: "Mobilfunk: Mitteilung „\(name)“ gesendet — Verbindung wird wieder eingeschaltet…")
        case (.on, false):
            return L10n.t("Мобільні дані: сповіщення «\(name)» не надіслано (немає дозволу) — увімкніть мобільні дані вручну.",
                          "Mobile data: “\(name)” notification not posted (no permission) — turn mobile data back on by hand.",
                          ru: "Мобильные данные: уведомление «\(name)» не отправлено (нет разрешения) — включите мобильные данные вручную.",
                          de: "Mobilfunk: Mitteilung „\(name)“ nicht gesendet (keine Berechtigung) — mobile Daten von Hand wieder einschalten.")
        }
    }

    private static func bodyText(phase: Phase) -> String {
        switch phase {
        case .off:
            return L10n.t("вимикаю стільникові дані перед встановленням",
                          "turning mobile data off before the install",
                          ru: "выключаю мобильные данные перед установкой",
                          de: "Mobilfunk vor der Installation ausschalten")
        case .on:
            return L10n.t("вмикаю стільникові дані після встановлення",
                          "turning mobile data back on after the install",
                          ru: "включаю мобильные данные после установки",
                          de: "Mobilfunk nach der Installation wieder einschalten")
        }
    }
}
