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

    /// The endpoint serving the current selection. With several configured,
    /// "the" URL/key/label always means the one the selected model lives on.
    static var activeEndpoint: CustomEndpoint? {
        CustomEndpointRegistry.resolve(selectedModel)?.endpoint
            ?? CustomEndpointRegistry.endpoints.first
    }

    /// The model name to send, with the endpoint prefix stripped.
    static var activeModelName: String {
        CustomEndpointRegistry.resolve(selectedModel)?.model ?? selectedModel
    }

    static var baseURL: String {
        get { activeEndpoint?.baseURL ?? (UserDefaults.standard.string(forKey: baseURLKey) ?? "") }
        set {
            // Writing through updates the active endpoint, creating the first
            // one if none exists — keeps the single-endpoint call sites honest.
            if var endpoint = activeEndpoint {
                endpoint.baseURL = newValue
                CustomEndpointRegistry.upsert(endpoint)
            } else {
                let created = CustomEndpoint(baseURL: newValue)
                CustomEndpointRegistry.upsert(created)
            }
            UserDefaults.standard.set(newValue, forKey: baseURLKey)
        }
    }

    static var selectedModel: String {
        get { UserDefaults.standard.string(forKey: selectedModelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: selectedModelKey) }
    }

    /// Last successful `/v1/models` result. Lets the chat picker, Shortcuts and
    /// the watch offer the full model list without a network round-trip.
    /// Every model across every endpoint, as composed `endpointID::model` ids.
    static var cachedModels: [String] {
        get { CustomEndpointRegistry.allComposedModelIDs() }
        set {
            // Legacy single-endpoint writers hand us bare model names for the
            // active endpoint; store them there.
            guard var endpoint = activeEndpoint else { return }
            endpoint.cachedModels = newValue.map {
                CustomEndpointRegistry.resolve($0)?.model ?? $0
            }
            CustomEndpointRegistry.upsert(endpoint)
        }
    }

    /// Optional friendly name ("Mac Studio", "Work vLLM") shown in pickers.
    static var label: String {
        get { UserDefaults.standard.string(forKey: labelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: labelKey) }
    }

    /// Optional bearer token. LM Studio ignores it; vLLM, LiteLLM and hosted
    /// gateways usually require one.
    ///
    /// **Cached deliberately.** A Keychain read is a synchronous XPC round-trip
    /// to securityd, and this is read from timer-driven paths — the 10s device
    /// heartbeat and the 60s model refresh, both of which run on the main
    /// actor. Reading through to the Keychain on every tick is the same
    /// main-thread stall that has beachballed this app before. Written rarely
    /// (only from the settings pane), so cache it and invalidate on write.
    static var apiKey: String? {
        guard let endpoint = activeEndpoint else { return nil }
        return CustomEndpointRegistry.apiKey(for: endpoint)
    }

    /// Drop cached tokens. Call after writing a key in settings.
    static func invalidateAPIKeyCache() {
        for endpoint in CustomEndpointRegistry.endpoints {
            CustomEndpointRegistry.invalidateAPIKeyCache(for: endpoint.id)
        }
    }

    /// Whether to advertise native `tools` to this endpoint. On by default —
    /// LM Studio and vLLM support it — with an off switch for servers that
    /// accept the field but answer badly.
    static var nativeToolsEnabled: Bool {
        get { activeEndpoint?.nativeTools ?? (UserDefaults.standard.object(forKey: nativeToolsKey) as? Bool ?? true) }
        set {
            if var endpoint = activeEndpoint {
                endpoint.nativeTools = newValue
                CustomEndpointRegistry.upsert(endpoint)
            }
            UserDefaults.standard.set(newValue, forKey: nativeToolsKey)
        }
    }

    /// True when ANY endpoint is configured.
    static var isConfigured: Bool {
        CustomEndpointRegistry.endpoints.contains { $0.isConfigured }
    }

    /// Fortress Mode gate. Unlike Ollama, this provider is only as private as
    /// wherever the user pointed it: `http://192.168.1.42:1234` is self-hosted,
    /// `https://api.some-vendor.com/v1` is a third party wearing the same API.
    /// Fortress Mode asks about the provider, but privacy belongs to whichever
    /// endpoint is actually about to be used.
    static var isPrivateEndpoint: Bool {
        activeEndpoint?.isPrivate ?? false
    }

    /// Provider label for pickers — the user's name for it, else the host.
    static var displayLabel: String {
        activeEndpoint?.displayName ?? "Custom Endpoint"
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
            return UnpinnedSession.shared
        }
        return PinnedSession.shared
    }

    /// The bearer key for a request to `baseURL`. A nil `apiKey` used to fall through to the
    /// ACTIVE endpoint's key, so probing or using a second, keyless endpoint (a LAN LM Studio,
    /// another vendor) sent the first one's credential to it, in cleartext over plain http.
    /// The fallback now applies only when `baseURL` is on the active endpoint's own origin.
    nonisolated static func credential(explicit apiKey: String?, baseURL: String,
                                       activeBaseURL: String? = nil, activeKey: String? = nil) -> String? {
        if let apiKey { return apiKey }
        let active = activeBaseURL ?? CustomEndpointSettings.activeEndpoint?.baseURL
        guard let active, let a = URL(string: active.trimmingCharacters(in: .whitespacesAndNewlines)),
              let b = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let ah = a.host?.lowercased(), let bh = b.host?.lowercased(), ah == bh,
              (a.scheme ?? "").lowercased() == (b.scheme ?? "").lowercased(),
              (a.port ?? (a.scheme?.lowercased() == "https" ? 443 : 80)) == (b.port ?? (b.scheme?.lowercased() == "https" ? 443 : 80))
        else { return nil }
        return activeKey ?? CustomEndpointSettings.apiKey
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
        guard let configured = OpenAICompatibleURL.models(from: baseURL) else {
            throw OpenAICompatibleCheckError.invalidURL
        }
        let url = await EndpointValidator.connectionTarget(for: configured)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        authorized(&request, apiKey: Self.credential(explicit: apiKey, baseURL: baseURL))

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
        guard let configured = OpenAICompatibleURL.chatCompletions(from: baseURL) else {
            throw ModelError.invalidURL
        }
        let url = await EndpointValidator.connectionTarget(for: configured)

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
            url: url, body: &body, apiKey: Self.credential(explicit: apiKey, baseURL: baseURL), model: model, streaming: false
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
        guard let configured = OpenAICompatibleURL.chatCompletions(from: baseURL) else {
            throw ModelError.invalidURL
        }
        let url = await EndpointValidator.connectionTarget(for: configured)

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
        authorized(&request, apiKey: Self.credential(explicit: apiKey, baseURL: baseURL))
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
            // A line is only complete at "\n", so decode only then. Decoding the whole pending
            // buffer on EVERY byte made a long newline-free line (a hostile or MITM'd endpoint)
            // quadratic in time. A single pending line is capped too.
            guard byte == 0x0A else {
                if byteBuffer.count > 4 * 1024 * 1024 {
                    throw ModelError.apiError("The endpoint sent an oversized stream line; aborting.")
                }
                continue
            }
            guard let bufferString = String(data: byteBuffer, encoding: .utf8) else { continue }

            var remaining = bufferString
            // "\r\n" is a single Character in Swift, so firstIndex(of: "\n")
            // never finds the end of a CRLF line — match both.
            while let newlineIndex = remaining.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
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
                        guard fullContent.utf8.count + content.utf8.count <= 16 * 1024 * 1024 else {
                            throw ModelError.apiError("The endpoint's reply exceeded 16 MB; aborting.")
                        }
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
        authorized(&request, apiKey: apiKey)   // resolved by the caller (`credential(explicit:baseURL:)`)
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

// MARK: - Multiple endpoints

/// One configured OpenAI-compatible server. Ari supports several at once —
/// LM Studio on the Mac, a vLLM box, a hosted gateway — so each carries its own
/// URL, credentials, tool policy and model list.
struct CustomEndpoint: Codable, Identifiable, Equatable {
    let id: String
    var label: String
    var baseURL: String
    var nativeTools: Bool
    var cachedModels: [String]

    init(id: String = UUID().uuidString, label: String = "", baseURL: String = "",
         nativeTools: Bool = true, cachedModels: [String] = []) {
        self.id = id
        self.label = label
        self.baseURL = baseURL
        self.nativeTools = nativeTools
        self.cachedModels = cachedModels
    }

    /// Keychain account for this endpoint's optional bearer token.
    var keychainKey: String { "ari-openai-compatible-api-key-\(id)" }

    /// Name for pickers: the user's label, else the host, else a placeholder.
    var displayName: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = OpenAICompatibleURL.apiRoot(from: baseURL)?.host { return host }
        return "Custom Endpoint"
    }

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Fortress Mode gate, per endpoint.
    var isPrivate: Bool { isConfigured && OpenAICompatibleURL.isPrivate(baseURL) }
}

