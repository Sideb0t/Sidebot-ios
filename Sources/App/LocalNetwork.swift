import Foundation
import Network
import SwiftUI

/// LocalDev without a VPN: mDNS/Bonjour discovery on the local link plus the addresses this device holds.
///
/// `NSBonjourServices` in Info.plist declares the service types, so `NWBrowser` may browse them; the device's own
/// `en0` IPv4 is read with `getifaddrs`, and loopback is probed directly. Nothing here opens a tunnel — that is the
/// point: pairing and control use the same Wi-Fi the phone is already on.
@MainActor
final class LocalNetworkDiscovery: ObservableObject {
    static let shared = LocalNetworkDiscovery()

    struct Peer: Identifiable {
        let id: String
        let name: String
        let type: String
        let endpoint: String
    }

    @Published private(set) var peers: [Peer] = []
    @Published private(set) var addresses: [String] = []
    @Published private(set) var browsing = false

    /// The service types the broker looks for, matching `NSBonjourServices` in Info.plist.
    static let serviceTypes = ["_apple-mobdev2._tcp",
                               "_remotepairing._tcp",
                               "_remotepairing-pairable-host._tcp",
                               "_http._tcp",
                               "_utm_server._tcp",
                               "_ssh._tcp",
                               "_sftp-ssh._tcp",
                               "_rfb._tcp"]

    private var browsers: [NWBrowser] = []

    private init() {
        refreshInterfaces()
    }

    func refreshInterfaces() {
        addresses = LocalNetworkDiscovery.interfaceAddresses()
    }

    /// This phone's own Wi-Fi address with the default RPPairing port, en0 first, for the cases where mDNS says
    /// nothing (a network that filters multicast) and the listener sits on its usual port.
    nonisolated static func ownWiFiEndpoints() -> [String] {
        interfaceAddresses().compactMap { entry in
            let parts = entry.components(separatedBy: " · ")
            guard parts.count == 2, parts[1].contains(".") else { return nil }
            return "\(parts[1]):49152"
        }
    }

    func interfaceSummary() -> [String] {
        refreshInterfaces()
        if addresses.isEmpty { return ["мережа: немає адрес (Wi-Fi вимкнено?)"] }
        return addresses.map { "мережа: \($0)" }
    }

    func startBrowsing() {
        guard !browsing else { return }
        browsing = true
        peers = []
        for type in LocalNetworkDiscovery.serviceTypes {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: parameters)
            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    if case .failed = state { self?.browsing = false }
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor in
                    guard let self else { return }
                    let found = results.map { result -> Peer in
                        var name = "?"
                        if case let .service(serviceName, _, _, _) = result.endpoint { name = serviceName }
                        return Peer(id: "\(type)|\(name)",
                                    name: name,
                                    type: type,
                                    endpoint: String(describing: result.endpoint))
                    }
                    var merged = self.peers.filter { peer in found.contains(where: { $0.id == peer.id }) == false }
                    merged.append(contentsOf: found)
                    self.peers = merged.sorted { $0.name < $1.name }
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stopBrowsing() {
        browsers.forEach { $0.cancel() }
        browsers = []
        browsing = false
    }

    /// The device's own IPv4 addresses (and IPv6 ones with a link scope), `en0` first.
    /// Readable from any thread: it only asks the kernel, so background discovery can use it too.
    nonisolated static func interfaceAddresses() -> [String] {
        var results: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return results }
        defer { freeifaddrs(pointer) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr else { continue }
            let family = address.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = family == UInt8(AF_INET6)
                ? socklen_t(MemoryLayout<sockaddr_in6>.size)
                : socklen_t(MemoryLayout<sockaddr_in>.size)
            if getnameinfo(address, size, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                let isLinkLocal = value.hasPrefix("fe80")
                if !isLinkLocal {
                    results.append("\(name) · \(value)")
                }
            }
        }
        return results
    }
}

