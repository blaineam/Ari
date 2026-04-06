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
}

/// Content item returned from a tool call
enum MCPContent {
    case text(String)
    case image(data: String, mimeType: String)
    case resource(uri: String, text: String?)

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

/// Saved MCP server configuration
struct MCPServerConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var endpoint: URL
    var authToken: String?
    var customHeaders: [String: String]?
    var isEnabled: Bool = true
    var lastConnected: Date?

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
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

/// Lightweight MCP client using Streamable HTTP transport.
/// Sandbox-compliant: uses only URLSession, no process spawning.
class MCPClient: ObservableObject {
    let config: MCPServerConfig

    @Published var state: MCPConnectionState = .disconnected
    @Published var serverInfo: MCPServerInfo?
    @Published var capabilities: MCPServerCapabilities?
    @Published var tools: [MCPTool] = []
    @Published var resources: [MCPResource] = []

    private var session: URLSession
    private var sessionID: String?
    private var requestID: Int = 0
    private let protocolVersion = "2025-03-26"

    init(config: MCPServerConfig) {
        self.config = config
        let urlConfig = URLSessionConfiguration.default
        urlConfig.timeoutIntervalForRequest = 30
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
        // Send session termination if we have a session
        if sessionID != nil {
            // Best-effort DELETE to terminate session
            var request = URLRequest(url: config.endpoint)
            request.httpMethod = "DELETE"
            applyHeaders(to: &request)
            if let sid = sessionID {
                request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            }
            _ = try? await session.data(for: request)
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
                    case "resource":
                        if let resource = item["resource"] as? [String: Any],
                           let uri = resource["uri"] as? String {
                            let text = resource["text"] as? String
                            content.append(.resource(uri: uri, text: text))
                        }
                    default:
                        if let text = item["text"] as? String {
                            content.append(.text(text))
                        }
                    }
                }
            }

            return MCPToolResult(content: content, isError: isError)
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

    // MARK: - HTTP Transport

    private func sendRequest(method: String, params: [String: AnyCodable]?) async throws -> Any {
        requestID += 1
        let rpcRequest = JSONRPCRequest(id: requestID, method: method, params: params)

        let encoder = JSONEncoder()
        let body = try encoder.encode(rpcRequest)

        // Validate endpoint scheme to prevent file:// or other dangerous URL schemes
        guard let scheme = config.endpoint.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MCPError.invalidResponse
        }

        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyHeaders(to: &request)

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw MCPError.invalidResponse
        }

        // Extract session ID from response headers (validate for header injection)
        if let sid = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id"),
           !sid.contains("\r"), !sid.contains("\n"), !sid.contains("\0") {
            sessionID = sid
        }

        // Handle HTTP errors
        switch httpResponse.statusCode {
        case 200, 202:
            break
        case 401:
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
        let rpcResponse = try decoder.decode(JSONRPCResponse.self, from: data)

        if let error = rpcResponse.error {
            throw MCPError.rpcError(code: error.code, message: error.message)
        }

        return rpcResponse.result?.value ?? [String: Any]()
    }

    private func sendNotification(method: String, params: [String: AnyCodable]?) async throws {
        let notification = JSONRPCNotification(method: method, params: params)

        let encoder = JSONEncoder()
        let body = try encoder.encode(notification)

        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyHeaders(to: &request)

        let (_, response) = try await session.data(for: request)

        if let httpResponse = response as? HTTPURLResponse,
           let sid = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id") {
            sessionID = sid
        }
    }

    private func applyHeaders(to request: inout URLRequest) {
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")

        if let sid = sessionID {
            request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }

        if let token = config.authToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        if let custom = config.customHeaders {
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

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid response from MCP server"
        case .authenticationRequired: return "Authentication required"
        case .accessForbidden: return "Access forbidden"
        case .sessionExpired: return "Session expired — reconnect required"
        case .notFound: return "Resource not found"
        case .rateLimited: return "Rate limited — try again later"
        case .serverError(let code): return "Server error (\(code))"
        case .httpError(let code): return "HTTP error (\(code))"
        case .rpcError(_, let message): return message
        }
    }
}
