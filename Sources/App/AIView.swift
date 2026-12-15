import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

#if canImport(FoundationModels)
import FoundationModels
#endif

/// What the Linux tab is showing below its title: the terminal, the AI, or the file browser. The terminal's own
/// input bar switches between Shell and AI without leaving the pane.
enum LinuxPane: String, CaseIterable, Identifiable {
    case terminal
    case ai
    case files

    var id: String { rawValue }

    var title: String {
        switch self {
        case .terminal: return L10n.t("Термінал", "Terminal")
        case .ai: return "AI"
        case .files: return L10n.t("Файли", "Files")
        }
    }

    var symbol: String {
        switch self {
        case .terminal: return "terminal"
        case .ai: return "brain"
        case .files: return "folder"
        }
    }
}

@MainActor
final class LinuxPaneStore: ObservableObject {
    static let shared = LinuxPaneStore()
    @Published var pane: LinuxPane = .terminal
    /// The terminal's input mode: a shell command or a question for the local model.
    @Published var inputIsAI = false
    private init() {}
}

/// One downloadable offline model.
struct AIModel: Identifiable, Hashable {
    var id: String
    var name: String
    var sizeLabel: String
    var url: String
    var note: String

    var fileName: String { (url as NSString).lastPathComponent }
}

/// The offline AI of the Linux tab.
///
/// Two engines are aimed at, and the app says which one is actually here:
/// * **Apple FoundationModels** (iOS 26+, `canImport(FoundationModels)`) — in-process, no download.
/// * **llama.cpp on Metal** — needs the engine and a `.gguf`. This build downloads and keeps the `.gguf` files and
///   reports the engine as not linked instead of pretending to generate text.
@MainActor
final class AIStore: ObservableObject {
    static let shared = AIStore()

    @Published var messages: [AIMessage] = []
    @Published var status = ""
    @Published private(set) var progress: [String: Double] = [:]
    @Published var selectedModel: String?
    @Published var busy = false

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var delegates: [String: ModelDownloader] = [:]
    // The session has to outlive the call: a released URLSession cancels the tasks it owns.
    private var sessions: [String: URLSession] = [:]

    private init() {
        selectedModel = installedModels.first?.id
    }

    var modelsDirectory: URL {
        let url = RuntimePaths.documents.appendingPathComponent("AI/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static let catalog: [AIModel] = [
        AIModel(id: "smollm2-360m",
                name: "SmolLM2 360M Instruct",
                sizeLabel: "≈ 0.3 GB",
                url: "https://huggingface.co/bartowski/SmolLM2-360M-Instruct-GGUF/resolve/main/SmolLM2-360M-Instruct-Q4_K_M.gguf",
                note: L10n.t("найшвидший, для коротких відповідей", "the fastest, for short answers")),
        AIModel(id: "qwen25-05b",
                name: "Qwen 2.5 0.5B Instruct",
                sizeLabel: "≈ 0.4 GB",
                url: "https://huggingface.co/bartowski/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf",
                note: L10n.t("жвавий, добре тримає інструкції", "lively, follows instructions well")),
        AIModel(id: "qwen25-15b",
                name: "Qwen 2.5 1.5B Instruct",
                sizeLabel: "≈ 1.1 GB",
                url: "https://huggingface.co/bartowski/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/Qwen2.5-1.5B-Instruct-Q4_K_M.gguf",
                note: L10n.t("розумніший, повільніший", "smarter, slower")),
        AIModel(id: "llama32-1b",
                name: "Llama 3.2 1B Instruct",
                sizeLabel: "≈ 0.8 GB",
                url: "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf",
                note: L10n.t("загальні задачі", "general tasks")),
        AIModel(id: "gemma2-2b",
                name: "Gemma 2 2B IT",
                sizeLabel: "≈ 1.6 GB",
                url: "https://huggingface.co/bartowski/gemma-2-2b-it-GGUF/resolve/main/gemma-2-2b-it-Q4_K_M.gguf",
                note: L10n.t("найбільша з каталогу", "the largest in the catalog")),
    ]

    var installedModels: [AIModel] {
        AIStore.catalog.filter { FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent($0.fileName).path) }
    }

