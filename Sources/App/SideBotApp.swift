import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SideBotApp: App {
    @StateObject private var model = SideBotModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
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
    static let accent = Color(red: 0.28, green: 0.92, blue: 0.55)
    static let background = Color(red: 0.04, green: 0.05, blue: 0.06)
    static let card = Color(red: 0.09, green: 0.10, blue: 0.12)
    static let stroke = Color.white.opacity(0.08)
}

struct RootView: View {
    @EnvironmentObject private var model: SideBotModel
    @ObservedObject private var android = AndroidStore.shared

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
        // A file picker the embedded UI asked for (ipa / p12 / pairing / apk).
        .fileImporter(isPresented: Binding(get: { model.picker != nil },
                                          set: { if !$0 { model.cancelPicker() } }),
                      allowedContentTypes: allowedTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { model.handlePickedFile(url) } else { model.cancelPicker() }
            case .failure(let error):
                model.cancelPicker()
                if (error as NSError).code != NSUserCancelledError {
                    model.errorMessage = error.localizedDescription
                }
            }
        }
        // Any tab can launch a guest: the full-screen host lives at the root, not inside the container tab.
        .fullScreenCover(item: $model.launchedApp) { app in
            GuestScreen(app: app, jit: model.launchedWithJIT)
                .environmentObject(model)
        }
        .fullScreenCover(item: $android.attempt) { entry in
            AndroidAttemptView(entry: entry)
        }
        .alert(L10n.t("Помилка", "Error"),
               isPresented: Binding(get: { model.errorMessage != nil },
                                    set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var allowedTypes: [UTType] {
        switch model.picker {
        case .ipa:
            return [UTType(filenameExtension: "ipa") ?? .data, .data]
        case .p12:
            return [UTType(filenameExtension: "p12") ?? .data, .data]
        case .pairing:
            return [UTType(filenameExtension: "mobiledevicepairing") ?? .data, .data]
        case .apk:
            return [UTType(filenameExtension: "apk") ?? .data, .data]
        case .none:
            return [.data]
        }
    }
}
