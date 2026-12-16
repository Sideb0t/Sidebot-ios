import Foundation
import Network

/// Where this iPhone's RPPairing listener can be reached without a VPN, and in what order to try.
///
/// The port is not a constant: `_remotepairing._tcp` on the local link advertises the listener that answers
/// pair-verify, and its port changes between runs. Bonjour hands over a service, never the `host:port` the C
/// surface takes, so every browsed service is resolved through one short `NWConnection`: once it is `.ready`,
/// `currentPath?.remoteEndpoint` is the address the phone actually answers on.
///
/// With LocalDevVPN (or WireGuard) the phone is at `10.7.0.1:49152` and needs no discovery at all, so that
/// address stays first while the tunnel answers. `127.0.0.1:49152` and `[::ffff:127.0.0.1]:49152` are last: they
/// refuse instantly when nothing is there, which keeps a "nothing is reachable" answer quick instead of waiting
/// out a connect timeout on an address that is routed nowhere.
///
/// Everything here is thread-safe: the store reads `candidates()` on the main thread, discovery refreshes it in
/// the background while it browses.
enum SideloaderEndpoints {
    /// `host:port` of services seen on the local link, the RPPairing listener first.
    static private(set) var discovered: [String] = []
    /// Whether `10.7.0.1:49152` accepts a connection right now.
    static private(set) var loopbackUp = false
    static private(set) var lastRefresh: Date?
    static private(set) var lastError: String?

    /// How long a resolved answer is used before the local link is browsed again.
    static let maxAge: TimeInterval = 20

    private static let lock = NSLock()
    private static var refreshing = false

    /// Every place to try, most likely first, without duplicates.
    ///
    /// The phone answers pair-verify on its Wi-Fi address long before it answers on `fe80::` link-local IPv6, and a
    /// link-local address cannot even be dialled without the interface zone, which `host:port` does not carry: so
    /// IPv4 (or a resolved name) comes first, global IPv6 after it, and link-local last.
    static func candidates() -> [String] {
        lock.lock()
        let found = dialOrder(discovered)
        let vpn = loopbackUp
        lock.unlock()

        var list: [String] = []
        if vpn { list.append("10.7.0.1:49152") }
        list.append(contentsOf: found)
        list.append(contentsOf: LocalNetworkDiscovery.ownWiFiEndpoints())
        list.append("127.0.0.1:49152")
        list.append("[::ffff:127.0.0.1]:49152")
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// `host:port` in the order worth dialling: IPv4 literals and names, then global IPv6, then `fe80::`.
    static func dialOrder(_ endpoints: [String]) -> [String] {
        endpoints.enumerated()
            .sorted { lhs, rhs in
                let left = priority(of: lhs.element)
                let right = priority(of: rhs.element)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// 0 for an address that needs no zone (IPv4 or a host name), 1 for IPv6, 2 for link-local/multicast IPv6.
    static func priority(of endpoint: String) -> Int {
        let host = hostPart(of: endpoint)
        if host.contains(".") { return 0 }
        if host.hasPrefix("fe80") || host.hasPrefix("ff") { return 2 }
        return 1
    }

    /// The address inside `[v6]:port` or before the port in `v4:port`, lowercased.
    static func hostPart(of endpoint: String) -> String {
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<close]).lowercased()
        }
        if let colon = endpoint.lastIndex(of: ":") {
            return String(endpoint[endpoint.startIndex..<colon]).lowercased()
        }
        return endpoint.lowercased()
    }

    /// One line for the diagnostics: how many Bonjour answers there are and whether the loopback tunnel is up.
    static func summaryLine() -> String {
        lock.lock()
        let count = discovered.count
        let vpn = loopbackUp
        lock.unlock()
        let bonjour = count == 0
            ? L10n.t("Bonjour: нічого не знайдено", "Bonjour: nothing found")
            : L10n.t("Bonjour: \(count) адрес(и)", "Bonjour: \(count) address(es)")
        let tunnel = vpn ? L10n.t("10.7.0.1:49152 відповідає", "10.7.0.1:49152 answers")
                         : L10n.t("10.7.0.1:49152 не відповідає", "10.7.0.1:49152 does not answer")
        return "\(bonjour) · \(tunnel)"
    }

