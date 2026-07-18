//
//  LocalInferenceServer.swift
//  Ari
//
//  Loopback-only inference API. Lets local developer tooling (Knox, scripts,
//  editors) run prompts through every model Ari can already reach — cloud
//  providers, Ollama, Bedrock, Apple Intelligence, and on-device MLX — without
//  each tool having to reimplement Ari's provider catalog and key handling.
//
//  Posture mirrors LocalHTTPServer.swift: Network.framework NWListener bound to
//  loopback with every off-device interface prohibited. Two things are stricter
//  here, because this endpoint spends the user's API credits rather than
//  serving static files:
//
//    1. AUTHENTICATION IS REQUIRED, even on loopback. Loopback is not a trust
//       boundary on a multi-process machine: any local process — including a
//       web page in any browser issuing a cross-origin form POST — could
//       otherwise drive the user's paid API keys. Every request must carry
//       `Authorization: Bearer <token>`. The token lives in the keychain and is
//       compared in constant time.
//    2. OFF BY DEFAULT, with an explicit settings toggle. Turning a chat app
//       into a local API server is not something that should ever happen
//       silently.
//
//  Additionally: we require a non-simple content type and reject requests
//  carrying an `Origin` header, so a browser cannot reach this endpoint even
//  with a valid token leaked into a page.
//
//  TOOL CALLING: Ari has no native provider tool-calling anywhere (see
//  LocalAPIToolProtocol.swift for the full explanation). Tool support here is
//  "prompted": schemas are rendered into the system prompt and calls are
//  scraped back out of the text. This works on every backend including
//  on-device MLX, but reliability varies by model, so /v1/models and
//  /v1/health both advertise `tool_mode: "prompted"` rather than implying
//  native support. Callers that need certainty should probe (see docs).
//

import Foundation
import Network

@MainActor
final class LocalInferenceServer: ObservableObject {

    static let shared = LocalInferenceServer()

    // MARK: - Persisted settings

    static let enabledDefaultsKey = "LocalAPI_Enabled"
    static let portDefaultsKey = "LocalAPI_Port"
    static let tokenKeychainKey = "ari-local-api-token"

    static let defaultPort: UInt16 = 8765

    // MARK: - Published state

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var boundPort: UInt16 = 0
    @Published var lastError: String?
    /// Timestamp of the most recent authenticated request, for the settings UI.
    @Published private(set) var lastRequestAt: Date?
    @Published private(set) var rejectedRequestCount: Int = 0

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ari.local-inference-api", qos: .userInitiated)

    /// Max accepted request body. Tool results (file contents) can be large;
    /// 8 MB is generous while still bounding memory from a hostile local caller.
    nonisolated static let maxBodyBytes = 8 * 1024 * 1024

    // MARK: - Token management

    /// The current API token, generating and persisting one on first use.
    @discardableResult
    func ensureToken() -> String {
        if let existing = KeychainManager.shared.getString(forKey: Self.tokenKeychainKey),
           !existing.isEmpty {
            return existing
        }
        let token = Self.generateToken()
        _ = KeychainManager.shared.setString(token, forKey: Self.tokenKeychainKey)
        return token
    }

    var currentToken: String? {
        KeychainManager.shared.getString(forKey: Self.tokenKeychainKey)
    }

    /// Replace the token. Any client holding the old one is immediately locked out.
    @discardableResult
    func regenerateToken() -> String {
        let token = Self.generateToken()
        _ = KeychainManager.shared.setString(token, forKey: Self.tokenKeychainKey)
        // Keep the handoff file in step, so clients aren't left holding a
        // token that no longer works with no way to discover the new one.
        if isRunning { publishTokenFile(token) }
        return token
    }

