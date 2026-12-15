import CoreMotion
import Foundation
import GameController
import SwiftUI
import UIKit
import WebKit

/// What a game browser needs beyond a web view: a real Bluetooth controller, the gyroscope as a mouse,
/// a pinned screen orientation, and a mode that keeps the game and drops the ads around it.
///
/// Everything is injected into the page as ordinary DOM events, the same way the on-screen gamepad works:
/// a controller button becomes the key the page already listens for, and the gyroscope becomes `mousemove`.

// MARK: - JavaScript

enum GameInputJS {
    /// One key down/up, sent to the focused element, the body and the window — whichever the page listens on.
    static func key(_ code: String, key: String, down: Bool) -> String {
        """
        (function(){
          var e = new KeyboardEvent('\(down ? "keydown" : "keyup")',
            {code:'\(code)', key:'\(key)', bubbles:true, cancelable:true});
          try{ (document.activeElement||document.body).dispatchEvent(e); }catch(err){}
          try{ document.body.dispatchEvent(e); }catch(err){}
          try{ window.dispatchEvent(e); }catch(err){}
        })();
        """
    }

    /// A pointer the page sees as a mouse: the position starts in the middle of the screen and moves by `dx,dy`.
    static let gyroSetup = """
    (function(){
      if(window.__sbGyro) return;
      window.__sbGyro = {x: innerWidth/2, y: innerHeight/2};
      window.__sbGyroMove = function(dx, dy){
        var g = window.__sbGyro;
        g.x = Math.max(0, Math.min(innerWidth,  g.x + dx));
        g.y = Math.max(0, Math.min(innerHeight, g.y + dy));
        var target = document.elementFromPoint(g.x, g.y) || document.body;
        var opts = {clientX:g.x, clientY:g.y, movementX:dx, movementY:dy,
                    bubbles:true, cancelable:true, view:window, pointerType:'mouse'};
        try{ target.dispatchEvent(new MouseEvent('mousemove', opts)); }catch(e){}
        try{ target.dispatchEvent(new PointerEvent('pointermove',
              Object.assign({pointerId:1, isPrimary:true}, opts))); }catch(e){}
      };
    })();
    """

    static func gyro(dx: Double, dy: Double) -> String {
        "try{ if(window.__sbGyroMove) window.__sbGyroMove(\(String(format: "%.2f", dx)), \(String(format: "%.2f", dy))); }catch(e){}"
    }

    /// «Тільки гра»: the biggest canvas/iframe takes the screen and everything around it is hidden.
    static let focusGame = """
    (function(){
      var best = null, area = 0;
      [].slice.call(document.querySelectorAll('canvas, iframe')).forEach(function(el){
        var r = el.getBoundingClientRect();
        var a = r.width * r.height;
        if (a > area) { area = a; best = el; }
      });
      if (!best || area < 10000) return;
      [].slice.call(document.body.children).forEach(function(node){
        if (node === best) return;
        var tag = node.tagName;
        if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'LINK') return;
        node.style.setProperty('display', 'none', 'important');
      });
      best.style.setProperty('position', 'fixed', 'important');
      best.style.setProperty('inset', '0', 'important');
      best.style.setProperty('width', '100vw', 'important');
      best.style.setProperty('height', '100vh', 'important');
      best.style.setProperty('z-index', '2147483000', 'important');
      try{ best.focus(); }catch(e){}
    })();
    """

    /// Puts the page back after «тільки гра» is switched off: a reload is the honest way, and the browser does it.
    static let restorePage = "try{ location.reload(); }catch(e){}"
}

// MARK: - Screen orientation

enum GameOrientation: String, CaseIterable, Identifiable {
    case auto
    case portrait
    case landscape

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return L10n.t("Як у застосунку", "Follow the app", ru: "Как в приложении", de: "Wie die App")
        case .portrait: return L10n.t("Портрет", "Portrait", ru: "Портрет", de: "Hochformat")
        case .landscape: return L10n.t("Ландшафт", "Landscape", ru: "Ландшафт", de: "Querformat")
        }
    }

    var mask: UIInterfaceOrientationMask {
        switch self {
        case .auto: return .allButUpsideDown
        case .portrait: return .portrait
        case .landscape: return .landscape
        }
    }
}

@MainActor
enum GameOrientationLock {
    /// Asks the active scene to rotate. The app declares all three orientations in Info.plist, so the request is
    /// allowed; a scene that refuses simply stays as it is.
    static func apply(_ orientation: GameOrientation) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: {
            $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
        }) ?? scenes.first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation.mask)) { _ in }
    }
}

// MARK: - Ad filter

enum GameAdFilter {
    private static let identifier = "sidebot-game-noads"

    /// Common ad and pop-under hosts are blocked, and the usual ad boxes are hidden by CSS. Both are ordinary
    /// content-blocker rules — nothing about the page's own scripts is changed.
    private static let rules = """
    [
      {"trigger":{"url-filter":".*","if-domain":[
        "*doubleclick.net","*googlesyndication.com","*adservice.google.com","*adsterra.com",
        "*propellerads.com","*popads.net","*onclickads.net","*popcash.net","*hilltopads.net",
        "*exoclick.com","*juicyads.com","*trafficjunky.net"]},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":
        ".adsbygoogle,.ad-slot,.adsbox,.advert,.advertisement,.ad-container,[id^=\\"ad-\\"],[id^=\\"ads-\\"],[class^=\\"ad-\\"],[class*=\\" ad-\\"],iframe[src*=\\"ads\\"],iframe[id*=\\"ad\\"],.popup-ad,.overlay-ad,.interstitial"
      }}
    ]
    """

    private static var cached: WKContentRuleList?

