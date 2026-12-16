import Foundation
import llama

/// Local text generation through llama.cpp, linked as the prebuilt `llama.framework` (scripts/fetch-llama.sh).
///
/// One model is kept loaded at a time. The engine runs on its own serial queue; callers invoke `generate` from a
/// background task. If the Metal path cannot load a model the same file is retried on the CPU, so a GPU problem
/// degrades speed instead of breaking the chat.
final class LlamaEngine {
    static let shared = LlamaEngine()

    struct EngineError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let queue = DispatchQueue(label: "com.sidebot.llama", qos: .userInitiated)
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var vocab: OpaquePointer?
    private var loadedPath: String?

    /// llama_backend_init() once per process.
    private static let backendReady: Void = {
        llama_backend_init()
    }()

    private init() {}

    /// The framework is linked into the app, so every call below goes to real llama.cpp code.
    static var isLinked: Bool { true }

    var loadedModelPath: String? {
        queue.sync { loadedPath }
    }

    /// Releases the loaded model; the next generate call loads its file again.
    func unload() {
        queue.sync {
            unloadLocked()
        }
    }

    private func unloadLocked() {
        if let context {
            llama_free(context)
            self.context = nil
        }
        if let model {
            llama_model_free(model)
            self.model = nil
        }
        vocab = nil
        loadedPath = nil
    }