    var customModels: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: modelsDirectory.path)) ?? []
        return files.filter { $0.hasSuffix(".gguf") }.sorted()
    }

    var engineStatus: String { AIEngine.status }

    func isInstalled(_ model: AIModel) -> Bool {
        FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent(model.fileName).path)
    }

    func progress(for model: AIModel) -> Double? { progress[model.id] }

    func download(_ model: AIModel) {
        guard let url = URL(string: model.url) else { return }
        status = L10n.t("Завантажую \(model.name)…", "Downloading \(model.name)…", ru: "Загружаю \(model.name)…", de: "\(model.name) wird geladen…")
        progress[model.id] = 0
        let downloader = ModelDownloader(model: model) { [weak self] value in
            Task { @MainActor in self?.progress[model.id] = value }
        } completion: { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.progress.removeValue(forKey: model.id)
                switch result {
                case .success(let temporary):
                    let destination = self.modelsDirectory.appendingPathComponent(model.fileName)
                    try? FileManager.default.removeItem(at: destination)
                    do {
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        self.status = L10n.t("\(model.name) завантажено", "\(model.name) downloaded", ru: "\(model.name) загружен", de: "\(model.name) geladen")
                        self.selectedModel = model.id
                    } catch {
                        self.status = error.localizedDescription
                    }
                case .failure(let error):
                    self.status = error.localizedDescription
                }
                self.tasks.removeValue(forKey: model.id)
                self.delegates.removeValue(forKey: model.id)
                self.sessions[model.id]?.finishTasksAndInvalidate()
                self.sessions.removeValue(forKey: model.id)
            }
        }
        let session = URLSession(configuration: .default, delegate: downloader, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        delegates[model.id] = downloader
        sessions[model.id] = session
        tasks[model.id] = task
        task.resume()
    }

    func cancel(_ model: AIModel) {
        tasks[model.id]?.cancel()
        tasks.removeValue(forKey: model.id)
        delegates.removeValue(forKey: model.id)
        progress.removeValue(forKey: model.id)
        status = L10n.t("Завантаження скасовано", "The download is cancelled")
    }

    func remove(_ model: AIModel) {
        try? FileManager.default.removeItem(at: modelsDirectory.appendingPathComponent(model.fileName))
        status = L10n.t("\(model.name) видалено", "\(model.name) removed", ru: "\(model.name) удалено", de: "\(model.name) gelöscht")
    }

    func importModel(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let destination = modelsDirectory.appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: url, to: destination)
            status = L10n.t("Модель додано: \(url.lastPathComponent)", "Model added: \(url.lastPathComponent)", ru: "Модель добавлена: \(url.lastPathComponent)", de: "Modell hinzugefügt: \(url.lastPathComponent)")
        } catch {
            status = error.localizedDescription
        }
    }

    func ask(_ prompt: String) async {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messages.append(AIMessage(role: .user, text: trimmed))
        busy = true
        defer { busy = false }
        let answer = await AIEngine.answer(trimmed)
        messages.append(AIMessage(role: .assistant, text: answer))
    }
}

struct AIMessage: Identifiable, Equatable {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role
    var text: String
}

/// The engines, and exactly what each can do here.
enum AIEngine {
    static var status: String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if SystemLanguageModel.default.isAvailable {
                return L10n.t("Apple FoundationModels · працює в процесі", "Apple FoundationModels · runs in process")
            }
            return L10n.t("Apple FoundationModels є, але модель недоступна (потрібен Apple Intelligence)",
                          "Apple FoundationModels is present, but the model is unavailable (Apple Intelligence is needed)")
        }
        #endif
        if isLlamaLinked {
            return L10n.t("llama.cpp підключено · Metal", "llama.cpp is linked · Metal")
        }
        return L10n.t("Локальний рушій не підключений: FoundationModels потребує iOS 26, llama.cpp у цій збірці немає. Моделі .gguf завантажуються й лежать готові.",
                      "No local engine is linked: FoundationModels needs iOS 26 and this build carries no llama.cpp. The .gguf models still download and stay ready.")
    }

    static var isLlamaLinked: Bool {
        dlopen("llama.framework/llama", RTLD_LAZY | RTLD_NOLOAD) != nil || NSClassFromString("LlamaContext") != nil
    }

    static func answer(_ prompt: String) async -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if !SystemLanguageModel.default.isAvailable {
                return L10n.t("Apple Intelligence недоступний на цьому пристрої — увімкніть його в Налаштуваннях.",
                              "Apple Intelligence is unavailable on this device — turn it on in Settings.")
            }
            do {
                let session = LanguageModelSession()
                let response = try await session.respond(to: prompt)
                return response.content
            } catch {
                return L10n.t("FoundationModels не відповів: \(error.localizedDescription)", "FoundationModels did not answer: \(error.localizedDescription)", ru: "FoundationModels не ответил: \(error.localizedDescription)", de: "FoundationModels hat nicht geantwortet: \(error.localizedDescription)")
            }
        }
        #endif
        return L10n.t("""
        Локальний AI ще не підключений у цій збірці.
        Що є насправді: моделі .gguf (SmolLM2, Qwen, Llama, Gemma) завантажуються у Documents/AI/Models і можуть бути обрані; \
        рушій llama.cpp (Metal) і Apple FoundationModels — окремі кроки, і жоден із них не ввімкнений тут.
        Поки що я можу виконати команду в Терміналі: напишіть її там, і вона піде в Kernarium.
        """,
        """
        The local AI is not linked in this build yet.
        What is real: the .gguf models (SmolLM2, Qwen, Llama, Gemma) download into Documents/AI/Models and can be chosen; \
        the llama.cpp (Metal) engine and Apple FoundationModels are separate steps, and neither is enabled here.
        For now the Terminal still runs commands: type one there and it goes to Kernarium.
        """)
    }
}

