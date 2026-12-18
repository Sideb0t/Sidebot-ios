import Foundation
import UIKit

/// The `/bonjour/*` HTTP bridge behind the guest's `minis-bonjour`: publishes services from the app process with
/// `NetService`, because code inside iSH cannot send the multicast advertisement itself. `sideloader pair` in the
/// guest runs `minis-bonjour advertise _remotepairing-pairable-host._tcp <name> <port> key=value …`, which arrives
/// here; `list` and `stop` answer the same JSON shape Open Minis' bridge does.
final class BonjourBridge: NSObject, NetServiceDelegate {
    static let shared = BonjourBridge()

    static let supportedTypes = [
        "_remotepairing-pairable-host._tcp",
        "_remotepairing._tcp",
        "_ssh._tcp",
        "_sftp-ssh._tcp",
        "_http._tcp",
        "_https._tcp",
        "_airplay._tcp",
        "_raop._tcp",
        "_sidebot._tcp",
    ]

    private final class Advert {
        let id = UUID()
        let type: String
        let name: String
        let port: Int
        let txt: [String: String]
        let service: NetService
        var state = "publishing"
        var error = ""

        init(type: String, name: String, port: Int, txt: [String: String], service: NetService) {
            self.type = type
            self.name = name
            self.port = port
            self.txt = txt
            self.service = service
        }
    }

    @MainActor private var adverts: [UUID: Advert] = [:]

    private override init() {
        super.init()
    }

    /// NetService types need the trailing dot; `.local.` is added by NetService itself and not repeated.
    static func normalizedType(_ raw: String) -> String {
        var type = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if type.isEmpty { type = "_remotepairing-pairable-host._tcp" }
        if type.hasSuffix(".local.") { type = String(type.dropLast(".local.".count)) }
        if !type.hasSuffix(".") { type += "." }
        return type
    }

    @MainActor
    func advertise(type: String, name: String, port: Int, txt: [String: String]) -> [String: Any] {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let serviceType = Self.normalizedType(type)
        guard !cleanName.isEmpty, port > 0, port <= 65535 else {
            return ["state": "failed", "error": "advertise needs a name and a port", "name": cleanName,
                    "type": serviceType, "port": port, "app_in_background": false, "txt": txt]
        }
        // A run that ended badly can leave an advertisement with the same name behind; replace it.
        _ = stop(all: false, name: cleanName, type: serviceType)
        let service = NetService(domain: "local.", type: serviceType, name: cleanName, port: Int32(port))
        service.delegate = self
        service.includesPeerToPeer = true
        service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
        let advert = Advert(type: serviceType, name: cleanName, port: port, txt: txt, service: service)
        adverts[advert.id] = advert
        service.publish(options: [])
        SideBotDiagLog.log("bonjour: advertise type=\(serviceType) name=\(cleanName) port=\(port) txt=\(txt.keys.sorted().joined(separator: ","))")
        return payload(for: advert)
    }

    @MainActor
    func stop(all: Bool, name: String, type: String) -> Int {
        var removed = 0
        let wantedType = type.isEmpty ? "" : Self.normalizedType(type)
        let wantedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for (id, advert) in adverts {
            let matches = all || ((wantedName.isEmpty || advert.name == wantedName)
                                    && (wantedType.isEmpty || advert.type == wantedType))
            if matches {
                advert.service.stop()
                advert.service.delegate = nil
                adverts.removeValue(forKey: id)
                removed += 1
            }
        }
        if removed > 0 { SideBotDiagLog.log("bonjour: stopped \(removed) advertisement(s)") }
        return removed
    }

    @MainActor
    func list() -> [[String: Any]] {
        adverts.values.map { payload(for: $0) }
    }

    @MainActor
    private func payload(for advert: Advert) -> [String: Any] {
        ["name": advert.name,
         "identifier": advert.name,
         "instance": advert.name,
         "type": advert.type,
         "port": advert.port,
         "state": advert.state,
         "app_in_background": UIApplication.shared.applicationState == .background,
         "txt": advert.txt,
         "error": advert.error]
    }

    // MARK: NetServiceDelegate

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        Task { @MainActor in
            for advert in self.adverts.values where advert.service === sender {
                advert.state = "published"
                advert.error = ""
            }
            SideBotDiagLog.log("bonjour: published \(sender.name) type=\(sender.type) port=\(sender.port)")
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        Task { @MainActor in
            let code = errorDict["NSNetServicesErrorCode"]?.intValue ?? 0
            for advert in self.adverts.values where advert.service === sender {
                advert.state = "failed"
                advert.error = "NetService didNotPublish (\(code))"
            }
            SideBotDiagLog.log("bonjour: didNotPublish \(sender.name) code=\(code)")
        }
    }

    nonisolated func netServiceDidStop(_ sender: NetService) {
        Task { @MainActor in
            for advert in self.adverts.values where advert.service === sender {
                advert.state = "stopped"
            }
        }
    }
}
