//
//  MCPClient.swift
//  Ari
//
//  Lightweight MCP (Model Context Protocol) client using Streamable HTTP transport.
//  App Store sandbox-compliant: uses URLSession only, no process spawning.
//  Implements JSON-RPC 2.0 over HTTP per the MCP specification.
//

import Foundation
#if canImport(os)
import os
#endif

// MARK: - MCP Data Types

/// An MCP tool definition exposed by a server
struct MCPTool: Codable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    let description: String?
    let inputSchema: MCPToolInputSchema?

    func hash(into hasher: inout Hasher) {
        hasher.combine(name)
    }

    static func == (lhs: MCPTool, rhs: MCPTool) -> Bool {
        lhs.name == rhs.name
    }
}

struct MCPToolInputSchema: Codable {
    let type: String?
    let properties: [String: MCPPropertySchema]?
    let required: [String]?
}

struct MCPPropertySchema: Codable {
    let type: String?
    let description: String?
    let enumValues: [String]?

    enum CodingKeys: String, CodingKey {
        case type, description
        case enumValues = "enum"
    }
}

/// Result from calling an MCP tool
struct MCPToolResult {
    let content: [MCPContent]
    let isError: Bool
    /// The machine-readable half of a result, when the server sends one.
    var structured: [String: Any]? = nil
    /// `_meta`, where a server puts what its own player needs.
    var meta: [String: Any]? = nil
}

/// Content item returned from a tool call
enum MCPContent {
    case text(String)
    case image(data: String, mimeType: String)
    case resource(uri: String, text: String?)
    case audio(data: String, mimeType: String)
    /// A file the server points to rather than sends.
    case resourceLink(uri: String, name: String?, mimeType: String?)

    var textValue: String? {
        switch self {
        case .text(let t): return t
        case .resource(_, let t): return t
        default: return nil
        }
    }
}

/// An MCP resource exposed by a server
struct MCPResource: Codable, Identifiable {
    var id: String { uri }
    let uri: String
    let name: String
    let description: String?
    let mimeType: String?
}

/// Server capabilities reported during initialization
struct MCPServerCapabilities: Codable {
    let tools: MCPCapabilityInfo?
    let resources: MCPCapabilityInfo?
    let prompts: MCPCapabilityInfo?
}

struct MCPCapabilityInfo: Codable {
    let listChanged: Bool?
}

/// Server information reported during initialization
struct MCPServerInfo: Codable {
    let name: String
    let version: String
}

// MARK: - MCP Connection State

enum MCPConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    static func == (lhs: MCPConnectionState, rhs: MCPConnectionState) -> Bool {
        switch (lhs, rhs) {
        case (.disconnected, .disconnected),
             (.connecting, .connecting),
             (.connected, .connected):
            return true
        case (.error(let a), .error(let b)):
            return a == b
        default:
            return false
        }
    }
}

// MARK: - MCP Server Configuration

/// How Ari talks to the MCP server.
enum MCPTransport: String, Codable, CaseIterable, Identifiable {
    /// JSON-RPC over Streamable HTTP (App Store–safe; URLSession only).
    case streamableHTTP = "http"
    /// JSON-RPC over stdio subprocess (macOS only — e.g. Xcode's `xcrun mcpbridge`).
    case stdio = "stdio"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .streamableHTTP: return "HTTP"
        case .stdio: return "stdio (local app)"
        }
    }
}

