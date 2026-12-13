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
    }

    /// Reverse-DNS characters only, no empty/leading-dot/`..` components: the id becomes a path component.
    static func isSafeBundleID(_ bundleID: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !bundleID.isEmpty, bundleID.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        return bundleID.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }
}
