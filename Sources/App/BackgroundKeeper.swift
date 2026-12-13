import AVFoundation
import CoreLocation
import Foundation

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
