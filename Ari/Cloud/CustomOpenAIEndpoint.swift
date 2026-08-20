//
//  CustomOpenAIEndpoint.swift
//  Ari
//
//  One provider for any server that speaks the OpenAI HTTP dialect:
//  LM Studio, vLLM, llama.cpp's `llama-server`, LiteLLM, LocalAI, Jan,
//  Ollama's own /v1 shim, Ari's own local inference API, or a private
//  cloud deployment. The user supplies a base URL (and an optional token);
//  models come from GET /v1/models and turns go to POST /v1/chat/completions.
//
//  Deliberately NOT folded into the OpenAI provider: that one is pinned to
//  api.openai.com and carries model-family quirks (Responses API for the pro
//  reasoning models, temperature==1 for gpt-5, vision gated on model prefix)
//  that make no sense for someone else's server.
//

import Foundation

// MARK: - URL shapes

/// Turns whatever the user typed into the API root that `/chat/completions`
/// and `/models` hang off.
///
/// People paste wildly different things here — LM Studio's server log prints
/// `http://192.168.1.42:1234/v1`, its UI shows a bare `localhost:1234`, and
/// plenty of docs quote the full `…/v1/chat/completions`. All of those should
/// work, so normalize instead of demanding one exact form.
enum OpenAICompatibleURL {
    /// Endpoint suffixes users paste by accident; stripped back to the root.
    private static let endpointSuffixes = [
        "/chat/completions", "/completions", "/embeddings", "/models"
    ]

    static func apiRoot(from raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // A bare `host:port` (or plain hostname) is the single most common
        // thing typed here. Assume http:// — validateLocalServiceURL still
        // refuses plaintext to anything that isn't on the user's own network,
        // so this can't silently downgrade a public endpoint.
        let lower = s.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            s = "http://" + s
        }

        while s.hasSuffix("/") { s.removeLast() }
        for suffix in endpointSuffixes where s.lowercased().hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        while s.hasSuffix("/") { s.removeLast() }

        guard let validated = EndpointValidator.validateLocalServiceURL(s) else { return nil }

        // Add the OpenAI version segment unless the user already did. A server
        // mounted under a prefix (`https://gw.example.com/openai/v1`) keeps it.
        if validated.path.lowercased().hasSuffix("/v1") { return validated }
        return validated.appendingPathComponent("v1")
    }

    static func chatCompletions(from raw: String) -> URL? {
        apiRoot(from: raw)?.appendingPathComponent("chat/completions")
    }

    static func models(from raw: String) -> URL? {
        apiRoot(from: raw)?.appendingPathComponent("models")
    }

    /// True when the configured endpoint lives on hardware the user controls
    /// (loopback, their LAN, their tailnet). Drives the Fortress Mode gate.
    static func isPrivate(_ raw: String) -> Bool {
        guard let url = apiRoot(from: raw), let host = url.host?.lowercased() else { return false }
        return EndpointValidator.isLocalOrPrivateHost(host)
    }
}

// MARK: - Settings

/// Everything the custom endpoint provider persists. Kept in one place so the
/// iOS settings pane, the macOS settings pane, the chat picker, Shortcuts, the
/// watch catalog and remote dispatch all read the same keys.
enum CustomEndpointSettings {
    static let baseURLKey = "OpenAICompatible_Base_URL"
    static let selectedModelKey = "SelectedOpenAICompatibleModel"
    static let cachedModelsKey = "OpenAICompatible_Cached_Models"
    static let labelKey = "OpenAICompatible_Label"
    static let nativeToolsKey = "OpenAICompatible_Native_Tools"

    /// LM Studio's out-of-the-box server address.
    static let defaultBaseURL = "http://localhost:1234/v1"

    static var baseURL: String {
        get { UserDefaults.standard.string(forKey: baseURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: baseURLKey) }
    }

    static var selectedModel: String {
        get { UserDefaults.standard.string(forKey: selectedModelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: selectedModelKey) }
    }

    /// Last successful `/v1/models` result. Lets the chat picker, Shortcuts and
    /// the watch offer the full model list without a network round-trip.
    static var cachedModels: [String] {
        get { UserDefaults.standard.stringArray(forKey: cachedModelsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: cachedModelsKey) }
    }

    /// Optional friendly name ("Mac Studio", "Work vLLM") shown in pickers.
    static var label: String {
        get { UserDefaults.standard.string(forKey: labelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: labelKey) }
    }

