import Foundation

/// Direct `lockdownd` check without a loopback VPN.
///
/// On iOS 26.4+ the sandbox refuses a connection to `127.0.0.1:62078`, and `lockdownd` only accepts a peer whose
/// source address is a local, non-loopback IPv4 interface. The public `ldprobe` research note describes the
/// transport that satisfies both: a dual-stack IPv6 socket with `IPV6_V6ONLY = 0`, bound to the loopback interface
/// with `IPV6_BOUND_IF` (`lo0`), dialling the IPv4-mapped address `::ffff:<interface IPv4>:62078`. The two wireless
/// setups where a suitable interface exists are Wi-Fi (`en0`) and Personal Hotspot on cellular (`bridge100`).
///
/// This is an original Swift implementation for SideBot of that transport idea. It is strictly read-only: the only
/// message it sends is the unauthenticated `QueryType` request (no pairing record, no state change), and it checks
/// that the answer names `com.apple.mobile.lockdown`.
enum DirectLockdownProbe {
    static let lockdowndPort: UInt16 = 62078
    /// Interfaces whose IPv4 address loops back locally, Wi-Fi first and Personal Hotspot second.
    static let interfaceOrder = ["en0", "bridge100"]
    /// Darwin `netinet6/in6.h` options: `IPV6_V6ONLY` (27) and `IPV6_BOUND_IF` (125). Numeric because the
    /// `IPV6_BOUND_IF` macro is not exported as a Swift name by every SDK version.
    private static let optionV6Only: Int32 = 27
    private static let optionBoundInterface: Int32 = 125

    struct Candidate: Equatable {
        let interface: String
        let ip: String
    }

    enum Reason: String {
        case noInterface = "no_interface"
        case timeout
        case refused
        case socket
        case handshake
        case unexpectedType = "unexpected_type"
    }

    struct Result: Equatable {
        let available: Bool
        let interface: String?
        let ip: String?
        let responseType: String?
        let detail: String
        let reason: Reason?
    }

    /// Active IPv4 addresses on `en0` (Wi-Fi) and `bridge100` (Personal Hotspot), Wi-Fi first.
    static func interfaces() -> [Candidate] {
        var found: [String: String] = [:]
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard interfaceOrder.contains(name), found[name] == nil else { continue }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard getnameinfo(address, size, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if !ip.isEmpty { found[name] = ip }
        }
        return interfaceOrder.compactMap { name in found[name].map { Candidate(interface: name, ip: $0) } }
    }

    /// Blocking probe; run it off the main thread. Tries `en0` and then `bridge100`, each with a tight timeout.
    /// Logs exactly one concise line to `SideBotDiagLog` (interface, address, result — no secrets).
    static func probe(timeout: TimeInterval = 1.2) -> Result {
        let candidates = interfaces()
        guard !candidates.isEmpty else {
            let detail = "no IPv4 on en0 or bridge100"
            SideBotDiagLog.log("direct lockdownd: unavailable — \(detail)")
            return Result(available: false, interface: nil, ip: nil, responseType: nil, detail: detail, reason: .noInterface)
        }
        let milliseconds = Int32(max(120, min(3000, timeout * 1000)))
        var attempts: [String] = []
        var last: Attempt?
        for candidate in candidates {
            let started = Date()
            let outcome = attempt(candidate, milliseconds: milliseconds)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            if outcome.available, let type = outcome.responseType {
                let detail = "\(candidate.interface) \(candidate.ip):\(lockdowndPort) → \(type) (\(elapsed) ms)"
                SideBotDiagLog.log("direct lockdownd: ok \(detail)")
                return Result(available: true, interface: candidate.interface, ip: candidate.ip,
                              responseType: type, detail: detail, reason: nil)
            }
            attempts.append("\(candidate.interface) \(candidate.ip): \(outcome.reason?.rawValue ?? "failed")")
            last = outcome
        }
        let summary = attempts.joined(separator: " · ")
        SideBotDiagLog.log("direct lockdownd: unavailable — \(summary)")
        return Result(available: false,
                      interface: candidates.last?.interface,
                      ip: candidates.last?.ip,
                      responseType: last?.responseType,
                      detail: summary,
                      reason: last?.reason ?? .handshake)
    }

    // MARK: Socket attempt

    private struct Attempt {
        let responseType: String?
        let reason: Reason?
        let detail: String
        var available: Bool { reason == nil && responseType != nil }
    }

    private static func attempt(_ candidate: Candidate, milliseconds: Int32) -> Attempt {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return Attempt(responseType: nil, reason: .socket, detail: "socket(AF_INET6): errno \(errno)")
        }
        defer { close(fd) }