/// A download with progress; the file lands in a temporary URL that the store moves into place.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    private let model: AIModel
    private let onProgress: (Double) -> Void
    private let completion: (Result<URL, Error>) -> Void

    init(model: AIModel,
         onProgress: @escaping (Double) -> Void,
         completion: @escaping (Result<URL, Error>) -> Void) {
        self.model = model
        self.onProgress = onProgress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // The temporary file is removed as soon as this returns, so it is copied out first.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + model.fileName)
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            completion(.success(kept))
        } catch {
            completion(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { completion(.failure(error)) }
    }
}

/// The AI pane: the engine's state, the model manager, and a chat that answers through whatever engine is here.
struct AIView: View {
    @ObservedObject private var store = AIStore.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var chrome = TabChrome.shared
    @State private var input = ""
    @State private var showImporter = false

    var body: some View {
        VStack(spacing: 0) {
            engineCard
            messagesList
            inputBar
        }
        .padding(.bottom, chrome.globalBarVisible ? 74 : 30)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data, .data]) { result in
            if case .success(let url) = result { store.importModel(from: url) }
        }
    }

    private var engineCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "brain").foregroundStyle(Theme.accent)
                Text(store.engineStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(AIStore.catalog) { model in
                        modelChip(model)
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label(L10n.t("Свій .gguf", "Own .gguf"), systemImage: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !store.status.isEmpty {
                Text(store.status).font(.system(size: 10)).foregroundStyle(Theme.accent)
            }
            if !store.customModels.isEmpty {
                Text(store.customModels.joined(separator: " · "))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func modelChip(_ model: AIModel) -> some View {
        let installed = store.isInstalled(model)
        let progress = store.progress(for: model)
        return Button {
            if installed {
                store.selectedModel = model.id
            } else if progress != nil {
                store.cancel(model)
            } else {
                store.download(model)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: installed ? (store.selectedModel == model.id ? "checkmark.circle.fill" : "circle.dashed")
                                            : (progress != nil ? "xmark.circle" : "arrow.down.circle"))
                    .font(.system(size: 12, weight: .semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Text(progress.map { "\(Int($0 * 100))%" } ?? model.sizeLabel)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(installed ? Theme.accent.opacity(0.18) : Color.white.opacity(0.06)))
            .overlay(Capsule().stroke(installed ? Theme.accent.opacity(0.4) : Color.clear))
            .foregroundStyle(installed ? Theme.accent : .white)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if installed {
                Button(role: .destructive) { store.remove(model) } label: {
                    Label(L10n.t("Видалити модель", "Remove the model"), systemImage: "trash")
                }
            } else {
                Button { store.download(model) } label: {
                    Label(L10n.t("Завантажити", "Download"), systemImage: "arrow.down.circle")
                }
            }
        }
    }

    private var messagesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if store.messages.isEmpty {
                        Text(L10n.t("Запитайте що-небудь — відповідь дасть той рушій, який реально є в збірці.",
                                    "Ask anything — the answer comes from whichever engine the build really has."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    }
                    ForEach(store.messages) { message in
                        HStack {
                            if message.role == .user { Spacer(minLength: 40) }
                            Text(message.text)
                                .font(.system(size: 12.5))
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 12)
                                    .fill(message.role == .user ? Theme.accent.opacity(0.18) : Color.white.opacity(0.06)))
                                .foregroundStyle(.white)
                            if message.role == .assistant { Spacer(minLength: 40) }
                        }
                        .padding(.horizontal, 12)
                        .id(message.id)
                    }
                    if store.busy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.t("думаю…", "thinking…")).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                    }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: store.messages.count) { _, _ in
                if let last = store.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField(L10n.t("Запитання до локального AI", "A question for the local AI"), text: $input)
                .font(.system(size: 12.5))
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                .onSubmit { send() }
            Button {
                send()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
            .disabled(store.busy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.background)
    }

    private func send() {
        let value = input
        input = ""
        Task { await store.ask(value) }
    }
}
