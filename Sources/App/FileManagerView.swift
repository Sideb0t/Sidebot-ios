import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// One file or folder the browser lists.
struct FMEntry: Identifiable, Hashable {
    var url: URL
    var name: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?

    var id: URL { url }
}

/// A place the browser can start from: the app's own documents, the Kernarium root, the container and the ROMs.
struct FMRoot: Identifiable, Hashable {
    var id: String
    var title: String
    var url: URL

    @MainActor static func all() -> [FMRoot] {
        let documents = RuntimePaths.documents
        var roots: [FMRoot] = [
            FMRoot(id: "documents", title: L10n.t("Документи", "Documents"), url: documents),
            FMRoot(id: "container", title: L10n.t("Контейнер", "Container"), url: RuntimePaths.applications),
            FMRoot(id: "data", title: L10n.t("Дані ROM", "ROM data"), url: RuntimePaths.data),
            FMRoot(id: "tweaks", title: L10n.t("Твіки", "Tweaks"), url: RuntimePaths.tweaks),
            FMRoot(id: "linux", title: "Linux /root",
                   url: documents.appendingPathComponent("Kernarium/root", isDirectory: true)),
            FMRoot(id: "alpine", title: "Alpine rootfs", url: ISHBridge.shared.rootPath),
        ]
        for profile in RomStore.shared.profiles {
            roots.append(FMRoot(id: "rom-\(profile.id)", title: "ROM · \(profile.name)",
                                url: RomStore.shared.directory(for: profile)))
        }
        return roots
    }
}

@MainActor
final class FileBrowserModel: ObservableObject {
    @Published var root: FMRoot
    @Published var path: [URL] = []
    @Published var entries: [FMEntry] = []
    @Published var query = ""
    @Published var message = ""
    @Published var isSearching = false

    init() {
        root = FMRoot.all()[0]
        load()
    }

    var current: URL { path.last ?? root.url }

    var breadcrumb: String {
        let base = root.url.path
        let full = current.path
        guard full.hasPrefix(base) else { return full }
        let tail = String(full.dropFirst(base.count))
        return root.title + (tail.isEmpty ? "" : tail)
    }

    func select(_ newRoot: FMRoot) {
        root = newRoot
        path = []
        load()
    }

    func load() {
        let fm = FileManager.default
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        let urls = (try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: keys,
                                                options: [.skipsHiddenFiles])) ?? []
        entries = urls.compactMap { url -> FMEntry? in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return FMEntry(url: url,
                           name: url.lastPathComponent,
                           isDirectory: values?.isDirectory ?? false,
                           size: Int64(values?.fileSize ?? 0),
                           modified: values?.contentModificationDate)
        }
        .sorted { left, right in
            if left.isDirectory != right.isDirectory { return left.isDirectory }
            return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
        message = entries.isEmpty ? L10n.t("Порожньо", "Empty") : ""
    }

    func enter(_ entry: FMEntry) {
        guard entry.isDirectory else { return }
        path.append(entry.url)
        load()
    }

    func up() {
        if !path.isEmpty { path.removeLast(); load() }
    }

    var filtered: [FMEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return entries }
        if isSearching {
            // Recursive search, bounded so a deep tree cannot stall the UI.
            var results: [FMEntry] = []
            let fm = FileManager.default
            if let enumerator = fm.enumerator(at: current, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) {
                var visited = 0
                while let url = enumerator.nextObject() as? URL {
                    visited += 1
                    if visited > 4000 { break }
                    guard url.lastPathComponent.lowercased().contains(needle) else { continue }
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                    results.append(FMEntry(url: url, name: url.lastPathComponent,
                                           isDirectory: values?.isDirectory ?? false,
                                           size: Int64(values?.fileSize ?? 0),
                                           modified: values?.contentModificationDate))
                }
            }
            return results
        }
        return entries.filter { $0.name.lowercased().contains(needle) }
    }

    func createFolder(_ name: String) {
        guard !name.isEmpty else { return }
        try? FileManager.default.createDirectory(at: current.appendingPathComponent(name), withIntermediateDirectories: true)
        load()
    }

    func createFile(_ name: String) {
        guard !name.isEmpty else { return }
        let url = current.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        load()
    }

    func rename(_ entry: FMEntry, to name: String) {
        guard !name.isEmpty else { return }
        try? FileManager.default.moveItem(at: entry.url, to: entry.url.deletingLastPathComponent().appendingPathComponent(name))
        load()
    }

    func delete(_ entry: FMEntry) {
        try? FileManager.default.removeItem(at: entry.url)
        load()
    }

    func importFile(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let destination = current.appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: url, to: destination)
            load()
        } catch {
            message = error.localizedDescription
        }
    }

    /// Unpacks an archive beside itself: a `.zip` into a folder of the same name, a `.deb` through the tweak reader.
    func unpack(_ entry: FMEntry) {
        let fm = FileManager.default
        let folder = entry.url.deletingPathExtension()
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            if entry.url.pathExtension.lowercased() == "zip" {
                try fm.unzipItem(at: entry.url, to: folder)
            } else if entry.url.pathExtension.lowercased() == "deb" {
                let payload = try TweaksInstaller.unpack(try Data(contentsOf: entry.url))
                for file in payload.entries where !file.path.contains("..") {
                    var relative = file.path
                    while relative.hasPrefix("./") { relative.removeFirst(2) }
                    let target = folder.appendingPathComponent(relative)
                    try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? file.data.write(to: target)
                }
            } else {
                message = L10n.t("Розпакування підтримує .zip і .deb", "Unpacking supports .zip and .deb")
                return
            }
            load()
            message = L10n.t("Розпаковано у \(folder.lastPathComponent)", "Unpacked into \(folder.lastPathComponent)", ru: "Распаковано в \(folder.lastPathComponent)", de: "Ausgepackt in \(folder.lastPathComponent)")
        } catch {
            message = error.localizedDescription
        }
    }
}