    /// Compiles once per process; `WKContentRuleListStore` keeps the result on disk for the next launch.
    static func ruleList() async -> WKContentRuleList? {
        if let cached { return cached }
        return await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                                                                    encodedContentRuleList: rules) { list, error in
                if let error {
                    NSLog("[SideBot] game ad filter not compiled: %@", error.localizedDescription)
                }
                cached = list
                continuation.resume(returning: list)
            }
        }
    }
}

// MARK: - Controller and gyroscope

/// Holds the connected Bluetooth controller and the gyroscope, and forwards both into the page of the game browser.
@MainActor
final class GameInputHub: ObservableObject {
    static let shared = GameInputHub()

    @Published private(set) var controllerName: String?
    @Published private(set) var gyroscopeOn = false

    /// The browser that receives the injected events; set while the game browser is on screen.
    weak var web: GameWebController?

    private let motion = CMMotionManager()
    private var observers: [NSObjectProtocol] = []
    private var listening = false
    private var lastYaw = 0.0
    private var lastPitch = 0.0

    private init() {}

    // MARK: Controller

    func startController() {
        guard !listening else { return }
        listening = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            Task { @MainActor in self?.attach(controller) }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            Task { @MainActor in
                guard let self, self.controllerName == controller.vendorName else { return }
                self.controllerName = nil
            }
        })
        if let controller = GCController.controllers().first {
            attach(controller)
        }
    }

    func stopController() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        listening = false
        controllerName = nil
        for controller in GCController.controllers() {
            controller.extendedGamepad?.valueChangedHandler = nil
            controller.microGamepad?.valueChangedHandler = nil
        }
    }

    private func attach(_ controller: GCController) {
        controllerName = controller.vendorName ?? L10n.t("Контролер", "Controller", ru: "Контроллер", de: "Controller")
        if let extended = controller.extendedGamepad {
            extended.valueChangedHandler = { [weak self] pad, element in
                let name = element.localizedName ?? ""
                Task { @MainActor in self?.handleExtended(pad, element: name) }
            }
            return
        }
        if let micro = controller.microGamepad {
            micro.valueChangedHandler = { [weak self] pad, element in
                let name = element.localizedName ?? ""
                Task { @MainActor in self?.handleMicro(pad, element: name) }
            }
        }
    }

    private func handleExtended(_ pad: GCExtendedGamepad, element: String) {
        let pressed = { (button: GCControllerButtonInput) in button.isPressed }
        switch element {
        case "A Button", "Button A": send(code: "Space", key: " ", pressed(pad.buttonA))
        case "B Button", "Button B": send(code: "ShiftLeft", key: "Shift", pressed(pad.buttonB))
        case "X Button", "Button X": send(code: "KeyE", key: "e", pressed(pad.buttonX))
        case "Y Button", "Button Y": send(code: "KeyR", key: "r", pressed(pad.buttonY))
        case "Left Shoulder": send(code: "KeyQ", key: "q", pressed(pad.leftShoulder))
        case "Right Shoulder": send(code: "KeyF", key: "f", pressed(pad.rightShoulder))
        default: break
        }
        stick(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
        if element.contains("D-pad") || element.contains("Directional") || element.contains("DPad") {
            send(code: "ArrowLeft", key: "ArrowLeft", pad.dpad.left.isPressed)
            send(code: "ArrowRight", key: "ArrowRight", pad.dpad.right.isPressed)
            send(code: "ArrowUp", key: "ArrowUp", pad.dpad.up.isPressed)
            send(code: "ArrowDown", key: "ArrowDown", pad.dpad.down.isPressed)
        }
    }

    private func handleMicro(_ pad: GCMicroGamepad, element: String) {
        switch element {
        case "A Button", "Button A": send(code: "Space", key: " ", pad.buttonA.isPressed)
        case "X Button", "Button X": send(code: "ShiftLeft", key: "Shift", pad.buttonX.isPressed)
        default: break
        }
        stick(pad.dpad.xAxis.value, pad.dpad.yAxis.value)
    }

    /// The left stick and the d-pad both move as arrow keys, with a dead zone so a resting stick sends nothing.
    private func stick(_ x: Float, _ y: Float) {
        let dead: Float = 0.35
        send(code: "ArrowLeft", key: "ArrowLeft", x < -dead)
        send(code: "ArrowRight", key: "ArrowRight", x > dead)
        send(code: "ArrowUp", key: "ArrowUp", y > dead)
        send(code: "ArrowDown", key: "ArrowDown", y < -dead)
    }

    private func send(code: String, key: String, _ down: Bool) {
        web?.run(GameInputJS.key(code, key: key, down: down))
    }

    // MARK: Gyroscope

    func toggleGyroscope() {
        gyroscopeOn ? stopGyroscope() : startGyroscope()
    }

    func startGyroscope() {
        guard motion.isDeviceMotionAvailable else { return }
        gyroscopeOn = true
        lastYaw = 0
        lastPitch = 0
        web?.run(GameInputJS.gyroSetup)
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            Task { @MainActor in
                // Rotation rate is degrees per second: 60 Hz of yaw becomes horizontal pointer movement.
                let yaw = data.rotationRate.z
                let pitch = data.rotationRate.x
                let dx = (yaw - self.lastYaw) * 1.8
                let dy = (pitch - self.lastPitch) * 1.8
                self.lastYaw = yaw
                self.lastPitch = pitch
                guard abs(dx) > 0.2 || abs(dy) > 0.2 else { return }
                self.web?.run(GameInputJS.gyro(dx: dx, dy: dy))
            }
        }
    }

    func stopGyroscope() {
        guard gyroscopeOn else { return }
        gyroscopeOn = false
        motion.stopDeviceMotionUpdates()
    }
}
