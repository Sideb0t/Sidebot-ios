import Foundation
import UIKit
import WebKit

/// The JS bridge: `window.webkit.messageHandlers.sidebot` accepts `{action, …}` messages from the page
/// (the embedded offline UI and sidebot.html), and the host answers by calling `window.sidebotReceive(state)`.
///
/// Local UI actions: `state`, `pickIpa`, `pickP12 {password}`, `pickPairing`, `launch {guest, jit}`,
/// `remove {bundle}`, `signAll`, `removeCert`, `certCheck`, `keepAlive {mode}`, `audio {on}`, `location {on}`,
/// `catalog`, `catalogInstall {url, name}`, `addSource {url}`, `removeSource {url}`, `apkImport`,
/// `apkScan {id}`, `apkRemove {id}`, `apkAttempt {id}`, `vpn`, `vpnStatus`, `connect {url}`,
/// `offline`, `browse {url}`, `copy {text}`, `terminal {cmd, target, url}`, `terminalCheck {url}`,
/// `terminalOpen {url}`, `open {tab}`.
final class SideBotWebBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "sidebot"
    weak var model: SideBotModel?
    weak var web: WebController?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName, let body = message.body as? [String: Any] else { return }
        let action = (body["action"] as? String)?.lowercased() ?? ""
        Task { @MainActor in
            guard let model = self.model else { return }
            await self.handle(action: action, body: body, model: model)
        }
    }

    @MainActor
    private func handle(action: String, body: [String: Any], model: SideBotModel) async {
        switch action {
        case "state", "status":
            pushState(model)

        case "pickipa", "importipa":
            model.requestPicker(.ipa)

        case "pickp12", "importp12":
            let password = (body["password"] as? String) ?? ""
            model.requestPicker(.p12, p12Password: password)

        case "pickpairing", "importpairing":
            model.requestPicker(.pairing)

        case "pickprovision", "importprovision", "pickmobileprovision":
            model.requestPicker(.provision)

        case "apkimport":
            model.requestPicker(.apk)

        case "keepalive", "keep-alive":
            let mode = KeepAliveMode(rawValue: (body["mode"] as? String)?.lowercased() ?? "off") ?? .off
            model.setKeepAlive(mode)
            pushState(model)

        case "audio":
            let on = Self.boolValue(body["on"])
            var mode = model.keeper.mode
            switch (on, mode) {
            case (true, .off): mode = .audio
            case (true, .location): mode = .both
            case (false, .audio): mode = .off
            case (false, .both): mode = .location
            default: break
            }
            model.setKeepAlive(mode)
            pushState(model)

        case "location":
            let on = Self.boolValue(body["on"])
            var mode = model.keeper.mode
            switch (on, mode) {
            case (true, .off): mode = .location
            case (true, .audio): mode = .both
            case (false, .location): mode = .off
            case (false, .both): mode = .audio
            default: break
            }
            model.setKeepAlive(mode)
            pushState(model)

        case "launch":
            let guest = (body["guest"] as? String) ?? (body["bundle"] as? String) ?? ""
            let jit = Self.boolValue(body["jit"])
            if let error = await model.launch(argument: guest, jit: jit) {
                model.errorMessage = error
                event(model, ["event": "message", "level": "err", "text": error])
            }
            pushState(model)

        case "remove":
            let bundle = (body["bundle"] as? String) ?? ""
            model.remove(bundleID: bundle)
            pushState(model)

        case "signall", "refreshall", "refresh-all":
            await model.refreshAll()
            pushState(model)

        case "removecert":
            model.removeCertificate()
            pushState(model)

        case "certcheck":
            await model.validateCertificate()
            pushState(model)

        case "install":
            if let raw = body["url"] as? String, let remote = URL(string: raw) {
                if let error = await model.install(remoteURL: remote) {
                    model.errorMessage = error
                    event(model, ["event": "message", "level": "err", "text": error])
                }
                pushState(model)
            }

        case "cataloginstall":
            guard let raw = body["url"] as? String, let remote = URL(string: raw) else { return }
            let name = (body["name"] as? String) ?? ""
            event(model, ["event": "message", "level": "", "text": L10n.t("Завантажую \(name.isEmpty ? remote.lastPathComponent : name)…", "Downloading \(name.isEmpty ? remote.lastPathComponent : name)…", ru: "Загружаю \(name.isEmpty ? remote.lastPathComponent : name)…", de: "\(name.isEmpty ? remote.lastPathComponent : name) wird geladen…")])
            if let error = await model.install(remoteURL: remote) {
                model.errorMessage = error
                event(model, ["event": "message", "level": "err", "text": error])
            } else {
                event(model, ["event": "message", "level": "ok",
                              "text": L10n.t("Встановлено у контейнер. Запускайте з «Моїх додатків».", "Installed into the container. Launch it from My Apps.")])
            }
            pushState(model)

        case "catalog":
            let result = await CatalogStore.shared.load()
            var payload: [String: Any] = [
                "event": "catalog",
                "apps": result.apps.map { $0.payload },
                "sources": result.sources.map { ["url": $0.url, "name": $0.name] },
                "errors": result.errors.map { ["url": $0.url, "message": $0.message] },
            ]
            if !model.installed.isEmpty { payload["installed"] = model.installed.map { $0.bundleID } }
            event(model, payload)

        case "addsource":
            if let raw = body["url"] as? String, let url = CatalogStore.normalize(raw) {
                CatalogStore.shared.addSource(url)
                event(model, ["event": "message", "level": "ok", "text": L10n.t("Джерело додано. Оновлюю каталог…", "Source added. Refreshing the catalog…")])
                let result = await CatalogStore.shared.load()
                event(model, ["event": "catalog",
                              "apps": result.apps.map { $0.payload },
                              "sources": result.sources.map { ["url": $0.url, "name": $0.name] },
                              "errors": result.errors.map { ["url": $0.url, "message": $0.message] }])
            }

        case "removesource":
            if let raw = body["url"] as? String {
                CatalogStore.shared.removeSource(raw)
                let result = await CatalogStore.shared.load()
                event(model, ["event": "catalog",
                              "apps": result.apps.map { $0.payload },
                              "sources": result.sources.map { ["url": $0.url, "name": $0.name] },
                              "errors": result.errors.map { ["url": $0.url, "message": $0.message] }])
            }

        case "apkscan":
            let id = (body["id"] as? String) ?? ""
            if let entry = AndroidStore.shared.entries.first(where: { $0.id == id }) {
                _ = AndroidStore.shared.rescan(entry)
                event(model, ["event": "message", "level": "", "text": L10n.t("Перескановано: \(entry.name)", "Scanned again: \(entry.name)", ru: "Пересканировано: \(entry.name)", de: "Gescannt: \(entry.name)")])
            }
            pushState(model)

        case "apkremove":
            let id = (body["id"] as? String) ?? ""
            if let entry = AndroidStore.shared.entries.first(where: { $0.id == id }) {
                AndroidStore.shared.remove(entry)
            }
            pushState(model)

        case "apkattempt":
            let id = (body["id"] as? String) ?? ""
            if let entry = AndroidStore.shared.entries.first(where: { $0.id == id }) {
                AndroidStore.shared.attempt = entry
            }

        case "vpn":
            if !LoopbackVPN.enableFirstAvailable() {
                event(model, ["event": "message", "level": "err",
                              "text": L10n.t("Жодного застосунку тунелю не встановлено (VPN-профіль WireGuard або сумісний).",
                                             "No tunnel app is installed (VPN-профіль WireGuard або сумісний).")])
            }
            LoopbackVPN.probe { result in
                Task { @MainActor in
                    model.setVPN(result)
                    self.event(model, ["event": "vpn", "status": model.vpnStatus, "detail": model.vpnDetail])
                }
            }
            pushState(model)

        case "vpnstatus":
            LoopbackVPN.probe { result in
                Task { @MainActor in
                    model.setVPN(result)
                    self.event(model, ["event": "vpn", "status": model.vpnStatus, "detail": model.vpnDetail])
                }
            }

        case "connect":
            guard let raw = body["url"] as? String else { return }
            model.serverMode = "checking"
            self.event(model, ["serverMode": "checking"])
            web?.connect(to: raw, model: model)

        case "offline":
            web?.loadOffline()
            model.serverMode = "offline"
            pushState(model)

        case "browse":
            if let raw = body["url"] as? String, let url = URL(string: raw) {
                web?.load(url.absoluteString)
            }

        case "game", "opengame":
            // A game tile from the page opens the full-screen game browser, not an in-page navigation.
            guard let raw = body["url"] as? String, let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            model.gameBrowser = GameBrowserRequest(url: url)

        case "copy":
            if let text = body["text"] as? String {
                UIPasteboard.general.string = text
                event(model, ["event": "message", "level": "ok", "text": L10n.t("Скопійовано", "Copied"), "ms": 1400])
            }

        case "terminal":
            let command = (body["cmd"] as? String) ?? ""
            let target = (body["target"] as? String) ?? "local"
            let base = (body["url"] as? String) ?? model.serverURL
            let lines: [SideBotTerminal.Line]
            if target == "remote" {
                lines = await SideBotTerminal.runRemote(base: base, command: command)
            } else {
                lines = await SideBotTerminal.runLocal(command: command, model: model)
            }
            event(model, ["event": "terminal",
                          "cmd": command,
                          "target": target,
                          "lines": lines.map { ["text": $0.text, "kind": $0.kind] }])
            // `idroid` with a saved address is the one local command that also navigates.
            if target == "local", ["idroid", "linux"].contains(command.trimmingCharacters(in: .whitespaces).lowercased()),
               !model.idroidURL.isEmpty {
                web?.load(model.idroidURL)
            }

        case "setidroidurl":
            if let raw = body["url"] as? String { model.setIDroidURL(raw) }
            pushState(model)

        case "openapp":
            guard let raw = body["scheme"] as? String, let url = URL(string: raw) else { return }
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            } else {
                let name = url.scheme ?? raw
                event(model, ["event": "message", "level": "err",
                              "text": L10n.t("\(name) не встановлено. Поставте застосунок з App Store або в контейнер SideBot.", "\(name) is not installed. Get it from the App Store or into the SideBot container.", ru: "\(name) не установлен. Поставьте приложение из App Store или в контейнер SideBot.", de: "\(name) ist nicht festgelegt. Stellen Sie die App aus dem App Store oder in einem SideBot-Container bereit.")])
            }

        case "exportcloudinit":
            let files = (body["files"] as? [[String: Any]]) ?? []
            let directory = RuntimePaths.documents.appendingPathComponent("Exports", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var urls: [URL] = []
            for file in files {
                guard let name = file["name"] as? String, let content = file["content"] as? String else { continue }
                let safeName = name.replacingOccurrences(of: "/", with: "-")
                let url = directory.appendingPathComponent(safeName)
                if (try? Data(content.utf8).write(to: url)) != nil { urls.append(url) }
            }
            if urls.isEmpty {
                event(model, ["event": "message", "level": "err", "text": L10n.t("Нічого не згенеровано.", "Nothing to export.")])
            } else {
                SideBotShare.present(items: urls)
                event(model, ["event": "message", "level": "ok",
                              "text": L10n.t("Готово: cloud-init і setup-idroid.sh у Share Sheet (можна зберегти у Файли).",
                                             "Done: cloud-init and setup-idroid.sh in the Share Sheet (save them to Files).")])
            }

        case "terminalcheck":
            let base = (body["url"] as? String) ?? model.serverURL
            let status = await SideBotTerminal.checkRemote(base: base)
            event(model, ["event": "terminalRemote",
                          "url": base,
                          "alive": status.alive,
                          "terminal": status.terminal,
                          "detail": status.detail])

        case "terminalopen":
            let base = (body["url"] as? String) ?? model.serverURL
            let status = await SideBotTerminal.checkRemote(base: base)
            if status.terminal, let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/terminal") {
                web?.load(url.absoluteString)
            } else {
                event(model, ["event": "message", "level": "err",
                              "text": L10n.t("На \(base) немає /terminal. Локальні команди працюють тут, у SideBot.", "\(base) has no /terminal. Local commands still run here in SideBot.", ru: "На \(base) нет /terminal. Локальные команды работают здесь, в SideBot.", de: "Auf \(base) gibt es kein /terminal. Hier bei SideBot arbeiten lokale Teams.")])
            }

        case "open":
            let tab = SideBotTab(rawValue: (body["tab"] as? String)?.lowercased() ?? "sidebot") ?? .sidebot
            model.open(tab: tab)

        default:
            return
        }
        model.updateLiveActivity()
    }

    // MARK: Pushing state

    @MainActor
    func pushState(_ model: SideBotModel) {
        let json = model.bridgeStateJSON()
        web?.webView.evaluateJavaScript("window.sidebotReceive(\(json));")
    }

    @MainActor
    func event(_ model: SideBotModel, _ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        web?.webView.evaluateJavaScript("window.sidebotReceive(\(json));")
    }

    /// JS sends booleans, but a page may send 1/0 too.
    private static func boolValue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return ["1", "true", "on", "yes"].contains(text.lowercased()) }
        return false
    }
}

