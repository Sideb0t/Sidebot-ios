// SPDX-License-Identifier: GPL-2.0-or-later
//
// The Android guest on the Kernarium runtime (imxieyi/Kernarium, GPL-2.0-or-later), bundled as
// `Frameworks/KRuntime_Android_6_18_4K.framework` and loaded with `dlopen` at the moment the Android screen asks for
// it — never linked, because the framework is built for iOS 26 and SideBot still installs on iOS 17.
//
// The runtime is a real Linux kernel 6.18 (User-Mode Linux) whose guest programs run on the engine's always-available
// interpreter (*gadgets*); the JIT is only reachable through memory a debugger prepared, so the request states the
// interpreter outright and nothing here needs a JIT entitlement. The screen draws what the guest's Virtio-GPU puts
// into an MTKView, sends touches and keys, and shows the kernel's console.
//
// One guest per process: `kernarium_runtime_loader_run` blocks until the guest ends (power-off, stop, failure), so it
// owns a thread of its own and the main thread stays free for UIKit and Metal.

import Foundation
import Metal
import MetalKit
import SwiftUI
import UIKit

/// The values the C API states in `KernariumRuntime.h`, spelled once so the run thread can read them without touching
/// the main actor.
enum KernariumRuntimeAPI {
    /// `KERNARIUM_RUNTIME_GUEST_ANDROID`.
    static let androidFlavor: UInt32 = 1
    /// `KERNARIUM_RUNTIME_ENGINE_GADGETS`: the interpreter, which every build carries.
    static let gadgetEngine: UInt32 = 2
    /// `KRuntime_Android_6_18_4K.framework` is built with `minos 26.0`; KosmicKrisp draws Vulkan through Metal 4.
    static let minimumSystemVersion = "26.0"
}

/// What the run thread needs, copied out of the main actor so the thread never touches UI state.
struct KernariumRunParameters: Sendable {
    var width: UInt32
    var height: UInt32
    var dotsPerInch: UInt32
    var memoryMiB: UInt32
    var processors: UInt32
    var releasePath: String
    var dataDiskPath: String
    var dataGiB: UInt32
    var timeZone: String
    var recordPath: String
}

/// The Android guest: availability, memory, the run thread, the console and input.
@MainActor
final class KernariumAndroidHost: ObservableObject {
    enum Phase: Equatable {
        /// Nothing has asked the device yet.
        case unknown
        /// This device cannot run it, with the reason the screen shows.
        case unsupported(String)
        /// The runtime is there and the image can be started.
        case ready
        case booting
        case running
        case ended(Int32)
    }

    static let shared = KernariumAndroidHost()

    @Published private(set) var phase: Phase = .unknown
    @Published private(set) var console: [KernariumLine] = []
    /// Guest RAM the next run would ask for, for the card that shows it.
    @Published private(set) var memoryLabel = "—"
    /// Warnings that do not stop a run: a build signed without Increased Memory Limit, a small GPU budget.
    @Published private(set) var notices: [String] = []
    /// What the run in hand (or the next one) executes guest code on.
    @Published private(set) var engineLabel = ""

    private var runtimeLoaded = false
    /// The thread of the run in hand; nil when no run owns one (the runtime allows one at a time per process).
    private var runThread: Thread?
    /// The view the current run draws into. The runtime keeps the pointer for the guest's whole life, so the view
    /// must outlive the screen that showed it: it is held here until the run returns.
    private var runDisplay: MTKView?
    private var displaySize = CGSize.zero
    private var consoleBuffer = Data()

    private init() {
        engineLabel = L10n.t("інтерпретатор (без JIT)", "the interpreter (no JIT)",
                             ru: "интерпретатор (без JIT)", de: "der Interpreter (ohne JIT)")
    }

    // MARK: - Availability

