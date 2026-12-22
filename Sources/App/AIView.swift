import Combine
import Foundation
import SwiftUI
import UIKit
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
/// The engine that answers is whichever one is really loaded here:
/// * **llama.cpp** (linked as `llama.framework`) on a downloaded `.gguf` — the default once a model is on disk.
/// * **Cloud API** (OpenAI-compatible: Gemini, OpenAI, OpenRouter, DeepSeek, Ollama) with an API key in the Keychain.
/// * **Apple FoundationModels** (iOS 26+) as a fallback when neither is chosen.
/// Both working engines get the local MCP tools (`127.0.0.1:8787/mcp`) when the switch below is on.
@MainActor
final class AIStore: ObservableObject {
    static let shared = AIStore()

    @Published var messages: [AIMessage] = []
    @Published var status = ""
    @Published private(set) var progress: [String: Double] = [:]
    @Published var selectedModel: String?
    @Published var busy = false

    // Cloud provider (OpenAI-compatible), kept in UserDefaults; the key itself lives in the Keychain.
    @Published var useCloud = false
    @Published var cloudPreset = "gemini"
    @Published var cloudBase = ""
    @Published var cloudModel = ""
    @Published var cloudKey = ""
    @Published var mcpToolsEnabled = true

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var delegates: [String: ModelDownloader] = [:]
    // The session has to outlive the call: a released URLSession cancels the tasks it owns.
    private var sessions: [String: URLSession] = [:]

    private init() {
        selectedModel = installedModels.first?.id
        let defaults = UserDefaults.standard
        useCloud = defaults.bool(forKey: "sidebot.ai.useCloud")
        cloudPreset = defaults.string(forKey: "sidebot.ai.cloudPreset") ?? "gemini"
        let preset = AIStore.preset(id: cloudPreset)
        cloudBase = defaults.string(forKey: "sidebot.ai.cloudBase") ?? preset.baseURL
        cloudModel = defaults.string(forKey: "sidebot.ai.cloudModel") ?? preset.model
        cloudKey = AIKeychain.read() ?? ""
        mcpToolsEnabled = defaults.object(forKey: "sidebot.ai.mcpTools") as? Bool ?? true
    }

    static func preset(id: String) -> CloudPreset {
        CloudPreset.all.first { $0.id == id } ?? CloudPreset.all[0]
    }

    func applyPreset(_ id: String) {
        cloudPreset = id
        let preset = AIStore.preset(id: id)
        cloudBase = preset.baseURL
        cloudModel = preset.model
        saveCloudSettings()
    }