enum SideBotBridgeScript {
    /// Installed at document start so the page can talk to the host before it renders.
    static let source = """
    (function () {
      if (window.sidebot) { return; }
      var callbacks = [];
      window.sidebot = {
        version: 1,
        state: null,
        post: function (action, payload) {
          var message = Object.assign({ action: action }, payload || {});
          try { window.webkit.messageHandlers.sidebot.postMessage(message); } catch (e) {}
        },
        onState: function (callback) { if (typeof callback === 'function') { callbacks.push(callback); } },
        refresh: function () { this.post('state'); },
        keepAlive: function (mode) { this.post('keepAlive', { mode: mode }); },
        audio: function (on) { this.post('audio', { on: !!on }); },
        location: function (on) { this.post('location', { on: !!on }); },
        launch: function (guest, jit) { this.post('launch', { guest: guest, jit: !!jit }); },
        install: function (url) { this.post('install', { url: url }); },
        refreshAll: function () { this.post('refreshAll'); },
        openTab: function (tab) { this.post('open', { tab: tab }); }
      };
      window.sidebotReceive = function (state) {
        window.sidebot.state = state;
        for (var i = 0; i < callbacks.length; i++) {
          try { callbacks[i](state); } catch (e) {}
        }
        try { window.dispatchEvent(new CustomEvent('sidebot-state', { detail: state })); } catch (e) {}
      };
    })();
    """
}