/// Saved MCP server configuration
struct MCPServerConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    /// HTTP endpoint (streamableHTTP). For stdio, use a placeholder like `mcp://stdio/xcode`.
    var endpoint: URL
    var authToken: String?
    var customHeaders: [String: String]?
    var isEnabled: Bool = true
    var lastConnected: Date?
    /// Transport; defaults to HTTP for configs saved before this field existed.
    var transport: MCPTransport = .streamableHTTP
    /// Executable for stdio transport (e.g. `/usr/bin/xcrun`).
    var command: String?
    /// Arguments for stdio transport (e.g. `["mcpbridge"]`).
    var arguments: [String]?

    /// A copy with only the fields the edit sheet controls replaced. Everything else (custom headers, last-connected time) is carried over:
    /// rebuilding the config from the sheet's fields dropped the headers, and saving then deleted their Keychain item (round 17).
    func edited(name: String, endpoint: URL, authToken: String?, isEnabled: Bool, command: String? = nil, arguments: [String]? = nil) -> MCPServerConfig {
        var copy = self
        copy.name = name
        copy.endpoint = endpoint
        copy.authToken = authToken
        copy.isEnabled = isEnabled
        if transport == .stdio { copy.command = command; copy.arguments = arguments }
        return copy
    }

    enum CodingKeys: String, CodingKey {
        case id, name, endpoint, authToken, customHeaders, isEnabled, lastConnected
        case transport, command, arguments
    }

    init(
        id: UUID = UUID(),
        name: String,
        endpoint: URL,
        authToken: String? = nil,
        customHeaders: [String: String]? = nil,
        isEnabled: Bool = true,
        lastConnected: Date? = nil,
        transport: MCPTransport = .streamableHTTP,
        command: String? = nil,
        arguments: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.authToken = authToken
        self.customHeaders = customHeaders
        self.isEnabled = isEnabled
        self.lastConnected = lastConnected
        self.transport = transport
        self.command = command
        self.arguments = arguments
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        endpoint = try c.decode(URL.self, forKey: .endpoint)
        authToken = try c.decodeIfPresent(String.self, forKey: .authToken)
        customHeaders = try c.decodeIfPresent([String: String].self, forKey: .customHeaders)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        transport = try c.decodeIfPresent(MCPTransport.self, forKey: .transport) ?? .streamableHTTP
        command = try c.decodeIfPresent(String.self, forKey: .command)
        arguments = try c.decodeIfPresent([String].self, forKey: .arguments)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// One-line summary for the server list UI.
    var connectionSummary: String {
        switch transport {
        case .streamableHTTP:
            return endpoint.host ?? endpoint.absoluteString
        case .stdio:
            let cmd = command ?? "command"
            let args = (arguments ?? []).joined(separator: " ")
            return args.isEmpty ? cmd : "\(cmd) \(args)"
        }
    }

    /// Xcode 26.3+ built-in MCP server via `xcrun mcpbridge` (stdio, macOS).
    static func xcodePreset() -> MCPServerConfig {
        MCPServerConfig(
            name: "Xcode",
            endpoint: URL(string: "mcp://stdio/xcode")!,
            transport: .stdio,
            command: "/usr/bin/xcrun",
            arguments: ["mcpbridge"]
        )
    }
}

// MARK: - JSON-RPC Types

private struct JSONRPCRequest: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: [String: AnyCodable]?
}

private struct JSONRPCNotification: Encodable {
    let jsonrpc = "2.0"
    let method: String
    let params: [String: AnyCodable]?
}

private struct JSONRPCResponse: Decodable {
    let jsonrpc: String
    let id: Int?
    let result: AnyCodable?
    let error: JSONRPCError?
}

private struct JSONRPCError: Decodable {
    let code: Int
    let message: String
    let data: AnyCodable?
}

// MARK: - AnyCodable Helper

/// Type-erased Codable for JSON-RPC params/results
struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported type")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }
}

// MARK: - MCP Client

/// Requests waiting for a stdio reply. Every access holds `lock`, so it is safe to hand to a timer closure (no `self` capture).
final class StdioWaiters: @unchecked Sendable {
    private let lock = NSLock()
    private var table: [Int: CheckedContinuation<Any, Error>] = [:]
    func add(_ id: Int, _ c: CheckedContinuation<Any, Error>) { lock.lock(); table[id] = c; lock.unlock() }
    func take(_ id: Int) -> CheckedContinuation<Any, Error>? { lock.lock(); defer { lock.unlock() }; return table.removeValue(forKey: id) }
    func takeAll() -> [CheckedContinuation<Any, Error>] { lock.lock(); defer { lock.unlock() }; let v = Array(table.values); table.removeAll(); return v }
}

