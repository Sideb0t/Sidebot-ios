import SwiftUI

@main
struct SideBotApp: App {
    @StateObject private var model = SideBotModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in
                    model.handle(url: url)
                }
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.28, green: 0.92, blue: 0.55)
    static let background = Color(red: 0.04, green: 0.05, blue: 0.06)
    static let card = Color(red: 0.09, green: 0.10, blue: 0.12)
    static let stroke = Color.white.opacity(0.08)
}

struct RootView: View {
    @EnvironmentObject private var model: SideBotModel

    var body: some View {
        TabView(selection: $model.selectedTab) {
            WebTab()
                .tabItem { Label("SideBot", systemImage: "shippingbox.fill") }
                .tag(SideBotTab.sidebot)

            ContainerTab()
                .tabItem { Label(L10n.t("Контейнер", "Container"), systemImage: "square.stack.3d.up.fill") }
                .tag(SideBotTab.container)

            AndroidTab()
                .tabItem { Label("Android", systemImage: "cube.transparent.fill") }
                .tag(SideBotTab.android)

            SettingsTab()
                .tabItem { Label(L10n.t("Налаштування", "Settings"), systemImage: "slider.horizontal.3") }
                .tag(SideBotTab.settings)
        }
        .background(Theme.background.ignoresSafeArea())
    }
}
