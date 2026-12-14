import Combine
import Foundation
import UIKit

/// Reads and writes the `LCAppInfo.plist` the embedded LiveContainer runtime keeps inside every guest bundle.
/// Every per-app switch the container tab offers lands here, so it survives a relaunch and is what the runtime
/// reads when the app is signed and started.
enum AppInfoStore {
    static func read(_ appURL: URL) -> [String: Any] {
        let url = appURL.appendingPathComponent("LCAppInfo.plist")
        return (NSDictionary(contentsOf: url) as? [String: Any]) ?? [:]
    }

    static func write(_ info: [String: Any], to appURL: URL) {
        let url = appURL.appendingPathComponent("LCAppInfo.plist")
        if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) {
            try? data.write(to: url)
        }
    }

    static func mutate(_ appURL: URL, _ body: (inout [String: Any]) -> Void) {
        var info = read(appURL)
        body(&info)
        write(info, to: appURL)
    }

    static func set(_ key: String, _ value: Any?, appURL: URL) {
        mutate(appURL) { info in
            if let value {
                info[key] = value
            } else {
                info.removeValue(forKey: key)
            }
        }
    }

    static func flag(_ key: String, in info: [String: Any]) -> Bool {
        if let number = info[key] as? NSNumber { return number.boolValue }
        return (info[key] as? Bool) ?? false
    }

    static func string(_ key: String, in info: [String: Any]) -> String {
        (info[key] as? String) ?? ""
    }

    /// `17.4` → the `spoofSDKVersion` number the runtime's dyld hook reads (major << 16 | minor << 8 | patch).
    static func sdkVersion(from iosVersion: String) -> UInt32? {
        let parts = iosVersion.split(separator: ".").compactMap { UInt32($0) }
        guard let major = parts.first else { return nil }
        let minor = parts.count > 1 ? parts[1] : 0
        let patch = parts.count > 2 ? parts[2] : 0
        return (major << 16) | (minor << 8) | patch
    }
}

/// The tint a banner takes from its app icon: the icon is drawn into one pixel and that colour is lifted to a
/// readable brightness, the same idea as LiveContainer's banner background.
enum IconTint {
    private static var cache: [String: UIColor] = [:]

    static func color(for image: UIImage?, key: String) -> UIColor {
        if let cached = cache[key] { return cached }
        let color = averageColor(of: image)
        cache[key] = color
        return color
    }

    private static func averageColor(of image: UIImage?) -> UIColor {
        guard let cgImage = image?.cgImage else { return UIColor(red: 0.25, green: 0.35, blue: 0.55, alpha: 1) }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return UIColor(red: 0.25, green: 0.35, blue: 0.55, alpha: 1)
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let red = CGFloat(pixel[0]) / 255, green = CGFloat(pixel[1]) / 255, blue = CGFloat(pixel[2]) / 255
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        UIColor(red: red, green: green, blue: blue, alpha: 1).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        if brightness < 0.08 && saturation < 0.1 {
            return UIColor(red: 0.35, green: 0.40, blue: 0.52, alpha: 1)
        }
        return UIColor(hue: hue,
                       saturation: max(0.25, min(saturation, 0.9)),
                       brightness: max(0.42, min(brightness, 0.85)),
                       alpha: 1)
    }
}

/// Which guest is on screen right now, so its banner can show a running badge and its run button can say
/// that it is already open.
@MainActor
final class GuestRuntimeState: ObservableObject {
    static let shared = GuestRuntimeState()
    @Published private(set) var runningBundle: String?
    @Published private(set) var runningName: String?

    private init() {}

    func markRunning(bundle: String?, name: String?) {
        runningBundle = bundle
        runningName = name
    }

    func clear() {
        runningBundle = nil
        runningName = nil
    }

    func isRunning(_ bundle: String) -> Bool {
        runningBundle?.caseInsensitiveCompare(bundle) == .orderedSame
    }
}

/// The badge count a banner shows: notifications SideBot posted for that guest (a start, a finish, a failure)
/// since the last time the guest was opened. It is the host's own count — guest push notifications are the
/// LiveProcess extension's business, and are not counted here.
@MainActor
final class GuestNoticeStore: ObservableObject {
    static let shared = GuestNoticeStore()
    @Published private(set) var counts: [String: Int] = [:]

    private init() {}

    func note(bundle: String) {
        guard !bundle.isEmpty else { return }
        counts[bundle, default: 0] += 1
    }

    func clear(bundle: String) {
        counts.removeValue(forKey: bundle)
    }

    func count(_ bundle: String) -> Int {
        counts[bundle] ?? 0
    }
}
