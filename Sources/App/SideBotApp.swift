import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SideBotApp: App {
    @StateObject private var model = SideBotModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            SideBotRootView()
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

enum Theme {
    static let accent = Color(red: 0.24, green: 0.86, blue: 1.00)
    static let background = Color(red: 0.035, green: 0.045, blue: 0.075)
    static let card = Color(red: 0.06, green: 0.085, blue: 0.13)
    static let stroke = Color.white.opacity(0.08)
}