    /// Runs one chat completion over `messages` (oldest first) and returns the generated text.
    func generate(modelPath: String,
                  messages: [(role: String, content: String)],
                  maxTokens: Int = 400) throws -> String {
        try queue.sync {
            _ = Self.backendReady
            try loadLocked(path: modelPath)
            guard let model, let context, let vocab else {
                throw EngineError(message: L10n.t("Модель не завантажена.", "The model is not loaded."))
            }
            let prompt = try Self.chatPrompt(model: model, messages: messages)
            let tokens = try Self.tokenize(vocab: vocab, text: prompt)
            guard !tokens.isEmpty else {
                throw EngineError(message: L10n.t("Порожній запит.", "Empty prompt."))
            }

            llama_memory_clear(llama_get_memory(context), true)
            guard let batch = llama_batch_ext_init(context) else {
                throw EngineError(message: L10n.t("llama.cpp не виділив batch.", "llama.cpp could not allocate a batch."))
            }
            defer { llama_batch_ext_free(batch) }

            var position: Int32 = 0
            let chunk = 256
            var index = 0
            while index < tokens.count {
                let end = min(tokens.count, index + chunk)
                llama_batch_ext_clear(batch)
                var lastIndex: Int32 = -1
                for i in index..<end {
                    let idx = llama_batch_ext_add_token(batch, 0, tokens[i])
                    if idx < 0 {
                        throw EngineError(message: "llama.cpp: token \(i) was rejected (\(idx))")
                    }
                    var pos = position
                    _ = llama_batch_ext_set_pos(batch, idx, &pos)
                    position += 1
                    lastIndex = idx
                }
                if lastIndex >= 0 {
                    _ = llama_batch_ext_set_output_logits(batch, lastIndex, true)
                }
                let rc = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
                if rc < 0 {
                    throw EngineError(message: "llama.cpp: decode failed (\(rc))")
                }
                index = end
            }

            guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
                throw EngineError(message: L10n.t("llama.cpp не створив sampler.", "llama.cpp could not create a sampler."))
            }
            defer { llama_sampler_free(sampler) }
            llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40))
            llama_sampler_chain_add(sampler, llama_sampler_init_top_p(0.95, 1))
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.7))
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 1...UInt32.max)))

            var output = ""
            var produced = 0
            while produced < maxTokens {
                let token = llama_sampler_sample(sampler, context, -1)
                if llama_vocab_is_eog(vocab, token) { break }
                llama_sampler_accept(sampler, token)
                output += Self.tokenText(vocab: vocab, token: token)
                if output.utf8.count > 16_000 { break }

                llama_batch_ext_clear(batch)
                let idx = llama_batch_ext_add_token(batch, 0, token)
                if idx < 0 { break }
                var pos = position
                _ = llama_batch_ext_set_pos(batch, idx, &pos)
                position += 1
                _ = llama_batch_ext_set_output_logits(batch, idx, true)
                let rc = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
                if rc < 0 { break }
                produced += 1
            }
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func loadLocked(path: String) throws {
        if loadedPath == path, model != nil, context != nil { return }
        unloadLocked()
        guard FileManager.default.fileExists(atPath: path) else {
            throw EngineError(message: L10n.t("Файл моделі не знайдено: \(path)", "Model file not found: \(path)"))
        }
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = 99
        var loaded = path.withCString { llama_model_load_from_file($0, modelParams) }
        if loaded == nil {
            // Metal refused the model (or the device cannot give it GPU memory): run on the CPU instead.
            modelParams.n_gpu_layers = 0
            loaded = path.withCString { llama_model_load_from_file($0, modelParams) }
        }
        guard let loaded else {
            throw EngineError(message: L10n.t("llama.cpp не зміг завантажити модель \(URL(fileURLWithPath: path).lastPathComponent).",
                                               "llama.cpp could not load \(URL(fileURLWithPath: path).lastPathComponent)."))
        }
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = 2048
        contextParams.n_batch = 512
        let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount)))
        contextParams.n_threads = threads
        contextParams.n_threads_batch = threads
        guard let ctx = llama_init_from_model(loaded, contextParams) else {
            llama_model_free(loaded)
            throw EngineError(message: L10n.t("llama.cpp не зміг створити контекст.", "llama.cpp could not create a context."))
        }
        guard let v = llama_model_get_vocab(loaded) else {
            llama_free(ctx)
            llama_model_free(loaded)
            throw EngineError(message: L10n.t("llama.cpp не знайшов словник моделі.", "llama.cpp found no vocabulary in the model."))
        }
        self.model = loaded
        self.context = ctx
        self.vocab = v
        self.loadedPath = path
    }

    // MARK: Prompt & tokens

    private static func chatPrompt(model: OpaquePointer, messages: [(role: String, content: String)]) throws -> String {
        var allocated: [UnsafeMutablePointer<CChar>?] = []
        defer { allocated.forEach { free($0) } }
        var chat: [llama_chat_message] = []
        for message in messages {
            let role = strdup(message.role)
            let content = strdup(message.content)
            allocated.append(role)
            allocated.append(content)
            let rolePointer: UnsafePointer<CChar>? = role.map { UnsafePointer($0) }
            let contentPointer: UnsafePointer<CChar>? = content.map { UnsafePointer($0) }
            chat.append(llama_chat_message(role: rolePointer, content: contentPointer))
        }
        let templatePointer = llama_model_chat_template(model, nil)
        let template = templatePointer.map { String(cString: $0) }
        if let template, !template.isEmpty {
            var capacity = 4096
            for message in messages { capacity += message.content.utf8.count * 2 + 64 }
            while capacity < 262_144 {
                var buffer = [CChar](repeating: 0, count: capacity)
                let produced: Int32 = chat.withUnsafeBufferPointer { chatBuffer in
                    template.withCString { templateCString in
                        llama_chat_apply_template(templateCString, chatBuffer.baseAddress, chatBuffer.count,
                                                  true, &buffer, Int32(capacity))
                    }
                }
                if produced > 0 && Int(produced) <= capacity {
                    let bytes = buffer.prefix(Int(produced)).map { UInt8(bitPattern: $0) }
                    return String(decoding: bytes, as: UTF8.self)
                }
                if produced <= 0 { break }
                capacity = Int(produced) + 32
            }
        }
        // The model carries no chat template: ChatML is what the Qwen family expects and other instruct models read.
        var prompt = ""
        for message in messages {
            prompt += "<|im_start|>\(message.role)\n\(message.content)<|im_end|>\n"
        }
        prompt += "<|im_start|>assistant\n"
        return prompt
    }

    private static func tokenize(vocab: OpaquePointer, text: String) throws -> [Int32] {
        var capacity = max(64, text.utf8.count + 32)
        for _ in 0..<4 {
            var tokens = [Int32](repeating: 0, count: capacity)
            let count: Int32 = text.withCString { cString -> Int32 in
                tokens.withUnsafeMutableBufferPointer { tokenBuffer in
                    llama_tokenize(vocab, cString, Int32(strlen(cString)),
                                   tokenBuffer.baseAddress, Int32(capacity), true, true)
                }
            }
            if count > 0 && Int(count) <= capacity {
                return Array(tokens[0..<Int(count)])
            }
            if count < 0 && count != Int32.min {
                capacity = Int(-count) + 8
                continue
            }
            if count == 0 { return [] }
            break
        }
        throw EngineError(message: L10n.t("llama.cpp не токенізував запит.", "llama.cpp could not tokenize the prompt."))
    }

    private static func tokenText(vocab: OpaquePointer, token: Int32) -> String {
        var capacity = 64
        for _ in 0..<4 {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = llama_token_to_piece(vocab, token, &buffer, Int32(capacity), 0, false)
            if count >= 0 {
                let bytes = buffer[0..<Int(count)].map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            let needed = Int(-count)
            if needed <= capacity || needed > 1_000_000 { return "" }
            capacity = needed + 8
        }
        return ""
    }
}
