import AVFoundation
import CoreLocation
import Foundation
import UIKit

/// Keeps SideBot alive in the background the two ways iOS allows without a debugger:
/// a silent looping audio track (`.playback`, zero volume) and continuous location updates.
/// Both are opt-in in Settings and scriptable through Shortcuts / `sidebot://keep-alive`.
final class BackgroundKeeper: NSObject, ObservableObject {
    static let shared = BackgroundKeeper()

    private static let defaultsKey = "keepAliveMode"

    @Published private(set) var mode: KeepAliveMode = .off
    @Published private(set) var audioRunning = false
    @Published private(set) var locationRunning = false
    @Published private(set) var lastMessage: String?

    private var player: AVAudioPlayer?
    private var manager: CLLocationManager?

    private override init() {
        super.init()
        mode = KeepAliveMode(rawValue: UserDefaults.standard.string(forKey: Self.defaultsKey) ?? "") ?? .off
        observeAudioSession()
    }

    var isEnabled: Bool { mode != .off }

    /// Called once at launch so the chosen modes survive a restart.
    func restore() {
        apply(mode)
    }

    func setMode(_ newMode: KeepAliveMode) {
        UserDefaults.standard.set(newMode.rawValue, forKey: Self.defaultsKey)
        apply(newMode)
    }

    func apply(_ newMode: KeepAliveMode) {
        mode = newMode
        setAudio(newMode.wantsAudio)
        setLocation(newMode.wantsLocation)
    }

    // MARK: Silent audio

    private func setAudio(_ on: Bool) {
        guard on != audioRunning else { return }
        if on {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
                guard let url = Bundle.main.url(forResource: "silence", withExtension: "wav") else {
                    lastMessage = L10n.t("Немає silence.wav у бандлі.", "silence.wav is missing from the bundle.")
                    return
                }
                let audio = try AVAudioPlayer(contentsOf: url)
                audio.numberOfLoops = -1
                audio.volume = 0
                audio.prepareToPlay()
                audio.play()
                player = audio
                audioRunning = true
                lastMessage = L10n.t("Аудіо-луп працює.", "Audio loop is running.")
            } catch {
                audioRunning = false
                lastMessage = error.localizedDescription
            }
        } else {
            player?.stop()
            player = nil
            audioRunning = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: Surviving what iOS does to a silent session

    /// A call, Siri, a CarPlay handover or a media-services reset stops the loop, and a stopped loop is the same as
    /// no keep-alive: the process is suspended and the bot goes quiet. Both notifications are watched for as long as
    /// the app runs, and the loop is rebuilt whenever the mode asks for audio.
    private func observeAudioSession() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(audioInterrupted(_:)),
                           name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(audioServicesReset(_:)),
                           name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    @objc private func audioInterrupted(_ note: Notification) {
        let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
        guard AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        // An interruption that ended without `.shouldResume` was the system telling us to stay quiet — a call
        // still running, for instance. Only take the session back when iOS allows it.
        let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mode.wantsAudio else { return }
            if options & AVAudioSession.InterruptionOptions.shouldResume.rawValue == 0 {
                self.lastMessage = L10n.t("Тихе аудіо зупинило переривання — фон не тримається.",
                                         "An interruption stopped the silent audio — the background is not held.",
                                         ru: "Тихий звук остановило прерывание — фон не удерживается.",
                                         de: "Eine Unterbrechung hat das stille Audio gestoppt — der Hintergrund wird nicht gehalten.")
                return
            }
            self.restartAudio()
        }
    }

    @objc private func audioServicesReset(_ note: Notification) {
        // Every audio object is gone: the player, the session, the old loop. Whatever the interruption said, the
        // mode is what matters, so a wanted loop is rebuilt from scratch.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mode.wantsAudio else { return }
            self.restartAudio()
        }
    }

    /// Drops the old player and starts the loop again, without touching the saved mode.
    private func restartAudio() {
        player?.stop()
        player = nil
        audioRunning = false
        setAudio(true)
        if audioRunning {
            lastMessage = L10n.t("Аудіо-луп відновлено після переривання.",
                                "The audio loop was restored after an interruption.",
                                ru: "Аудио-цикл восстановлен после прерывания.",
                                de: "Die Audioschleife wurde nach der Unterbrechung wiederhergestellt.")
        }
    }

    // MARK: Location

    private func setLocation(_ on: Bool) {
        guard on != locationRunning else { return }
        if on {
            let location = manager ?? CLLocationManager()
            location.delegate = self
            location.desiredAccuracy = kCLLocationAccuracyHundredMeters
            location.distanceFilter = 25
            location.activityType = .other
            location.pausesLocationUpdatesAutomatically = false
            location.allowsBackgroundLocationUpdates = true
            location.showsBackgroundLocationIndicator = false
            location.requestAlwaysAuthorization()
            location.startUpdatingLocation()
            location.startMonitoringSignificantLocationChanges()
            manager = location
            locationRunning = true
            lastMessage = L10n.t("Локація тримає фон.", "Location keep-alive is on.")
        } else {
            manager?.stopUpdatingLocation()
            manager?.stopMonitoringSignificantLocationChanges()
            locationRunning = false
        }
    }
}

extension BackgroundKeeper: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            lastMessage = L10n.t("Доступ до локації вимкнено в Налаштуваннях iOS.",
                                 "Location access is off in iOS Settings.")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Receiving updates is the point: it keeps the process scheduled in the background.
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        lastMessage = error.localizedDescription
    }
}

/// A run that has to outlive the screen: signing and installing a big `.ipa` takes minutes, and iOS suspends an app
/// that left the foreground unless it is holding a background task.
///
/// The nesting is the point. The same install is entered three times over — the download, the unpacking, the
/// signature, the upload — and each of those may hand over to the next; one iOS task is shared by all of them and
/// ended by the last one out, so no step can end the allowance the next one still needs. The release closure is
/// idempotent: a caller that falls out of two `defer`s releases once.
enum BackgroundRun {
    private static let lock = NSLock()
    private static var depth = 0
    private static var identifier: UIBackgroundTaskIdentifier = .invalid

    /// Takes (or shares) the background allowance. Call the answer when the work is over — a `defer` is the place.
    static func hold(_ name: String = "sidebot.install") -> () -> Void {
        lock.lock()
        depth += 1
        let first = depth == 1
        lock.unlock()
        if first { onMain { begin(name) } }
        var released = false
        return {
            lock.lock()
            if released {
                lock.unlock()
                return
            }
            released = true
            depth = max(0, depth - 1)
            let last = depth == 0
            lock.unlock()
            if last { onMain { end() } }
        }
    }

    /// Whether a task is held right now — what the interface shows, and what a test can read.
    static var isHolding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return identifier != .invalid
    }

    private static func begin(_ name: String) {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            // Out of time. Ending it here is what keeps the app alive: the alternative is being killed with the
            // allowance still held, and the install state never written.
            onMain { end() }
        }
    }

    private static func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    private static func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.async(execute: body)
        }
    }
}