    /// Optional bearer token. LM Studio ignores it; vLLM, LiteLLM and hosted
    /// gateways usually require one.
    static var apiKey: String? {
        let value = KeychainManager.shared.getString(forKey: KeychainManager.openAICompatibleAPIKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Whether to advertise native `tools` to this endpoint. On by default —
    /// LM Studio and vLLM support it — with an off switch for servers that
    /// accept the field but answer badly.
    static var nativeToolsEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: nativeToolsKey) as? Bool ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: nativeToolsKey) }
    }

    static var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Fortress Mode gate. Unlike Ollama, this provider is only as private as
    /// wherever the user pointed it: `http://192.168.1.42:1234` is self-hosted,
    /// `https://api.some-vendor.com/v1` is a third party wearing the same API.
    static var isPrivateEndpoint: Bool {
        isConfigured && OpenAICompatibleURL.isPrivate(baseURL)
    }

    /// Provider label for pickers — the user's name for it, else the host.
    static var displayLabel: String {
        let custom = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        if let host = OpenAICompatibleURL.apiRoot(from: baseURL)?.host { return host }
        return "Custom Endpoint"
    }
}

// MARK: - Errors

/// Surfaced by the model fetch so the settings pane can show a real reason
/// instead of a generic failure.
enum OpenAICompatibleCheckError: LocalizedError {
    case invalidURL
    case network(String)
    case unauthorized
    case httpStatus(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL. Use http://<host-or-lan-ip>:<port> for a server on your own network (for example http://192.168.1.42:1234), or https:// for anything remote."
        case .network(let detail):
            return "Couldn't reach server: \(detail)"
        case .unauthorized:
            return "Server rejected the credentials (401/403). Add or correct the API key below — LM Studio needs none, vLLM and LiteLLM usually do."
        case .httpStatus(let code):
            return "Server responded with HTTP \(code)"
        case .invalidResponse:
            return "Unexpected response from /v1/models — is this an OpenAI-compatible server? In LM Studio, open the Developer tab and turn the server on."
        }
    }
}

// MARK: - Client

extension CloudModelClient {

    /// Which URLSession to use: local servers commonly run plain HTTP or a
    /// self-signed cert, so they must not go through the pinning session.
    private func session(for url: URL) -> URLSession {
        if let host = url.host?.lowercased(), EndpointValidator.isLocalOrPrivateHost(host) {
            return URLSession.shared
        }
        return PinnedSession.shared
    }

    private func authorized(_ request: inout URLRequest, apiKey: String?) {
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
    }

    // MARK: Model discovery

    /// Non-throwing convenience for background callers (chat picker refresh,
    /// remote-dispatch capability advertisement).
    func fetchOpenAICompatibleModels(baseURL: String, apiKey: String? = nil) async -> [String] {
        (try? await fetchOpenAICompatibleModelsThrowing(baseURL: baseURL, apiKey: apiKey)) ?? []
    }

    /// GET `<base>/models`. Surfaces the real failure reason for the settings UI.
    func fetchOpenAICompatibleModelsThrowing(baseURL: String, apiKey: String? = nil) async throws -> [String] {
        guard let url = OpenAICompatibleURL.models(from: baseURL) else {
            throw OpenAICompatibleCheckError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        authorized(&request, apiKey: apiKey ?? CustomEndpointSettings.apiKey)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session(for: url).data(for: request)
        } catch {
            throw OpenAICompatibleCheckError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw OpenAICompatibleCheckError.unauthorized
            }
            throw OpenAICompatibleCheckError.httpStatus(http.statusCode)
        }

