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
                    Text("Add an MCP server to extend AI capabilities with external tools.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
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
                    Text(server.endpoint.host ?? server.endpoint.absoluteString)
                        .font(.caption2)
                        .foregroundColor(.secondary)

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
    let onAdd: (MCPServerConfig) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Name", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                    TextField("Endpoint URL", text: $endpoint)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }

                Section("Authentication (Optional)") {
                    SecureField("Bearer Token", text: $authToken)
                }

                Section {
                    Text("MCP servers extend AI capabilities with external tools. The server must support Streamable HTTP transport.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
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
                        guard let url = URL(string: endpoint), !name.isEmpty else { return }
                        let config = MCPServerConfig(
                            name: name,
                            endpoint: url,
                            authToken: authToken.isEmpty ? nil : authToken
                        )
                        onAdd(config)
                        dismiss()
                    }
                    .disabled(name.isEmpty || endpoint.isEmpty || URL(string: endpoint) == nil)
                }
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 300)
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
    let serverID: UUID
    let onSave: (MCPServerConfig) -> Void

    init(server: MCPServerConfig, onSave: @escaping (MCPServerConfig) -> Void) {
        self.serverID = server.id
        self.onSave = onSave
        _name = State(initialValue: server.name)
        _endpoint = State(initialValue: server.endpoint.absoluteString)
        _authToken = State(initialValue: server.authToken ?? "")
        _isEnabled = State(initialValue: server.isEnabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Name", text: $name)
                    TextField("Endpoint URL", text: $endpoint)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }

                Section("Authentication") {
                    SecureField("Bearer Token", text: $authToken)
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
                        guard let url = URL(string: endpoint) else { return }
                        let config = MCPServerConfig(
                            id: serverID,
                            name: name,
                            endpoint: url,
                            authToken: authToken.isEmpty ? nil : authToken,
                            isEnabled: isEnabled
                        )
                        onSave(config)
                        dismiss()
                    }
                    .disabled(name.isEmpty || endpoint.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 300)
        #endif
    }
}
