import Foundation

/// Where the embedded LiveContainer runtime expects guests (LiveContainer's own layout under Documents).
enum RuntimePaths {
    static let fileManager = FileManager.default

    static var documents: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var applications: URL { documents.appendingPathComponent("Applications", isDirectory: true) }
    static var data: URL { documents.appendingPathComponent("Data/Application", isDirectory: true) }
    static var tweaks: URL { documents.appendingPathComponent("Tweaks", isDirectory: true) }
    static var imports: URL { documents.appendingPathComponent("Imports", isDirectory: true) }

    static func prepareDirectories() {
        for url in [applications, data, tweaks, imports] {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        installTweakLoader()
        installAgentDylib()
    }

    /// The tweak loader travels in `SideBot.app/Frameworks/TweakLoader.dylib`, but the runtime looks for it in
    /// `Documents/Tweaks/TweakLoader.dylib` (the guest's `@loader_path/../../Tweaks/TweakLoader.dylib` and the
    /// bootstrap's symlink both end there). Putting the bundled library there at startup is what makes tweaks load
    /// in containers; without it the folder stays empty and every injected guest fails to open.
    static func installTweakLoader() {
        let fm = fileManager
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/TweakLoader.dylib")
        guard fm.fileExists(atPath: bundled.path) else { return }
        let destination = tweaks.appendingPathComponent("TweakLoader.dylib")
        if let target = try? fm.destinationOfSymbolicLink(atPath: destination.path) {
            // The bootstrap leaves a symlink to the bundle path; refresh it when the app moved (a reinstall
            // changes the container UUID) instead of trusting a broken pointer.
            if !fm.fileExists(atPath: destination.path) || target != bundled.path {
                try? fm.removeItem(at: destination)
            }
        }
        if let existingSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber,
           let sourceSize = (try? fm.attributesOfItem(atPath: bundled.path))?[.size] as? NSNumber,
           existingSize.int64Value > 0, existingSize == sourceSize,
           (try? fm.destinationOfSymbolicLink(atPath: destination.path)) == nil {
            return
        }
        try? fm.removeItem(at: destination)
        try? fm.copyItem(at: bundled, to: destination)
    }

    /// The screen-tool agent (screenshot, tap, swipe, text for the page's agent.html) travels in
    /// `SideBot.app/Frameworks/SideBotAgent.dylib`. `Documents/Tweaks` is the one folder the container's loader and
    /// the signing path both look in for a library by name, so the bundled copy is put there at startup — no import,
    /// no separate download — and registered as a tweak so the list shows it as ready.
    static func installAgentDylib() {
        let fm = fileManager
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/SideBotAgent.dylib")
        guard fm.fileExists(atPath: bundled.path) else { return }
        try? fm.createDirectory(at: tweaks, withIntermediateDirectories: true)
        let destination = tweaks.appendingPathComponent("SideBotAgent.dylib")
        let needsCopy: Bool
        if let existingSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber,
           let sourceSize = (try? fm.attributesOfItem(atPath: bundled.path))?[.size] as? NSNumber,
           existingSize.int64Value > 0, existingSize == sourceSize {
            needsCopy = false
        } else {
            needsCopy = true
        }
        if needsCopy {
            try? fm.removeItem(at: destination)
            try? fm.copyItem(at: bundled, to: destination)
        }
        TweaksInstaller.registerBuiltIn("SideBotAgent.dylib")
    }

    /// Reverse-DNS characters only, no empty/leading-dot/`..` components: the id becomes a path component.
    static func isSafeBundleID(_ bundleID: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !bundleID.isEmpty, bundleID.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        return bundleID.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }
}
