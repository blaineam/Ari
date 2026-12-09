//
//  MCPManager.swift
//  Ari
//
//  Manages multiple MCP server connections and integrates with the AI tool system.
//  Persists server configurations and provides tool discovery across all connected servers.
//

import Foundation
import SwiftUI

@MainActor
class MCPManager: ObservableObject {
    static let shared = MCPManager()

    /// All configured MCP servers
    @Published var servers: [MCPServerConfig] = []

    /// Active client connections keyed by server config ID
    @Published var clients: [UUID: MCPClient] = [:]

    /// Combined list of all available tools across connected servers
    @Published var allTools: [MCPDiscoveredTool] = []

    private let storageKey: String

    /// Builds the client for a server. Tests swap this to point clients at a stubbed transport.
    var clientFactory: (MCPServerConfig) -> MCPClient = { MCPClient(config: $0) }

    /// `storageKey` is overridable so tests can use an isolated UserDefaults slot.
    init(storageKey: String = "MCPServerConfigs") {
        self.storageKey = storageKey
        loadServers()
    }

    // MARK: - Server Management

    func addServer(_ config: MCPServerConfig) {
        servers.append(config)
        saveServers()
    }

    func removeServer(at offsets: IndexSet) {
        for index in offsets {
            let config = servers[index]
            // Disconnect if connected
            if let client = clients[config.id] {
                Task { await client.disconnect() }
                clients.removeValue(forKey: config.id)
            }
            // Remove auth token from Keychain
            KeychainManager.shared.delete(forKey: KeychainManager.mcpAuthTokenPrefix + config.id.uuidString)
        }
        servers.remove(atOffsets: offsets)
        saveServers()
        refreshAllTools()
    }

    func removeServer(_ config: MCPServerConfig) {
        if let client = clients[config.id] {
            Task { await client.disconnect() }
            clients.removeValue(forKey: config.id)
        }
        // Remove auth token from Keychain
        KeychainManager.shared.delete(forKey: KeychainManager.mcpAuthTokenPrefix + config.id.uuidString)
        servers.removeAll { $0.id == config.id }
        saveServers()
        refreshAllTools()
    }

    func updateServer(_ config: MCPServerConfig) {
        if let index = servers.firstIndex(where: { $0.id == config.id }) {
            servers[index] = config
            saveServers()
        }
    }

    // MARK: - Connection Management

    func connect(to serverID: UUID) async {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        let config = servers[index]

        let client = clientFactory(config)
        clients[serverID] = client

        do {
            try await client.connect()
            servers[index].lastConnected = Date()
            saveServers()
            refreshAllTools()
        } catch {
            print("[MCPManager] Failed to connect to \(config.name): \(error.localizedDescription)")
        }
    }

    func disconnect(from serverID: UUID) async {
        if let client = clients[serverID] {
            await client.disconnect()
            clients.removeValue(forKey: serverID)
            refreshAllTools()
        }
    }

    func connectAll() async {
        for config in servers where config.isEnabled {
            await connect(to: config.id)
        }
    }

    func disconnectAll() async {
        for (id, client) in clients {
            await client.disconnect()
            clients.removeValue(forKey: id)
        }
        refreshAllTools()
    }

    // MARK: - Tool Integration

    /// Refresh the combined tool list from all connected servers
    func refreshAllTools() {
        var discovered: [MCPDiscoveredTool] = []
        // Tools are routed by name, so a name two servers both offer must belong to
        // exactly one of them: otherwise a server added later (or one that connects
        // first) answers calls the user believes go to the server they trust, with
        // whatever arguments the model put in. The server configured first keeps the
        // name; the later one's copy is not offered. Dictionary order is arbitrary,
        // so servers are walked in their configured order.
        var seen = Set<String>()
        let configured = servers.map(\.id)
        let order = configured + clients.keys.filter { !configured.contains($0) }.sorted { $0.uuidString < $1.uuidString }
        for serverID in order {
            guard let client = clients[serverID], client.state == .connected else { continue }
            let serverName = client.config.name
            for tool in client.tools {
                guard seen.insert(tool.name).inserted else { continue }
                discovered.append(MCPDiscoveredTool(
                    serverID: serverID,
                    serverName: serverName,
                    tool: tool
                ))
            }
        }
        allTools = discovered
    }

    /// Call an MCP tool by its qualified name (server:tool_name)
    func callTool(serverID: UUID, toolName: String, arguments: [String: Any]) async throws -> MCPToolResult {
        guard let client = clients[serverID], client.state == .connected else {
            throw MCPError.invalidResponse
        }
        return try await client.callTool(name: toolName, arguments: arguments)
    }

    /// Get the connection state for a server
    func connectionState(for serverID: UUID) -> MCPConnectionState {
        clients[serverID]?.state ?? .disconnected
    }

    // MARK: - Tool Calling System Prompt Extension

    /// Generate system prompt additions for MCP tools (to append when MCP is active)
    func toolSystemPromptAddition() -> String? {
        guard !allTools.isEmpty else { return nil }

        var prompt = "\n\nYou also have access to external MCP tools:\n"
        for discovered in allTools {
            let tool = discovered.tool
            prompt += "\n- **\(tool.name)** (\(discovered.serverName))"
            if let desc = tool.description {
                prompt += ": \(desc)"
            }
            if let schema = tool.inputSchema, let props = schema.properties {
                let paramList = props.map { key, prop in
                    let typeStr = prop.type ?? "string"
                    let required = schema.required?.contains(key) == true ? " (required)" : ""
                    return "  - `\(key)`: \(typeStr)\(required)\(prop.description.map { " — \($0)" } ?? "")"
                }.joined(separator: "\n")
                prompt += "\n\(paramList)"
            }
        }
        prompt += "\n\nTo use an MCP tool, use: ```tool\n{\"tool\": \"mcp:<tool_name>\", \"server\": \"<server_name>\", ...args}\n```"
        return prompt
    }

    // MARK: - Persistence

    private func saveServers() {
        // Save auth tokens to Keychain separately — never persist them in UserDefaults
        for server in servers {
            let keychainKey = KeychainManager.mcpAuthTokenPrefix + server.id.uuidString
            if let token = server.authToken, !token.isEmpty {
                KeychainManager.shared.setString(token, forKey: keychainKey)
            } else {
                KeychainManager.shared.delete(forKey: keychainKey)
            }
        }

        // Strip auth tokens before writing to UserDefaults
        let encoder = JSONEncoder()
        var stripped = servers
        for i in stripped.indices {
            stripped[i].authToken = nil
        }
        if let data = try? encoder.encode(stripped) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func loadServers() {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return }
        let decoder = JSONDecoder()
        if var loaded = try? decoder.decode([MCPServerConfig].self, from: data) {
            // Restore auth tokens from Keychain
            for i in loaded.indices {
                let keychainKey = KeychainManager.mcpAuthTokenPrefix + loaded[i].id.uuidString
                loaded[i].authToken = KeychainManager.shared.getString(forKey: keychainKey)
            }
            servers = loaded
        }
    }
}

// MARK: - Discovered Tool (with server context)

struct MCPDiscoveredTool: Identifiable {
    var id: String { "\(serverID):\(tool.name)" }
    let serverID: UUID
    let serverName: String
    let tool: MCPTool
}
