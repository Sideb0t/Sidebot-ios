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
    static func candidates() -> [String] {
        lock.lock()
        let found = discovered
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
        return found.filter { seen.insert($0).inserted }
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
    static func endpoint(host: NWEndpoint.Host, port: NWEndpoint.Port) -> String {
        let address = "\(host)"
        return address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }
}