extension SideBotModel {
    /// The state pushed into the page (and used by `window.sidebot.onState`).
    func bridgeStateJSON() -> String {
        let apps: [[String: Any]] = installed.map { app in
            [
                "bundle": app.bundleID,
                "name": app.displayName,
                "version": app.version,
                "build": app.build,
                "icon": GuestIconCache.iconDataURL(for: app) ?? "",
            ]
        }
        let android: [[String: Any]] = AndroidStore.shared.entries.map { entry in
            [
                "id": entry.id,
                "name": entry.name,
                "verdict": SideBotAndroidText.clean(entry.report?.verdict ?? ""),
                "summary": SideBotAndroidText.clean(entry.report?.summary ?? ""),
                "abis": entry.report?.abis ?? [],
            ]
        }
        let certificate: [String: Any] = [
            "configured": CertificateStore.shared.isConfigured,
            "team": certificate?.teamID ?? "",
            "days": certificate?.daysRemaining ?? -1,
            "subject": certificate?.subject ?? "",
        ]
        let sources: [[String: Any]] = CatalogStore.shared.sources.map { ["url": $0.url, "name": $0.name] }
        let payload: [String: Any] = [
            "kind": "state",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1",
            "serverURL": serverURL,
            "serverMode": serverMode,
            "serverAlive": serverMode == "server",
            "certificateDays": certificateDays,
            "keepAlive": keeper.mode.rawValue,
            "audio": keeper.audioRunning,
            "location": keeper.locationRunning,
            "apps": apps,
            "android": android,
            "pairing": pairingFiles,
            "sources": sources,
            "cert": certificate,
            "vpn": vpnStatus,
            "vpnDetail": vpnDetail,
            "guest": guestStatus.text,
            "busyText": busy ? statusLine : "",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }
}

/// Guest icons are encoded once per bundle build: a bridge state push must stay cheap.
enum GuestIconCache {
    private static var cache: [String: String] = [:]

    static func iconDataURL(for app: GuestApp) -> String? {
        let key = "\(app.bundleID)|\(app.version)|\(app.build)"
        if let cached = cache[key] { return cached.isEmpty ? nil : cached }
        guard let image = app.icon else { cache[key] = ""; return nil }
        let side: CGFloat = 96
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let scaled = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        guard let data = scaled.jpegData(compressionQuality: 0.8) else { cache[key] = ""; return nil }
        let url = "data:image/jpeg;base64,\(data.base64EncodedString())"
        cache[key] = url
        return url
    }
}
