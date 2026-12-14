import Foundation

/// The signature's remaining time, read from the provisioning profile inside the app bundle.
///
/// It lives in `Shared` on purpose: a widget extension cannot read the host app's App Group on a free Apple ID, but
/// it *can* read the `embedded.mobileprovision` its own bundle was signed with, so the lock-screen widget shows the
/// real 7-day countdown even with no shared container.
enum ProfileExpiry {
    struct Info {
        var expiresAt: Date
        var name: String

        var days: Int {
            Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0
        }

        /// `7д 04:12`
        var text: String {
            let seconds = max(0, expiresAt.timeIntervalSinceNow)
            let days = Int(seconds / 86_400)
            let hours = Int(seconds.truncatingRemainder(dividingBy: 86_400) / 3_600)
            let minutes = Int(seconds.truncatingRemainder(dividingBy: 3_600) / 60)
            return "\(days)d \(String(format: "%02d", hours)):\(String(format: "%02d", minutes))"
        }
    }

    static func current(bundle: Bundle = .main) -> Info? {
        var candidates: [URL] = []
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision") { candidates.append(url) }
        candidates.append(bundle.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        for url in candidates {
            guard let data = try? Data(contentsOf: url), let info = parse(data) else { continue }
            return info
        }
        return nil
    }

    static func parse(_ data: Data) -> Info? {
        var plistData: Data?
        if let start = data.range(of: Data("<?xml".utf8)),
           let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.count) {
            plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        } else if data.starts(with: Data("<?xml".utf8)) || data.starts(with: Data("bplist".utf8)) {
            plistData = data
        }
        guard let plistData,
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let expires = plist["ExpirationDate"] as? Date else { return nil }
        return Info(expiresAt: expires, name: (plist["Name"] as? String) ?? "SideBot")
    }
}