    /// Whether this build carries the Kernarium Android runtime. `SideBot-Lite.ipa` does not: the five frameworks
    /// are ~175 MB, so the lite build leaves them out and this screen says why instead of failing at `dlopen`.
    static var bundledRuntimePath: String? {
        let frameworks = Bundle.main.privateFrameworksPath
            ?? (Bundle.main.bundlePath as NSString).appendingPathComponent("Frameworks")
        let path = (frameworks as NSString).appendingPathComponent("KRuntime_Android_6_18_4K.framework")
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// True for the Full build; false for `SideBot-Lite.ipa`.
    static var hasBundledRuntime: Bool { bundledRuntimePath != nil }

    /// Whether this device can start a guest, and why not when it cannot. Cheap: no runtime is loaded here.
    func refreshAvailability() {
        if case .booting = phase { return }
        if case .running = phase { return }
        guard Self.hasBundledRuntime else {
            // iOS cannot add a .framework to an installed app, so the lite build cannot fetch it later either:
            // the honest answer is which .ipa carries Android.
            phase = .unsupported(L10n.t("Android-рушій входить лише у Full SideBot.ipa — ця збірка Lite, без нього (п'ять фреймворків важать ~175 МБ, а iOS не дає докачати .framework у встановлений застосунок). Поставте Full SideBot.ipa, щоб увімкнути Android; усі інші рушії в Lite на місці.",
                                        "The Android runtime ships only in the Full SideBot.ipa — this is the Lite build, without it (the five frameworks are ~175 MB, and iOS does not let a .framework be added to an installed app). Install the Full SideBot.ipa to use Android; every other engine is in Lite.",
                                        ru: "Рушій Android входит только в Full SideBot.ipa — это сборка Lite, без него (пять фреймворков весят ~175 МБ, а iOS не позволяет докачать .framework в установленное приложение). Поставьте Full SideBot.ipa, чтобы включить Android; остальные движки в Lite на месте.",
                                        de: "Die Android-Laufzeit ist nur im Full SideBot.ipa enthalten — dies ist der Lite-Build ohne sie (die fünf Frameworks wiegen ~175 MB, und iOS kann kein .framework zu einer installierten App hinzufügen). Für Android das Full SideBot.ipa installieren; alle anderen Engines sind in Lite enthalten."))
            return
        }
        guard #available(iOS 26.0, *) else {
            phase = .unsupported(L10n.t("Android потребує iOS 26 або новішої версії: рушій зібраний під iOS 26.0.",
                                        "Android needs iOS 26 or newer: the runtime is built for iOS 26.0.",
                                        ru: "Android требует iOS 26 или новее: движок собран под iOS 26.0.",
                                        de: "Android braucht iOS 26 oder neuer: die Laufzeit ist für iOS 26.0 gebaut."))
            return
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            phase = .unsupported(L10n.t("Metal недоступний у цьому процесі — гостьовий екран не буде куди малювати.",
                                        "Metal is not available in this process, so the guest has no screen to draw.",
                                        ru: "Metal недоступен в этом процессе — гостевому экрану некуда рисовать.",
                                        de: "Metal ist in diesem Prozess nicht verfügbar, der Gast hat keinen Bildschirm."))
            return
        }
        guard device.supportsFamily(.metal4) else {
            phase = .unsupported(L10n.t("Android малює через Metal 4 — потрібен чип A14 або новіший.",
                                        "Android draws through Metal 4: a chip from A14 on is needed.",
                                        ru: "Android рисует через Metal 4 — нужен чип A14 или новее.",
                                        de: "Android zeichnet über Metal 4: nötig ist ein Chip ab A14."))
            return
        }
        phase = .ready
        refreshMemory()
    }

    var isAvailable: Bool {
        if case .unsupported = phase { return false }
        if case .unknown = phase { return false }
        return true
    }

    var isRunning: Bool {
        if case .running = phase { return true }
        if case .booting = phase { return true }
        return false
    }

    /// The line the engine card shows.
    var availabilityText: String {
        switch phase {
        case .unknown: return L10n.t("перевіряю…", "checking…")
        case .unsupported(let reason): return reason
        case .ready: return L10n.t("готовий до запуску", "ready to start")
        case .booting: return L10n.t("гость завантажується", "the guest is booting")
        case .running: return L10n.t("гость працює", "the guest is running")
        case .ended(let status): return L10n.t("гість завершився (код \(status))", "the guest ended (status \(status))")
        }
    }

    // MARK: - Runtime

