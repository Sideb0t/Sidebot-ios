import Foundation

/// A streaming download of a remote `.ipa` with progress: bytes, percentage, MB/s and the ETA, reported about once
/// a second to the job that shows it (and to the Live Activity). Before this, `URLSession.download(from:)` gave no
/// signal until the whole 200+ MB file was on disk, so the page sat at «Завантажую SideBot.ipa…» without moving.
final class RemoteDownloader: NSObject, URLSessionDownloadDelegate {
    enum DownloadError: LocalizedError {
        case http(Int)
        case empty

        var errorDescription: String? {
            switch self {
            case .http(let code): return "HTTP \(code)"
            case .empty: return "The server sent an empty file"
            }
        }
    }

    private let destination: URL
    private let label: String
    private let onProgress: @MainActor (String, Int, Double?, Double?) -> Void
    private var session: URLSession?
    private var continuation: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    private var start = Date()
    private var lastReport = Date.distantPast
    private var finished = false
    private var resultError: Error?

    init(label: String, destination: URL,
         onProgress: @escaping @MainActor (String, Int, Double?, Double?) -> Void) {
        self.label = label
        self.destination = destination
        self.onProgress = onProgress
    }

    func start(from url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            start = Date()
            lastReport = .distantPast
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 1800
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }

    private func finish(_ error: Error?) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        session?.finishTasksAndInvalidate()
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let complete = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
        if !complete && now.timeIntervalSince(lastReport) < 0.8 { return }
        lastReport = now
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : -1
        let pct = expected > 0 ? min(100, Int(Double(totalBytesWritten) * 100.0 / Double(expected))) : 0
        let elapsed = max(0.05, now.timeIntervalSince(start))
        let speed = Double(totalBytesWritten) / elapsed / 1_048_576.0
        var eta: Double?
        if expected > 0, speed > 0, totalBytesWritten < expected {
            eta = Double(expected - totalBytesWritten) / 1_048_576.0 / speed
        }
        let written = Double(totalBytesWritten) / 1_048_576.0
        let totalMB = expected > 0 ? Double(expected) / 1_048_576.0 : 0
        let label = self.label
        let handler = self.onProgress
        Task { @MainActor in
            let text = Self.line(label: label, writtenMB: written, totalMB: totalMB, pct: pct,
                                 speed: speed, eta: eta)
            handler(text, pct, eta, speed)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            resultError = DownloadError.http(http.statusCode)
            return
        }
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            let size = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber
            if (size?.int64Value ?? 0) == 0 { resultError = DownloadError.empty }
        } catch {
            resultError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error ?? resultError)
    }

    /// `SideBot (Full) (14.0 / 227.4 MB · 6% · 21.8 MB/s · залишилось ~59 с)` — the same line Minis #85 prints.
    @MainActor
    private static func line(label: String, writtenMB: Double, totalMB: Double, pct: Int,
                             speed: Double, eta: Double?) -> String {
        let mb = L10n.t("МБ", "MB")
        let sec = L10n.t(" с", " s")
        if totalMB > 0 {
            var text = String(format: "%@ (%.1f / %.1f %@ · %d%%", label, writtenMB, totalMB, mb, pct)
            if speed > 0.05 { text += String(format: " · %.1f %@/%@", speed, mb, L10n.t("с", "s")) }
            if let eta, eta > 0 {
                let rounded = Int(eta.rounded())
                let etaText: String
                if rounded >= 60 {
                    etaText = "\(rounded / 60) " + L10n.t("хв", "min") + " \(rounded % 60)" + sec
                } else {
                    etaText = "\(rounded)" + sec
                }
                text += " · " + L10n.t("залишилось ~", "left ~") + etaText
            }
            text += ")"
            return text
        }
        return String(format: "%@ (%.1f %@ · %d%%", label, writtenMB, mb, pct) + ")"
    }
}