/// MCP client supporting Streamable HTTP (all platforms) and stdio (macOS).
/// HTTP path is App Store–safe (URLSession only). stdio spawns a local process
/// (e.g. Xcode's mcpbridge) so the agent can control that app via MCP tools.
class MCPClient: ObservableObject {
    let config: MCPServerConfig

    @Published var state: MCPConnectionState = .disconnected
    @Published var serverInfo: MCPServerInfo?
    @Published var capabilities: MCPServerCapabilities?
    @Published var tools: [MCPTool] = []
    @Published var resources: [MCPResource] = []

    private var session: URLSession
    /// The signed-in token for a connector that uses sign-in. `true` asks for
    /// a fresh one, after the server has refused the last.
    private let tokenProvider: ((_ forceRefresh: Bool) async throws -> String)?
    private var sessionID: String?
    private var requestID: Int = 0
    private let protocolVersion = "2025-03-26"

    #if os(macOS)
    private var stdioProcess: Process?
    private var stdioStdin: FileHandle?
    private var stdioStdout: FileHandle?
    private let stdioLock = NSLock()
    private var stdioBuffer = Data()
    /// Round 16: the waiting requests live in their own lock-guarded table, so the timeout closure captures the table (Sendable) and not `self`.
    private let pendingStdio = StdioWaiters()
    #endif