        guard let ids = Self.parseModelListPayload(data) else {
            throw OpenAICompatibleCheckError.invalidResponse
        }
        return ids
    }

    /// Parses the `/v1/models` body. Handles the OpenAI envelope
    /// (`{"data":[{"id":…}]}`), a bare array of objects, and a bare array of
    /// strings — all three appear in the wild across compatible servers.
    static func parseModelListPayload(_ data: Data) -> [String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }

        func ids(from array: [Any]) -> [String] {
            array.compactMap { element in
                if let s = element as? String { return s }
                if let dict = element as? [String: Any] {
                    return (dict["id"] as? String) ?? (dict["name"] as? String)
                }
                return nil
            }
        }

        if let dict = root as? [String: Any] {
            if let array = dict["data"] as? [Any] { return ids(from: array) }
            if let array = dict["models"] as? [Any] { return ids(from: array) }
            return nil
        }
        if let array = root as? [Any] { return ids(from: array) }
        return nil
    }

    // MARK: Chat

    /// Non-streaming turn. Used by callers that just want the finished text
    /// (chat-title generation, Shortcuts one-shots).
    func makeCustomOpenAIRequest(
        prompt: String,
        model: String,
        baseURL: String,
        apiKey: String? = nil,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        guard let url = OpenAICompatibleURL.chatCompletions(from: baseURL) else {
            throw ModelError.invalidURL
        }

        let messages = Self.buildCustomEndpointMessages(
            prompt: prompt,
            history: history,
            imageData: imageData,
            imageDataArray: imageDataArray,
            systemPrompt: systemPrompt,
            tools: []
        )

        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.7,
            "stream": false
        ]

        let data = try await sendCustomEndpointRequest(
            url: url, body: &body, apiKey: apiKey, model: model, streaming: false
        )

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        if let usage = json["usage"] as? [String: Any] {
            if let inputToks = usage["prompt_tokens"] as? Int { self.lastInputTokens = inputToks }
            if let outputToks = usage["completion_tokens"] as? Int { self.lastOutputTokens = outputToks }
        }
        self.lastServedModel = json["model"] as? String

        // Some servers put reasoning in `content` and the answer in
        // `reasoning_content`, or return an empty string with tool calls only.
        let content = (message["content"] as? String) ?? ""
        let toolCalls = (message["tool_calls"] as? [[String: Any]]) ?? []
        let merged = Self.mergeContentWithNativeToolCalls(content: content, toolCalls: toolCalls)
        let trimmed = merged.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ModelError.invalidResponse }
        return trimmed
    }

    /// Streaming turn over SSE — the path every interactive chat uses.
    func makeCustomOpenAIRequestStreaming(
        prompt: String,
        model: String,
        baseURL: String,
        apiKey: String? = nil,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        tools: [[String: Any]] = []
    ) async throws -> String {
        guard let url = OpenAICompatibleURL.chatCompletions(from: baseURL) else {
            throw ModelError.invalidURL
        }

        let messages = Self.buildCustomEndpointMessages(
            prompt: prompt,
            history: history,
            imageData: imageData,
            imageDataArray: imageDataArray,
            systemPrompt: systemPrompt,
            tools: tools
        )

        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.7,
            "stream": true,
            // Optional in the spec and not universally implemented — dropped
            // automatically by the retry below if the server objects.
            "stream_options": ["include_usage": true]
        ]
        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = "auto"
        }

        await setOutput(to: "")
        self.lastServedModel = nil

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 600
        authorized(&request, apiKey: apiKey ?? CustomEndpointSettings.apiKey)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var (bytes, response) = try await session(for: url).bytes(for: request)

        // Not every compatible server accepts the whole modern request. On a
        // 4xx that smells like "I don't know this field", strip the optional
        // extras and try once more rather than failing the user's turn.
        if let http = response as? HTTPURLResponse, Self.suggestsUnsupportedRequestField(http.statusCode) {
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte) }
            let detail = Self.customEndpointErrorMessage(from: errorData)

            body.removeValue(forKey: "stream_options")
            body.removeValue(forKey: "tools")
            body.removeValue(forKey: "tool_choice")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            (bytes, response) = try await session(for: url).bytes(for: request)
            if let retryHTTP = response as? HTTPURLResponse, retryHTTP.statusCode != 200 {
                var retryData = Data()
                for try await byte in bytes { retryData.append(byte) }
                let retryDetail = Self.customEndpointErrorMessage(from: retryData) ?? detail
                throw Self.customEndpointError(status: retryHTTP.statusCode, detail: retryDetail, model: model)
            }
        } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte) }
            throw Self.customEndpointError(
                status: http.statusCode,
                detail: Self.customEndpointErrorMessage(from: errorData),
                model: model
            )
        }

        var fullContent = ""
        var byteBuffer = Data()
        var toolCallAccumulator: [Int: [String: Any]] = [:]
        var sawAnyChunk = false

        for try await byte in bytes {
            byteBuffer.append(byte)
            guard let bufferString = String(data: byteBuffer, encoding: .utf8) else { continue }

            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let rawLine = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
                guard !line.isEmpty, line.hasPrefix("data:") else { continue }

                // Some servers emit `data:{…}` with no space after the colon.
                let jsonString = String(line.dropFirst(5))
                    .trimmingCharacters(in: .whitespaces)
                if jsonString == "[DONE]" { break }

                guard let jsonData = jsonString.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                    continue
                }
                sawAnyChunk = true
                if self.lastServedModel == nil, let served = json["model"] as? String {
                    self.lastServedModel = served
                }

                // An in-band error object can arrive mid-stream (context
                // overflow, model unloaded) — surface it instead of returning
                // a silently truncated answer.
                if let error = json["error"] {
                    let message = (error as? [String: Any])?["message"] as? String
                        ?? (error as? String)
                        ?? "Unknown error"
                    throw ModelError.apiError("Endpoint error: \(message)")
                }

                if let usage = json["usage"] as? [String: Any] {
                    if let inputToks = usage["prompt_tokens"] as? Int { self.lastInputTokens = inputToks }
                    if let outputToks = usage["completion_tokens"] as? Int { self.lastOutputTokens = outputToks }
                }

                if let choices = json["choices"] as? [[String: Any]],
                   let firstChoice = choices.first,
                   let delta = firstChoice["delta"] as? [String: Any] {
                    if let content = delta["content"] as? String, !content.isEmpty {
                        fullContent += content
                        await setOutput(to: fullContent)
                    }
                    if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                        CodeSessionNativeTools.mergeStreamingToolCallDeltas(
                            into: &toolCallAccumulator,
                            deltas: toolDeltas
                        )
                        if fullContent.isEmpty {
                            let names = toolCallAccumulator.values.compactMap {
                                ($0["function"] as? [String: Any])?["name"] as? String
                            }
                            if !names.isEmpty {
                                await setOutput(to: "Calling \(names.joined(separator: ", "))…")
                            }
                        }
                    }
                }
            }

            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        // A server that answered 200 and then streamed nothing parseable is a
        // real failure — reporting "..." would look like the model replied.
        guard sawAnyChunk else {
            throw ModelError.apiError("The endpoint accepted the request but streamed no data. Check that a model is loaded on the server.")
        }

        let nativeToolCalls = CodeSessionNativeTools.finalizedToolCalls(from: toolCallAccumulator)
        let merged = Self.mergeContentWithNativeToolCalls(content: fullContent, toolCalls: nativeToolCalls)
        let trimmed = merged.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmed.isEmpty ? "..." : trimmed)
        return trimmed.isEmpty ? "..." : trimmed
    }

    // MARK: Helpers

    /// Non-streaming POST with the same "retry without optional fields" rescue.
    private func sendCustomEndpointRequest(
        url: URL,
        body: inout [String: Any],
        apiKey: String?,
        model: String,
        streaming: Bool
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600
        authorized(&request, apiKey: apiKey ?? CustomEndpointSettings.apiKey)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session(for: url).data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode != 200 else { return data }

        throw Self.customEndpointError(
            status: http.statusCode,
            detail: Self.customEndpointErrorMessage(from: data),
            model: model
        )
    }

    /// 400/422 from a compatible server usually means "unknown field", which is
    /// worth one retry with the optional extras removed. 404 is not — that's a
    /// wrong path, and retrying the same URL would just fail identically.
    static func suggestsUnsupportedRequestField(_ status: Int) -> Bool {
        status == 400 || status == 422 || status == 501
    }

    /// Pulls a human message out of an OpenAI-style error envelope, a plain
    /// `{"message": …}`, or raw text.
    static func customEndpointErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? [String: Any],
               let message = error["message"] as? String {
                return message
            }
            if let error = json["error"] as? String { return error }
            if let message = json["message"] as? String { return message }
            if let detail = json["detail"] as? String { return detail }
        }
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : String(text.prefix(300))
    }

    static func customEndpointError(status: Int, detail: String?, model: String) -> ModelError {
        switch status {
        case 401, 403:
            return .apiError("Endpoint rejected the credentials (HTTP \(status)). Check the API key in Settings — LM Studio needs none, vLLM and LiteLLM usually do.")
        case 404:
            return .apiError("Endpoint has no model \"\(model)\" at this URL (HTTP 404). Re-run Validate Connection in Settings, or load the model on the server.")
        default:
            if let detail, !detail.isEmpty {
                return .apiError("Endpoint error (HTTP \(status)): \(detail)")
            }
            return .httpError(status)
        }
    }

    /// Builds the `messages` array. Images always go as `image_url` content
    /// blocks — the user attached them deliberately, and there is no model
    /// prefix to gate vision on when the server is someone else's.
    static func buildCustomEndpointMessages(
        prompt: String,
        history: [Chat],
        imageData: Data?,
        imageDataArray: [Data],
        systemPrompt: String,
        tools: [[String: Any]]
    ) -> [[String: Any]] {
        let systemContent = systemPrompt.isEmpty
            ? "You are a helpful assistant named Ari."
            : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"

        var messages: [[String: Any]] = [["role": "system", "content": systemContent]]

        let historyTurns = CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt, tools: tools)
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(historyTurns) {
            let role = chat.role == .user ? "user" : "assistant"
            if role == "user", let historyImages = chat.imageDataArray, !historyImages.isEmpty {
                messages.append([
                    "role": role,
                    "content": contentBlocks(text: chat.content, images: historyImages)
                ])
            } else {
                messages.append(["role": role, "content": chat.content])
            }
        }

        let imagesToProcess = imageDataArray.isEmpty ? (imageData.map { [$0] } ?? []) : imageDataArray
        if imagesToProcess.isEmpty {
            messages.append(["role": "user", "content": prompt])
        } else {
            messages.append([
                "role": "user",
                "content": contentBlocks(text: prompt, images: imagesToProcess)
            ])
        }
        return messages
    }

    private static func contentBlocks(text: String, images: [Data]) -> [[String: Any]] {
        var blocks: [[String: Any]] = [["type": "text", "text": text]]
        for image in images {
            blocks.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(image.base64EncodedString())"]
            ])
        }
        return blocks
    }
}