/// The Linux tab's Файли: a real file browser over the app's own file system and the container's folders.
struct FileManagerView: View {
    @StateObject private var browser = FileBrowserModel()
    @State private var showImporter = false
    @State private var preview: FMEntry?
    @State private var renameTarget: FMEntry?
    @State private var newName = ""
    @State private var showCreateFolder = false
    @State private var showCreateFile = false
    @State private var pendingDelete: FMEntry?
    @State private var runOutput: String?
    @State private var running: FMEntry?
    @ObservedObject private var chrome = TabChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            List {
                if browser.filtered.isEmpty {
                    Text(browser.message.isEmpty ? L10n.t("Нічого немає", "Nothing here") : browser.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(browser.filtered) { entry in
                    row(entry)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { browser.load() }
            .padding(.bottom, chrome.globalBarVisible ? 74 : 30)
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                browser.importFile(from: url)
            }
        }
        .sheet(item: $preview) { entry in
            FilePreview(entry: entry) { browser.load() }
                .presentationDetents([.large])
        }
        .sheet(isPresented: Binding(get: { runOutput != nil }, set: { if !$0 { runOutput = nil } })) {
            NavigationStack {
                ScrollView {
                    Text(runOutput ?? "")
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                }
                .background(Theme.background)
                .navigationTitle(running?.name ?? "Linux")
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close", ru: "Закрыть", de: "Schließen")) { runOutput = nil }
                } }
            }
            .presentationDetents([.medium, .large])
        }
        .alert(L10n.t("Нова папка", "New folder"), isPresented: $showCreateFolder) {
            TextField(L10n.t("Назва", "Name"), text: $newName)
            Button(L10n.t("Створити", "Create")) { browser.createFolder(newName); newName = "" }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { newName = "" }
        }
        .alert(L10n.t("Новий файл", "New file"), isPresented: $showCreateFile) {
            TextField(L10n.t("Назва", "Name"), text: $newName)
            Button(L10n.t("Створити", "Create")) { browser.createFile(newName); newName = "" }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { newName = "" }
        }
        .alert(L10n.t("Перейменувати", "Rename"), isPresented: Binding(get: { renameTarget != nil },
                                                                     set: { if !$0 { renameTarget = nil } })) {
            TextField(L10n.t("Нова назва", "New name"), text: $newName)
            Button(L10n.t("Зберегти", "Save")) {
                if let target = renameTarget { browser.rename(target, to: newName) }
                renameTarget = nil
                newName = ""
            }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { renameTarget = nil; newName = "" }
        }
        .confirmationDialog(L10n.t("Видалити \(pendingDelete?.name ?? "")?", "Delete \(pendingDelete?.name ?? "")?"),
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button(L10n.t("Видалити", "Delete"), role: .destructive) {
                if let entry = pendingDelete { browser.delete(entry) }
                pendingDelete = nil
            }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { pendingDelete = nil }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(FMRoot.all()) { root in
                        Button(root.title) { browser.select(root) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "internaldrive")
                        Text(browser.root.title).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .foregroundStyle(Theme.accent)
                }

                Button {
                    browser.up()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .bold))
                        .padding(6)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .disabled(browser.path.isEmpty)

                Spacer()

