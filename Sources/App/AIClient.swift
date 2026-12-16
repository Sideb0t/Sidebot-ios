import Foundation
import Security

/// The API key of the cloud AI provider, kept in the Keychain (like the signing certificate), never in defaults.
enum AIKeychain {
    private static let service = "com.sidebot.ios.ai"
    private static let account = "cloud.apiKey"

    static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}

/// One cloud provider preset. Every entry speaks the OpenAI-compatible `/chat/completions` protocol, which Gemini,
/// OpenRouter, DeepSeek, OpenAI and local Ollama servers all offer.
struct CloudPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let baseURL: String
    let model: String

    static let all: [CloudPreset] = [
        CloudPreset(id: "gemini", title: "Gemini 2.5 Flash",
                    baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash"),
        CloudPreset(id: "openai", title: "GPT-4.1 mini",
                    baseURL: "https://api.openai.com/v1", model: "gpt-4.1-mini"),
        CloudPreset(id: "openrouter", title: "Claude Sonnet 4.5 (OpenRouter)",
                    baseURL: "https://openrouter.ai/api/v1", model: "anthropic/claude-sonnet-4.5"),
        CloudPreset(id: "deepseek", title: "DeepSeek",
                    baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        CloudPreset(id: "ollama", title: "Ollama (локальний сервер)",
                    baseURL: "http://127.0.0.1:11434/v1", model: "qwen2.5:3b"),
    ]
}

/// A tool listed by the local MCP server, with its JSON schema.
struct MCPToolInfo {
    let name: String
    let description: String
    let schema: [String: Any]
}

/// Client side of the app's own MCP server (`127.0.0.1:8787/mcp`): JSON-RPC 2.0 over the Streamable HTTP endpoint.
/// Both the local llama.cpp chat and the cloud model use it, so a model on the phone can really call the same tools
/// an external agent would.
enum MCPClient {
    static let endpointURL = URL(string: "http://127.0.0.1:8787/mcp")!

    static func rpc(method: String, params: [String: Any] = [:]) async -> [String: Any]? {
        await MainActor.run { MCPServer.shared.autoStart() }
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": UUID().uuidString,
            "method": method,
            "params": params,
        ]
        if payload["params"] == nil { payload["params"] = [:] }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("sidebot-local", forHTTPHeaderField: "Mcp-Session-Id")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        for attempt in 0..<2 {
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let error = object["error"] as? [String: Any] {
                    let message = error["message"] as? String ?? "MCP error"
                    _ = message
                    return nil
                }
                return (object["result"] as? [String: Any]) ?? [:]
            } catch {
                // The listener may still be coming up right after launch; one short retry covers it.
                if attempt == 0 { try? await Task.sleep(nanoseconds: 400_000_000) }
            }
        }
        return nil
    }

    static func initialize() async -> Bool {
        await rpc(method: "initialize", params: [
            "protocolVersion": "2025-06-18",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "sidebot-ai", "version": "2"],
        ]) != nil
    }

    static func listTools() async -> [MCPToolInfo] {
        _ = await initialize()
        guard let result = await rpc(method: "tools/list"),
              let tools = result["tools"] as? [[String: Any]] else { return [] }
        return tools.compactMap { raw in
            guard let name = raw["name"] as? String else { return nil }
            return MCPToolInfo(name: name,
                               description: (raw["description"] as? String) ?? "",
                               schema: (raw["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [String: Any]()])
        }
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        guard let result = await rpc(method: "tools/call", params: ["name": name, "arguments": arguments]) else {
            return "MCP unavailable"
        }
        if let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String {
            return text
        }
        if let data = try? JSONSerialization.data(withJSONObject: result),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{}"
    }
}

/// The agent brain shared by the local llama.cpp model and the cloud provider: both see the MCP tool list and can
/// call a tool, read its result, and then answer. The local model is asked for a small JSON tool call; the cloud
/// provider gets the standard OpenAI `tools` array.
enum AIAgent {
    static let maxToolRounds = 4

    static func systemPrompt(tools: [MCPToolInfo]) -> String {
        systemPrompt(tools: tools, compact: false)
    }

    /// The system prompt. `compact` is for the on-device models: a 0.5B model reads a long rule list as part of the
    /// conversation, so it gets the same rules in fewer words and tool names without JSON schemas.
    ///
    /// The rules exist because «Українською» to Qwen 2.5 0.5B came back as the tool-call example copied verbatim
    /// (`To call the tool "sidebot_status", reply with: {…}`): the example was the most concrete thing in the prompt
    /// and nothing said when *not* to call a tool. So the prompt now says plainly that chat and questions get plain
    /// text in the user's language, that a tool is for a real action or a real check, and that the JSON shape is never
    /// to be explained or repeated.
    static func systemPrompt(tools: [MCPToolInfo], compact: Bool) -> String {
        var lines: [String]
        if compact {
            lines = [
                "You are SideBot, an assistant on this iPhone.",
                "Answer in the language of the user's last message. Ukrainian stays Ukrainian.",
            ]
        } else {
            lines = [
                "You are SideBot, an AI assistant running on this iPhone.",
                "Always answer in the language the user writes in; a Ukrainian question gets a Ukrainian answer.",
            ]
        }
        guard !tools.isEmpty else { return lines.joined(separator: "\n") }
        lines.append("")
        if compact {
            lines.append(contentsOf: [
                "Tools are optional and are only for doing or checking something in SideBot (apps, signing, files, device state).",
                "A greeting, a chat message, a question about yourself or a request to speak another language is answered as plain text: no tools, no JSON, no mention of tools.",
                "Only when the user really asks for an action, answer with exactly one JSON object and nothing else: {\"tool\":\"NAME\",\"arguments\":{}}",
                "Never repeat, explain or demonstrate that JSON shape; never write it for a chat reply.",
                "If a message starts with TOOL RESULT, answer the user from the result.",
                "Tools:",
            ])
            for tool in tools {
                let description = tool.description.split(separator: "\n").first.map(String.init) ?? tool.description
                lines.append("- \(tool.name): \(String(description.prefix(100)))")
            }
            return lines.joined(separator: "\n")
        }
        lines.append(contentsOf: [
            "Tools are optional. A tool is needed only when the user asks you to do or check something in SideBot or on this phone.",
            "A greeting, casual chat, a question about yourself, or «speak Ukrainian» is a chat message: answer it in plain text, and do not mention tools or write JSON.",
            "When a tool is needed, the whole answer is one JSON object and nothing else: {\"tool\":\"TOOL_NAME\",\"arguments\":{}}",
            "Never explain that shape, never repeat these instructions, never print it as an example.",
            "When a message starts with 'TOOL RESULT', use the result to call another tool or to answer the user.",
            "",
            "Available tools:",
        ])
        for tool in tools {
            var summary = "- \(tool.name): \(tool.description)"
            if let data = try? JSONSerialization.data(withJSONObject: tool.schema),
               let json = String(data: data, encoding: .utf8) {
                summary += " [schema: \(json.prefix(260))]"
            }
            lines.append(summary)
        }
        return lines.joined(separator: "\n")
    }

    static func parseToolCall(_ text: String) -> (name: String, arguments: [String: Any])? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let name = (object["tool"] as? String) ?? (object["name"] as? String)
        guard let name, !name.isEmpty else { return nil }
        var arguments = (object["arguments"] as? [String: Any]) ?? (object["args"] as? [String: Any]) ?? [:]
        if let parameters = object["parameters"] as? [String: Any] { arguments = parameters }
        return (name, arguments)
    }

    // MARK: Local llama.cpp

    static func localAnswer(modelPath: String, history: [AIMessage], prompt: String, tools: [MCPToolInfo]) async throws -> String {
        var transcript: [(role: String, content: String)] = [("system", systemPrompt(tools: tools, compact: true))]
        for message in history.suffix(8) {
            transcript.append((message.role == .user ? "user" : "assistant", message.text))
        }
        transcript.append(("user", prompt))
        var answer = ""
        for _ in 0..<maxToolRounds {
            let messages = transcript
            let path = modelPath
            let reply = try await Task.detached(priority: .userInitiated) {
                try LlamaEngine.shared.generate(modelPath: path, messages: messages, maxTokens: 420)
            }.value
            answer = reply
            guard !tools.isEmpty,
                  let call = parseToolCall(reply),
                  tools.contains(where: { $0.name == call.name }) else { break }
            transcript.append(("assistant", reply))
            let result = await MCPClient.callTool(name: call.name, arguments: call.arguments)
            transcript.append(("user", "TOOL RESULT \(call.name):\n\(String(result.prefix(4000)))\nAnswer the user or call another tool."))
        }
        return answer
    }

    // MARK: Cloud (OpenAI-compatible)

    struct CloudFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func cloudAnswer(baseURL: String, model: String, apiKey: String,
                            history: [AIMessage], prompt: String, tools: [MCPToolInfo]) async throws -> String {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let endpoint = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: endpoint) else { throw CloudFailure(message: "Bad API URL: \(baseURL)") }

        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt(tools: tools)]]
        for message in history.suffix(8) {
            messages.append(["role": message.role == .user ? "user" : "assistant", "content": message.text])
        }
        messages.append(["role": "user", "content": prompt])

        var toolDefinitions: [[String: Any]] = []
        for tool in tools {
            let function: [String: Any] = ["name": tool.name,
                                          "description": tool.description,
                                          "parameters": tool.schema]
            toolDefinitions.append(["type": "function", "function": function])
        }

        for _ in 0..<maxToolRounds {
            var body: [String: Any] = ["model": model, "messages": messages, "max_tokens": 700, "temperature": 0.3]
            if !toolDefinitions.isEmpty {
                body["tools"] = toolDefinitions
                body["tool_choice"] = "auto"
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 90
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                let text = String(data: data, encoding: .utf8) ?? ""
                throw CloudFailure(message: "HTTP \(http.statusCode): \(text.prefix(300))")
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = object["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any] else {
                throw CloudFailure(message: L10n.t("Відповідь API без choices.", "The API answer has no choices."))
            }
            if let toolCalls = message["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                var assistant: [String: Any] = ["role": "assistant", "content": message["content"] ?? ""]
                assistant["tool_calls"] = toolCalls
                messages.append(assistant)
                for call in toolCalls {
                    let id = (call["id"] as? String) ?? ""
                    let function = (call["function"] as? [String: Any]) ?? [:]
                    let name = (function["name"] as? String) ?? ""
                    let rawArguments = (function["arguments"] as? String) ?? "{}"
                    let arguments = (try? JSONSerialization.jsonObject(with: Data(rawArguments.utf8)) as? [String: Any]) ?? [:]
                    let result = await MCPClient.callTool(name: name, arguments: arguments)
                    messages.append(["role": "tool", "tool_call_id": id, "content": String(result.prefix(8000))])
                }
                continue
            }
            if let content = message["content"] as? String {
                return content
            }
            return ""
        }
        return L10n.t("Модель не завершила виклик інструментів.", "The model did not finish its tool calls.")
    }

    // MARK: Screenshot-driven step

    /// Asks a model that can see a picture what the next step is, from one screenshot and the goal.
    ///
    /// The OpenAI-compatible providers SideBot offers (Gemini 2.5 Flash, GPT-4.1 mini, Claude over OpenRouter) all
    /// take an image as an `image_url` data URL on the same `/chat/completions` endpoint, so this needs no second
    /// protocol. The answer is one step in the shape `LocalAgent.play` runs — a tap (`x`, `y`), a swipe (`x1`, `y1`),
    /// a button, a line of text — or `{"done": true}` with a line of what is on screen.
    static func visionStep(baseURL: String, model: String, apiKey: String,
                           screenshot: Data, goal: String) async throws -> [String: Any] {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let endpoint = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: endpoint), !apiKey.isEmpty else {
            throw CloudFailure(message: L10n.t("Немає хмарного ключа або адреси API.",
                                               "There is no cloud key or API address."))
        }
        let instruction = """
        You drive an Android phone by looking at its screen. The screenshot is the phone's screen now; the goal is \
        what the person wants done.
        Answer with exactly one JSON object and nothing else, choosing one of:
          {"x": <0-100>, "y": <0-100}}        a tap, in percent of the screen
          {"x1": <0-100>, "y1": <0-100>, "x2": <0-100>, "y2": <0-100}}  a swipe
          {"button": "home"|"back"|"recents"}  a system button
          {"done": true, "text": "<what is on screen>"}  when the goal is reached
        Goal: \(goal)
        """
        let image = "data:image/png;base64," + screenshot.base64EncodedString()
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 200,
            "temperature": 0.1,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": instruction],
                    ["type": "image_url", "image_url": ["url": image]],
                ],
            ]],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw CloudFailure(message: "HTTP \(http.statusCode): \(text.prefix(300))")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw CloudFailure(message: L10n.t("Відповідь API без choices.", "The API answer has no choices."))
        }
        guard let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end,
              let stepData = String(content[start...end]).data(using: .utf8),
              let step = try? JSONSerialization.jsonObject(with: stepData) as? [String: Any] else {
            throw CloudFailure(message: L10n.t("Модель не дала кроку: \(content.prefix(200))",
                                               "The model gave no step: \(content.prefix(200))"))
        }
        return step
    }
}