    func saveCloudSettings() {
        let defaults = UserDefaults.standard
        defaults.set(useCloud, forKey: "sidebot.ai.useCloud")
        defaults.set(cloudPreset, forKey: "sidebot.ai.cloudPreset")
        defaults.set(cloudBase, forKey: "sidebot.ai.cloudBase")
        defaults.set(cloudModel, forKey: "sidebot.ai.cloudModel")
        defaults.set(mcpToolsEnabled, forKey: "sidebot.ai.mcpTools")
        AIKeychain.save(cloudKey)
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
                note: L10n.t("класична Gemma, стабільна якість", "classic Gemma, steady quality",
                             ru: "классическая Gemma, стабильное качество", de: "klassisches Gemma, stabile Qualität")),
        // Verified 2026-12-22: each URL answered HTTP 200 (application/octet-stream) without a token; sizes are the
        // exact Content-Length values from the Hugging Face CDN.
        AIModel(id: "qwen35-2b",
                name: "Qwen 3.5 2B",
                sizeLabel: "1.28 GB · Q4_K_M",
                url: "https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/resolve/main/Qwen3.5-2B-Q4_K_M.gguf",
                note: L10n.t("нове покоління Qwen для iPhone", "the new Qwen generation for the iPhone",
                             ru: "новое поколение Qwen для iPhone", de: "die neue Qwen-Generation für das iPhone")),
        AIModel(id: "minicpm5-2b",
                name: "MiniCPM5 2B",
                sizeLabel: "1.56 GB · Q4_K_M",
                url: "https://huggingface.co/openbmb/MiniCPM5-2B-GGUF/resolve/main/MiniCPM5-2B-Q4_K_M.gguf",
                note: L10n.t("компактна модель OpenBMB", "the compact OpenBMB model",
                             ru: "компактная модель OpenBMB", de: "das kompakte OpenBMB-Modell")),
        AIModel(id: "lfm25-26b",
                name: "LFM2.5 2.6B",
                sizeLabel: "1.67 GB · Q4_K_M",
                url: "https://huggingface.co/LiquidAI/LFM2.5-2.6B-GGUF/resolve/main/LFM2.5-2.6B-Q4_K_M.gguf",
                note: L10n.t("LiquidAI LFM2.5, швидка на пристрої", "LiquidAI LFM2.5, fast on the device",
                             ru: "LiquidAI LFM2.5, быстрая на устройстве", de: "LiquidAI LFM2.5, schnell auf dem Gerät")),
        AIModel(id: "qwen35-4b",
                name: "Qwen 3.5 4B",
                sizeLabel: "2.74 GB · Q4_K_M",
                url: "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf",
                note: L10n.t("найрозумніша з нового покоління Qwen", "the smartest of the new Qwen generation",
                             ru: "самая умная из нового поколения Qwen", de: "die klügste der neuen Qwen-Generation")),
        AIModel(id: "gemma4-e2b",
                name: "Gemma 4 E2B IT",
                sizeLabel: "3.11 GB · Q4_K_M",
                url: "https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/main/gemma-4-E2B-it-Q4_K_M.gguf",
                note: L10n.t("Google Gemma 4 E2B IT — найбільша в каталозі", "Google Gemma 4 E2B IT — the largest in the catalog",
                             ru: "Google Gemma 4 E2B IT — самая большая в каталоге",
                             de: "Google Gemma 4 E2B IT — die größte im Katalog")),
    ]

    var installedModels: [AIModel] {
        AIStore.catalog.filter { FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent($0.fileName).path) }
    }

    var customModels: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: modelsDirectory.path)) ?? []
        return files.filter { $0.hasSuffix(".gguf") }.sorted()
    }

    var extraModels: [String] {
        let known = Set(AIStore.catalog.map { $0.fileName })
        return customModels.filter { !known.contains($0) }
    }

    /// The `.gguf` on disk the user selected (a catalog model or an imported file).
    var selectedModelFile: URL? {
        if let id = selectedModel {
            if let model = AIStore.catalog.first(where: { $0.id == id }) {
                let url = modelsDirectory.appendingPathComponent(model.fileName)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
            let custom = modelsDirectory.appendingPathComponent(id)
            if FileManager.default.fileExists(atPath: custom.path), id.hasSuffix(".gguf") { return custom }
        }
        if let first = installedModels.first {
            return modelsDirectory.appendingPathComponent(first.fileName)
        }
        return nil
    }

    var selectedModelTitle: String {
        if let id = selectedModel, let model = AIStore.catalog.first(where: { $0.id == id }) { return model.name }
        if let id = selectedModel, id.hasSuffix(".gguf") { return id }
        if let first = installedModels.first { return first.name }
        return L10n.t("модель не вибрано", "no model selected")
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
                        self.useCloud = false
                        self.saveCloudSettings()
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
        let url = modelsDirectory.appendingPathComponent(model.fileName)
        if LlamaEngine.shared.loadedModelPath == url.path { LlamaEngine.shared.unload() }
        try? FileManager.default.removeItem(at: url)
        if selectedModel == model.id {
            selectedModel = installedModels.first(where: { $0.id != model.id })?.id
        }
        status = L10n.t("\(model.name) видалено", "\(model.name) removed", ru: "\(model.name) удалено", de: "\(model.name) gelöscht")
    }

    func removeCustom(_ name: String) {
        let url = modelsDirectory.appendingPathComponent(name)
        if LlamaEngine.shared.loadedModelPath == url.path { LlamaEngine.shared.unload() }
        try? FileManager.default.removeItem(at: url)
        if selectedModel == name {
            selectedModel = installedModels.first?.id
        }
        status = L10n.t("\(name) видалено", "\(name) removed")
    }

    func importModel(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let destination = modelsDirectory.appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: url, to: destination)
            selectedModel = url.lastPathComponent
            useCloud = false
            saveCloudSettings()
            status = L10n.t("Модель додано: \(url.lastPathComponent)", "Model added: \(url.lastPathComponent)", ru: "Модель добавлена: \(url.lastPathComponent)", de: "Modell hinzugefügt: \(url.lastPathComponent)")
        } catch {
            status = error.localizedDescription
        }
    }

    func selectLocal(_ id: String) {
        selectedModel = id
        useCloud = false
        saveCloudSettings()
    }

    func ask(_ prompt: String) async {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let history = messages
        messages.append(AIMessage(role: .user, text: trimmed))
        busy = true
        defer { busy = false }
        let answer = await AIEngine.answer(trimmed, history: history)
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
    @MainActor
    static var status: String {
        let store = AIStore.shared
        if store.useCloud {
            if store.cloudKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.t("Хмарний API вибрано, але ключа немає — введіть ключ або перемкніться на локальну модель.",
                              "Cloud API is selected but there is no key — enter one or switch to a local model.")
            }
            return L10n.t("Хмарний API · \(store.cloudModel)", "Cloud API · \(store.cloudModel)")
                + (store.mcpToolsEnabled ? " · MCP" : "")
        }
        if let _ = store.selectedModelFile {
            return L10n.t("llama.cpp · \(store.selectedModelTitle) · Metal", "llama.cpp · \(store.selectedModelTitle) · Metal")
                + (store.mcpToolsEnabled ? " · MCP" : "")
        }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if SystemLanguageModel.default.isAvailable {
                return L10n.t("Apple FoundationModels · працює в процесі", "Apple FoundationModels · runs in process")
            }
            return L10n.t("Apple FoundationModels є, але модель недоступна (потрібен Apple Intelligence). Завантажте .gguf модель нижче — вона працює без Apple Intelligence.",
                          "Apple FoundationModels is present, but the model is unavailable (Apple Intelligence is needed). Download a .gguf model below — it works without Apple Intelligence.")
        }
        #endif
        return L10n.t("Немає локальної моделі: завантажте .gguf нижче (рушій llama.cpp у збірці) або вкажіть хмарний API-ключ.",
                      "No local model: download a .gguf below (the llama.cpp engine is in the build) or enter a cloud API key.")
    }

    static var isLlamaLinked: Bool { LlamaEngine.isLinked }

    @MainActor
    static func answer(_ prompt: String, history: [AIMessage]) async -> String {
        let store = AIStore.shared
        var tools: [MCPToolInfo] = []
        if store.mcpToolsEnabled {
            tools = await MCPClient.listTools()
        }
        if store.useCloud {
            let key = store.cloudKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                return L10n.t("Вкажіть API-ключ хмарного провайдера в блоці «Хмарний API».",
                              "Enter the cloud provider's API key in the “Cloud API” block.")
            }
            do {
                return try await AIAgent.cloudAnswer(baseURL: store.cloudBase, model: store.cloudModel,
                                                     apiKey: key, history: history, prompt: prompt, tools: tools)
            } catch {
                return L10n.t("Хмарний API: \(error.localizedDescription)", "Cloud API: \(error.localizedDescription)")
            }
        }
        if let file = store.selectedModelFile {
            do {
                return try await AIAgent.localAnswer(modelPath: file.path, history: history,
                                                     prompt: prompt, tools: tools)
            } catch {
                return L10n.t("llama.cpp: \(error.localizedDescription)", "llama.cpp: \(error.localizedDescription)")
            }
        }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if !SystemLanguageModel.default.isAvailable {
                return L10n.t("Apple Intelligence недоступний на цьому пристрої — завантажте .gguf модель нижче або вкажіть хмарний ключ.",
                              "Apple Intelligence is unavailable on this device — download a .gguf model below or enter a cloud key.")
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
        return L10n.t("Локальний AI не вибрано: завантажте модель .gguf або вкажіть хмарний API-ключ.",
                      "No local AI is selected: download a .gguf model or enter a cloud API key.")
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

/// The AI pane: the engine's state, the model manager, the cloud key, MCP tools and a chat that answers through
/// whichever engine is really selected.

/// A piece of an assistant answer: prose, or one fenced code block with its own «Копіювати» (#52991).
struct AISegment: Identifiable {
    enum Kind { case text, code }

    let id: Int
    let kind: Kind
    var text: String
    var language: String = ""

    /// Splits an answer at its ``` fences. An unclosed fence runs to the end, which is what a streamed answer looks
    /// like while it is still arriving, and a fence with no language gives an empty `language`.
    static func split(_ raw: String) -> [AISegment] {
        var segments: [AISegment] = []
        var buffer: [String] = []
        var language = ""
        var inCode = false
        var index = 0
        func flush() {
            let text = buffer.joined(separator: "\n")
            buffer.removeAll()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            segments.append(AISegment(id: index, kind: inCode ? .code : .text, text: text, language: language))
            index += 1
        }
        for line in raw.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                flush()
                if inCode {
                    inCode = false
                    language = ""
                } else {
                    inCode = true
                    language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            buffer.append(line)
        }
        flush()
        return segments
    }
}

/// A code block in an answer: the language, the code itself, one tap that copies it without the fences (#52991),
/// and — for a shell command — one tap that runs it in the terminal so the live output is right there (#53011).
struct AICodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false
    @State private var ran = false

    /// A block whose language says it is a command rather than a piece of a program.
    private var isShell: Bool {
        ["sh", "bash", "zsh", "shell", "console", "terminal", "command", "cmd", "fish"].contains(language.lowercased())
    }

    /// The command as a shell would take it: a leading `$ ` or `> ` prompt is not part of it, and a comment line is
    /// skipped, so a block copied out of a guide runs.
    private var command: String {
        code.components(separatedBy: "\n")
            .map { line -> String in
                var text = line
                while text.hasPrefix("$ ") || text.hasPrefix("> ") { text.removeFirst(2) }
                return text
            }
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("#")
            }
            .joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                if isShell {
                    Button {
                        runInTerminal()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: ran ? "checkmark" : "play.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text(ran ? L10n.t("У терміналі", "In the terminal", ru: "В терминале", de: "Im Terminal")
                                     : L10n.t("В термінал", "To the terminal", ru: "В терминал", de: "Ins Terminal"))
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(ran ? Color.green.opacity(0.22) : Theme.accent.opacity(0.16)))
                        .foregroundStyle(ran ? Color.green : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(command.isEmpty)
                    .accessibilityLabel(L10n.t("Виконати в терміналі", "Run it in the terminal"))
                }
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copied ? L10n.t("Скопійовано", "Copied", ru: "Скопировано", de: "Kopiert")
                                    : L10n.t("Копіювати", "Copy", ru: "Копировать", de: "Kopieren"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(copied ? Color.green.opacity(0.22) : Color.white.opacity(0.10)))
                    .foregroundStyle(copied ? Color.green : Color.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("Копіювати код", "Copy the code"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(white: 0.92))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 9)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.10)))
    }

    /// Runs the block in `KernariumRuntime` and takes the person to the terminal pane, where the output appears.
    /// A block of several lines runs line by line: the shell here takes one command at a time, and the console must
    /// show each answer before the next line goes in.
    private func runInTerminal() {
        let lines = command.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        LinuxPaneStore.shared.inputIsAI = false
        LinuxPaneStore.shared.pane = .terminal
        LinuxSurfaceStore.shared.surface = .linux
        ran = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { ran = false }
        Task { @MainActor in
            for line in lines {
                await KernariumRuntime.shared.submit(line)
            }
        }
    }
}