struct LocalNetworkScreen: View {
    @ObservedObject private var discovery = LocalNetworkDiscovery.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @Environment(\.dismiss) private var dismiss
    @State private var probeResult: String?
    @State private var sideloaderResult: String?
    @State private var sideloaderBusy = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(discovery.addresses, id: \.self) { address in
                        Label(address, systemImage: "wifi")
                            .font(.footnote.monospaced())
                    }
                    if discovery.addresses.isEmpty {
                        Text(L10n.t("Wi-Fi не дає адрес — увімкніть його, і LocalDev побачить пристрій у мережі.",
                                    "Wi-Fi is not giving an address — turn it on and LocalDev sees the device on the link."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(L10n.t("Адреси пристрою", "Device addresses"))
                }

                Section {
                    if discovery.peers.isEmpty {
                        Text(discovery.browsing
                             ? L10n.t("Шукаю… (mDNS, 4 типи сервісів)", "Searching… (mDNS, 4 service types)")
                             : L10n.t("Не запущено", "Not started"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(discovery.peers) { peer in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.name).font(.footnote.weight(.medium))
                            Text("\(peer.type) · \(peer.endpoint)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button {
                        if discovery.browsing {
                            discovery.stopBrowsing()
                        } else {
                            discovery.startBrowsing()
                        }
                    } label: {
                        Label(discovery.browsing ? L10n.t("Зупинити пошук", "Stop browsing")
                                                 : L10n.t("Шукати в локальній мережі", "Browse the local network"),
                              systemImage: discovery.browsing ? "stop.circle" : "dot.radiowaves.left.and.right")
                    }
                } header: {
                    Text("mDNS / Bonjour")
                } footer: {
                    Text(L10n.t("_apple-mobdev2._tcp, _remotepairing._tcp, _remotepairing-pairable-host._tcp, _http._tcp — ті самі типи, що в Info.plist. Без VPN.",
                                "_apple-mobdev2._tcp, _remotepairing._tcp, _remotepairing-pairable-host._tcp, _http._tcp — the same types as in Info.plist. No VPN."))
                }

                Section {
                    Button {
                        Task {
                            let started = Date()
                            let local = await ServerProbe.check("http://127.0.0.1:\(kernarium.botPort)", timeout: 1.5)
                            let ms = Int(Date().timeIntervalSince(started) * 1000)
                            probeResult = local
                                ? "127.0.0.1:\(kernarium.botPort) · ✓ \(ms) мс"
                                : "127.0.0.1:\(kernarium.botPort) · ✗ (бот не запущений?)"
                        }
                    } label: {
                        Label(L10n.t("Перевірити локальний бот", "Probe the local bot"), systemImage: "waveform.path.ecg")
                    }
                    if let probeResult {
                        Text(probeResult)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Loopback")
                }

                // The in-process sideloader, tried without a VPN: pair-verify with the pairing record, the
                // RemotePairing tunnel, RSD and lockdownd, on every address SideloaderEndpoints knows.
                Section {
                    Button {
                        sideloaderBusy = true
                        sideloaderResult = nil
                        Task {
                            if SideloaderEndpoints.needsRefresh { _ = await SideloaderEndpoints.refresh() }
                            let outcome = await Task.detached(priority: .userInitiated) { () -> String in
                                switch SideloaderClient.checkFirst() {
                                case .success(let found):
                                    let identity = found.identity
                                    return "\(found.endpoint) · ✓ \(identity.name), iOS \(identity.ios) · \(identity.model) · \(identity.udid)"
                                case .failure(let failure):
                                    return "✗ \(failure.message)"
                                }
                            }.value
                            sideloaderResult = outcome
                            sideloaderBusy = false
                        }
                    } label: {
                        Label(sideloaderBusy
                              ? L10n.t("Перевіряю…", "Checking…")
                              : L10n.t("Перевірити підключення (LocalDevVPN)", "Check the connection (LocalDevVPN)"),
                              systemImage: "bolt.horizontal.circle")
                    }
                    .disabled(sideloaderBusy || !SideloaderClient.isReal)
                    if let sideloaderResult {
                        Text(sideloaderResult)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("sideloader")
                } footer: {
                    Text(SideloaderClient.isReal
                         ? L10n.t("Rust idevice у застосунку: адреса з _remotepairing._tcp, 10.7.0.1:49152 — коли ввімкнено VPN, далі власна адреса Wi-Fi і loopback.",
                                  "Rust idevice inside the app: the _remotepairing._tcp address, 10.7.0.1:49152 while the VPN is on, then this phone's Wi-Fi address and loopback.")
                         : L10n.t("У цій збірці лише заглушка sideloader.", "This build carries only the sideloader stub."))
                }
            }
            .navigationTitle(L10n.t("Локальна мережа", "Local network"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .onAppear { discovery.refreshInterfaces() }
            .onDisappear { discovery.stopBrowsing() }
        }
    }
}
