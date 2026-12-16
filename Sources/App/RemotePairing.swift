import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI
import UIKit
import ZIPFoundation

/// Another iPhone SideBot can drive: one found on the local link over Bonjour, one learned through the P2P
/// transport, or one typed in by hand.
struct RemoteDevice: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case bonjour
        case tailcat
        case manual

        var title: String {
            switch self {
            case .bonjour: return L10n.t("локальна мережа", "local network")
            case .tailcat: return "tailcat P2P"
            case .manual: return L10n.t("вручну", "manual")
            }
        }
    }

    var id: String { "\(kind.rawValue)|\(name)|\(host)" }
    var name: String
    var host: String
    var kind: Kind
    var address: String { host.contains("://") ? host : "http://\(host)" }
}

/// Who this SideBot is pointed at for Side by Side and the Автоклікер's Пульт, and where the candidates come from.
///
/// Discovery has two real inputs and one honest gap:
/// * **Bonjour** — `LocalNetworkDiscovery` browses `_http._tcp` and the device services on the same Wi-Fi.
/// * **tailcat P2P** — a peer reaches this device over the private transport; the peers the transport announces are
///   listed here. The transport itself (`slopus/tailcat-swift`) is a separate Swift package; when it is not linked
///   into the build, `tailcatStatus` says so and only manual peers are offered.
/// * **Manual** — an address typed in, which always works when the two devices can reach each other.
@MainActor
final class RemotePairingStore: ObservableObject {
    static let shared = RemotePairingStore()

    @Published private(set) var bonjourPeers: [RemoteDevice] = []
    @Published private(set) var tailcatPeers: [RemoteDevice] = []
    @Published var manualPeers: [RemoteDevice] = []
    @Published var current: RemoteDevice?
    @Published var tailcat = TailcatConfig.load() {
        didSet { tailcat.save() }
    }

    private init() {}

    var allDevices: [RemoteDevice] {
        var seen: Set<String> = []
        var result: [RemoteDevice] = []
        for device in bonjourPeers + tailcatPeers + manualPeers where !seen.contains(device.id) {
            seen.insert(device.id)
            result.append(device)
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var tailcatStatus: String {
        TailcatConfig.engineStatus
    }

    /// True when a second iPhone is selected, which changes what Side by Side and Пульт show.
    var isRemote: Bool { current != nil }

    func refreshFromDiscovery() {
        bonjourPeers = LocalNetworkDiscovery.shared.peers
            .filter { $0.type.contains("_http") || $0.type.contains("_rfb") || $0.type.contains("_utm") }
            .map { peer in
                RemoteDevice(name: peer.name, host: endpointHost(peer.endpoint), kind: .bonjour)
            }
    }

    private func endpointHost(_ endpoint: String) -> String {
        // NWBrowser renders an endpoint as `host:port`; keep whatever is printable and let the address stay as is.
        if let range = endpoint.range(of: "host: ") {
            return String(endpoint[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ")]"))
        }
        return endpoint
    }

    func addManual(name: String, host: String) {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if !value.contains("://") { value = "http://\(value)" }
        let device = RemoteDevice(name: name.isEmpty ? value : name, host: value, kind: .manual)
        manualPeers.append(device)
        saveManual()
    }

    func remove(_ device: RemoteDevice) {
        manualPeers.removeAll { $0.id == device.id }
        saveManual()
        if current?.id == device.id { current = nil }
    }

    func connect(_ device: RemoteDevice) {
        current = device
        UserDefaults.standard.set(device.id, forKey: "sidebot.remote.current")
        SideBotModel.shared.statusLine = L10n.t("Підключено до \(device.name)", "Connected to \(device.name)", ru: "Подключен к \(device.name)", de: "Verbunden mit \(device.name)")
    }

    func disconnect() {
        current = nil
        UserDefaults.standard.removeObject(forKey: "sidebot.remote.current")
    }

    /// The control page of the selected device, when there is one.
    func controlURL(page: String = "sidebot.html") -> String? {
        guard let current else { return nil }
        return "\(current.address)/\(page)"
    }

    var snapshot: [String: Any] {
        ["manual": manualPeers.map { ["name": $0.name, "host": $0.host] },
         "current": current?.name ?? "",
         "tailcat": ["relay": tailcat.relay, "exitNode": tailcat.exitNode, "allowed": tailcat.allowed]]
    }

    private func saveManual() {
        let raw = manualPeers.map { ["name": $0.name, "host": $0.host] }
        UserDefaults.standard.set(raw, forKey: "sidebot.remote.manual")
    }

    func loadManual() {
        let raw = (UserDefaults.standard.array(forKey: "sidebot.remote.manual") as? [[String: String]]) ?? []
        manualPeers = raw.compactMap { entry in
            guard let host = entry["host"] else { return nil }
            return RemoteDevice(name: entry["name"] ?? host, host: host, kind: .manual)
        }
    }
}

/// The tailcat transport's settings: the relay to fall back on, the exit node a ROM's proxy can point at, and the
/// keys allowed to reach this device.
///
/// The transport itself is `slopus/tailcat-swift` (P2P WireGuard with a DERP fallback, no VPN profile and no
/// account). This build carries the configuration, the `sidebot://tailcat?…` route and the QR handshake; the
/// package is not linked, so `engineStatus` reports that instead of implying a tunnel is up.
struct TailcatConfig: Codable, Equatable {
    var relay: String
    var exitNode: String
    var allowed: [String]
    var enabled: Bool

    static let defaults = TailcatConfig(relay: "derp.sidebot.local:443", exitNode: "", allowed: [], enabled: false)

    static func load() -> TailcatConfig {
        guard let data = UserDefaults.standard.data(forKey: "sidebot.tailcat"),
              let config = try? JSONDecoder().decode(TailcatConfig.self, from: data) else { return .defaults }
        return config
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "sidebot.tailcat")
        }
    }

