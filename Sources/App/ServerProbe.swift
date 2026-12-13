import Foundation

/// Is there a SideBot server at this address right now? A refused TCP connection answers instantly; a live
/// server answers with any HTTP status. Used by the first tab to choose the server UI or the embedded one,
/// and by the Terminal's `ping`.
enum ServerProbe {
    static func check(_ address: String, timeout: TimeInterval = 1.5) async -> Bool {
        guard let url = normalizedURL(address) else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("SideBot/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(for: request)
            return response is HTTPURLResponse
        } catch {
            return false
        }
    }

    static func normalizedURL(_ address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let value = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        return URL(string: value)
    }
}
