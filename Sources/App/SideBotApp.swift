import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SideBotApp: App {
    @UIApplicationDelegateAdaptor(SideBotAppDelegate.self) private var appDelegate
    @StateObject private var model = SideBotModel.shared
    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Nothing that talks to a system service belongs here: this runs before UIApplicationMain, where
        // UNUserNotificationCenter, AVAudioSession, CLLocationManager, NWBrowser and ActivityKit are not yet
        // usable and take the process down. SideBotModel.shared is only built (stored defaults, no services);
        // the local backend, the MCP endpoint and every registration happen in
        // application(_:didFinishLaunchingWithOptions:) — still before the first view, so the web tab never
        // sees a listener that is still starting.
    }

    var body: some Scene {
        WindowGroup {
            SideBotRootView()
                .id(language.revision)
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in
                    model.handle(url: url)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.didBecomeActive() }
                }
        }
    }
}

/// The launch order the crash report demanded: the app finishes launching first, then the services come up.
@MainActor
final class SideBotAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        SideBotModel.shared.startAfterLaunch()
        return true
    }
}

enum Theme {
    static let accent = Color(red: 0.24, green: 0.86, blue: 1.00)
    static let background = Color(red: 0.035, green: 0.045, blue: 0.075)
    static let card = Color(red: 0.06, green: 0.085, blue: 0.13)
    static let stroke = Color.white.opacity(0.08)
}
