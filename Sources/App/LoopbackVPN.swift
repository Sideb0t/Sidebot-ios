import SwiftUI
import UIKit

/// One-tap Loopback VPN: hands the tunnel app a deep link, then comes straight back to SideBot.
///
/// The tunnel app owns the tunnel; this only asks it to turn the loopback endpoint (`10.7.0.1`) on. The first app
/// that accepts the link wins, so the order matters: a purpose-built LocalDevVPN first, then WireGuard, then Clash Mi.
enum LoopbackVPN {
    struct Target: Identifiable {
        let id: String
        let scheme: String
        let title: String
        let storeHint: String
    }

    static let targets: [Target] = [
        Target(id: "localdevvpn",
               scheme: "localdevvpn://enable?scheme=sidebot",
               title: L10n.t("VPN 10.7.0.1", "VPN 10.7.0.1"),
               storeHint: L10n.t("тунель 10.7.0.1", "tunnel 10.7.0.1")),
        Target(id: "wireguard",
               scheme: "wireguard://",
               title: "WireGuard",
               storeHint: L10n.t("увімкніть тунель 10.7.0.1 у застосунку", "turn the 10.7.0.1 tunnel on in the app")),
        Target(id: "clashmi",
               scheme: "clashmi://",
               title: "Clash Mi",
               storeHint: L10n.t("профіль з 10.7.0.1", "a profile with 10.7.0.1")),
        Target(id: "sing-box",
               scheme: "sing-box://",
               title: "sing-box MT",
               storeHint: L10n.t("профіль з 10.7.0.1", "a profile with 10.7.0.1")),
    ]

    /// TCP ports a running 10.7.0.1 tunnel answers on, in the order StikDebug-style tools try them:
    /// lockdownd, SSH, a SOCKS proxy, then plain HTTP.
    static let probePorts: [UInt16] = [62078, 22, 1080, 8080]

    /// What a tunnel check found.
    enum ProbeResult: Equatable {
        case unknown
        case up(port: UInt16)
        case down(String?)
    }

    /// Whether `10.7.0.1` accepts a connection right now — the same question StikDebug's TunnelManager asks
    /// before it starts talking to the device. Runs off the main thread; `completion` comes back on it.
    static func probe(completion: @escaping (ProbeResult) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            for port in probePorts {
                if connectTest(host: "10.7.0.1", port: port, timeout: 0.6) {
                    DispatchQueue.main.async { completion(.up(port: port)) }
                    return
                }
            }
            DispatchQueue.main.async { completion(.down(nil)) }
        }
    }

    /// Opens the first tunnel app that answers, in `targets` order. Returns false when none of them is installed.
    @discardableResult
    static func enableFirstAvailable(completion: ((String?) -> Void)? = nil) -> Bool {
        guard let target = targets.first(where: { target in
            guard let url = URL(string: target.scheme) else { return false }
            return UIApplication.shared.canOpenURL(url)
        }), let url = URL(string: target.scheme) else {
            completion?(nil)
            return false
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            completion?(opened ? target.title : nil)
        }
        return true
    }

    /// Whether any of the tunnel apps is installed at all.
    static var anyInstalled: Bool {
        targets.contains { target in
            guard let url = URL(string: target.scheme) else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
    }

    /// Whether the loopback tunnel answers on the RPPairing port — the address SideBot's own sideloader dials
    /// first when LocalDevVPN (or WireGuard) is up. Blocking: call it off the main thread.
    static func sideloaderReachable(port: UInt16 = 49152, timeout: TimeInterval = 0.6) -> Bool {
        connectTest(host: "10.7.0.1", port: port, timeout: timeout)
    }

    private static func connectTest(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let info = result else { return false }
        defer { freeaddrinfo(result) }

        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let started = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if started == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, Int32(timeout * 1000))
        guard ready > 0 else { return false }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return false }
        return soError == 0
    }
}

/// The chip shown above the web view and in Settings.
struct LoopbackVPNButton: View {
    var compact = false
    @State private var probe: LoopbackVPN.ProbeResult = .unknown
    @State private var checking = false

    private var tint: Color {
        switch probe {
        case .up: return Theme.accent
        case .down: return .orange
        case .unknown: return .secondary
        }
    }

    private var detail: String {
        switch probe {
        case .up(let port): return "10.7.0.1:\(port)"
        case .down: return "10.7.0.1 —"
        case .unknown: return L10n.t("перевірити", "check")
        }
    }

    var body: some View {
        Button {
            if !LoopbackVPN.enableFirstAvailable() {
                refresh()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: probe == .unknown ? "network.badge.shield.half.filled" : (isUp ? "checkmark.shield.fill" : "exclamationmark.shield"))
                    .font(.caption)
                if !compact {
                    Text(L10n.t("Loopback VPN", "Loopback VPN")).font(.caption.weight(.semibold))
                }
                Text(detail).font(.caption2.monospaced())
                    .foregroundStyle(tint.opacity(0.85))
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(tint.opacity(0.14)))
            .overlay(Capsule().stroke(tint.opacity(0.35)))
            .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Coming back from the tunnel app: ask 10.7.0.1 again.
            refresh(after: 0.6)
        }
    }

    private var isUp: Bool {
        if case .up = probe { return true }
        return false
    }

    private func refresh(after delay: TimeInterval = 0) {
        guard !checking else { return }
        checking = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            LoopbackVPN.probe { result in
                probe = result
                checking = false
            }
        }
    }
}