/// The set of configured endpoints, and the encoding that lets one
/// `ModelProvider` case address all of them.
///
/// A selected model is stored as `"<endpointID>::<model>"`. `ModelCatalog`
/// already splits its entity ids on the FIRST `"::"`, so a catalog id of
/// `"OpenAI-Compatible::<endpointID>::<model>"` round-trips without changing
/// that parser. A bare model id with no separator is treated as belonging to
/// the first endpoint, which is what every selection saved by 5.12.0 looks like.
enum CustomEndpointRegistry {
    static let endpointsKey = "OpenAICompatible_Endpoints"
    static let separator = "::"

    private static let lock = NSLock()

    static var endpoints: [CustomEndpoint] {
        get {
            lock.lock(); defer { lock.unlock() }
            guard let data = UserDefaults.standard.data(forKey: endpointsKey),
                  let decoded = try? JSONDecoder().decode([CustomEndpoint].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            lock.lock(); defer { lock.unlock() }
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: endpointsKey)
            }
        }
    }

    static func endpoint(withID id: String) -> CustomEndpoint? {
        endpoints.first { $0.id == id }
    }

    /// Stores the endpoint. When an EXISTING endpoint's server (scheme, host or port) changes,
    /// its saved API key is deleted: the key was issued for the old server and must not follow
    /// the URL to a new one (editing a URL keystroke by keystroke persists every partial value,
    /// and the background probes would send the old key to each). Returns true when a key was
    /// removed so the editor can clear its field.
    @discardableResult
    static func upsert(_ endpoint: CustomEndpoint) -> Bool {
        var all = endpoints
        var keyCleared = false
        if let index = all.firstIndex(where: { $0.id == endpoint.id }) {
            if serverIdentity(all[index].baseURL) != serverIdentity(endpoint.baseURL),
               KeychainManager.shared.getString(forKey: endpoint.keychainKey) != nil {
                KeychainManager.shared.delete(forKey: endpoint.keychainKey)
                invalidateAPIKeyCache(for: endpoint.id)
                keyCleared = true
            }
            all[index] = endpoint
        } else {
            all.append(endpoint)
        }
        endpoints = all
        return keyCleared
    }

    /// scheme://host:port of a base URL (lower-cased), the part an API key is bound to.
    nonisolated static func serverIdentity(_ baseURL: String) -> String {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return "" }
        let scheme = (url.scheme ?? "").lowercased()
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    static func remove(id: String) {
        // Decide before the endpoint goes: once it is gone, resolve() hands a
        // dangling selection to the first remaining endpoint, so asking
        // afterwards could never match and the stale selection survived.
        let selectionPointedHere = resolve(CustomEndpointSettings.selectedModel)?.endpoint.id == id
        endpoints = endpoints.filter { $0.id != id }
        KeychainManager.shared.delete(forKey: "ari-openai-compatible-api-key-\(id)")
        invalidateAPIKeyCache(for: id)
        // Drop the selection if it pointed at the endpoint that just went away.
        if selectionPointedHere {
            CustomEndpointSettings.selectedModel = ""
        }
    }

    /// Compose the stored id for a model on a given endpoint.
    static func composedID(endpointID: String, model: String) -> String {
        "\(endpointID)\(separator)\(model)"
    }

    /// Split a stored selection back into the endpoint that serves it and the
    /// model name to send. Returns nil when nothing is configured.
    static func resolve(_ storedID: String) -> (endpoint: CustomEndpoint, model: String)? {
        let all = endpoints
        guard !all.isEmpty else { return nil }
        if let range = storedID.range(of: separator) {
            let id = String(storedID[..<range.lowerBound])
            let model = String(storedID[range.upperBound...])
            if let match = all.first(where: { $0.id == id }), !model.isEmpty {
                return (match, model)
            }
        }
        // No separator (or an endpoint that no longer exists): a 5.12.0-era
        // selection. Attribute it to the first endpoint rather than losing it.
        guard !storedID.isEmpty, let first = all.first else { return nil }
        return (first, storedID)
    }

    /// Every model across every configured endpoint, as stored ids.
    static func allComposedModelIDs() -> [String] {
        endpoints.flatMap { endpoint in
            endpoint.cachedModels.map { composedID(endpointID: endpoint.id, model: $0) }
        }
    }

    // MARK: Per-endpoint API keys

    static func apiKey(for endpoint: CustomEndpoint) -> String? {
        keyCacheLock.lock(); defer { keyCacheLock.unlock() }
        if let cached = keyCache[endpoint.id] { return cached }
        let value = KeychainManager.shared.getString(forKey: endpoint.keychainKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = (value?.isEmpty == false) ? value : nil
        // updateValue, not subscript assignment: storing a nil through the
        // subscript would REMOVE the entry and defeat the cache for endpoints
        // that legitimately have no key.
        keyCache.updateValue(resolved, forKey: endpoint.id)
        return resolved
    }

    static func setAPIKey(_ key: String, for endpoint: CustomEndpoint) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            KeychainManager.shared.delete(forKey: endpoint.keychainKey)
        } else {
            KeychainManager.shared.setString(trimmed, forKey: endpoint.keychainKey)
        }
        invalidateAPIKeyCache(for: endpoint.id)
    }

    static func invalidateAPIKeyCache(for id: String) {
        keyCacheLock.lock(); keyCache.removeValue(forKey: id); keyCacheLock.unlock()
    }

    /// Cached for the same reason the single-endpoint accessor is: this is read
    /// from the 10s heartbeat and the 60s model refresh, and a Keychain read is
    /// a synchronous XPC round-trip.
    private nonisolated(unsafe) static var keyCache: [String: String?] = [:]
    private static let keyCacheLock = NSLock()

    // MARK: Migration

    /// Fold a 5.12.0 single-endpoint configuration into the array, once.
    static func migrateSingleEndpointIfNeeded() {
        guard endpoints.isEmpty else { return }
        let legacyURL = UserDefaults.standard.string(forKey: CustomEndpointSettings.baseURLKey) ?? ""
        guard !legacyURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let migrated = CustomEndpoint(
            label: UserDefaults.standard.string(forKey: CustomEndpointSettings.labelKey) ?? "",
            baseURL: legacyURL,
            nativeTools: UserDefaults.standard.object(forKey: CustomEndpointSettings.nativeToolsKey) as? Bool ?? true,
            cachedModels: UserDefaults.standard.stringArray(forKey: CustomEndpointSettings.cachedModelsKey) ?? []
        )
        // Carry the old single Keychain item over to the per-endpoint account.
        if let legacyKey = KeychainManager.shared.getString(forKey: KeychainManager.openAICompatibleAPIKey),
           !legacyKey.isEmpty {
            KeychainManager.shared.setString(legacyKey, forKey: migrated.keychainKey)
        }
        endpoints = [migrated]

        // Re-point an existing selection at the migrated endpoint.
        let selected = CustomEndpointSettings.selectedModel
        if !selected.isEmpty, !selected.contains(separator) {
            CustomEndpointSettings.selectedModel = composedID(endpointID: migrated.id, model: selected)
        }
        print("🔀 [Endpoints] migrated single custom endpoint → registry (\(migrated.displayName))")
    }
}
