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
    /// Opt-in: also accept connections arriving over a Tailscale tailnet.
    /// OFF by default — loopback-only remains the shipping posture.
    static let allowTailnetDefaultsKey = "LocalAPI_AllowTailnet"

    /// Is this peer allowed to talk to the local API?
    ///
    /// Loopback is always fine. A tailnet peer is fine only when the user opted
    /// in. Everything else — the coffee-shop LAN, another device on home Wi-Fi —
    /// is refused at accept time.
    ///
    /// Tailscale hands out 100.64.0.0/10 (CGNAT) for IPv4 and fd7a:115c:a1e0::/48
    /// for IPv6. The /10 bound matters: 100.0.0.0-100.63.255.255 and
    /// 100.128.0.0-100.255.255.255 are ordinary public space.
    nonisolated static func isPermittedPeer(_ endpoint: NWEndpoint, allowTailnet: Bool) -> Bool {
        guard case let .hostPort(host, _) = endpoint else {
            // Unknown endpoint shape — refuse rather than guess.
            return false
        }
        switch host {
        case .ipv4(let addr):
            let b = addr.rawValue
            guard b.count == 4 else { return false }
            if b[0] == 127 { return true }                       // loopback
            guard allowTailnet else { return false }
            return b[0] == 100 && (64...127).contains(b[1])      // CGNAT /10
        case .ipv6(let addr):
            if addr == .loopback { return true }
            guard allowTailnet else { return false }
            let b = addr.rawValue
            guard b.count == 16 else { return false }
            // fd7a:115c:a1e0::/48
            return b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c
                && b[4] == 0xa1 && b[5] == 0xe0
        case .name(let name, _):
            if name == "localhost" { return true }
            guard allowTailnet else { return false }
            return name.hasSuffix(".ts.net")
        @unknown default:
            return false
        }
    }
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

    /// The request line and headers of a legitimate client are a few hundred bytes. Read
    /// before anyone has proven they hold the token, so it is kept small.
    nonisolated static let maxHeaderBytes = 32 * 1024
    /// A peer that has not delivered a complete request by then is dropped: a connection that
    /// trickles a byte at a time would otherwise be held open for ever (and 16 of them used up
    /// every slot below).
    nonisolated static let requestDeadline: TimeInterval = 20
    /// Simultaneous connections. This is a developer endpoint with a handful of clients.
    nonisolated static let maxConnections = 16
    private let connectionLock = NSLock()
    private nonisolated(unsafe) var openConnections = 0

    /// Reserve a connection slot; false when the cap is reached.
    private nonisolated func takeSlot() -> Bool {
        connectionLock.lock(); defer { connectionLock.unlock() }
        guard openConnections < Self.maxConnections else { return false }
        openConnections += 1
        return true
    }

    private nonisolated func releaseSlot() {
        connectionLock.lock(); defer { connectionLock.unlock() }
        openConnections = max(0, openConnections - 1)
    }

    /// Whether the request is complete: set once headers and body are in, so the deadline
    /// only ever drops a connection that is still being read.
    private final class RequestProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var isDone: Bool { lock.withLock { done } }
        func finish() { lock.withLock { done = true } }
    }

    /// The Host header names this machine (or a tailnet name): anything else is a page
    /// that was rebound to 127.0.0.1 by DNS.
    nonisolated static func isPermittedHost(_ hostHeader: String?) -> Bool {
        guard var host = hostHeader?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty else { return true }
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if let colon = host.lastIndex(of: ":"), host.filter({ $0 == ":" }).count == 1 {
            host = String(host[..<colon])
        }
        if host == "localhost" || host.hasSuffix(".ts.net") || host.hasSuffix(".local") { return true }
        // An IP literal is not a name an attacker can point at us.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) { return true }
        return host.contains(":") && host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }

    // MARK: - Token management

    /// The current API token, generating and persisting one on first use.
    @discardableResult
    func ensureToken() -> String {
        if let existing = LocalAPITokenStore.read(), !existing.isEmpty { return existing }
        let token = Self.generateToken()
        LocalAPITokenStore.write(token)
        return token
    }

    var currentToken: String? { LocalAPITokenStore.read() }

    /// Replace the token. Any client holding the old one is immediately locked out.
    @discardableResult
    func regenerateToken() -> String {
        let token = Self.generateToken()
        LocalAPITokenStore.write(token)
        return token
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
    nonisolated private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    // MARK: - Lifecycle

    /// Start if the user has enabled the API. Safe to call on app launch.
    func startIfEnabled() {
        // Screenshot mode: no server, no port, no token — and therefore no
        // keychain (LocalAPITokenStore is gated the same way).
        if AriScreenshotMode.isActive { return }
        guard UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey) else { return }
        try? start()
    }

    func start(port: UInt16? = nil) throws {
        guard !isRunning else { return }
        lastError = nil
        ensureToken()

        let stored = UInt16(UserDefaults.standard.integer(forKey: Self.portDefaultsKey))
        let wanted = port ?? (stored == 0 ? Self.defaultPort : stored)

        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        // Loopback only by default. Same posture as LocalHTTPServer: require the
        // loopback interface and prohibit every interface that could carry
        // off-device traffic, so this cannot be reached from the network.
        //
        // With LocalAPI_AllowTailnet on, the interface restriction is lifted so
        // the Tailscale utun (which Network.framework reports as .other) can
        // carry traffic. That alone would expose the endpoint to the whole LAN,
        // so it is NOT the only control: every accepted connection is checked
        // against isPermittedPeer below and dropped unless it came from loopback
        // or a tailnet address. Bearer-token auth still applies on top.
        let allowTailnet = UserDefaults.standard.bool(forKey: Self.allowTailnetDefaultsKey)
        if allowTailnet {
            params.prohibitedInterfaceTypes = [.cellular]
        } else {
            params.requiredInterfaceType = .loopback
            params.prohibitedInterfaceTypes = [.cellular, .wifi, .wiredEthernet, .other]
        }
        params.includePeerToPeer = false
        // No SO_REUSEADDR: with it another local process that sets it too could bind 127.0.0.1:<port> (a more
        // specific address than this wildcard listener) and harvest every client's bearer token. A bind
        // failure is reported rather than shared. Without the tailnet option the listener is also bound to the
        // loopback address itself, not just restricted to the loopback interface.
        let endpointPort = NWEndpoint.Port(rawValue: wanted) ?? .any
        if !allowTailnet {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)
        }
        let listener = allowTailnet ? try NWListener(using: params, on: endpointPort) : try NWListener(using: params)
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
            guard Self.isPermittedPeer(conn.endpoint, allowTailnet: allowTailnet) else {
                // Not loopback, and not a tailnet address — refuse before a
                // single byte is read, so an unauthorized peer never even gets
                // to attempt token auth.
                conn.cancel()
                return
            }
            guard self.takeSlot() else { conn.cancel(); return }
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .cancelled, .failed: self?.releaseSlot()
                default: break
                }
            }
            let progress = RequestProgress()
            conn.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + Self.requestDeadline) {
                if !progress.isDone { conn.cancel() }
            }
            self.receive(on: conn, buffer: Data(), progress: progress)
        }

        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        boundPort = 0
    }

    // MARK: - Request reading

    /// Accumulate until headers are complete and the full Content-Length body
    /// has arrived. LocalHTTPServer can get away with a single 16 KB read
    /// because it never accepts bodies; this endpoint routinely receives
    /// multi-hundred-KB tool results.
    private nonisolated func receive(on conn: NWConnection, buffer: Data, progress: RequestProgress) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }

            var acc = buffer
            if let data { acc.append(data) }

            guard let headerEnd = Self.findHeaderEnd(acc) else {
                // No end of headers yet: bounded by the header cap, not the body cap.
                if isComplete || acc.count > Self.maxHeaderBytes { conn.cancel(); return }
                self.receive(on: conn, buffer: acc, progress: progress)
                return
            }
            if headerEnd.lowerBound > Self.maxHeaderBytes { conn.cancel(); return }

            let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
            let headerText = String(decoding: headerData, as: UTF8.self)
            let contentLength = Self.contentLength(in: headerText) ?? 0
            // `Content-Length: -1` makes the body range below invalid, which traps:
            // any local (or tailnet) peer could crash the app before authenticating.
            if contentLength < 0 {
                progress.finish()
                self.send(status: 400, json: ["error": ["message": "invalid Content-Length"]], on: conn)
                return
            }

            // Prove the token before reading a body: an unauthenticated peer does not get
            // to make this process buffer megabytes (or hold the connection while it does).
            if !Self.headersAreAuthorised(headerText, expectedToken: LocalAPITokenStore.read()) {
                progress.finish()
                // Same answers (and the same rejected-request count) as `route`: a cross-origin or wrong-Host request is a 403, a missing or wrong token a 401.
                let forbidden = Self.header("Origin", in: headerText) != nil || !Self.isPermittedHost(Self.header("Host", in: headerText))
                Task { @MainActor in
                    self.rejectedRequestCount += 1
                    if forbidden {
                        let why = Self.header("Origin", in: headerText) != nil ? "cross-origin requests are not permitted" : "unexpected Host header"
                        self.send(status: 403, json: ["error": ["message": why]], on: conn)
                    } else {
                        self.send(status: 401,
                                  json: ["error": ["message": "missing or invalid bearer token",
                                                   "type": "authentication_error"]],
                                  on: conn,
                                  extraHeaders: ["WWW-Authenticate": "Bearer"])
                    }
                }
                return
            }

            if contentLength > Self.maxBodyBytes {
                progress.finish()
                self.send(status: 413, json: ["error": ["message": "request body too large"]], on: conn)
                return
            }

            let bodyStart = headerEnd.upperBound
            let have = acc.count - bodyStart
            if have < contentLength {
                if isComplete { conn.cancel(); return }
                self.receive(on: conn, buffer: acc, progress: progress)
                return
            }

            let body = acc.subdata(in: bodyStart..<(bodyStart + contentLength))
            progress.finish()
            Task { @MainActor in
                self.route(headerText: headerText, body: body, conn: conn)
            }
        }
    }

    /// The Origin, Host and bearer-token checks, on the headers alone.
    nonisolated static func headersAreAuthorised(_ headerText: String, expectedToken: String?) -> Bool {
        if header("Origin", in: headerText) != nil { return false }
        guard isPermittedHost(header("Host", in: headerText)) else { return false }
        guard let provided = bearerToken(in: headerText), let expected = expectedToken, !expected.isEmpty else { return false }
        return constantTimeEquals(provided, expected)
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

        if !Self.isPermittedHost(Self.header("Host", in: headerText)) {
            rejectedRequestCount += 1
            send(status: 403, json: ["error": ["message": "unexpected Host header"]], on: conn)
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

        case ("GET", "/v1/models"), ("GET", "/models"):
            send(status: 200, json: modelsPayload(), on: conn)

        // Ollama-compatible model list, so tools that speak Ollama can
        // enumerate Ari's catalog without a special case.
        case ("GET", "/api/tags"):
            send(status: 200, json: ollamaTagsPayload(), on: conn)

        case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
            // Require a non-simple content type: another layer that a browser
            // form POST cannot satisfy without a preflight we never answer.
            let ctype = Self.header("Content-Type", in: headerText) ?? ""
            guard ctype.lowercased().contains("application/json") else {
                sendError(status: 415, message: "Content-Type must be application/json",
                          type: "invalid_request_error", on: conn)
                return
            }
            Task { @MainActor in await self.handleChatCompletion(body: body, conn: conn, dialect: .openAI) }

        // Ollama-compatible chat.
        case ("POST", "/api/chat"):
            Task { @MainActor in await self.handleChatCompletion(body: body, conn: conn, dialect: .ollama) }

        default:
            sendError(status: 404, message: "no such endpoint: \(method) \(path)",
                      type: "invalid_request_error", code: "unknown_endpoint", on: conn)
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
                // OpenAI clients expect `created`; Ari's catalog is static, so
                // report a stable epoch rather than inventing churn.
                "created": 0,
                "owned_by": e.providerRawValue,
                "display_name": e.displayName,
                "ari_provider": e.providerRawValue,
                "ari_model_id": e.modelID,
                "ari_private": e.provider?.isPrivateProvider ?? false,
                // Uniform across every model: this server dispatches through
                // IntentModelRouter, which never advertises native `tools` —
                // schemas go in the prompt and calls are parsed from text,
                // whatever the underlying provider supports in-app.
                "tool_mode": "prompted",
            ]
        }
        return ["object": "list", "data": data, "tool_mode": "prompted"]
    }

    // MARK: - /api/tags (Ollama-compatible)

    @MainActor
    private func ollamaTagsPayload() -> [String: Any] {
        let entities = ModelCatalog.entities(from: ModelCatalog.liveSource)
        let models: [[String: Any]] = entities.map { e in
            [
                "name": e.id,
                "model": e.id,
                "modified_at": "1970-01-01T00:00:00Z",
                // Ari does not expose weights, so size/digest are not
                // meaningful. Report zeros rather than fabricating values.
                "size": 0,
                "digest": "",
                "details": [
                    "parent_model": "",
                    "format": "ari",
                    "family": e.providerRawValue,
                    "families": [e.providerRawValue],
                    "parameter_size": "",
                    "quantization_level": "",
                ] as [String: Any],
            ]
        }
        return ["models": models]
    }

    // MARK: - /v1/chat/completions

    /// Which wire dialect the caller is speaking. The engine is identical; only
    /// the envelope differs.
    enum ChatDialect { case openAI, ollama }

    @MainActor
    private func handleChatCompletion(body: Data, conn: NWConnection, dialect: ChatDialect) async {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendError(status: 400, message: "body must be a JSON object",
                      type: "invalid_request_error", on: conn)
            return
        }
        guard let rawMessages = root["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
            sendError(status: 400, message: "`messages` is required and must be non-empty",
                      type: "invalid_request_error", code: "missing_messages", on: conn)
            return
        }

        // Ollama streams by default; OpenAI does not.
        let wantsStream = (root["stream"] as? Bool) ?? (dialect == .ollama)

        // Resolve the requested model against the live catalog.
        let requested = (root["model"] as? String) ?? ""
        guard let resolved = resolveModel(requested) else {
            sendError(status: 404,
                      message: "unknown model \"\(requested)\". GET /v1/models for the available list.",
                      type: "invalid_request_error", code: "model_not_found", on: conn)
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
            let requestedMaxTokens = min(max((root["max_tokens"] as? Int) ?? 16384, 1), 200_000)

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

            let modelID = ModelCatalog.entityID(provider: resolved.provider, modelID: resolved.modelID)
            let finish = parsed.calls.isEmpty ? "stop" : "tool_calls"
            let completionID = "aricmpl-\(UUID().uuidString.prefix(12))"
            let created = Int(Date().timeIntervalSince1970)

            // Usage. Ari's provider clients don't surface upstream token counts,
            // so these are ESTIMATES from character length (~4 chars/token) and
            // are flagged as such. Never present a guess as a metered number.
            let promptChars = folded.history.reduce(folded.prompt.count) { $0 + $1.content.count }
            let usage: [String: Any] = [
                "prompt_tokens": promptChars / 4,
                "completion_tokens": text.count / 4,
                "total_tokens": (promptChars + text.count) / 4,
                "ari_estimated": true,
            ]

            switch dialect {
            case .ollama:
                sendOllamaChat(modelID: modelID, content: text, streaming: wantsStream,
                               usage: usage, on: conn)
            case .openAI:
                if wantsStream {
                    sendOpenAIStream(completionID: completionID, created: created, modelID: modelID,
                                     message: message, finish: finish, usage: usage, on: conn)
                } else {
                    send(status: 200, json: [
                        "id": completionID,
                        "object": "chat.completion",
                        "created": created,
                        "model": modelID,
                        "tool_mode": "prompted",
                        "usage": usage,
                        "choices": [[
                            "index": 0,
                            "message": message,
                            "logprobs": NSNull(),
                            "finish_reason": finish,
                        ]],
                    ], on: conn)
                }
            }

        } catch {
            sendError(status: 502, message: error.localizedDescription,
                      type: "upstream_error", on: conn)
        }
    }

    // MARK: - Streaming envelopes

    /// Server-sent events in OpenAI's `chat.completion.chunk` shape.
    ///
    /// `IntentModelRouter.respond` returns final text only, so there is no
    /// incremental source to relay — the whole answer is emitted as one content
    /// delta followed by a terminating chunk and `[DONE]`. That is a valid SSE
    /// stream and unmodified OpenAI clients consume it correctly; it simply
    /// arrives all at once rather than token by token.
    @MainActor
    private func sendOpenAIStream(
        completionID: String, created: Int, modelID: String,
        message: [String: Any], finish: String, usage: [String: Any],
        on conn: NWConnection
    ) {
        func chunk(_ delta: [String: Any], finish: Any) -> String {
            let obj: [String: Any] = [
                "id": completionID,
                "object": "chat.completion.chunk",
                "created": created,
                "model": modelID,
                "choices": [["index": 0, "delta": delta, "finish_reason": finish]],
            ]
            let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
            return "data: \(String(decoding: data, as: UTF8.self))\n\n"
        }

        var body = chunk(["role": "assistant"], finish: NSNull())
        if let content = message["content"] as? String, !content.isEmpty {
            body += chunk(["content": content], finish: NSNull())
        }
        if let toolCalls = message["tool_calls"] {
            body += chunk(["tool_calls": toolCalls], finish: NSNull())
        }
        body += chunk([:], finish: finish)
        // Optional per OpenAI's stream_options; harmless to always include.
        if let usageData = try? JSONSerialization.data(withJSONObject: [
            "id": completionID, "object": "chat.completion.chunk", "created": created,
            "model": modelID, "choices": [], "usage": usage,
        ]) {
            body += "data: \(String(decoding: usageData, as: UTF8.self))\n\n"
        }
        body += "data: [DONE]\n\n"

        sendRaw(status: 200, contentType: "text/event-stream; charset=utf-8",
                body: Data(body.utf8), on: conn)
    }

    /// Ollama's `/api/chat` envelope — NDJSON when streaming, one object when not.
    @MainActor
    private func sendOllamaChat(
        modelID: String, content: String, streaming: Bool,
        usage: [String: Any], on conn: NWConnection
    ) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        func obj(_ msg: String, done: Bool) -> [String: Any] {
            var o: [String: Any] = [
                "model": modelID,
                "created_at": stamp,
                "message": ["role": "assistant", "content": msg],
                "done": done,
            ]
            if done {
                o["done_reason"] = "stop"
                o["prompt_eval_count"] = usage["prompt_tokens"] ?? 0
                o["eval_count"] = usage["completion_tokens"] ?? 0
            }
            return o
        }
        func line(_ o: [String: Any]) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8)
            return String(decoding: d, as: UTF8.self) + "\n"
        }
        if streaming {
            let body = line(obj(content, done: false)) + line(obj("", done: true))
            sendRaw(status: 200, contentType: "application/x-ndjson",
                    body: Data(body.utf8), on: conn)
        } else {
            send(status: 200, json: obj(content, done: true), on: conn)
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
        sendRaw(status: status, contentType: "application/json; charset=utf-8",
                body: body, on: conn, extraHeaders: extraHeaders)
    }

    private nonisolated func sendRaw(
        status: Int,
        contentType: String,
        body: Data,
        on conn: NWConnection,
        extraHeaders: [String: String] = [:]
    ) {
        let reason = ["200": "OK", "400": "Bad Request", "401": "Unauthorized",
                      "403": "Forbidden", "404": "Not Found", "413": "Payload Too Large",
                      "415": "Unsupported Media Type", "500": "Internal Server Error",
                      "502": "Bad Gateway"][String(status)] ?? "OK"
        var headers = """
        HTTP/1.1 \(status) \(reason)\r
        Content-Type: \(contentType)\r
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

    /// OpenAI-style error envelope: { error: { message, type, param, code } }.
    private nonisolated func sendError(
        status: Int,
        message: String,
        type: String,
        code: String? = nil,
        on conn: NWConnection,
        extraHeaders: [String: String] = [:]
    ) {
        send(status: status, json: ["error": [
            "message": Self.redactSecrets(message),
            "type": type,
            "param": NSNull(),
            "code": code as Any? ?? NSNull(),
        ]], on: conn, extraHeaders: extraHeaders)
    }

    /// Defence in depth for the one place upstream text crosses back to a
    /// client: provider error bodies. No provider is known to echo credentials,
    /// and Ari never puts a key in an error itself — but an error string is the
    /// only channel where upstream bytes reach the caller, so scrub anything
    /// shaped like a credential before it leaves the process.
    nonisolated static func redactSecrets(_ text: String) -> String {
        var out = text
        let patterns = [
            "sk-[A-Za-z0-9_\\-]{16,}",          // OpenAI / Anthropic style
            "xai-[A-Za-z0-9_\\-]{16,}",         // xAI
            "AKIA[0-9A-Z]{16}",                 // AWS access key id
            "AIza[0-9A-Za-z_\\-]{30,}",         // Google
            "ari-[0-9a-f]{64}",                 // this API's own token
            "(?i)bearer\\s+[A-Za-z0-9._\\-]{16,}",
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            out = re.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "«redacted»"
            )
        }
        return out
    }
}

// MARK: - Token storage

/// Where the local-API token lives.
///
/// On macOS this deliberately uses the **file-based login keychain**, not the
/// data-protection keychain that `KeychainManager` uses for provider API keys.
///
/// Why the difference: provider keys should be as locked down as possible, and
/// nothing outside Ari ever needs them. This token is the opposite — its whole
/// job is to be handed to another local process (Knox, a script, an editor), so
/// it has to live somewhere a command-line client can read. The data-protection
/// keychain (which `keychain-access-groups` + `kSecAttrSynchronizable` select)
/// is unreadable by CLI tools, which is exactly why an earlier iteration of this
/// had to fall back to a plaintext file. A login-keychain generic password
/// removes that file entirely: it is encrypted at rest, unlocked with the login
/// keychain, and readable via
///
///     security find-generic-password -s ari-local-api -w
///
/// This is the same shape Knox already uses for its own Anthropic key
/// (`knox-anthropic-api`), so clients need no new mechanism.
///
/// ACCESS CONTROL: the item is created with the default ACL, so only Ari is
/// pre-trusted. The first time a different program (e.g. `security` on behalf of
/// Knox) reads it, macOS prompts the user to allow access. That prompt is the
/// feature — it is an explicit, per-client consent gate that a 0600 file could
/// never provide. "Always Allow" persists the grant.
///
/// NOTE: this stores only Ari's OWN endpoint token. No provider API key is ever
/// written here, returned by the API, or otherwise exposed to a client.
enum LocalAPITokenStore {

    /// Keychain service name. Clients look this up by name.
    static let service = "ari-local-api"

    static var account: String {
        #if os(macOS)
        return NSUserName()
        #else
        return "ari"
        #endif
    }

    private static func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        // Force the legacy file-based login keychain — the whole point, since
        // the data-protection keychain is invisible to command-line clients.
        q[kSecUseDataProtectionKeychain as String] = false
        #endif
        return q
    }

    /// Developer / CI override: `ARI_LOCAL_API_TOKEN` in Ari's environment wins
    /// over the keychain, and nothing is persisted.
    ///
    /// This exists because the keychain handoff is deliberately one-directional:
    /// Ari can write its own item, but a *sandboxed* app cannot silently adopt
    /// one created by another program (the sandbox keychain check denies it even
    /// with an allow-all ACL), and an external reader needs a one-time user
    /// approval. Neither is workable for an automated or headless setup, so the
    /// launcher can pin the token instead — the same escape hatch Jupyter and
    /// other local servers provide.
    ///
    /// Not a weakening of the model: setting this requires control of Ari's
    /// launch environment, which is strictly more access than reading the token.
    static var environmentOverride: String? {
        let v = ProcessInfo.processInfo.environment["ARI_LOCAL_API_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }

    /// Under XCTest the token lives here instead of the keychain. On a Mac the
    /// real item is the owner's login-keychain token that Knox and scripts
    /// read, so a test that regenerated it would lock them out. Nil (unused)
    /// in production.
    private static let testBox: TestTokenBox? =
        (AriScreenshotMode.isRunningTests && !AriScreenshotMode.isActive) ? TestTokenBox() : nil

    private final class TestTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func get() -> String? { lock.withLock { value } }
        func set(_ v: String?) { lock.withLock { value = v } }
    }

    static func read() -> String? {
        // Screenshot mode never reaches SecItem*: a fixed, fictional token so
        // the Local Inference API section renders as configured.
        if AriScreenshotMode.isActive { return AriDemoSecrets.localAPIToken }
        if let override = environmentOverride { return override }
        if let testBox { return testBox.get() }
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)
        else { return nil }
        return token
    }

    @discardableResult
    static func write(_ token: String) -> Bool {
        if AriScreenshotMode.isActive { return true }   // screenshot mode: no keychain
        // An environment-pinned token is authoritative and intentionally not
        // persisted — don't touch the keychain behind the operator's back.
        if environmentOverride != nil { return true }
        if let testBox { testBox.set(token); return true }
        delete()
        var q = baseQuery()
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrLabel as String] = "Ari Local Inference API token"
        q[kSecAttrDescription as String] = "Bearer token for Ari's loopback inference API"
        #if os(macOS)
        // Available whenever the login keychain is unlocked.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        #else
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        #endif
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        if AriScreenshotMode.isActive { return true }   // screenshot mode: no keychain
        if let testBox { testBox.set(nil); return true }
        return SecItemDelete(baseQuery() as CFDictionary) == errSecSuccess
    }
}
