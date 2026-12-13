import Foundation
import WebKit

/// The JS bridge: `window.webkit.messageHandlers.sidebot` accepts `{action, …}` messages from the page
/// (sidebot.html and friends), and the host answers by calling `window.sidebotReceive(state)`.
///
/// Actions: `state`, `keepAlive {mode}`, `audio {on}`, `location {on}`, `launch {guest, jit}`,
/// `install {url}`, `refreshAll`, `open {tab}`.
final class SideBotWebBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "sidebot"
    weak var model: SideBotModel?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName, let body = message.body as? [String: Any] else { return }
        let action = (body["action"] as? String)?.lowercased() ?? ""
        Task { @MainActor in
            guard let model = self.model else { return }
            switch action {
            case "state", "status":
                break
            case "keepalive", "keep-alive":
                let mode = KeepAliveMode(rawValue: (body["mode"] as? String)?.lowercased() ?? "off") ?? .off
                model.setKeepAlive(mode)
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
            case "launch":
                let guest = (body["guest"] as? String) ?? (body["bundle"] as? String) ?? ""
                let jit = (body["jit"] as? Bool) ?? false
                model.selectedTab = .container
                if let error = await model.launch(argument: guest, jit: jit) {
                    model.errorMessage = error
                }
            case "install":
                if let raw = body["url"] as? String, let remote = URL(string: raw) {
                    model.selectedTab = .container
                    if let error = await model.install(remoteURL: remote) {
                        model.errorMessage = error
                    }
                }
            case "refreshall", "refresh-all":
                await model.refreshAll()
            case "open":
                let tab = SideBotTab(rawValue: (body["tab"] as? String)?.lowercased() ?? "sidebot") ?? .sidebot
                model.selectedTab = tab
            default:
                return
            }
            model.updateLiveActivity()
        }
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
        let payload: [String: Any] = [
            "certificateDays": certificateDays,
            "keepAlive": keeper.mode.rawValue,
            "audio": keeper.audioRunning,
            "location": keeper.locationRunning,
            "apps": installed.count,
            "serverURL": serverURL,
            "guest": guestStatus.text,
            "certificate": CertificateStore.shared.isConfigured,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }
}