    /// What can be said about the transport in this build.
    static var engineStatus: String {
        if TailcatEngine.isLinked {
            return L10n.t("tailcat-swift підключено: P2P WireGuard з DERP-фолбеком",
                          "tailcat-swift is linked: P2P WireGuard with a DERP fallback")
        }
        return L10n.t("tailcat-swift не підключений у цій збірці: налаштування, QR і маршрут sidebot://tailcat зберігаються, тунель не піднімається",
                      "tailcat-swift is not linked in this build: the settings, the QR and the sidebot://tailcat route are stored, the tunnel does not come up")
    }

    /// `sidebot://tailcat?relay=…&exit=…&allow=key1,key2&on=1`
    static func from(url: URL) -> TailcatConfig? {
        guard url.scheme?.lowercased() == "sidebot",
              (url.host ?? "").lowercased() == "tailcat" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value?.removingPercentEncoding
        }
        var config = TailcatConfig.load()
        if let relay = value("relay"), !relay.isEmpty { config.relay = relay }
        if let exit = value("exit") ?? value("exitnode") { config.exitNode = exit }
        if let allow = value("allow") {
            config.allowed = allow.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if let on = value("on") { config.enabled = on == "1" || on.lowercased() == "true" }
        return config
    }

    var shareURL: String {
        var components = URLComponents()
        components.scheme = "sidebot"
        components.host = "tailcat"
        components.queryItems = [
            URLQueryItem(name: "relay", value: relay),
            URLQueryItem(name: "exit", value: exitNode),
            URLQueryItem(name: "allow", value: allowed.joined(separator: ",")),
            URLQueryItem(name: "on", value: enabled ? "1" : "0"),
        ]
        return components.string ?? "sidebot://tailcat"
    }
}

/// Looks for a linked tailcat transport. A linked build exposes `sb_tailcat_start`; without it nothing pretends
/// the tunnel exists.
enum TailcatEngine {
    private static var handle: UnsafeMutableRawPointer?

    static var isLinked: Bool {
        if handle != nil { return true }
        for name in ["TailcatKit", "Tailcat", "TailcatFFI"] {
            if let found = dlopen("\(name).framework/\(name)", RTLD_LAZY | RTLD_NOLOAD) {
                handle = found
                return true
            }
        }
        if let found = dlopen("TailcatKit.framework/TailcatKit", RTLD_LAZY) {
            handle = found
            return true
        }
        return false
    }
}

