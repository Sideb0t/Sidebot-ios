// SPDX-License-Identifier: GPL-2.0-or-later
//
// The Android release image: download it once, expand it into `Documents/Android/<release>`, and tell the screen
// what it has. The archive is 1.1 GB and its system disk alone is 1.1 GB, so both the download and the expansion
// stream through the disk; nothing of that size is ever held in memory.

import Foundation
import SwiftUI
import UIKit

/// Progress of the expansion. `sb_untar_gz` calls this on the background GCD thread that expands the archive;
/// the context is nil and the store is reached only through its singleton inside a main-actor task, so no
/// `@MainActor` object is ever unboxed or touched on that thread (which crashes the Swift runtime).
private func andariumExpansionProgress(_ fraction: Double, _ context: UnsafeMutableRawPointer?) {
    Task { @MainActor in
        AndariumImageStore.shared.noteExpansion(fraction)
    }
}

@MainActor
final class AndariumImageStore: ObservableObject {
    enum Phase: Equatable {
        /// No image on disk yet.
        case absent
        case downloading(Double)
        case expanding(Double)
        /// The release folder is complete and a guest can boot from it.
        case ready(URL)
        case failed(String)
    }

    struct Release {
        let id: String
        let task: String
        let detail: String
        let url: String
        let bytes: Int64
        /// The folder inside the archive, which is what the runtime is pointed at.
        let directoryName: String
    }

    static let shared = AndariumImageStore()

    /// `andarium-1.3` → the accepted LineageOS 24 release the bundled runtime's AOT was made from. The AOT only
    /// applies to this exact release: the runtime checks the release id, the manifest hash and the system disk hash.
    let release = Release(id: "lineage24-mainline6.18-4k-20261214-los24-r39",
                          task: "LineageOS 24 · Android 17 · arm64",
                          detail: "1,02 ГБ · один раз · у Documents/Android",
                          url: "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.3/lineage24-mainline6.18-4k-20261214-los24-r39.tar.gz",
                          bytes: 1_096_384_375,
                          directoryName: "lineage24-mainline6.18-4k-20261214-los24-r39")

    @Published private(set) var phase: Phase = .absent
    @Published private(set) var status = ""
    /// Free space the image needs before it is fetched: the archive and its expansion.
    @Published private(set) var freeSpaceLabel = ""

    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?
    private var progressTimer: Timer?
    private var expanding = false

    private init() {
        refresh()
    }

    // MARK: - Paths

