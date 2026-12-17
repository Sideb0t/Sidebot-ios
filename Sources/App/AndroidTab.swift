import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Android apps through SideBot's own translation layer: an APK is scanned for what running it would take,
/// and the experimental in-process attempt can be started (the layer's `tl_attempt_*` entry points).
///
/// This is the layer's own state of the art: the scan is exact, while the attempt loads the APK's arm64 libraries
/// into JIT memory and reports what happened in its log — the engine's documentation says the runtime does not open most
/// apps yet, and the screen says the same instead of pretending.
@MainActor
final class AndroidStore: ObservableObject {
    static let shared = AndroidStore()

    struct Entry: Identifiable {
        let id: String
        let name: String
        let apkURL: URL
        var report: TLReport?

        var subtitle: String {
            guard let report else { return L10n.t("Ще не сканували", "Not scanned yet") }
            let abis = report.abis.isEmpty ? "—" : report.abis.joined(separator: ", ")
            return "\(SideBotAndroidText.clean(report.verdict)) · \(abis)"
        }
    }

    @Published var entries: [Entry] = []
    @Published var busy = false
    @Published var statusLine = ""
    @Published var errorMessage: String?
    /// A run the embedded UI (or the tab) asked to open full screen.
    @Published var attempt: Entry?
    /// The scan/settings screen of one APK: shown by tapping the card, while its «Запустити» starts the attempt.
    @Published var detail: Entry?
    /// Whether the attempt runs in the Dalvik interpreter without JIT (no MAP_JIT needed).
    @Published var attemptInterp = false

    private var root: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TranslationLayer/Apps", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private init() {
        reload()
    }

    func reload() {
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var seen: [String: URL] = [:]
        var duplicates = 0
        var loaded: [Entry] = []
        for folder in directories {
            let apk = folder.appendingPathComponent("base.apk")
            guard FileManager.default.fileExists(atPath: apk.path) else { continue }
            let name = (try? String(contentsOf: folder.appendingPathComponent("name.txt"), encoding: .utf8))
                ?? folder.lastPathComponent
            // The same .apk can arrive twice — once through the page's «+ Імпорт APK» and once through the tab's
            // picker — and then the container showed two identical rows (AlfaBox-2.5.1 twice on IMG_3223). One
            // copy is the app; the other is a byte-for-byte import of it, so only the first stays in the list and
            // the duplicate folder is removed instead of lingering as an invisible copy.
            let fingerprint = "\(name.lowercased())|\(fileSize(apk))"
            if let kept = seen[fingerprint], kept != folder {
                if (try? FileManager.default.removeItem(at: folder)) != nil { duplicates += 1 }
                continue
            }
            seen[fingerprint] = folder
            loaded.append(Entry(id: folder.lastPathComponent, name: name, apkURL: apk, report: nil))
        }
        entries = loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for index in entries.indices {
            entries[index].report = scanReport(apk: entries[index].apkURL)
        }
        if duplicates > 0 {
            statusLine = L10n.t("Прибрано дублікатів APK: \(duplicates)", "Removed \(duplicates) duplicate APK copy(ies)")
        }
    }

    /// The APK's size in bytes, or 0 when it cannot be read.
    private func fileSize(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Caches the report beside the APK, so the list stays informative across launches.
    private func scanReport(apk: URL) -> TLReport? {
        let cached = apk.deletingLastPathComponent().appendingPathComponent("report.json")
        if let data = try? Data(contentsOf: cached), let report = try? JSONDecoder().decode(TLReport.self, from: data) {
            return report
        }
        let result = TLBridge.scan(paths: [apk.path])
        if let report = result.report {
            try? Data(result.rawJSON.utf8).write(to: cached)
            return report
        }
        return nil
    }

    func importAPK(from url: URL) async {
        busy = true
        defer { busy = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let name = url.deletingPathExtension().lastPathComponent
        let size = fileSize(url)
        if entries.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame && fileSize($0.apkURL) == size }) {
            statusLine = L10n.t("\(name) вже в списку — копію не додаю.", "\(name) is already in the list — not adding a copy.")
            return
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent("base.apk"))
            try Data(name.utf8).write(to: folder.appendingPathComponent("name.txt"))
            statusLine = L10n.t("Сканую \(name)…", "Scanning \(name)…", ru: "Сканую \(name)…", de: "Scannen \(name)…")
            reload()
            if let entry = entries.first(where: { $0.id == folder.lastPathComponent }), let report = entry.report {
                statusLine = "\(report.verdict): \(report.summary)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The imported `.apk` of one folder, as the local server serves it (`/apk/<id>/base.apk`).
    nonisolated static func apkFile(id: String) -> URL? {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TranslationLayer/Apps", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("base.apk")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The address the Android guest fetches this `.apk` from. The runtime gives the guest two disks and an adb
    /// key and no shared folder, so a file is handed over through the network and never by a copy into the guest.
    func guestURL(for entry: Entry) -> String {
        "http://127.0.0.1:\(LocalBotServer.defaultPort)/apk/\(entry.id)/base.apk"
    }

    func remove(_ entry: Entry) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(entry.id, isDirectory: true))
        reload()
    }

    func rescan(_ entry: Entry) -> TLReport? {
        let cached = entry.apkURL.deletingLastPathComponent().appendingPathComponent("report.json")
        try? FileManager.default.removeItem(at: cached)
        let result = TLBridge.scan(paths: [entry.apkURL.path])
        if result.report != nil {
            try? Data(result.rawJSON.utf8).write(to: cached)
        }
        reload()
        return result.report
    }
}