    /// Loads the one bundled Android runtime. It stays loaded for the life of the process and cannot be swapped.
    @discardableResult
    func loadRuntime() -> Bool {
        if runtimeLoaded { return true }
        guard Self.hasBundledRuntime else {
            append(L10n.t("Android-рушій є лише у Full SideBot.ipa — у цій збірці Lite його немає.",
                          "The Android runtime is only in the Full SideBot.ipa — this Lite build has none.",
                          ru: "Движок Android есть только в Full SideBot.ipa — в этой сборке Lite его нет.",
                          de: "Die Android-Laufzeit gibt es nur im Full SideBot.ipa — dieser Lite-Build hat keine."), .err)
            return false
        }
        guard #available(iOS 26.0, *) else { return false }
        let status = kernarium_runtime_loader_select(KernariumRuntimeAPI.androidFlavor)
        guard status == 0 else {
            append(L10n.t("Android-рантайм не завантажився (код \(status)).",
                          "The Android runtime did not load (code \(status)).",
                          ru: "Android-рантайм не загрузился (код \(status)).",
                          de: "Die Android-Laufzeit wurde nicht geladen (Code \(status))."), .err)
            return false
        }
        runtimeLoaded = true
        let entitlements = kernarium_runtime_loader_memory_entitlements()
        if entitlements.increased_memory_limit == 0 {
            notices.append(L10n.t("Збірку підписано без Increased Memory Limit — гість отримає менше RAM, ніж міг би.",
                                  "This build is signed without Increased Memory Limit, so the guest gets less RAM than it could.",
                                  ru: "Сборка подписана без Increased Memory Limit — гость получит меньше RAM.",
                                  de: "Dieser Build ist ohne Increased Memory Limit signiert, der Gast bekommt weniger RAM."))
        }
        kernarium_runtime_loader_set_console_output_handler { data in
            // The block's bytes are valid for the call only; `Data` is a value, so handing it to the main actor is a copy
            // the runtime never sees.
            Task { @MainActor in KernariumAndroidHost.shared.ingest(data) }
        }
        refreshMemory()
        return true
    }

    /// The guest RAM and the vCPU count a start would ask for, from the runtime's own budget, so a size this host
    /// refuses is never offered.
    var virtualProcessorCount: UInt32 {
        // `activeProcessorCount` is the one iOS offers; the runtime caps it for its memory budget anyway.
        let cores = UInt32(max(1, ProcessInfo.processInfo.activeProcessorCount))
        return max(1, kernarium_runtime_loader_application_vcpu_limit(cores))
    }

    var guestMemoryMiB: UInt32 {
        kernarium_runtime_loader_default_guest_memory_mib(virtualProcessorCount,
                                                          kernarium_runtime_loader_launch_memory_set())
    }

    func refreshMemory() {
        let memory = guestMemoryMiB
        let range = kernarium_runtime_loader_guest_memory_range()
        if range.largest_mib > 0 {
            memoryLabel = "\(memory) MB · до \(range.largest_mib) MB"
        } else {
            memoryLabel = "\(memory) MB"
        }
    }

    // MARK: - Run