    /// - Parameter urlSessionConfiguration: test seam (a stub URLProtocol);
    ///   the app always uses `.default`.
    init(config: MCPServerConfig, urlSessionConfiguration: URLSessionConfiguration = .default,
         tokenProvider: ((_ forceRefresh: Bool) async throws -> String)? = nil) {
        self.config = config
        self.tokenProvider = tokenProvider
        let urlConfig = urlSessionConfiguration
        urlConfig.timeoutIntervalForRequest = 90
        urlConfig.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: urlConfig)
    }

    // MARK: - Connection

    /// Connect to the MCP server (initialize handshake)
    func connect() async throws {
        await MainActor.run { state = .connecting }

        do {
            // Step 1: Send initialize request
            let initParams: [String: AnyCodable] = [
                "protocolVersion": AnyCodable(protocolVersion),
                "capabilities": AnyCodable([String: Any]()),
                "clientInfo": AnyCodable([
                    "name": "Ari",
                    "version": "4.0.0"
                ] as [String: Any])
            ]

            let result = try await sendRequest(method: "initialize", params: initParams)

            // Parse server info
            if let resultDict = result as? [String: Any] {
                if let serverInfoDict = resultDict["serverInfo"] as? [String: Any],
                   let name = serverInfoDict["name"] as? String,
                   let version = serverInfoDict["version"] as? String {
                    let info = MCPServerInfo(name: name, version: version)
                    await MainActor.run { self.serverInfo = info }
                }

                // Parse capabilities
                if let capDict = resultDict["capabilities"] as? [String: Any] {
                    let hasTools = capDict["tools"] != nil
                    let hasResources = capDict["resources"] != nil
                    let hasPrompts = capDict["prompts"] != nil

                    let caps = MCPServerCapabilities(
                        tools: hasTools ? MCPCapabilityInfo(listChanged: nil) : nil,
                        resources: hasResources ? MCPCapabilityInfo(listChanged: nil) : nil,
                        prompts: hasPrompts ? MCPCapabilityInfo(listChanged: nil) : nil
                    )
                    await MainActor.run { self.capabilities = caps }
                }
            }

            // Step 2: Send initialized notification
            try await sendNotification(method: "notifications/initialized", params: nil)

            await MainActor.run { state = .connected }

            // Step 3: Auto-fetch tools and resources
            if capabilities?.tools != nil {
                try await fetchTools()
            }
            if capabilities?.resources != nil {
                try await fetchResources()
            }

            print("[MCP] Connected to \(serverInfo?.name ?? config.name) v\(serverInfo?.version ?? "?")")
        } catch {
            let message = error.localizedDescription
            await MainActor.run { state = .error(message) }
            throw error
        }
    }

    /// Disconnect from the server
    func disconnect() async {
        #if os(macOS)
        if config.transport == .stdio {
            stopStdioProcess()
        }
        #endif

        // Send session termination if we have a session (HTTP only)
        if config.transport == .streamableHTTP, sessionID != nil {
            // Best-effort DELETE to terminate session
            var request = URLRequest(url: config.endpoint)
            request.httpMethod = "DELETE"
            try? await authorize(&request, forceRefresh: false)
            if let sid = sessionID {
                request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            }
            _ = try? await transfer(request)
        }

        sessionID = nil
        await MainActor.run {
            state = .disconnected
            tools = []
            resources = []
            serverInfo = nil
            capabilities = nil
        }
    }

    // MARK: - Tools

    /// Fetch available tools from the server
    func fetchTools() async throws {
        let result = try await sendRequest(method: "tools/list", params: nil)

        if let dict = result as? [String: Any],
           let toolsArray = dict["tools"] as? [[String: Any]] {

            var parsed: [MCPTool] = []
            for toolDict in toolsArray {
                guard let name = toolDict["name"] as? String else { continue }
                let desc = toolDict["description"] as? String

                var inputSchema: MCPToolInputSchema?
                if let schemaDict = toolDict["inputSchema"] as? [String: Any] {
                    inputSchema = parseInputSchema(schemaDict)
                }

                parsed.append(MCPTool(name: name, description: desc, inputSchema: inputSchema))
            }

            let finalParsed = parsed
            await MainActor.run { self.tools = finalParsed }
            print("[MCP] Discovered \(finalParsed.count) tools from \(config.name)")
        }
    }

    /// Call a tool on the server
    func callTool(name: String, arguments: [String: Any]) async throws -> MCPToolResult {
        let params: [String: AnyCodable] = [
            "name": AnyCodable(name),
            "arguments": AnyCodable(arguments)
        ]

        let result = try await sendRequest(method: "tools/call", params: params)

        if let dict = result as? [String: Any] {
            let isError = dict["isError"] as? Bool ?? false
            var content: [MCPContent] = []

            if let contentArray = dict["content"] as? [[String: Any]] {
                for item in contentArray {
                    let type = item["type"] as? String ?? "text"
                    switch type {
                    case "text":
                        if let text = item["text"] as? String {
                            content.append(.text(text))
                        }
                    case "image":
                        if let data = item["data"] as? String,
                           let mimeType = item["mimeType"] as? String {
                            content.append(.image(data: data, mimeType: mimeType))
                        }
                    case "audio":
                        if let data = item["data"] as? String,
                           let mimeType = item["mimeType"] as? String {
                            content.append(.audio(data: data, mimeType: mimeType))
                        }
                    case "resource_link":
                        if let uri = item["uri"] as? String {
                            content.append(.resourceLink(uri: uri, name: item["name"] as? String,
                                                         mimeType: item["mimeType"] as? String))
                        }
                    case "resource":
                        if let resource = item["resource"] as? [String: Any],
                           let uri = resource["uri"] as? String {
                            let text = resource["text"] as? String
                            let mimeType = resource["mimeType"] as? String
                            if let blob = resource["blob"] as? String,
                               let mimeType, mimeType.hasPrefix("audio/") {
                                content.append(.audio(data: blob, mimeType: mimeType))
                            } else {
                                content.append(.resource(uri: uri, text: text))
                            }
                        }
                    default:
                        if let text = item["text"] as? String {
                            content.append(.text(text))
                        }
                    }
                }
            }

            return MCPToolResult(content: content, isError: isError,
                                 structured: dict["structuredContent"] as? [String: Any],
                                 meta: dict["_meta"] as? [String: Any])
        }

        return MCPToolResult(content: [.text("No response")], isError: true)
    }

    // MARK: - Resources

    /// Fetch available resources from the server
    func fetchResources() async throws {
        let result = try await sendRequest(method: "resources/list", params: nil)

        if let dict = result as? [String: Any],
           let resourcesArray = dict["resources"] as? [[String: Any]] {

            var parsed: [MCPResource] = []
            for resDict in resourcesArray {
                guard let uri = resDict["uri"] as? String,
                      let name = resDict["name"] as? String else { continue }
                let desc = resDict["description"] as? String
                let mimeType = resDict["mimeType"] as? String
                parsed.append(MCPResource(uri: uri, name: name, description: desc, mimeType: mimeType))
            }

            let finalParsed = parsed
            await MainActor.run { self.resources = finalParsed }
        }
    }

    /// Read a specific resource
    func readResource(uri: String) async throws -> String {
        let params: [String: AnyCodable] = [
            "uri": AnyCodable(uri)
        ]

        let result = try await sendRequest(method: "resources/read", params: params)

        if let dict = result as? [String: Any],
           let contents = dict["contents"] as? [[String: Any]],
           let first = contents.first {
            return first["text"] as? String ?? first["blob"] as? String ?? ""
        }

        return ""
    }

    // MARK: - Transport dispatch

    private func sendRequest(method: String, params: [String: AnyCodable]?) async throws -> Any {
        requestID += 1
        let id = requestID
        let rpcRequest = JSONRPCRequest(id: id, method: method, params: params)
        let encoder = JSONEncoder()
        let body = try encoder.encode(rpcRequest)

        #if os(macOS)
        if config.transport == .stdio {
            return try await sendStdioRequest(id: id, body: body)
        }
        #else
        if config.transport == .stdio {
            throw MCPError.stdioUnavailable
        }
        #endif

        return try await sendHTTPRequest(body: body, id: id)
    }

    private func sendNotification(method: String, params: [String: AnyCodable]?) async throws {
        let notification = JSONRPCNotification(method: method, params: params)
        let encoder = JSONEncoder()
        let body = try encoder.encode(notification)

        #if os(macOS)
        if config.transport == .stdio {
            try await sendStdioNotification(body: body)
            return
        }
        #else
        if config.transport == .stdio {
            throw MCPError.stdioUnavailable
        }
        #endif

        try await sendHTTPNotification(body: body)
    }

    // MARK: - HTTP Transport

    /// The request with its headers, including the sign-in token if there is one.
    private func authorize(_ request: inout URLRequest, forceRefresh: Bool) async throws {
        applyHeaders(to: &request)
        if let tokenProvider {
            // Never over plain http.
            guard config.endpoint.scheme?.lowercased() == "https" else { throw MCPOAuthError.insecureURL }
            let token = try await tokenProvider(forceRefresh)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Largest reply or stdio message taken from an MCP server. `data(for:)` buffered a whole body (a streaming reply may
    /// run 300 s) and `Content-Length` was trusted: a hostile or compromised server could exhaust memory.
    static let maxMessageBytes = 8 * 1024 * 1024

    /// A session id is echoed into every later request header: printable ASCII only, bounded.
    static func acceptableSessionID(_ sid: String) -> String? {
        guard !sid.isEmpty, sid.utf8.count <= 256, sid.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        return sid
    }

    /// A redirect would take the token and the request wherever it pointed.
    private func transfer(_ request: URLRequest) async throws -> (Data, URLResponse) {
        // Never followed, whatever the credential: a custom header such as
        // `X-API-Key` is carried across a redirect to another host as readily as
        // an `Authorization` token, and a JSON-RPC endpoint has no reason to redirect.
        let (bytes, response) = try await session.bytes(for: request, delegate: MCPRedirectRefuser())
        if response.expectedContentLength > Int64(Self.maxMessageBytes) { throw MCPError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > Self.maxMessageBytes { throw MCPError.invalidResponse }
        }
        return (data, response)
    }

    /// Streamable HTTP lets a server answer with an event stream. This reads
    /// the whole stream and returns the event that answers request `id`.
    static func message(inEventStream data: Data, answering id: Int) -> Data? {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        for event in text.components(separatedBy: "\n\n") {
            let payload = event.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.hasPrefix("data:") }
                .map { line -> Substring in
                    let value = line.dropFirst(5)
                    return value.first == " " ? value.dropFirst() : value
                }
                .joined(separator: "\n")
            let candidate = Data(payload.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: candidate) as? [String: Any],
                  (object["id"] as? NSNumber)?.intValue == id,
                  object["result"] != nil || object["error"] != nil
            else { continue }
            return candidate
        }
        return nil
    }

    private func sendHTTPRequest(body: Data, id: Int, isRetry: Bool = false) async throws -> Any {
        // Validate endpoint scheme to prevent file:// or other dangerous URL schemes
        guard let scheme = config.endpoint.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MCPError.invalidResponse
        }

        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        try await authorize(&request, forceRefresh: isRetry)

        let (data, response) = try await transfer(request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw MCPError.invalidResponse
        }

        // Extract session ID from response headers (validate for header injection)
        if let sid = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id"), let ok = Self.acceptableSessionID(sid) {
            sessionID = ok
        }

        // Handle HTTP errors
        switch httpResponse.statusCode {
        case 200, 202:
            break
        case 401:
            // Refused before it ran, so asking again cannot do anything twice.
            if tokenProvider != nil, !isRetry {
                return try await sendHTTPRequest(body: body, id: id, isRetry: true)
            }
            throw MCPError.authenticationRequired
        case 403:
            throw MCPError.accessForbidden
        case 404:
            if sessionID != nil {
                sessionID = nil
                throw MCPError.sessionExpired
            }
            throw MCPError.notFound
        case 429:
            throw MCPError.rateLimited
        default:
            if httpResponse.statusCode >= 500 {
                throw MCPError.serverError(httpResponse.statusCode)
            }
            throw MCPError.httpError(httpResponse.statusCode)
        }

        // Parse JSON-RPC response
        let decoder = JSONDecoder()
        var payload = data
        if httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .hasPrefix("text/event-stream") == true {
            guard let message = Self.message(inEventStream: data, answering: id) else {
                throw MCPError.invalidResponse
            }
            payload = message
        }
        let rpcResponse = try decoder.decode(JSONRPCResponse.self, from: payload)

        if let error = rpcResponse.error {
            throw MCPError.rpcError(code: error.code, message: error.message)
        }

        return rpcResponse.result?.value ?? [String: Any]()
    }

    private func sendHTTPNotification(body: Data) async throws {
        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        try await authorize(&request, forceRefresh: false)

        let (_, response) = try await transfer(request)

        if let httpResponse = response as? HTTPURLResponse,
           let sid = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id"), let ok = Self.acceptableSessionID(sid) {
            sessionID = ok
        }
    }

    // MARK: - stdio Transport (macOS)

    #if os(macOS)
    private func ensureStdioProcess() throws {
        if let p = stdioProcess, p.isRunning { return }

        guard let command = config.command, !command.isEmpty else {
            throw MCPError.stdioMisconfigured
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = config.arguments ?? []
        process.environment = WorkspaceSeatbelt.scrubbedChildEnvironment(ProcessInfo.processInfo.environment)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        // Log stderr for diagnostics (Xcode mcpbridge may print useful errors)
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8), !s.isEmpty {
                print("[MCP stdio stderr] \(s.prefix(500))")
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.handleStdioData(data)
        }

        try process.run()
        stdioProcess = process
        stdioStdin = inPipe.fileHandleForWriting
        stdioStdout = outPipe.fileHandleForReading
        print("[MCP] Started stdio process: \(command) \((config.arguments ?? []).joined(separator: " "))")
    }

    private func stopStdioProcess() {
        stdioStdout?.readabilityHandler = nil
        stdioProcess?.terminate()
        stdioProcess = nil
        stdioStdin = nil
        stdioStdout = nil
        let pending = pendingStdio.takeAll()
        stdioLock.lock()
        stdioBuffer = Data()
        stdioLock.unlock()
        for cont in pending {
            cont.resume(throwing: MCPError.stdioDisconnected)
        }
    }

    private func sendStdioRequest(id: Int, body: Data) async throws -> Any {
        try ensureStdioProcess()
        // Round 11: register the waiting request BEFORE the write (a fast server's reply used to arrive with nobody to give it to, and the
        // caller hung for good) and give it a time limit (a server that never answers used to hold the tool loop forever).
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any, Error>) in
            pendingStdio.add(id, cont)
            do { try writeStdioMessage(body) } catch {
                pendingStdio.take(id)?.resume(throwing: error)
                return
            }
            let waiters = pendingStdio
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.stdioTimeout(forBody: body)) {
                waiters.take(id)?.resume(throwing: MCPError.timedOut)
            }
        }
    }

    static let stdioRequestTimeout: TimeInterval = 60
    /// Round 12: a tool call (a build, a browser task, a large export) may legitimately run for minutes; the 60 s limit made it fail while the
    /// server kept running and dropped its late reply. Calls get a longer limit; everything else (initialize, list) keeps 60 s.
    nonisolated static let stdioToolCallTimeout: TimeInterval = 600
    nonisolated static func stdioTimeout(forBody body: Data) -> TimeInterval {
        if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any], obj["method"] as? String == "tools/call" { return stdioToolCallTimeout }
        return stdioRequestTimeout
    }

    private func sendStdioNotification(body: Data) async throws {
        try ensureStdioProcess()
        try writeStdioMessage(body)
    }

    /// MCP stdio framing: Content-Length header + JSON body
    private func writeStdioMessage(_ jsonBody: Data) throws {
        guard let stdin = stdioStdin else { throw MCPError.stdioDisconnected }
        let header = "Content-Length: \(jsonBody.count)\r\n\r\n"
        guard let headerData = header.data(using: .utf8) else { throw MCPError.invalidResponse }
        stdin.write(headerData)
        stdin.write(jsonBody)
    }

    private func handleStdioData(_ data: Data) {
        stdioLock.lock()
        stdioBuffer.append(data)
        // A server that never completes a message must not grow the buffer without end.
        if stdioBuffer.count > Self.maxMessageBytes + 65_536 { stdioBuffer.removeAll() }

        while true {
            guard let message = Self.extractFramedMessage(from: &stdioBuffer) else { break }
            stdioLock.unlock()
            processStdioMessage(message)
            stdioLock.lock()
        }
        stdioLock.unlock()
    }

    /// Parse one Content-Length framed message from the buffer; returns nil if incomplete.
    private static func extractFramedMessage(from buffer: inout Data) -> Data? {
        // Need header terminator
        guard let headerEndRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            // Fallback: some servers send newline-delimited JSON without framing
            if let nl = buffer.firstIndex(of: UInt8(ascii: "\n")),
               let first = buffer.first, first == UInt8(ascii: "{") {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            return nil
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        guard let header = String(data: headerData, encoding: .utf8) else {
            buffer.removeSubrange(buffer.startIndex..<headerEndRange.upperBound)
            return nil
        }
        var contentLength: Int?
        for line in header.split(whereSeparator: { $0 == "\r" || $0 == "\n" }) {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                contentLength = Int(parts[1])
            }
        }
        guard let length = contentLength, length >= 0, length <= maxMessageBytes else {
            // A declared size the app will not buffer: drop everything rather than wait for it.
            buffer.removeAll()
            return nil
        }
        let bodyStart = headerEndRange.upperBound
        let bodyEnd = buffer.index(bodyStart, offsetBy: length, limitedBy: buffer.endIndex)
        guard let bodyEnd, bodyEnd <= buffer.endIndex else { return nil }
        let body = buffer.subdata(in: bodyStart..<bodyEnd)
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)
        return body
    }

    private func processStdioMessage(_ data: Data) {
        let decoder = JSONDecoder()
        guard let rpc = try? decoder.decode(JSONRPCResponse.self, from: data) else {
            // Might be a notification from server — ignore for now
            if let s = String(data: data, encoding: .utf8) {
                print("[MCP stdio] non-response: \(s.prefix(200))")
            }
            return
        }
        guard let id = rpc.id else { return }

        guard let cont = pendingStdio.take(id) else { return }
        if let error = rpc.error {
            cont.resume(throwing: MCPError.rpcError(code: error.code, message: error.message))
        } else {
            cont.resume(returning: rpc.result?.value ?? [String: Any]())
        }
    }
    #endif

    private func applyHeaders(to request: inout URLRequest) {
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")

        if let sid = sessionID {
            request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }

        // Credentials (bearer token, custom headers such as X-API-Key or Cookie) go out only
        // over https or to a loopback/LAN host: over plain http to a public host they would
        // cross the network in the clear (ATS is off app-wide, so nothing else stops it).
        let credentialsAllowed: Bool = {
            guard let scheme = config.endpoint.scheme?.lowercased() else { return false }
            if scheme == "https" { return true }
            guard scheme == "http", let host = config.endpoint.host else { return false }
            return EndpointValidator.isLocalOrPrivateHost(host)
        }()

        if credentialsAllowed, let token = config.authToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        if credentialsAllowed, let custom = config.customHeaders {
            // Block security-sensitive headers that could enable request smuggling
            let forbidden: Set<String> = ["host", "transfer-encoding", "content-length",
                                          "content-encoding", "connection", "upgrade",
                                          "authorization", "mcp-protocol-version", "mcp-session-id"]
            for (key, value) in custom {
                guard !forbidden.contains(key.lowercased()) else {
                    print("[MCP] Blocked forbidden custom header: \(key)")
                    continue
                }
                // Reject header names or values containing CRLF to prevent header injection
                guard !key.contains("\r"), !key.contains("\n"),
                      !value.contains("\r"), !value.contains("\n") else {
                    print("[MCP] Blocked header with CRLF characters: \(key)")
                    continue
                }
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
    }

    // MARK: - Helpers

    private func parseInputSchema(_ dict: [String: Any]) -> MCPToolInputSchema {
        let type = dict["type"] as? String
        let required = dict["required"] as? [String]

        var properties: [String: MCPPropertySchema]?
        if let propsDict = dict["properties"] as? [String: [String: Any]] {
            var parsed: [String: MCPPropertySchema] = [:]
            for (key, propDict) in propsDict {
                parsed[key] = MCPPropertySchema(
                    type: propDict["type"] as? String,
                    description: propDict["description"] as? String,
                    enumValues: propDict["enum"] as? [String]
                )
            }
            properties = parsed
        }

        return MCPToolInputSchema(type: type, properties: properties, required: required)
    }
}

// MARK: - MCP Errors

enum MCPError: LocalizedError {
    case invalidResponse
    case authenticationRequired
    case accessForbidden
    case sessionExpired
    case notFound
    case rateLimited
    case serverError(Int)
    case httpError(Int)
    case rpcError(code: Int, message: String)
    case stdioUnavailable
    case stdioMisconfigured
    case stdioDisconnected
    case timedOut

    var errorDescription: String? {
        switch self {
        case .timedOut: return "The MCP server did not answer in time"
        case .invalidResponse: return "Invalid response from MCP server"
        case .authenticationRequired: return "Authentication required"
        case .accessForbidden: return "Access forbidden"
        case .sessionExpired: return "Session expired — reconnect required"
        case .notFound: return "Resource not found"
        case .rateLimited: return "Rate limited — try again later"
        case .serverError(let code): return "Server error (\(code))"
        case .httpError(let code): return "HTTP error (\(code))"
        case .rpcError(_, let message): return message
        case .stdioUnavailable: return "stdio MCP is only available on macOS"
        case .stdioMisconfigured: return "stdio MCP server needs a command path (e.g. /usr/bin/xcrun)"
        case .stdioDisconnected: return "stdio MCP process disconnected"
        }
    }
}

extension MCPServerConfig {
    /// The placeholder endpoint a stdio server carries (`mcp://stdio/<name>`). Round 18: built with URLComponents, so a name with a space, a `%` or
    /// non-ASCII text is percent-encoded instead of making `URL(string:)` return nil and a force-unwrap crash the Settings sheet.
    static func stdioPlaceholderURL(name: String) -> URL {
        var components = URLComponents()
        components.scheme = "mcp"
        components.host = "stdio"
        components.path = "/" + name.lowercased()
        return components.url ?? URL(string: "mcp://stdio/server")!
    }
}
