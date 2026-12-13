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
               title: "LocalDevVPN",
               storeHint: L10n.t("тунель 10.7.0.1", "tunnel 10.7.0.1")),
        Target(id: "wireguard",
               scheme: "wireguard://",
               title: "WireGuard",
               storeHint: L10n.t("увімкніть тунель 10.7.0.1 у застосунку", "turn the 10.7.0.1 tunnel on in the app")),
        Target(id: "clashmi",
               scheme: "clashmi://",
               title: "Clash Mi",
               storeHint: L10n.t("профіль з 10.7.0.1", "a profile with 10.7.0.1")),
    ]

    @discardableResult
    static func enableFirstAvailable(completion: ((String?) -> Void)? = nil) -> Bool {
        let candidates = targets.filter { target in
            guard let url = URL(string: target.scheme) else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
        guard let target = candidates.first, let url = URL(string: target.scheme) else {
            completion?(nil)
            return false
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            completion?(opened ? target.title : nil)
        }
        return true
    }

    static var anyInstalled: Bool {
        targets.contains { target in
            guard let url = URL(string: target.scheme) else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
    }
}

/// The chip shown above the web view and in Settings.
struct LoopbackVPNButton: View {
    var compact = false

    var body: some View {
        Button {
            LoopbackVPN.enableFirstAvailable()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.caption)
                if !compact {
                    Text(L10n.t("Loopback VPN", "Loopback VPN")).font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Theme.accent.opacity(0.16)))
            .overlay(Capsule().stroke(Theme.accent.opacity(0.35)))
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
    }
}