    /// Starts the guest on `release` (a `.kern` folder: `release-manifest.json`, `boot/kernel-command-line.txt`,
    /// `guest/system.img`, `guest/partition-layout.json`) with its user disk at `dataDisk`.
    ///
    /// `view` draws the guest and gives the request its pixel size; `density` is Android's dots per inch, which keeps
    /// the guest's interface the size of a phone's.
    func boot(view: MTKView, release: URL, dataDisk: URL, dataGiB: UInt32 = 8) {
        guard !isRunning, runThread == nil else { return }
        guard isAvailable else { return }
        guard loadRuntime() else { return }
        guard view.drawableSize.width >= 1, view.drawableSize.height >= 1 else {
            append(L10n.t("Екран гостья ще не має розміру — спробуйте ще раз.",
                          "The guest's screen has no size yet — try again.",
                          ru: "Экран гостя ещё не имеет размера — попробуйте ещё раз.",
                          de: "Der Gastbildschirm hat noch keine Größe — bitte erneut versuchen."), .err)
            return
        }
        let memory = guestMemoryMiB
        guard kernarium_runtime_loader_guest_memory_admitted(memory) != 0 else {
            append(L10n.t("Система не дасть гостю \(memory) MB RAM — зменшіть розмір або закрийте інші застосунки.",
                          "The system will not give the guest \(memory) MB of RAM — lower the size or close other apps.",
                          ru: "Система не даст гостю \(memory) MB RAM — уменьшите размер или закройте другие приложения.",
                          de: "Das System gibt dem Gast keine \(memory) MB RAM — Größe senken oder andere Apps schließen."), .err)
            return
        }

        let pixelWidth = UInt32(view.drawableSize.width.rounded(.down))
        let pixelHeight = UInt32(view.drawableSize.height.rounded(.down))
        let density = UInt32((160.0 * Double(view.contentScaleFactor)).rounded())
        let processors = virtualProcessorCount
        let recordPath = dataDisk.deletingLastPathComponent().appendingPathComponent("session.json").path
        let request = KernariumRunParameters(width: pixelWidth,
                                    height: pixelHeight,
                                    dotsPerInch: max(72, density),
                                    memoryMiB: memory,
                                    processors: processors,
                                    releasePath: release.path,
                                    dataDiskPath: dataDisk.path,
                                    dataGiB: dataGiB,
                                    timeZone: TimeZone.current.identifier,
                                    recordPath: recordPath)

        displaySize = CGSize(width: Double(pixelWidth), height: Double(pixelHeight))
        runDisplay = view
        phase = .booting
        consoleBuffer.removeAll()
        append(L10n.t("Старт Android · \(release.lastPathComponent) · \(memory) MB · \(processors) vCPU · інтерпретатор (без JIT)",
                      "Starting Android · \(release.lastPathComponent) · \(memory) MB · \(processors) vCPU · the interpreter (no JIT)",
                      ru: "Старт Android · \(release.lastPathComponent) · \(memory) MB · \(processors) vCPU · интерпретатор (без JIT)",
                      de: "Android-Start · \(release.lastPathComponent) · \(memory) MB · \(processors) vCPU · der Interpreter (ohne JIT)"), .dim)

        // The run keeps its thread for the guest's whole life and the runtime reaches the main queue while it
        // starts, so it never runs on the main thread or on the cooperative pool.
        let thread = Thread { [weak self] in
            let status = KernariumAndroidHost.runGuest(view: view, request: request)
            Task { @MainActor in self?.finished(status) }
        }
        thread.name = "kernarium-android"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 << 20
        runThread = thread
        thread.start()
    }

    private func finished(_ status: Int32) {
        runThread = nil
        runDisplay = nil
        phase = .ended(status)
        let clean = status == 0
        append(clean
               ? L10n.t("Гість вимкнувся чисто (код 0). Android можна запустити знову.",
                        "The guest powered off cleanly (status 0). Android can be started again.",
                        ru: "Гость выключился чисто (код 0). Android можно запустить снова.",
                        de: "Der Gast hat sauber ausgeschaltet (Status 0). Android lässt sich erneut starten.")
               : L10n.t("Гість завершився з кодом \(status). Якщо запуск не вдався, потрібен перезапуск застосунку: рушій тримає одного гостья на процес.",
                        "The guest ended with status \(status). After a failed start the app has to be relaunched: the runtime holds one guest per process.",
                        ru: "Гость завершился с кодом \(status). После неудачного запуска нужно перезапустить приложение: движок держит одного гостя на процесс.",
                        de: "Der Gast endete mit Status \(status). Nach einem fehlgeschlagenen Start muss die App neu geöffnet werden: die Laufzeit hält einen Gast pro Prozess."),
               clean ? .ok : .err)
    }