struct AndroidTab: View {
    @ObservedObject private var store = AndroidStore.shared
    @State private var showImporter = false
    @State private var pendingDelete: AndroidStore.Entry?
    @State private var guestEntry: AndroidStore.Entry?
    @State private var guestURL: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        importCard
                        if !store.statusLine.isEmpty {
                            Text(store.statusLine)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if store.entries.isEmpty {
                            emptyCard
                        } else {
                            ForEach(store.entries) { entry in
                                NavigationLink {
                                    AndroidDetailView(entry: entry)
                                        .environmentObject(SideBotModel.shared)
                                } label: {
                                    row(entry)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        guestEntry = entry
                                        guestURL = store.guestURL(for: entry)
                                    } label: {
                                        Label(L10n.t("Посилання для Android-гостя", "Link for the Android guest"),
                                              systemImage: "link")
                                    }
                                    Button(role: .destructive) { store.remove(entry) } label: {
                                        Label(L10n.t("Видалити", "Remove"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                        Text(L10n.t("Рушій SideBot Android (GPL-2.0-or-later). Сканування точне; запуск — експериментальний.",
                                    "Engine: SideBot Android (GPL-2.0-or-later). The scan is exact; the run is experimental."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    .padding(16)
                }
            }
            .alert(L10n.t("Файл для Android-гостя", "The file for the Android guest",
                          ru: "Файл для гостя Android", de: "Die Datei für den Android-Gast"),
                   isPresented: Binding(get: { guestURL != nil }, set: { if !$0 { guestURL = nil } })) {
                Button(L10n.t("Копіювати посилання", "Copy the link")) {
                    UIPasteboard.general.string = guestURL
                }
                Button(L10n.t("Закрити", "Close"), role: .cancel) {}
            } message: {
                Text(guestMessage)
            }
            .navigationTitle(L10n.t("Android / APK", "Android / APK"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [UTType(filenameExtension: "apk") ?? .data, .data]) { result in
                if case .success(let url) = result {
                    Task { await store.importAPK(from: url) }
                }
            }
            .alert(L10n.t("Помилка", "Error"),
                   isPresented: Binding(get: { store.errorMessage != nil },
                                        set: { if !$0 { store.errorMessage = nil } })) {
                Button("OK", role: .cancel) { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
        }
    }

    /// What this link is, and what it is not. The Kernarium runtime gives an Android guest two disks, an adb key
    /// and port forwarding; there is no shared folder between iOS and the guest, so SideBot cannot copy a file in.
    /// It serves the .apk on loopback instead, and the guest fetches it from inside — with its own browser when the
    /// guest's network reaches this server, or over adb.
    private var guestMessage: String {
        guard let url = guestURL else { return "" }
        let name = guestEntry?.name ?? "APK"
        if !KernariumAndroidHost.hasBundledRuntime {
            return L10n.t("\(name) віддається локальним сервером SideBot за адресою \(url). Але ця збірка — Lite: Android-рушія в ній немає, тож відкрити посилання всередині Android нічим. Потрібен Full SideBot.ipa.",
                          "\(name) is served by SideBot's local server at \(url). But this is the Lite build: it carries no Android runtime, so there is nothing inside Android to open it with. The Full SideBot.ipa is needed.",
                          ru: "\(name) отдаётся локальным сервером SideBot по адресу \(url). Но эта сборка — Lite: движка Android в ней нет, открывать ссылку внутри Android нечем. Нужен Full SideBot.ipa.",
                          de: "\(name) wird vom lokalen Server von SideBot unter \(url) ausgeliefert. Dies ist aber der Lite-Build ohne Android-Laufzeit — im Gast gibt es nichts, was den Link öffnen könnte. Nötig ist das Full SideBot.ipa.")
        }
        return L10n.t("\(name) віддається локальним сервером SideBot: \(url). Рушій дає гостью два диски й adb, а спільної теки між iOS і Android немає — тому файл не копіюється всередину, а завантажується з гостья: відкрийте адресу браузером Android (гостьова мережа має бачити цей сервер) або заберіть файл через adb. Сам SideBot у гость нічого не ставить.",
                      "\(name) is served by SideBot's local server: \(url). The runtime gives the guest two disks and adb, and no shared folder between iOS and Android — so the file is not copied in, it is downloaded from inside: open the address in Android's browser (the guest's network has to reach this server) or pull it over adb. SideBot itself installs nothing inside the guest.",
                      ru: "\(name) отдаётся локальным сервером SideBot: \(url). Движок даёт гостю два диска и adb, а общей папки между iOS и Android нет — поэтому файл не копируется внутрь, а скачивается из гостя: откройте адрес браузером Android (сеть гостя должна видеть этот сервер) или заберите файл через adb. Сам SideBot в госте ничего не ставит.",
                      de: "\(name) wird vom lokalen Server von SideBot ausgeliefert: \(url). Die Laufzeit gibt dem Gast zwei Datenträger und adb, aber keinen gemeinsamen Ordner zwischen iOS und Android — die Datei wird also nicht hineinkopiert, sondern im Gast heruntergeladen: die Adresse im Browser von Android öffnen (das Netz des Gasts muss diesen Server erreichen) oder die Datei über adb holen. SideBot selbst installiert im Gast nichts.")
    }

    private var importCard: some View {
        Button {
            showImporter = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Імпорт .apk", "Import .apk"))
                        .font(.headline)
                    Text(L10n.t("Сканування: ABI, Dex, нативні бібліотеки", "Scan: ABIs, Dex, native libraries"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.busy { ProgressView() }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
        }
        .buttonStyle(.plain)
        .disabled(store.busy)
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "shippingbox.and.arrow.backward")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(L10n.t("Жодного APK", "No APK yet"))
                .font(.headline)
            Text(L10n.t("Імпортуйте .apk — SideBot покаже, що потрібно, щоб його запустити, і дасть спробувати запуск.",
                        "Import an .apk — SideBot shows what running it would take and offers the attempt."))
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private func row(_ entry: AndroidStore.Entry) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11).fill(Color.green.opacity(0.16))
                Image(systemName: "cube.fill").foregroundStyle(Theme.accent)
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).font(.headline).lineLimit(1)
                Text(entry.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }
}

struct AndroidDetailView: View {
    @ObservedObject private var store = AndroidStore.shared
    let entry: AndroidStore.Entry

    private var report: TLReport? {
        store.entries.first(where: { $0.id == entry.id })?.report ?? entry.report
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let report {
                    verdictCard(report)
                    facts(report)
                    if let libraries = report.libraries, !libraries.isEmpty {
                        librariesSection(libraries)
                    }
                } else {
                    Text(L10n.t("Звіту немає.", "No report.")).foregroundStyle(.secondary)
                }

                Button {
                    store.attemptInterp = false
                    store.attempt = entry
                } label: {
                    Label(L10n.t("Спробувати запуск (JIT → інтерпретатор)", "Try running it (JIT → interpreter)"),
                          systemImage: "play.circle.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.accent.opacity(0.18)))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)

                Button {
                    store.attemptInterp = true
                    store.attempt = entry
                } label: {
                    Label(L10n.t("Запуск без JIT (інтерпретатор DEX)", "Run without JIT (DEX interpreter)"),
                          systemImage: "cpu")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.16)))
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                Text(L10n.t("Без JIT arm64-бібліотеки APK не завантажуються (їм потрібен MAP_JIT). Режим без JIT виконує класи APK у вбудованому інтерпретаторі Dalvik: без виконуваної пам'яті й без втручання інших застосунків.",
                            "Without JIT the APK's arm64 libraries are not loaded (they need MAP_JIT). The no-JIT mode runs the APK's classes in the built-in Dalvik interpreter: no executable memory and no other app involved."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Button {
                    _ = store.rescan(entry)
                } label: {
                    Label(L10n.t("Пересканувати", "Scan again"), systemImage: "arrow.clockwise")
                        .font(.footnote)
                }
            }
            .padding(16)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func verdictCard(_ report: TLReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: report.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(report.ok ? Theme.accent : .orange)
                Text(SideBotAndroidText.clean(report.verdict)).font(.headline)
            }
            Text(SideBotAndroidText.clean(report.summary)).font(.footnote).foregroundStyle(.secondary)
            if let engine = report.engine {
                Text(L10n.t("Рушій: \(engine)", "Engine: \(engine)", ru: "Движущий: \(engine)", de: "Fahrer: \(engine)")).font(.caption2.monospaced())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private func facts(_ report: TLReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fact("ABI", report.abis.isEmpty ? "—" : report.abis.joined(separator: ", "))
            fact("Dex", "\(report.dexCount) · \(ByteCountFormatter.string(fromByteCount: report.dexBytes, countStyle: .file))")
            fact(L10n.t("Маніфест", "Manifest"), report.hasManifest ? "✓" : "—")
            fact(L10n.t("Нативні бібліотеки", "Native libraries"), "\(report.libraries?.count ?? 0)")
            if let systemLibraries = report.systemLibraries, !systemLibraries.isEmpty {
                fact(L10n.t("Системні", "System"), systemLibraries.joined(separator: ", "))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private func fact(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key).font(.caption).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func librariesSection(_ libraries: [TLLibrary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("Бібліотеки", "Libraries")).font(.headline)
            ForEach(libraries) { library in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(library.name).font(.caption.monospaced()).lineLimit(1)
                        Spacer()
                        Text(library.status).font(.caption2).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text(library.abi).font(.caption2).foregroundStyle(.secondary)
                        if let layout = library.layout { Text(layout).font(.caption2).foregroundStyle(.secondary) }
                        if let bytes = library.bytes {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if let notes = library.notes, !notes.isEmpty {
                        Text(notes.map { SideBotAndroidText.clean($0) }.joined(separator: " · ")).font(.caption2).foregroundStyle(.orange)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card.opacity(0.7)))
            }
        }
    }
}

/// Full-screen experimental run: the engine's attempt, its frames and its log.
struct AndroidAttemptView: View {
    let entry: AndroidStore.Entry
    var interpOnly: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var image: CGImage?
    @State private var log = ""
    @State private var frames = 0
    @State private var finished = false
    @State private var timer: Timer?
    @State private var generation: UInt64 = 0
    @State private var frameSize = CGSize(width: 720, height: 1280)
    @State private var copied = false

    /// No bar over the attempt (IMG_3228, #52090, #52106): the guest gets the screen, the log stays reachable at the
    /// bottom with a one-tap «Копіювати», and the way out is the same draggable glass «Назад» the .ipa guest uses.
    private var logHeight: CGFloat {
        if image == nil && finished { return 320 }
        return image == nil ? 200 : 150
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                if let image {
                    GeometryReader { proxy in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        let point = guestPoint(value.location, in: proxy.size)
                                        TLBridge.sendTouch(action: value.translation == .zero ? 0 : 2,
                                                           x: point.x, y: point.y)
                                    }
                                    .onEnded { value in
                                        let point = guestPoint(value.location, in: proxy.size)
                                        TLBridge.sendTouch(action: 1, x: point.x, y: point.y)
                                    }
                            )
                    }
                } else {
                    VStack(spacing: 12) {
                        if finished {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                        }
                        Text(finished
                             ? L10n.t("Кадрів не було — лог нижче.", "No frames were produced — the log is below.")
                             : L10n.t("Запускаю гостьові бібліотеки…", "Starting the guest libraries…"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !log.isEmpty {
                    logPanel
                }
            }
            FullScreenBackButton {
                TLBridge.attemptStop()
                TLBridge.attemptReset()
                dismiss()
            }
        }
        .statusBarHidden(true)
        .onAppear(perform: start)
        .onDisappear {
            timer?.invalidate()
            TLBridge.attemptStop()
        }
    }

    private var logPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(entry.name) · \(interpOnly ? L10n.t("без JIT", "no JIT") : "JIT") · \(frames) fps\(finished ? L10n.t(" · завершено", " · done") : "")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button {
                    UIPasteboard.general.string = log
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                } label: {
                    Label(copied ? L10n.t("Скопійовано", "Copied") : L10n.t("Копіювати", "Copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(copied ? Color.green.opacity(0.22) : Color.white.opacity(0.12)))
                        .foregroundStyle(copied ? Color.green : Color.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("Копіювати лог", "Copy the log"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ScrollView {
                Text(log)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: logHeight - 40)
            .background(Color.white.opacity(0.04))
        }
        .background(.ultraThinMaterial)
    }

    private func start() {
        TLBridge.attemptReset()
        let started = interpOnly
            ? TLBridge.attemptStartInterp(paths: [entry.apkURL.path], seconds: 60)
            : TLBridge.attemptStart(paths: [entry.apkURL.path], seconds: 60)
        guard started else {
            log = L10n.t("Рушій SideBot Android відмовився стартувати.", "The SideBot Android engine refused to start.")
            finished = true
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { _ in
            Task { @MainActor in
                frames = TLBridge.attemptFrames()
                if let frame = TLBridge.nextFrame(lastGeneration: &generation) {
                    image = frame.image
                    frameSize = CGSize(width: frame.image.width, height: frame.image.height)
                }
                if TLBridge.attemptDone().done {
                    finished = true
                    log = SideBotAndroidText.clean(TLBridge.attemptLog() ?? "")
                    timer?.invalidate()
                }
            }
        }
    }

    private func guestPoint(_ location: CGPoint, in size: CGSize) -> CGPoint {
        guard size.width > 0, size.height > 0 else { return location }
        let scaleX = frameSize.width / size.width
        let scaleY = frameSize.height / size.height
        return CGPoint(x: location.x * scaleX, y: location.y * scaleY)
    }
}