    // MARK: - Token handoff file
    //
    // The token lives in the keychain, but the keychain here is the
    // data-protection keychain (keychain-access-groups + synchronizable), which
    // command-line tools cannot read. Without a handoff the user would have to
    // copy-paste the token into every client by hand.
    //
    // So while the API is ENABLED, Ari also publishes the token to a 0600 file
    // in the user's home directory — the same pattern Jupyter, Docker and other
    // local dev servers use. It is written only while the server is enabled and
    // deleted the moment it is turned off.
    //
    // Trade-off, stated plainly: a 0600 file is weaker at rest than the
    // keychain. It is readable by any process running AS THIS USER, whereas the
    // keychain requires the app's entitlement. That is the cost of making local
    // tools work without manual copy-paste. Users who want the stronger posture
    // can leave this file out of the loop by disabling the API when not in use
    // (which deletes it) and pasting the token from Settings instead.
    static var tokenFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ari", isDirectory: true)
            .appendingPathComponent("local-api-token")
    }

    private func publishTokenFile(_ token: String) {
        let url = Self.tokenFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Data(token.utf8).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            lastError = "could not publish token file: \(error.localizedDescription)"
        }
    }

    private func removeTokenFile() {
        try? FileManager.default.removeItem(at: Self.tokenFileURL)
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // SecRandomCopyBytes effectively never fails, but never silently
            // fall back to a weak source for a credential.
            bytes = (0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }
        }
        return "ari-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison — avoids leaking the token prefix through
    /// response timing to a local process that can measure it.
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    // MARK: - Lifecycle

    /// Start if the user has enabled the API. Safe to call on app launch.
    func startIfEnabled() {
        guard UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey) else { return }
        try? start()
    }

    func start(port: UInt16? = nil) throws {
        guard !isRunning else { return }
        lastError = nil
        publishTokenFile(ensureToken())

        let stored = UInt16(UserDefaults.standard.integer(forKey: Self.portDefaultsKey))
        let wanted = port ?? (stored == 0 ? Self.defaultPort : stored)

        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        // Loopback only. Same posture as LocalHTTPServer: require the loopback
        // interface and prohibit every interface that could carry off-device
        // traffic, so this cannot be reached from the network.
        params.requiredInterfaceType = .loopback
        params.prohibitedInterfaceTypes = [.cellular, .wifi, .wiredEthernet, .other]
        params.includePeerToPeer = false
        params.allowLocalEndpointReuse = true

        let endpointPort = NWEndpoint.Port(rawValue: wanted) ?? .any
        let listener = try NWListener(using: params, on: endpointPort)
        self.listener = listener

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            Task { @MainActor in
                switch state {
                case .ready:
                    self.isRunning = true
                    if let p = listener.port?.rawValue { self.boundPort = p }
                case .failed(let error):
                    self.isRunning = false
                    self.lastError = error.localizedDescription
                    listener.cancel()
                case .cancelled:
                    self.isRunning = false
                default:
                    break
                }
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            conn.start(queue: self.queue)
            self.receive(on: conn, buffer: Data())
        }

        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        boundPort = 0
        // The handoff file exists only while the server does.
        removeTokenFile()
    }

    // MARK: - Request reading

    /// Accumulate until headers are complete and the full Content-Length body
    /// has arrived. LocalHTTPServer can get away with a single 16 KB read
    /// because it never accepts bodies; this endpoint routinely receives
    /// multi-hundred-KB tool results.
    private nonisolated func receive(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }

            var acc = buffer
            if let data { acc.append(data) }

            guard let headerEnd = Self.findHeaderEnd(acc) else {
                if isComplete || acc.count > Self.maxBodyBytes { conn.cancel(); return }
                self.receive(on: conn, buffer: acc)
                return
            }

            let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
            let headerText = String(decoding: headerData, as: UTF8.self)
            let contentLength = Self.contentLength(in: headerText) ?? 0

            if contentLength > Self.maxBodyBytes {
                self.send(status: 413, json: ["error": ["message": "request body too large"]], on: conn)
                return
            }

            let bodyStart = headerEnd.upperBound
            let have = acc.count - bodyStart
            if have < contentLength {
                if isComplete { conn.cancel(); return }
                self.receive(on: conn, buffer: acc)
                return
            }

            let body = acc.subdata(in: bodyStart..<(bodyStart + contentLength))
            Task { @MainActor in
                self.route(headerText: headerText, body: body, conn: conn)
            }
        }
    }

    private nonisolated static func findHeaderEnd(_ data: Data) -> Range<Int>? {
        let marker = Data("\r\n\r\n".utf8)
        guard let r = data.range(of: marker) else { return nil }
        return r
    }

    private nonisolated static func contentLength(in headers: String) -> Int? {
        for line in headers.components(separatedBy: "\r\n").dropFirst() {
            guard let idx = line.firstIndex(of: ":") else { continue }
            if line[..<idx].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private nonisolated static func header(_ name: String, in headers: String) -> String? {
        for line in headers.components(separatedBy: "\r\n").dropFirst() {
            guard let idx = line.firstIndex(of: ":") else { continue }
            if line[..<idx].trimmingCharacters(in: .whitespaces).lowercased() == name.lowercased() {
                return String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - Routing

    @MainActor
    private func route(headerText: String, body: Data, conn: NWConnection) {
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            send(status: 400, json: ["error": ["message": "malformed request line"]], on: conn)
            return
        }
        let method = parts[0]
        let path = String(parts[1].split(separator: "?").first ?? Substring(parts[1]))

        // Browser-origination guard. A page cannot set Authorization on a
        // simple cross-origin request, but refuse anything carrying Origin
        // outright so a token leaked into a page is still not usable, and
        // never emit CORS headers.
        if Self.header("Origin", in: headerText) != nil {
            rejectedRequestCount += 1
            send(status: 403, json: ["error": ["message": "cross-origin requests are not permitted"]], on: conn)
            return
        }

        // Auth on every route, including health — an unauthenticated caller
        // should not be able to confirm the endpoint is live or enumerate models.
        guard let provided = Self.bearerToken(in: headerText),
              let expected = currentToken,
              !expected.isEmpty,
              Self.constantTimeEquals(provided, expected) else {
            rejectedRequestCount += 1
            send(status: 401,
                 json: ["error": ["message": "missing or invalid bearer token",
                                  "type": "authentication_error"]],
                 on: conn,
                 extraHeaders: ["WWW-Authenticate": "Bearer"])
            return
        }

        lastRequestAt = Date()

        switch (method, path) {
        case ("GET", "/v1/health"), ("GET", "/health"):
            send(status: 200, json: [
                "status": "ok",
                "app": "Ari",
                "api_version": 1,
                "tool_mode": "prompted",
                "tool_mode_detail": "Tool schemas are rendered into the system prompt and calls are parsed from model text. No Ari backend supports native provider tool-calling. Reliability varies by model.",
            ], on: conn)

        case ("GET", "/v1/models"):
            send(status: 200, json: modelsPayload(), on: conn)

        case ("POST", "/v1/chat/completions"):
            // Require a non-simple content type: another layer that a browser
            // form POST cannot satisfy without a preflight we never answer.
            let ctype = Self.header("Content-Type", in: headerText) ?? ""
            guard ctype.lowercased().contains("application/json") else {
                send(status: 415, json: ["error": ["message": "Content-Type must be application/json"]], on: conn)
                return
            }
            Task { @MainActor in await self.handleChatCompletion(body: body, conn: conn) }

        default:
            send(status: 404, json: ["error": ["message": "no such endpoint: \(method) \(path)"]], on: conn)
        }
    }

    private nonisolated static func bearerToken(in headers: String) -> String? {
        guard let value = header("Authorization", in: headers) else { return nil }
        let prefix = "bearer "
        guard value.lowercased().hasPrefix(prefix) else { return nil }
        return String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - /v1/models

    @MainActor
    private func modelsPayload() -> [String: Any] {
        let entities = ModelCatalog.entities(from: ModelCatalog.liveSource)
        let data: [[String: Any]] = entities.map { e in
            [
                "id": e.id,                       // "<Provider>::<model id>"
                "object": "model",
                "owned_by": e.providerRawValue,
                "display_name": e.displayName,
                "ari_provider": e.providerRawValue,
                "ari_model_id": e.modelID,
                "ari_private": e.provider?.isPrivateProvider ?? false,
                // Uniform across every model: Ari has no native tool-calling.
                "tool_mode": "prompted",
            ]
        }
        return ["object": "list", "data": data, "tool_mode": "prompted"]
    }

    // MARK: - /v1/chat/completions

    @MainActor
    private func handleChatCompletion(body: Data, conn: NWConnection) async {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            send(status: 400, json: ["error": ["message": "body must be a JSON object"]], on: conn)
            return
        }
        guard let rawMessages = root["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
            send(status: 400, json: ["error": ["message": "`messages` is required and must be non-empty"]], on: conn)
            return
        }

        // Resolve the requested model against the live catalog.
        let requested = (root["model"] as? String) ?? ""
        guard let resolved = resolveModel(requested) else {
            send(status: 404, json: ["error": [
                "message": "unknown model \"\(requested)\". GET /v1/models for the available list.",
                "type": "model_not_found",
            ]], on: conn)
            return
        }

        // Parse caller-supplied tool definitions (OpenAI shape).
        var tools: [LocalAPIToolDefinition] = []
        if let rawTools = root["tools"] as? [[String: Any]] {
            for t in rawTools {
                let fn = (t["function"] as? [String: Any]) ?? t
                guard let name = fn["name"] as? String else { continue }
                tools.append(LocalAPIToolDefinition(
                    name: name,
                    description: (fn["description"] as? String) ?? "",
                    parametersSchema: (fn["parameters"] as? [String: Any]) ?? [:]
                ))
            }
        }

        // Fold the OpenAI message array into Ari's (instructions, history, prompt).
        let folded = Self.foldMessages(rawMessages, tools: tools)

        do {
            // Ari's chat paths cap output at 4096 (Anthropic/Bedrock) or 8192
            // (Gemini) tokens, which is right for conversation but silently
            // truncates a long single response — an audit report, say. API
            // callers get a much larger default and may raise it further.
            let requestedMaxTokens = (root["max_tokens"] as? Int) ?? 16384

            let text = try await IntentModelRouter.respond(
                to: folded.prompt,
                model: resolved,
                history: folded.history,
                maxTokens: requestedMaxTokens
            )

            let allowed = Set(tools.map(\.name))
            let parsed = allowed.isEmpty
                ? (calls: [LocalAPIToolCall](), strippedText: text)
                : LocalAPIToolProtocol.parseToolCalls(from: text, allowedNames: allowed)

            var message: [String: Any] = ["role": "assistant"]
            if parsed.calls.isEmpty {
                message["content"] = text
            } else {
                // OpenAI sends content: null alongside tool_calls when the model
                // wrote no prose. Preserve any prose it did write.
                message["content"] = parsed.strippedText.isEmpty
                    ? NSNull() as Any
                    : parsed.strippedText as Any
            }
            if !parsed.calls.isEmpty {
                message["tool_calls"] = parsed.calls.map { c in
                    [
                        "id": c.id,
                        "type": "function",
                        "function": ["name": c.name, "arguments": c.argumentsJSON],
                    ] as [String: Any]
                }
            }

            let payload: [String: Any] = [
                "id": "aricmpl-\(UUID().uuidString.prefix(12))",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": ModelCatalog.entityID(provider: resolved.provider, modelID: resolved.modelID),
                "tool_mode": "prompted",
                "choices": [[
                    "index": 0,
                    "message": message,
                    "finish_reason": parsed.calls.isEmpty ? "stop" : "tool_calls",
                ]],
            ]
            send(status: 200, json: payload, on: conn)

        } catch {
            send(status: 502, json: ["error": [
                "message": error.localizedDescription,
                "type": "upstream_error",
            ]], on: conn)
        }
    }

    /// Map a caller's model string onto the live catalog. Accepts the full
    /// "<Provider>::<id>" entity id, or a bare model id matched across providers.
    @MainActor
    private func resolveModel(_ requested: String) -> IntentModelRouter.ResolvedModel? {
        let entities = ModelCatalog.entities(from: ModelCatalog.liveSource)

        if requested.isEmpty {
            guard let d = ModelCatalog.defaultEntity(from: ModelCatalog.liveSource),
                  let p = d.provider else { return nil }
            return .init(provider: p, modelID: d.modelID, displayName: d.displayName)
        }
        if let match = entities.first(where: { $0.id == requested }), let p = match.provider {
            return .init(provider: p, modelID: match.modelID, displayName: match.displayName)
        }
        if let parsed = ModelCatalog.parseEntityID(requested) {
            let name = entities.first(where: { $0.id == requested })?.displayName ?? parsed.modelID
            return .init(provider: parsed.provider, modelID: parsed.modelID, displayName: name)
        }
        if let match = entities.first(where: { $0.modelID == requested }), let p = match.provider {
            return .init(provider: p, modelID: match.modelID, displayName: match.displayName)
        }
        return nil
    }

    // MARK: - Message folding

    struct FoldedMessages {
        var history: [Chat]
        var prompt: String
    }

    /// Collapse an OpenAI `messages` array into Ari's shape:
    /// system text (+ rendered tool instructions) is prepended to the first
    /// user turn, `tool` results become user turns, and consecutive same-role
    /// turns are merged — Anthropic in particular rejects non-alternating
    /// transcripts, and Ari's clients pass history straight through.
    ///
    /// Note: `IntentModelRouter.respond` supplies `AriPersona.instructions` to
    /// backends itself, so a caller's system prompt is carried in-band rather
    /// than through the `instructions` parameter.
    static func foldMessages(_ raw: [[String: Any]], tools: [LocalAPIToolDefinition]) -> FoldedMessages {
        func textOf(_ m: [String: Any]) -> String {
            if let s = m["content"] as? String { return s }
            // OpenAI multi-part content blocks.
            if let parts = m["content"] as? [[String: Any]] {
                return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            return ""
        }

        var systemChunks: [String] = []
        var turns: [Chat] = []

        for m in raw {
            let role = (m["role"] as? String) ?? "user"
            let content = textOf(m)
            switch role {
            case "system", "developer":
                if !content.isEmpty { systemChunks.append(content) }
            case "assistant":
                if !content.isEmpty { turns.append(Chat(role: .bot, content: content)) }
            case "tool", "function":
                let name = (m["name"] as? String) ?? "tool"
                turns.append(Chat(
                    role: .user,
                    content: LocalAPIToolProtocol.renderToolResults([(name: name, content: content)])
                ))
            default:
                turns.append(Chat(role: .user, content: content))
            }
        }

        let toolInstructions = LocalAPIToolProtocol.renderToolInstructions(tools)
        let preamble = (systemChunks + [toolInstructions])
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")

        // Prepend the preamble to the first user turn so it survives providers
        // that only accept alternating user/assistant transcripts.
        if !preamble.isEmpty {
            if let idx = turns.firstIndex(where: { $0.role == .user }) {
                turns[idx] = Chat(role: .user, content: preamble + "\n\n---\n\n" + turns[idx].content)
            } else {
                turns.insert(Chat(role: .user, content: preamble), at: 0)
            }
        }

        // Merge consecutive same-role turns.
        var merged: [Chat] = []
        for t in turns {
            if let last = merged.last, last.role == t.role {
                merged[merged.count - 1] = Chat(role: last.role, content: last.content + "\n\n" + t.content)
            } else {
                merged.append(t)
            }
        }

        // The final user turn becomes the prompt; everything before is history.
        if let last = merged.last, last.role == .user {
            return FoldedMessages(history: Array(merged.dropLast()), prompt: last.content)
        }
        return FoldedMessages(history: merged, prompt: "Continue.")
    }

    // MARK: - Response writer

    private nonisolated func send(
        status: Int,
        json: [String: Any],
        on conn: NWConnection,
        extraHeaders: [String: String] = [:]
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]))
            ?? Data("{\"error\":{\"message\":\"response encoding failed\"}}".utf8)
        let reason = ["200": "OK", "400": "Bad Request", "401": "Unauthorized",
                      "403": "Forbidden", "404": "Not Found", "413": "Payload Too Large",
                      "415": "Unsupported Media Type", "500": "Internal Server Error",
                      "502": "Bad Gateway"][String(status)] ?? "OK"
        var headers = """
        HTTP/1.1 \(status) \(reason)\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(body.count)\r
        Cache-Control: no-store\r
        Connection: close\r
        Server: Ari-LocalAPI/1.0\r

        """
        for (k, v) in extraHeaders { headers += "\(k): \(v)\r\n" }
        headers += "\r\n"
        var out = Data(headers.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}
