//
//  MCPSettingsView.swift
//  Ari
//
//  Settings view for managing MCP server connections.
//  Users can add, remove, and connect to MCP servers.
//

import SwiftUI

struct MCPSettingsView: View {
    @ObservedObject var manager = MCPManager.shared
    @State private var showingAddServer = false
    @State private var editingServer: MCPServerConfig?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "puzzlepiece.extension")
                    .foregroundColor(.accentColor)
                Text("MCP Servers")
                    .font(.headline)
                Spacer()
                Button {
                    showingAddServer = true
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            if manager.servers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "puzzlepiece")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("No MCP Servers")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("Add an MCP server so the agent can control external apps (Xcode, browsers, issue trackers, …).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    #if os(macOS)
                    Button {
                        addXcodePreset()
                    } label: {
                        Label("Connect Xcode MCP", systemImage: "hammer.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 4)
                    #endif
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                List {
                    ForEach(manager.servers) { server in
                        MCPServerRow(server: server, manager: manager)
                            .contextMenu {
                                Button {
                                    editingServer = server
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }

                                let state = manager.connectionState(for: server.id)
                                if state == .connected {
                                    Button {
                                        Task { await manager.disconnect(from: server.id) }
                                    } label: {
                                        Label("Disconnect", systemImage: "wifi.slash")
                                    }
                                } else {
                                    Button {
                                        Task { await manager.connect(to: server.id) }
                                    } label: {
                                        Label("Connect", systemImage: "wifi")
                                    }
                                }

                                Divider()

                                Button(role: .destructive) {
                                    manager.removeServer(server)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                    }
                    .onDelete { offsets in
                        manager.removeServer(at: offsets)
                    }
                }
                .listStyle(.plain)
            }

            // Connected tools summary
            if !manager.allTools.isEmpty {
                Divider()
                HStack {
                    Image(systemName: "wrench.and.screwdriver")
                        .foregroundColor(.green)
                    Text("\(manager.allTools.count) tools available")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }

            #if os(macOS)
            if !manager.servers.contains(where: { $0.name == "Xcode" && $0.transport == .stdio }) {
                Divider()
                Button {
                    addXcodePreset()
                } label: {
                    Label("Add Xcode MCP", systemImage: "hammer")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
            #endif
        }
        .sheet(isPresented: $showingAddServer) {
            MCPAddServerSheet { config in
                manager.addServer(config)
                Task { await manager.connect(to: config.id) }
            }
        }
        .sheet(item: $editingServer) { server in
            MCPEditServerSheet(server: server) { updated in
                manager.updateServer(updated)
            }
        }
    }

    #if os(macOS)
    private func addXcodePreset() {
        let config = MCPServerConfig.xcodePreset()
        manager.addServer(config)
        Task { await manager.connect(to: config.id) }
    }
    #endif
}

// MARK: - Server Row

struct MCPServerRow: View {
    let server: MCPServerConfig
    @ObservedObject var manager: MCPManager

    var body: some View {
        HStack(spacing: 10) {
            // Status indicator
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack(spacing: 4) {
                    Text(server.transport.displayName)
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12))
                        .cornerRadius(3)
                    Text(server.connectionSummary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    if let client = manager.clients[server.id], client.state == .connected {
                        Text("(\(client.tools.count) tools)")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                }
            }

            Spacer()

            // Connect/disconnect button
            Button {
                Task {
                    let state = manager.connectionState(for: server.id)
                    if state == .connected {
                        await manager.disconnect(from: server.id)
                    } else {
                        await manager.connect(to: server.id)
                    }
                }
            } label: {
                Group {
                    let state = manager.connectionState(for: server.id)
                    switch state {
                    case .connecting:
                        ProgressView()
                            .scaleEffect(0.6)
                    case .connected:
                        Image(systemName: "wifi")
                            .foregroundColor(.green)
                    case .error:
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.red)
                    default:
                        Image(systemName: "wifi.slash")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch manager.connectionState(for: server.id) {
        case .connected: return .green
        case .connecting: return .yellow
        case .error: return .red
        case .disconnected: return .gray
        }
    }
}

// MARK: - Add Server Sheet

struct MCPAddServerSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var endpoint = ""
    @State private var authToken = ""
    @State private var transport: MCPTransport = .streamableHTTP
    @State private var command = "/usr/bin/xcrun"
    @State private var arguments = "mcpbridge"
    let onAdd: (MCPServerConfig) -> Void

    private var canAdd: Bool {
        guard !name.isEmpty else { return false }
        switch transport {
        case .streamableHTTP:
            return !endpoint.isEmpty && URL(string: endpoint) != nil
        case .stdio:
            return !command.isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Name", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                    #if os(macOS)
                    Picker("Transport", selection: $transport) {
                        ForEach(MCPTransport.allCases) { t in
                            Text(t.displayName).tag(t)
                        }
                    }
                    #endif
                    if transport == .streamableHTTP {
                        TextField("Endpoint URL", text: $endpoint)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    } else {
                        TextField("Command", text: $command)
                            .font(.system(.body, design: .monospaced))
                        TextField("Arguments (space-separated)", text: $arguments)
                            .font(.system(.body, design: .monospaced))
                    }
                }

                if transport == .streamableHTTP {
                    Section("Authentication (Optional)") {
                        SecureField("Bearer Token", text: $authToken)
                    }
                }

                Section {
                    Text(transport == .stdio
                         ? "stdio launches a local MCP process (macOS). For Xcode: enable Intelligence → MCP in Xcode Settings, then use command `/usr/bin/xcrun` with args `mcpbridge`. The agent can then call Xcode tools (build, test, project structure) via mcp:… in a Code Session."
                         : "HTTP MCP servers must support Streamable HTTP transport. Works on iOS and macOS.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                #if os(macOS)
                Section {
                    Button {
                        name = "Xcode"
                        transport = .stdio
                        command = "/usr/bin/xcrun"
                        arguments = "mcpbridge"
                    } label: {
                        Label("Fill Xcode preset", systemImage: "hammer")
                    }
                }
                #endif
            }
            .navigationTitle("Add MCP Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let config: MCPServerConfig
                        switch transport {
                        case .streamableHTTP:
                            guard let url = URL(string: endpoint) else { return }
                            config = MCPServerConfig(
                                name: name,
                                endpoint: url,
                                authToken: authToken.isEmpty ? nil : authToken,
                                transport: .streamableHTTP
                            )
                        case .stdio:
                            let args = arguments
                                .split(whereSeparator: { $0.isWhitespace })
                                .map(String.init)
                            config = MCPServerConfig(
                                name: name,
                                endpoint: URL(string: "mcp://stdio/\(name.lowercased())")!,
                                transport: .stdio,
                                command: command,
                                arguments: args
                            )
                        }
                        onAdd(config)
                        dismiss()
                    }
                    .disabled(!canAdd)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 380)
        #endif
    }
}

// MARK: - Edit Server Sheet

struct MCPEditServerSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var name: String
    @State private var endpoint: String
    @State private var authToken: String
    @State private var isEnabled: Bool
    @State private var transport: MCPTransport
    @State private var command: String
    @State private var arguments: String
    let serverID: UUID
    let onSave: (MCPServerConfig) -> Void

    init(server: MCPServerConfig, onSave: @escaping (MCPServerConfig) -> Void) {
        self.serverID = server.id
        self.onSave = onSave
        _name = State(initialValue: server.name)
        _endpoint = State(initialValue: server.endpoint.absoluteString)
        _authToken = State(initialValue: server.authToken ?? "")
        _isEnabled = State(initialValue: server.isEnabled)
        _transport = State(initialValue: server.transport)
        _command = State(initialValue: server.command ?? "")
        _arguments = State(initialValue: (server.arguments ?? []).joined(separator: " "))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Name", text: $name)
                    Text("Transport: \(transport.displayName)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if transport == .streamableHTTP {
                        TextField("Endpoint URL", text: $endpoint)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    } else {
                        TextField("Command", text: $command)
                            .font(.system(.body, design: .monospaced))
                        TextField("Arguments", text: $arguments)
                            .font(.system(.body, design: .monospaced))
                    }
                }

                if transport == .streamableHTTP {
                    Section("Authentication") {
                        SecureField("Bearer Token", text: $authToken)
                    }
                }

                Section {
                    Toggle("Enabled", isOn: $isEnabled)
                }
            }
            .navigationTitle("Edit Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let config: MCPServerConfig
                        switch transport {
                        case .streamableHTTP:
                            guard let url = URL(string: endpoint) else { return }
                            config = MCPServerConfig(
                                id: serverID,
                                name: name,
                                endpoint: url,
                                authToken: authToken.isEmpty ? nil : authToken,
                                isEnabled: isEnabled,
                                transport: .streamableHTTP
                            )
                        case .stdio:
                            let args = arguments
                                .split(whereSeparator: { $0.isWhitespace })
                                .map(String.init)
                            config = MCPServerConfig(
                                id: serverID,
                                name: name,
                                endpoint: URL(string: endpoint) ?? URL(string: "mcp://stdio/\(name.lowercased())")!,
                                isEnabled: isEnabled,
                                transport: .stdio,
                                command: command,
                                arguments: args
                            )
                        }
                        onSave(config)
                        dismiss()
                    }
                    .disabled(name.isEmpty || (transport == .streamableHTTP && endpoint.isEmpty) || (transport == .stdio && command.isEmpty))
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 340)
        #endif
    }
}
