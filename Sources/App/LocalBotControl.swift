import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The one-tap local server control the brief asks for: start it, restart it, and see the state it is in.
/// Used in Settings and at the top of the Linux tab, so the same button is in both places.
struct LocalBotControl: View {
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var mcp = MCPServer.shared
    @State private var copied = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                    Text(kernarium.localStatusText)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("HTTP")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button {
                        kernarium.restartLocal()
                    } label: {
                        Label(kernarium.botRunning ? L10n.t("Перезапустити локалку", "Restart the local server")
                                                   : L10n.t("Запустити локалку", "Start the local server"),
                              systemImage: kernarium.botRunning ? "arrow.clockwise" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 11).fill(Theme.accent.opacity(0.18)))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIPasteboard.general.string = "http://127.0.0.1:\(kernarium.botPort)/sidebot.html"
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 40, height: 36)
                            .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(0.08)))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    Image(systemName: mcp.running ? "point.3.connected.trianglepath.dotted" : "point.3.filled.connected.trianglepath.dotted")
                        .font(.system(size: 12))
                        .foregroundStyle(mcp.running ? Theme.accent : .secondary)
                    Text(mcp.statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("", isOn: $mcp.enabled)
                        .labelsHidden()
                        .scaleEffect(0.8)
                }
                Text(L10n.t("MCP: агент підключається до http://127.0.0.1:8787/mcp — керування тим самим, що роблять вкладки.",
                            "MCP: an agent connects to http://127.0.0.1:8787/mcp and drives what the tabs drive."))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusColor: Color {
        if kernarium.botRunning && kernarium.localReady { return .green }
        if kernarium.botRunning { return .orange }
        return .red
    }
}

/// The apps installed on the iPhone — what «Мої додатки» shows — with where the list comes from and the one-tap
/// import of a list the sideloader pushed.
struct DeviceAppsView: View {
    @ObservedObject private var store = DeviceAppsStore.shared
    @State private var showImporter = false

    var body: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "iphone")
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.apps.isEmpty ? L10n.t("Список порожній", "The list is empty") : store.sourceLabel)
                        .font(.system(size: 13, weight: .semibold))
                    Text(InstallationProxy.status)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    store.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }

            ForEach(store.apps) { app in
                HStack(spacing: 10) {
                    Group {
                        if let icon = store.icon(for: app.bundleID) {
                            Image(uiImage: icon).resizable().scaledToFill()
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.15))
                                Image(systemName: "app.dashed").foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Text(app.bundleID).font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if let expires = app.expiresAt {
                        Text("\(max(0, Calendar.current.dateComponents([.day], from: Date(), to: expires).day ?? 0))\(L10n.t("д", "d"))")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Button {
                showImporter = true
            } label: {
                Label(L10n.t("Імпорт apps.json від sideloader", "Import the sideloader's apps.json"),
                      systemImage: "square.and.arrow.down")
            }
            if !store.apps.isEmpty {
                Button(role: .destructive) {
                    store.save([])
                } label: {
                    Label(L10n.t("Очистити кеш списку", "Clear the cached list"), systemImage: "trash")
                }
            }
        } header: {
            Text(L10n.t("Додатки на iPhone", "Apps on the iPhone"))
        } footer: {
            Text(L10n.t("Це список додатків, встановлених на сам iPhone. Гостьові додатки Контейнера тут не з'являються — вони живуть лише у вкладці «Контейнер». Список береться з InstallationProxy, коли в збірці є клієнт парування, інакше — з кешу, який sideloader кладе в Documents/DeviceApps/apps.json.",
                        "This is the list of apps installed on the iPhone itself. The container's guest apps never appear here — they live in the Контейнер tab only. The list comes from InstallationProxy when the build carries a pairing client, otherwise from the cache the sideloader writes to Documents/DeviceApps/apps.json."))
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType(filenameExtension: "json") ?? .data, .data]) { result in
            if case .success(let url) = result {
                _ = store.ingest(url: url)
            }
        }
    }
}

/// The tweaks a `.deb` or a bare `.dylib` left in `Documents/Tweaks`, with the loader's state.
struct TweaksView: View {
    @State private var showImporter = false
    @State private var installed: [TweaksInstaller.Installed] = []
    @State private var message: String?
    @State private var busy = false
    @State private var loaded = false

    var body: some View {
        Section {
            Button {
                showImporter = true
            } label: {
                Label(L10n.t("Імпорт .deb або .dylib", "Import a .deb or a .dylib"),
                      systemImage: "shippingbox.and.arrow.backward")
            }
            .disabled(busy)
            ForEach(installed) { tweak in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tweak.package).font(.system(size: 13, weight: .medium))
                    Text("\(tweak.folder) · \(tweak.dylibs.count) .dylib")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if installed.isEmpty {
                Text(L10n.t("Твіків ще немає.", "No tweaks yet."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if let message {
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.accent)
            }
        } header: {
            Text(L10n.t("Твіки", "Tweaks"))
        } footer: {
            Text(TweaksInstaller.loaderAvailable
                 ? L10n.t("TweakLoader.dylib є у Documents/Tweaks — рушій інжектить його в гостьові додатки.",
                          "TweakLoader.dylib is in Documents/Tweaks — the runtime injects it into guest apps.")
                 : L10n.t(".deb розпаковується повністю, але TweakLoader.dylib у цій збірці немає, тож інжекція не вмикається: файли лежать готові.",
                          "A .deb is unpacked completely, but this build carries no TweakLoader.dylib, so injection stays off: the files are extracted and ready."))
        }
        .fileImporter(isPresented: $showImporter,
                      // A tweak is either the package or the bare library out of it: both end up in the same folder.
                      allowedContentTypes: [UTType(filenameExtension: "deb") ?? .data,
                                            UTType(filenameExtension: "dylib") ?? .data,
                                            .data]) { result in
            guard case .success(let url) = result else { return }
            message = nil
            busy = true
            // The unpack reads the whole package and writes every file: never on the main actor, where it froze the
            // Settings list while it ran (#52559).
            Task {
                let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                    do { return .success(try TweaksInstaller.install(picked: url, for: nil)) }
                    catch { return .failure(error) }
                }.value
                busy = false
                switch outcome {
                case .success(let folder):
                    message = L10n.t("Розпаковано у \(folder.lastPathComponent)", "Unpacked into \(folder.lastPathComponent)", ru: "Распаковано в \(folder.lastPathComponent)", de: "Ausgepackt in \(folder.lastPathComponent)")
                case .failure(let error):
                    message = error.localizedDescription
                }
                await reloadTweaks()
            }
        }
        .task {
            await reloadTweaks()
        }
    }

    /// Lists the tweak folders off the main actor, once per opening of Settings: the walk reads a manifest per
    /// package, and doing it in `onAppear` while the list scrolls was the other half of the stutter (#52559).
    private func reloadTweaks() async {
        let items = await Task.detached(priority: .utility) { TweaksInstaller.installed() }.value
        installed = items
        loaded = true
    }
}