        var noSigpipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))

        // Dual-stack: a v4-mapped destination is accepted on an AF_INET6 socket only when IPV6_V6ONLY is off.
        var v6Only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, optionV6Only, &v6Only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return Attempt(responseType: nil, reason: .socket, detail: "IPV6_V6ONLY: errno \(errno)")
        }

        // Route the socket through lo0: the sandbox's local-port rule keys on the interface, while lockdownd
        // accepts the peer because the source address is still the interface's own IPv4.
        let loopbackIndex = if_nametoindex("lo0")
        guard loopbackIndex != 0 else {
            return Attempt(responseType: nil, reason: .socket, detail: "if_nametoindex(lo0): errno \(errno)")
        }
        var boundIndex = loopbackIndex
        guard setsockopt(fd, IPPROTO_IPV6, optionBoundInterface, &boundIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return Attempt(responseType: nil, reason: .socket, detail: "IPV6_BOUND_IF: errno \(errno)")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return Attempt(responseType: nil, reason: .socket, detail: "O_NONBLOCK: errno \(errno)")
        }

        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = lockdowndPort.bigEndian
        let mapped = "::ffff:\(candidate.ip)"
        let converted = withUnsafeMutableBytes(of: &address.sin6_addr) { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return inet_pton(AF_INET6, mapped, base)
        }
        guard converted == 1 else {
            return Attempt(responseType: nil, reason: .socket, detail: "inet_pton(\(mapped)) failed")
        }

        let addressLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let started = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, addressLength)
            }
        }
        if started != 0 {
            let code = errno
            guard code == EINPROGRESS else {
                return Attempt(responseType: nil, reason: code == ECONNREFUSED ? .refused : .socket,
                               detail: "connect: errno \(code)")
            }
            guard wait(fd: fd, event: Int16(POLLOUT), milliseconds: milliseconds) != 0 else {
                return Attempt(responseType: nil, reason: .timeout, detail: "connect timeout")
            }
            var socketError: Int32 = 0
            var errorLength = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 else {
                return Attempt(responseType: nil, reason: .socket, detail: "SO_ERROR: errno \(errno)")
            }
            if socketError != 0 {
                return Attempt(responseType: nil, reason: socketError == ECONNREFUSED ? .refused : .socket,
                               detail: "connect: errno \(socketError)")
            }
        }

        guard let frame = queryTypeFrame() else {
            return Attempt(responseType: nil, reason: .handshake, detail: "could not encode QueryType")
        }
        guard sendAll(fd: fd, data: frame, milliseconds: milliseconds) else {
            return Attempt(responseType: nil, reason: .handshake, detail: "QueryType send failed")
        }
        guard let header = receiveExact(fd: fd, count: 4, milliseconds: milliseconds) else {
            return Attempt(responseType: nil, reason: .handshake, detail: "no QueryType answer")
        }
        let size = bigEndianLength(header)
        guard size > 0, size <= 1 << 20 else {
            return Attempt(responseType: nil, reason: .handshake, detail: "bad answer length")
        }
        guard let body = receiveExact(fd: fd, count: Int(size), milliseconds: milliseconds) else {
            return Attempt(responseType: nil, reason: .handshake, detail: "truncated QueryType answer")
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: body, options: [], format: nil),
              let dictionary = plist as? [String: Any] else {
            return Attempt(responseType: nil, reason: .handshake, detail: "unreadable QueryType answer")
        }
        let type = (dictionary["Type"] as? String) ?? ""
        if type == "com.apple.mobile.lockdown" {
            return Attempt(responseType: type, reason: nil, detail: "ok")
        }
        if type.isEmpty {
            return Attempt(responseType: nil, reason: .handshake, detail: "answer has no Type")
        }
        return Attempt(responseType: type, reason: .unexpectedType, detail: "unexpected Type \(type)")
    }

    /// `QueryType` framed as lockdownd expects it: 4-byte big-endian length + XML plist.
    private static func queryTypeFrame() -> Data? {
        let request: [String: Any] = ["Label": "SideBot.ipa", "Request": "QueryType"]
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0) else {
            return nil
        }
        var frame = Data()
        let length = UInt32(plist.count)
        frame.append(UInt8((length >> 24) & 0xff))
        frame.append(UInt8((length >> 16) & 0xff))
        frame.append(UInt8((length >> 8) & 0xff))
        frame.append(UInt8(length & 0xff))
        frame.append(plist)
        return frame
    }

    private static func bigEndianLength(_ data: Data) -> UInt32 {
        let bytes = [UInt8](data)
        guard bytes.count == 4 else { return 0 }
        return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    }

    // MARK: Non-blocking I/O

    /// Waits for one event on `fd`; 0 means the timeout ran out or the poll failed.
    private static func wait(fd: Int32, event: Int16, milliseconds: Int32) -> Int16 {
        var descriptor = pollfd(fd: fd, events: event, revents: 0)
        let ready = poll(&descriptor, 1, milliseconds)
        guard ready > 0 else { return 0 }
        return descriptor.revents
    }

    private static func sendAll(fd: Int32, data: Data, milliseconds: Int32) -> Bool {
        data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return data.isEmpty }
            let total = buffer.count
            var sent = 0
            var waits = 0
            while sent < total {
                let wrote = send(fd, UnsafeRawPointer(base + sent), total - sent, 0)
                if wrote > 0 { sent += wrote; continue }
                if wrote < 0 && errno == EINTR { continue }
                if wrote < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    waits += 1
                    if waits > 64 || wait(fd: fd, event: Int16(POLLOUT), milliseconds: milliseconds) == 0 { return false }
                    continue
                }
                return false
            }
            return true
        }
    }

    private static func receiveExact(fd: Int32, count: Int, milliseconds: Int32) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var received = 0
            var waits = 0
            while received < count {
                let got = recv(fd, UnsafeMutableRawPointer(base + received), count - received, 0)
                if got > 0 { received += got; continue }
                if got == 0 { return false }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    waits += 1
                    if waits > 64 || wait(fd: fd, event: Int16(POLLIN), milliseconds: milliseconds) == 0 { return false }
                    continue
                }
                return false
            }
            return true
        }
        return ok ? data : nil
    }
}