/// An assistant answer with its code blocks cut out of the prose, so each one can be copied on its own.
struct AIMessageBody: View {
    let text: String

    var body: some View {
        let segments = AISegment.split(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(segments) { segment in
                if segment.kind == .code {
                    AICodeBlock(language: segment.language, code: segment.text)
                } else {
                    Text(segment.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

struct AIView: View {
    @ObservedObject private var store = AIStore.shared
    @ObservedObject private var kernarium = KernariumRuntime.shared
    @ObservedObject private var chrome = TabChrome.shared
    @State private var input = ""
    @State private var showImporter = false
    @State private var showCloud = false

    var body: some View {
        VStack(spacing: 0) {
            engineCard
            inputBar
            messagesList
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
                    ForEach(store.extraModels, id: \.self) { name in
                        customChip(name)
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
            HStack(spacing: 8) {
                modeChip(L10n.t("Локальна модель", "Local model"), active: !store.useCloud) {
                    store.useCloud = false
                    store.saveCloudSettings()
                }
                modeChip(L10n.t("Хмарний API", "Cloud API"), active: store.useCloud) {
                    store.useCloud = true
                    store.saveCloudSettings()
                }
                Button {
                    showCloud.toggle()
                } label: {
                    Image(systemName: showCloud ? "chevron.up.circle" : "gearshape.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                Spacer()
                Toggle(isOn: Binding(get: { store.mcpToolsEnabled },
                                     set: { store.mcpToolsEnabled = $0; store.saveCloudSettings() })) {
                    Text("MCP")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(store.mcpToolsEnabled ? Theme.accent : .secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                Text(store.mcpToolsEnabled ? L10n.t("інструменти MCP:", "MCP tools:") + " 8787" : L10n.t("MCP вимкнено", "MCP off"))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if showCloud {
                Divider().overlay(Color.white.opacity(0.08))
                cloudForm
            }
            if !store.status.isEmpty {
                Text(store.status).font(.system(size: 10)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var cloudForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(selection: Binding(get: { store.cloudPreset },
                                      set: { store.applyPreset($0) })) {
                ForEach(CloudPreset.all) { preset in
                    Text(preset.title).tag(preset.id)
                }
            } label: {
                Text(L10n.t("Провайдер", "Provider")).font(.system(size: 11, weight: .semibold))
            }
            .font(.system(size: 11))
            TextField("Base URL", text: Binding(get: { store.cloudBase },
                                                set: { store.cloudBase = $0 }))
                .font(.system(size: 10, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
            TextField(L10n.t("Модель", "Model"), text: Binding(get: { store.cloudModel },
                                                               set: { store.cloudModel = $0 }))
                .font(.system(size: 10, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
            SecureField(L10n.t("API-ключ (зберігається в Keychain)", "API key (kept in the Keychain)"), text: Binding(get: { store.cloudKey },
                                                                                                                    set: { store.cloudKey = $0 }))
                .font(.system(size: 10, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
            Button {
                store.saveCloudSettings()
                store.status = L10n.t("Хмарний API збережено", "Cloud API saved")
            } label: {
                Text(L10n.t("Зберегти ключ", "Save the key"))
                    .font(.system(size: 11, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Theme.accent.opacity(0.2)))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
            Text(L10n.t("Обидва режими можуть викликати інструменти MCP (127.0.0.1:8787/mcp), коли перемикач MCP увімкнено.",
                        "Both modes can call the MCP tools (127.0.0.1:8787/mcp) while the MCP switch is on."))
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }

    private func modeChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(active ? Theme.accent.opacity(0.2) : Color.white.opacity(0.05)))
                .overlay(Capsule().stroke(active ? Theme.accent.opacity(0.5) : Color.clear))
                .foregroundStyle(active ? Theme.accent : .white.opacity(0.65))
        }
        .buttonStyle(.plain)
    }

    private func modelChip(_ model: AIModel) -> some View {
        let installed = store.isInstalled(model)
        let progress = store.progress(for: model)
        let selected = installed && (store.selectedModel == model.id || (store.selectedModel == nil && store.installedModels.first?.id == model.id))
        return Button {
            if installed {
                store.selectLocal(model.id)
            } else if progress != nil {
                store.cancel(model)
            } else {
                store.download(model)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: installed ? (selected ? "checkmark.circle.fill" : "circle.dashed")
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
            .background(Capsule().fill(selected ? Theme.accent.opacity(0.22) : (installed ? Theme.accent.opacity(0.10) : Color.white.opacity(0.06))))
            .overlay(Capsule().stroke(selected ? Theme.accent.opacity(0.6) : (installed ? Theme.accent.opacity(0.3) : Color.clear)))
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

    private func customChip(_ name: String) -> some View {
        let selected = store.selectedModel == name && !store.useCloud
        return Button {
            store.selectLocal(name)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 11, weight: .semibold))
                Text(name).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(selected ? Theme.accent.opacity(0.22) : Color.white.opacity(0.06)))
            .overlay(Capsule().stroke(selected ? Theme.accent.opacity(0.6) : Color.clear))
            .foregroundStyle(selected ? Theme.accent : .white)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) { store.removeCustom(name) } label: {
                Label(L10n.t("Видалити модель", "Remove the model"), systemImage: "trash")
            }
        }
    }

    private var messagesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if store.messages.isEmpty {
                        Text(L10n.t("Запитайте що-небудь — відповідь дасть вибраний рушій: llama.cpp на завантаженій .gguf або хмарний API.",
                                    "Ask anything — the selected engine answers: llama.cpp on the downloaded .gguf or the cloud API."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    }
                    ForEach(store.messages) { message in
                        HStack {
                            if message.role == .user { Spacer(minLength: 40) }
                            Group {
                                if message.role == .assistant {
                                    // A code block gets its own card and its own one-tap «Копіювати» (#52991).
                                    AIMessageBody(text: message.text)
                                } else {
                                    Text(message.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.white)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12)
                                .fill(message.role == .user ? Theme.accent.opacity(0.18) : Color.white.opacity(0.06)))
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
            TextField(L10n.t("Запитання до AI", "A question for the AI"), text: $input)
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