    /// One run of the runtime, blocked on the thread the caller gave it.
    nonisolated static func runGuest(view: MTKView, request: KernariumRunParameters) -> Int32 {
        let parameters = kernarium_runtime_loader_launch_memory_set()
        return request.releasePath.withCString { release in
            request.dataDiskPath.withCString { dataDisk in
                request.timeZone.withCString { zone in
                    request.recordPath.withCString { record in
                        var boot = kernarium_runtime_boot()
                        boot.struct_size = UInt32(MemoryLayout<kernarium_runtime_boot>.size)
                        boot.width = request.width
                        boot.height = request.height
                        boot.dots_per_inch = request.dotsPerInch
                        boot.guest_memory_mib = request.memoryMiB
                        boot.guest_processor_count = request.processors
                        // The guest follows the window, so a rotation or a split view reaches Android.
                        boot.auto_resize_guest = 1
                        boot.android_release_path = release
                        boot.android_data_disk_path = dataDisk
                        boot.android_data_gib = request.dataGiB
                        boot.android_time_zone = zone
                        boot.session_record_path = record
                        // The conservative launch parameters the default RAM was computed with.
                        boot.gpu_budget_application_mib = parameters.application_mib
                        boot.gpu_budget_engine_mib = parameters.engine_mib
                        boot.gpu_budget_headroom_mib = parameters.headroom_mib
                        // The interpreter, always available; the AOT the release was accepted with stays on.
                        boot.use_jit = KernariumRuntimeAPI.gadgetEngine
                        boot.android_aot_disabled = 0
                        return withUnsafePointer(to: &boot) { pointer in
                            kernarium_runtime_loader_run(view, pointer)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Lifecycle

    /// Asks the guest to power off. The run thread returns on its own; `finished` then says how it ended.
    func requestStop() {
        guard isRunning else { return }
        kernarium_runtime_loader_request_stop()
        append(L10n.t("Прошу гостья вимкнутися…", "Asking the guest to power off…",
                      ru: "Прошу гостя выключиться…", de: "Der Gast wird gebeten, auszuschalten…"), .dim)
    }

    /// Has the guest write its disks back; the call waits at most a few seconds for the guest.
    func syncToDisk() {
        guard isRunning else { return }
        var settle = kernarium_runtime_settle()
        settle.struct_size = UInt32(MemoryLayout<kernarium_runtime_settle>.size)
        _ = kernarium_runtime_loader_sync(&settle)
    }

    /// Leaves the guest safely abandonable while the app is in the background; pair it with `resume()`.
    func quiesce() {
        guard isRunning else { return }
        var settle = kernarium_runtime_settle()
        settle.struct_size = UInt32(MemoryLayout<kernarium_runtime_settle>.size)
        _ = kernarium_runtime_loader_quiesce(&settle)
    }

    func resume() {
        guard isRunning else { return }
        kernarium_runtime_loader_resume()
    }

    // MARK: - Input

    /// A touch in guest pixels — the size the request gave the screen.
    func touch(slot: Int, x: CGFloat, y: CGFloat, pressed: Bool) {
        guard isRunning, displaySize.width > 0, displaySize.height > 0 else { return }
        let clampedX = UInt32(min(max(0, x), displaySize.width - 1))
        let clampedY = UInt32(min(max(0, y), displaySize.height - 1))
        kernarium_runtime_loader_send_touch(UInt32(max(0, min(slot, 9))), clampedX, clampedY, pressed ? 1 : 0)
    }

    func cancelTouch(slot: Int) {
        guard isRunning else { return }
        kernarium_runtime_loader_cancel_touch(UInt32(max(0, min(slot, 9))))
    }

    /// A hardware keyboard key, by Android's own key code.
    func key(_ code: UInt16, pressed: Bool) {
        guard isRunning else { return }
        kernarium_runtime_loader_send_key(code, pressed ? 1 : 0)
    }

    // MARK: - Console

    private func ingest(_ bytes: Data) {
        consoleBuffer.append(bytes)
        var lines: [String] = []
        while let newline = consoleBuffer.range(of: Data([0x0A])) {
            let line = consoleBuffer.subdata(in: consoleBuffer.startIndex..<newline.lowerBound)
            consoleBuffer.removeSubrange(consoleBuffer.startIndex..<newline.upperBound)
            lines.append(String(decoding: line, as: UTF8.self))
        }
        for line in lines { append(line, .out) }
        // A kernel that prints without a newline must not grow this buffer forever.
        if consoleBuffer.count > 64 * 1024 {
            append(String(decoding: consoleBuffer, as: UTF8.self), .out)
            consoleBuffer.removeAll()
        }
        if case .booting = phase { phase = .running }
    }

    private func append(_ text: String, _ kind: KernariumLine.Kind) {
        guard !text.isEmpty else { return }
        console.append(KernariumLine(text: text, kind: kind))
        if console.count > 4000 { console.removeFirst(console.count - 4000) }
    }

    /// The whole console as one string, for the one-tap «Копіювати».
    var consoleText: String {
        console.map { $0.text }.joined(separator: "\n")
    }

    func clearConsole() {
        console.removeAll()
        consoleBuffer.removeAll()
    }
}