/// A QR code for the tailcat handshake or any other `sidebot://` route, drawn with CoreImage.
enum QRCode {
    static func image(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Pick another iPhone to drive: the devices discovered on the local link, the P2P peers, and a manual address.
struct RemoteDevicePicker: View {
    let onSelect: (RemoteDevice) -> Void
    @ObservedObject private var store = RemotePairingStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var showAdd = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.allDevices) { device in
                        Button {
                            store.connect(device)
                            onSelect(device)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: device.kind == .bonjour ? "wifi" : (device.kind == .tailcat ? "point.3.connected.trianglepath.dotted" : "link"))
                                    .foregroundStyle(Theme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name).font(.system(size: 14, weight: .semibold))
                                    Text("\(device.kind.title) · \(device.host)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if store.current?.id == device.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            if device.kind == .manual {
                                Button(role: .destructive) { store.remove(device) } label: {
                                    Label(L10n.t("Прибрати", "Remove"), systemImage: "trash")
                                }
                            }
                        }
                    }
                    if store.allDevices.isEmpty {
                        Text(L10n.t("Пристроїв не знайдено. Увімкніть пошук у LocalDev або додайте адресу вручну.",
                                    "No devices found. Start browsing in LocalDev or add an address by hand."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(L10n.t("Інший iPhone", "Another iPhone"))
                } footer: {
                    Text(store.tailcatStatus)
                }

                Section {
                    Button {
                        store.refreshFromDiscovery()
                    } label: {
                        Label(L10n.t("Шукати в локальній мережі", "Browse the local network"),
                              systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button {
                        showAdd = true
                    } label: {
                        Label(L10n.t("Додати адресу вручну", "Add an address by hand"), systemImage: "plus")
                    }
                    if store.current != nil {
                        Button(role: .destructive) {
                            store.disconnect()
                            dismiss()
                        } label: {
                            Label(L10n.t("Від'єднатися", "Disconnect"), systemImage: "xmark.circle")
                        }
                    }
                }

                Section {
                    HStack {
                        Text("tailcat").font(.system(size: 12, weight: .semibold, design: .monospaced))
                        Spacer()
                        Text(store.tailcat.relay).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                    if let qr = QRCode.image(for: store.tailcat.shareURL) {
                        VStack(spacing: 8) {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(height: 160)
                            Text(store.tailcat.shareURL)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }
                } header: {
                    Text(L10n.t("P2P (tailcat)", "P2P (tailcat)"))
                }
            }
            .navigationTitle(L10n.t("Пристрої", "Devices"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .alert(L10n.t("Адреса пристрою", "The device address"), isPresented: $showAdd) {
                TextField(L10n.t("Назва", "Name"), text: $name)
                TextField("http://192.168.1.10:8080", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(L10n.t("Додати", "Add")) { store.addManual(name: name, host: host) }
                Button(L10n.t("Скасувати", "Cancel"), role: .cancel) {}
            }
            .onAppear {
                store.loadManual()
                store.refreshFromDiscovery()
            }
        }
    }
}

/// The chip Side by Side and Пульт show in their strip: who is being driven, or a one-tap way to pick.
struct RemoteDeviceChip: View {
    @ObservedObject private var store = RemotePairingStore.shared
    @State private var showPicker = false
    var onChange: ((RemoteDevice?) -> Void)?

    var body: some View {
        Button {
            showPicker = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: store.isRemote ? "iphone.gen3.badge.wifi" : "iphone.gen3")
                    .font(.system(size: 10, weight: .semibold))
                Text(store.current?.name ?? L10n.t("Інший iPhone", "Another iPhone"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(store.isRemote ? Theme.accent.opacity(0.2) : Color.white.opacity(0.07)))
            .overlay(Capsule().stroke(store.isRemote ? Theme.accent.opacity(0.5) : Color.white.opacity(0.10)))
            .foregroundStyle(store.isRemote ? Theme.accent : Color.white.opacity(0.7))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showPicker) {
            RemoteDevicePicker { device in
                onChange?(device)
            }
            .presentationDetents([.medium, .large])
        }
    }
}

/// Re-signs the app's own installation so a 7-day signature can be renewed from inside SideBot.
///
/// Signing the bundle that is currently running would invalidate the running process, so the honest route is the
/// the sideloader's own self-refresh uses: take `SideBot.ipa` (the sideloader leaves it in `Documents/`), sign its bundle with
/// the imported certificate and hand the result to the installer. Without that .ipa the app says so instead of
/// pretending the signature was renewed.
enum SelfRefresh {
    @MainActor static func run() async -> String? {
        guard CertificateStore.shared.isConfigured else {
            return GuestLibraryError.noCertificate.errorDescription
        }
        let fm = FileManager.default
        let source = RuntimePaths.documents.appendingPathComponent("SideBot.ipa")
        guard fm.fileExists(atPath: source.path) else {
            return L10n.t("Self-refresh потребує SideBot.ipa у Documents (його кладе sideloader). Файлу немає — перепідпишіть SideBot у застосунку.",
                          "Self-refresh needs SideBot.ipa in Documents (the sideloader puts it there). The file is missing — re-sign SideBot in the app instead.")
        }
        let work = RuntimePaths.imports.appendingPathComponent("self-refresh-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.unzipItem(at: source, to: work)
        } catch {
            return error.localizedDescription
        }
        let payload = work.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard let app = apps.first else {
            return L10n.t("У SideBot.ipa немає Payload/.app.", "SideBot.ipa carries no Payload/.app.")
        }
        if let error = await GuestLibrary.shared.sign(path: app.path, force: true) {
            return error
        }
        let output = RuntimePaths.documents
            .appendingPathComponent("SelfRefresh", isDirectory: true)
            .appendingPathComponent("SideBot-refreshed.ipa")
        try? fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try? fm.removeItem(at: output)
            // `Payload/` is kept as the parent folder, which is exactly what an .ipa needs.
            try fm.zipItem(at: payload.deletingLastPathComponent(), to: output,
                           shouldKeepParent: true, compressionMethod: .deflate)
        } catch {
            return error.localizedDescription
        }
        SideBotShare.present(items: [output])
        return nil
    }
}