                Button {
                    showCreateFolder = true
                } label: {
                    Image(systemName: "folder.badge.plus").font(.system(size: 13))
                }
                .buttonStyle(.plain)
                Button {
                    showCreateFile = true
                } label: {
                    Image(systemName: "doc.badge.plus").font(.system(size: 13))
                }
                .buttonStyle(.plain)
                Button {
                    showImporter = true
                } label: {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 13))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField(L10n.t("Пошук", "Search"), text: $browser.query)
                    .font(.system(size: 12))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle(isOn: $browser.isSearching) {
                    Text(L10n.t("всередині", "deep")).font(.system(size: 10))
                }
                .toggleStyle(.button)
                .scaleEffect(0.8)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))

            Text(browser.breadcrumb)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    private func row(_ entry: FMEntry) -> some View {
        Button {
            if entry.isDirectory { browser.enter(entry) } else { preview = entry }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol(for: entry))
                    .font(.system(size: 15))
                    .foregroundStyle(entry.isDirectory ? Theme.accent : Color.white.opacity(0.75))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if !entry.isDirectory { Text(sizeLabel(entry.size)) }
                        if let modified = entry.modified { Text(dateLabel(modified)) }
                    }
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if entry.isDirectory {
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .contextMenu {
            if entry.isDirectory {
                Button { browser.enter(entry) } label: { Label(L10n.t("Відкрити", "Open"), systemImage: "folder") }
            } else {
                Button { preview = entry } label: { Label(L10n.t("Переглянути", "Preview"), systemImage: "eye") }
            }
            Button {
                UIPasteboard.general.string = entry.url.path
            } label: {
                Label(L10n.t("Копіювати шлях", "Copy the path"), systemImage: "doc.on.doc")
            }
            if !entry.isDirectory {
                if Self.isTextFile(entry.url) {
                    Button { preview = entry } label: {
                        Label(L10n.t("Редагувати", "Edit", ru: "Редактировать", de: "Bearbeiten"),
                              systemImage: "square.and.pencil")
                    }
                }
                if ["sh", "py", "bash"].contains(entry.url.pathExtension.lowercased()) {
                    Button {
                        running = entry
                        runOutput = L10n.t("Запускаю…", "Running…", ru: "Запускаю…", de: "Läuft…")
                        Task {
                            var output: String?
                            if await ISHBridge.shared.bootAsync() {
                                output = await ISHBridge.shared.runFile(entry.url)
                            }
                            runOutput = output ?? ISHBridge.shared.lastError ?? "guest kernel is not available"
                        }
                    } label: {
                        Label(L10n.t("Запустити в Linux", "Run in Linux", ru: "Запустить в Linux", de: "In Linux ausführen"),
                              systemImage: "play.circle")
                    }
                }
                Button { SideBotShare.present(items: [entry.url]) } label: {
                    Label(L10n.t("Експорт", "Export"), systemImage: "square.and.arrow.up")
                }
                if ["zip", "deb"].contains(entry.url.pathExtension.lowercased()) {
                    Button { browser.unpack(entry) } label: {
                        Label(L10n.t("Розпакувати", "Unpack"), systemImage: "archivebox")
                    }
                }
            }
            Button { newName = entry.name; renameTarget = entry } label: {
                Label(L10n.t("Перейменувати", "Rename"), systemImage: "pencil")
            }
            Button(role: .destructive) { pendingDelete = entry } label: {
                Label(L10n.t("Видалити", "Delete"), systemImage: "trash")
            }
        }
    }

    static func isTextFile(_ url: URL) -> Bool {
        ["txt", "md", "sh", "py", "js", "json", "plist", "log", "conf", "yml", "yaml", "c", "h", "swift", "rs", "html", "css"]
            .contains(url.pathExtension.lowercased())
    }

    private func symbol(for entry: FMEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        switch entry.url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic": return "photo"
        case "json": return "curlybraces"
        case "plist": return "list.bullet.rectangle"
        case "log", "txt", "md": return "doc.text"
        case "sh", "py", "js", "swift", "c", "h", "rs": return "chevron.left.forwardslash.chevron.right"
        case "zip", "deb", "ipa", "apk": return "archivebox"
        case "gguf": return "brain"
        case "dylib", "framework": return "shippingbox"
        default: return "doc"
        }
    }

    private func sizeLabel(_ size: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    private func dateLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// Open a file: text and plist in an editor, images as pictures, anything else as a size and an Export button.
struct FilePreview: View {
    let entry: FMEntry
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isText = false
    @State private var image: UIImage?
    @State private var jsonNote: String?
    @State private var isDirty = false

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding()
                    }
                } else if isText {
                    TextEditor(text: $text)
                        .font(.system(size: 12, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .background(Theme.background)
                        .onChange(of: text) { _, _ in isDirty = true }
                        .padding(.horizontal, 8)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "doc").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text(sizeText).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                        Button {
                            SideBotShare.present(items: [entry.url])
                        } label: {
                            Label(L10n.t("Експорт", "Export"), systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
                if isText {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.t("Зберегти", "Save")) {
                            try? text.write(to: entry.url, atomically: true, encoding: .utf8)
                            isDirty = false
                            onSave()
                        }
                        // A JSON file is only saved when it still parses.
                        .disabled(isDirty == false || (entry.url.pathExtension.lowercased() == "json" && !isValidJSON))
                    }
                }
            }
            .onAppear(perform: loadPreview)
        }
    }

    private var sizeText: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: entry.size)
    }

    private var isValidJSON: Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }

    private func loadPreview() {
        guard let data = try? Data(contentsOf: entry.url), data.count < 4_000_000 else { return }
        let ext = entry.url.pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains(ext) {
            image = UIImage(data: data)
            return
        }
        if ext == "plist" {
            if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let json = try? JSONSerialization.data(withJSONObject: plist, options: [.prettyPrinted, .sortedKeys]),
               let rendered = String(data: json, encoding: .utf8) {
                text = rendered
                jsonNote = L10n.t("plist показано як JSON", "The plist is shown as JSON")
            }
            isText = !text.isEmpty
            return
        }
        if let string = String(data: data, encoding: .utf8) {
            text = string
            isText = true
        }
    }
}