    var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Android", isDirectory: true)
    }

    /// The `.kern` folder the runtime boots from.
    var releaseDirectory: URL { root.appendingPathComponent(release.directoryName, isDirectory: true) }

    /// The guest's own disk, outside the release folder so a re-download never touches it.
    var dataDisk: URL { root.appendingPathComponent("android-data.img") }

    var archive: URL { root.appendingPathComponent((URL(string: release.url)?.lastPathComponent) ?? "image.tar.gz") }

    /// What a boot needs, one by one, so a half-expanded image is never offered as ready.
    private var requiredFiles: [String] {
        ["release-manifest.json", "boot/kernel-command-line.txt", "guest/system.img", "guest/partition-layout.json"]
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }

    // MARK: - State

    func refresh() {
        guard !expanding else { return }
        if case .downloading = phase { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        refreshFreeSpace()
        let missing = requiredFiles.filter {
            !FileManager.default.fileExists(atPath: releaseDirectory.appendingPathComponent($0).path)
        }
        if missing.isEmpty {
            phase = .ready(releaseDirectory)
            status = L10n.t("Образ на місці · \(release.directoryName)",
                            "The image is in place · \(release.directoryName)",
                            ru: "Образ на месте · \(release.directoryName)",
                            de: "Das Image liegt bereit · \(release.directoryName)")
            return
        }
        if FileManager.default.fileExists(atPath: archive.path) {
            phase = .absent
            status = L10n.t("Архів завантажено, але не розпаковано — натисніть «Розпакувати».",
                            "The archive is downloaded but not expanded — press “Expand”.",
                            ru: "Архив загружен, но не распакован — нажмите «Распаковать».",
                            de: "Das Archiv ist geladen, aber nicht entpackt — „Entpacken“ drücken.")
            return
        }
        phase = .absent
        status = L10n.t("Образ ще не завантажено.", "The image is not downloaded yet.",
                        ru: "Образ ещё не загружен.", de: "Das Image ist noch nicht geladen.")
    }

    private func refreshFreeSpace() {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free = values?.volumeAvailableCapacityForImportantUsage ?? 0
        freeSpaceLabel = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
    }

    var isBusy: Bool {
        if expanding { return true }
        switch phase {
        case .downloading, .expanding: return true
        default: return false
        }
    }

    // MARK: - Download

    func download() {
        guard !isBusy, let url = URL(string: release.url) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free = values?.volumeAvailableCapacityForImportantUsage ?? 0
        // The archive and its expansion live side by side until the archive is removed.
        // The archive and the folder it expands into are on the disk at the same time; the archive is removed after.
        guard free > release.bytes * 2 + 256 * 1024 * 1024 else {
            phase = .failed(L10n.t("Мало місця: потрібно близько 2,4 ГБ вільно, є \(freeSpaceLabel).",
                                   "Not enough room: about 2.4 GB free is needed, \(freeSpaceLabel) is free.",
                                   ru: "Мало места: нужно около 2,4 ГБ свободно, есть \(freeSpaceLabel).",
                                   de: "Zu wenig Platz: nötig sind rund 2,4 GB frei, vorhanden sind \(freeSpaceLabel)."))
            return
        }
        phase = .downloading(0)
        status = L10n.t("Завантажую образ…", "Downloading the image…",
                        ru: "Загружаю образ…", de: "Das Image wird geladen…")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: configuration, delegate: nil, delegateQueue: nil)
        self.session = session
        let destination = archive
        let task = session.downloadTask(with: URLRequest(url: url)) { [weak self] temp, response, error in
            Task { @MainActor in
                guard let self else { return }
                self.stopProgressTimer()
                self.downloadTask = nil
                self.session = nil
                if let error {
                    self.phase = .failed(error.localizedDescription)
                    return
                }
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    self.phase = .failed(L10n.t("Сервер повернув код \(http.statusCode).",
                                                "The server returned \(http.statusCode).",
                                                ru: "Сервер вернул код \(http.statusCode).",
                                                de: "Der Server hat den Code \(http.statusCode) zurückgegeben."))
                    return
                }
                guard let temp else {
                    self.phase = .failed(L10n.t("Порожня відповідь.", "The answer was empty."))
                    return
                }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: temp, to: destination)
                    let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    guard size > 900 * 1024 * 1024 else {
                        self.phase = .failed(L10n.t("Файл замалий (\(size) байтів) — це не образ.",
                                                    "The file is too small (\(size) bytes) to be the image.",
                                                    ru: "Файл слишком мал (\(size) байт) — это не образ.",
                                                    de: "Die Datei ist zu klein (\(size) Bytes), um das Image zu sein."))
                        return
                    }
                    self.status = L10n.t("Завантажено \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) · розпаковую…",
                                         "Downloaded \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) · expanding…",
                                         ru: "Загружено \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) · распаковываю…",
                                         de: "\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) geladen · wird entpackt…")
                    self.expand()
                } catch {
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }
        downloadTask = task
        task.resume()
        // Progress from the task's own byte count: one timer for the whole download, whatever the session's queue.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                guard let task = self.downloadTask else { timer.invalidate(); return }
                let expected = task.countOfBytesExpectedToReceive
                if expected > 0 {
                    let fraction = Double(task.countOfBytesReceived) / Double(expected)
                    self.phase = .downloading(min(0.99, fraction))
                    self.status = L10n.t("Завантажую · \(Int(fraction * 100))% · \(ByteCountFormatter.string(fromByteCount: task.countOfBytesReceived, countStyle: .file)) з \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))",
                                         "Downloading · \(Int(fraction * 100))% · \(ByteCountFormatter.string(fromByteCount: task.countOfBytesReceived, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))",
                                         ru: "Загружаю · \(Int(fraction * 100))% · \(ByteCountFormatter.string(fromByteCount: task.countOfBytesReceived, countStyle: .file)) из \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))",
                                         de: "Lädt · \(Int(fraction * 100))% · \(ByteCountFormatter.string(fromByteCount: task.countOfBytesReceived, countStyle: .file)) von \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))")
                }
            }
        }
        progressTimer = timer
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        session?.invalidateAndCancel()
        session = nil
        stopProgressTimer()
        phase = .absent
        status = L10n.t("Завантаження зупинено.", "The download is stopped.",
                        ru: "Загрузка остановлена.", de: "Der Download ist gestoppt.")
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    // MARK: - Expansion

    /// Expands the downloaded archive into `Documents/Android`, then removes the archive.
    func expand() {
        guard !expanding, FileManager.default.fileExists(atPath: archive.path) else { return }
        expanding = true
        phase = .expanding(0)
        status = L10n.t("Розпаковую образ…", "Expanding the image…",
                        ru: "Распаковываю образ…", de: "Das Image wird entpackt…")
        let source = archive.path
        let destination = root.path
        // The expander writes below Documents/Android straight away: the folder must exist before it starts.
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            expanding = false
            phase = .failed(L10n.t("Не вдалося створити теку образу: \(error.localizedDescription)",
                                   "Could not create the image folder: \(error.localizedDescription)",
                                   ru: "Не удалось создать папку образа: \(error.localizedDescription)",
                                   de: "Der Image-Ordner konnte nicht angelegt werden: \(error.localizedDescription)"))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var error = [CChar](repeating: 0, count: 512)
            let result = source.withCString { from in
                destination.withCString { to in
                    error.withUnsafeMutableBufferPointer { buffer in
                        sb_untar_gz(from, to, andariumExpansionProgress, nil, buffer.baseAddress, buffer.count)
                    }
                }
            }
            let message = String(cString: error)
            Task { @MainActor in
                AndariumImageStore.shared.finishExpansion(result: result, message: message)
            }
        }
    }

    /// Called on the main actor once per percent while the archive expands.
    func noteExpansion(_ fraction: Double) {
        guard case .expanding = phase else { return }
        phase = .expanding(min(0.99, fraction))
        if fraction > 0 {
            status = L10n.t("Розпаковую · \(Int(fraction * 100))%",
                            "Expanding · \(Int(fraction * 100))%",
                            ru: "Распаковываю · \(Int(fraction * 100))%",
                            de: "Entpacke · \(Int(fraction * 100))%")
        } else {
            status = L10n.t("Розпаковую · початок", "Expanding · starting",
                            ru: "Распаковываю · начало", de: "Entpacke · Beginn")
        }
    }

    private func finishExpansion(result: Int32, message: String) {
        expanding = false
        guard result == 0 else {
            let detail = message.isEmpty ? "code \(result)" : message
            phase = .failed(L10n.t("Розпакування не вдалося: \(detail)",
                                   "The expansion failed: \(detail)",
                                   ru: "Распаковка не удалась: \(detail)",
                                   de: "Das Entpacken scheiterte: \(detail)"))
            return
        }
        let missing = requiredFiles.filter {
            !FileManager.default.fileExists(atPath: releaseDirectory.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            phase = .failed(L10n.t("В архіві немає \(missing.joined(separator: ", ")) — образ не той.",
                                   "The archive has no \(missing.joined(separator: ", ")) — it is not the image.",
                                   ru: "В архиве нет \(missing.joined(separator: ", ")) — образ не тот.",
                                   de: "Im Archiv fehlt \(missing.joined(separator: ", ")) — das ist nicht das Image."))
            return
        }
        // The archive is 1.1 GB and no longer needed: the release folder holds everything a boot reads.
        try? FileManager.default.removeItem(at: archive)
        phase = .ready(releaseDirectory)
        refreshFreeSpace()
        status = L10n.t("Образ готовий: \(release.directoryName)", "The image is ready: \(release.directoryName)",
                        ru: "Образ готов: \(release.directoryName)", de: "Das Image ist bereit: \(release.directoryName)")
    }

    /// Removes the image and the guest's own disk; the person starts from a clean Android.
    func removeImage() {
        guard !isBusy else { return }
        try? FileManager.default.removeItem(at: releaseDirectory)
        try? FileManager.default.removeItem(at: dataDisk)
        try? FileManager.default.removeItem(at: archive)
        phase = .absent
        status = L10n.t("Образ і диск гостя видалено.", "The image and the guest's disk are removed.",
                        ru: "Образ и диск гостя удалены.", de: "Image und Gastdatenträger sind entfernt.")
        refreshFreeSpace()
    }
}