    /// Whether anything on the list is known to answer a connection — the loopback tunnel or a resolved service.
    /// When nothing is, there is nothing worth dialling, so callers can answer at once instead of timing out.
    static var hasLiveEndpoint: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loopbackUp || !discovered.isEmpty
    }

    static var needsRefresh: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !refreshing else { return false }
        guard let last = lastRefresh else { return true }
        return Date().timeIntervalSince(last) > maxAge
    }

    /// Probes the loopback tunnel and browses the local link, then remembers the answer.
    /// Returns true when it differs from the previous one.
    @discardableResult
    static func refresh(timeout: TimeInterval = 3) async -> Bool {
        lock.lock()
        if refreshing {
            lock.unlock()
            return false
        }
        refreshing = true
        lock.unlock()

        let vpn = await probeLoopback()
        let found = await resolveRemotePairing(timeout: timeout)

        lock.lock()
        let changed = found != discovered || vpn != loopbackUp
        discovered = found
        loopbackUp = vpn
        lastRefresh = Date()
        refreshing = false
        lock.unlock()
        return changed
    }

    /// Whether the loopback tunnel takes a connection on the RPPairing port, asked off the calling thread.
    static func probeLoopback() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: LoopbackVPN.sideloaderReachable())
            }
        }
    }

    /// Browses the service types that carry RemotePairing and returns the `host:port` of each answer.
    static func resolveRemotePairing(timeout: TimeInterval = 3) async -> [String] {
        var found: [String] = []
        for type in ["_remotepairing._tcp", "_apple-mobdev2._tcp"] {
            found.append(contentsOf: await resolveServices(type, timeout: timeout))
        }
        var seen = Set<String>()
        return dialOrder(found.filter { seen.insert($0).inserted })
    }

    /// One Bonjour type, browsed for `timeout` seconds; every service seen is resolved to its address.
    static func resolveServices(_ type: String, timeout: TimeInterval) async -> [String] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            let queue = DispatchQueue(label: "sidebot.bonjour.\(type)")
            let stateLock = NSLock()
            var results: [String] = []
            var finished = false
            var connections: [NWConnection] = []

            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: parameters)

            let finish = {
                stateLock.lock()
                if finished {
                    stateLock.unlock()
                    return
                }
                finished = true
                let answer = results
                stateLock.unlock()
                browser.cancel()
                connections.forEach { $0.cancel() }
                continuation.resume(returning: answer)
            }

            browser.stateUpdateHandler = { state in
                if case let .failed(error) = state {
                    stateLock.lock()
                    lastError = "\(type): \(error)"
                    stateLock.unlock()
                    finish()
                }
            }

            browser.browseResultsChangedHandler = { found, _ in
                for result in found {
                    guard case .service = result.endpoint else { continue }
                    let connection = NWConnection(to: result.endpoint, using: .tcp)
                    stateLock.lock()
                    connections.append(connection)
                    stateLock.unlock()
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
                                stateLock.lock()
                                results.append(SideloaderEndpoints.endpoint(host: host, port: port))
                                stateLock.unlock()
                            }
                            connection.cancel()
                        case .failed, .cancelled:
                            connection.cancel()
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }

            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish() }
        }
    }

    /// `host:port` as the C surface parses it — IPv6 in brackets.
    ///
    /// Bonjour resolves a link-local service to `fe80::…%en0`: the zone is an interface name, and the Rust side
    /// parses the string as a `SocketAddr`, which takes no zone. Dropping it keeps the address well formed; the
    /// link-local answer is dialled last, after every address that needs no zone at all.
    static func endpoint(host: NWEndpoint.Host, port: NWEndpoint.Port) -> String {
        var address = "\(host)"
        if let zone = address.firstIndex(of: "%") { address = String(address[address.startIndex..<zone]) }
        return address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }
}
