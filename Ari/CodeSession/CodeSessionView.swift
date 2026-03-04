//
//  CodeSessionView.swift
//  Ari
//
//  UI for managing code sessions — workspace selection, tool approval, session history (macOS only)
//  Supports multiple workspace directories per conversation.
//

import SwiftUI

#if os(macOS)

struct CodeSessionView: View {
    @ObservedObject var sessionManager = CodeSessionManager.shared
    @ObservedObject var chatModel = ChatModel.shared
    @Environment(\.dismiss) var dismiss
    @State private var newWhitelistCommand = ""
    @State private var newDangerousCommand = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Code Session")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                if sessionManager.isActive {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                        Text("Active")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    workspaceSection
                    if sessionManager.isActive {
                        securitySection
                        pendingApprovalsSection
                        historySection
                    }
                }
                .padding()
            }
        }
        .frame(minWidth: 550, idealWidth: 650, maxWidth: 750, minHeight: 450, idealHeight: 550)
    }

    // MARK: - Workspace Section

    private var workspaceSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Label("Workspaces", systemImage: "folder.fill")
                    .font(.headline)

                if sessionManager.workspaceURLs.isEmpty {
                    Text("No workspace selected. Add a project folder to begin.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(sessionManager.workspaceURLs, id: \.path) { url in
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundColor(.accentColor)
                            Text(url.path)
                                .font(.system(.body, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(action: {
                                sessionManager.removeWorkspace(url, chatModel: chatModel)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove this workspace")
                        }
                        .padding(8)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)
                    }
                }

                HStack {
                    Button(action: {
                        if let convID = chatModel.current?.id {
                            sessionManager.selectWorkspace(for: convID, chatModel: chatModel)
                        }
                    }) {
                        Label("Add Workspace", systemImage: "folder.badge.plus")
                    }

                    Spacer()

                    if sessionManager.isActive {
                        Button(action: {
                            sessionManager.deactivateWorkspace(chatModel: chatModel)
                        }) {
                            Label("Deactivate", systemImage: "stop.circle")
                        }
                        .foregroundColor(.red)
                    } else if !sessionManager.workspaceURLs.isEmpty {
                        Button(action: {
                            sessionManager.activateSession(chatModel: chatModel)
                        }) {
                            Label("Activate", systemImage: "play.circle")
                        }
                        .foregroundColor(.green)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Security Section

    private var securitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Security", systemImage: "lock.shield")
                    .font(.headline)

                Toggle("Auto-approve file reads & directory listings", isOn: Binding(
                    get: { sessionManager.autoApproveReads },
                    set: { sessionManager.autoApproveReads = $0 }
                ))

                Toggle("Auto-approve file writes & edits within workspace", isOn: Binding(
                    get: { sessionManager.autoApproveWorkspaceEdits },
                    set: { sessionManager.autoApproveWorkspaceEdits = $0 }
                ))

                Text("When enabled, file writes and edits are auto-approved if the target path is strictly within a workspace directory. Symlinks, hardlinks, and all filesystem escapes are blocked. Shell commands always require your approval.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                // Whitelisted commands
                HStack {
                    Text("Auto-Approved Commands")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Spacer()
                    Button("Reset Defaults") {
                        sessionManager.resetCommandLists()
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }

                Text("These commands run without asking. Click \u{2715} to remove.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                commandTagsView(
                    commands: sessionManager.whitelistedCommands,
                    tagColor: .green,
                    onRemove: { sessionManager.removeFromWhitelist($0) }
                )

                HStack {
                    TextField("Add command...", text: $newWhitelistCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: 180)
                        .onSubmit {
                            guard !newWhitelistCommand.isEmpty else { return }
                            sessionManager.addToWhitelist(newWhitelistCommand)
                            newWhitelistCommand = ""
                        }
                    Button("Add") {
                        guard !newWhitelistCommand.isEmpty else { return }
                        sessionManager.addToWhitelist(newWhitelistCommand)
                        newWhitelistCommand = ""
                    }
                    .disabled(newWhitelistCommand.isEmpty)
                }

                Divider()

                // Dangerous commands
                Text("Always-Ask Commands")
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("These commands always require per-use approval, even if whitelisted.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                commandTagsView(
                    commands: sessionManager.dangerousCommands,
                    tagColor: .red,
                    onRemove: { sessionManager.removeDangerous($0) }
                )

                HStack {
                    TextField("Add command...", text: $newDangerousCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: 180)
                        .onSubmit {
                            guard !newDangerousCommand.isEmpty else { return }
                            sessionManager.addToDangerous(newDangerousCommand)
                            newDangerousCommand = ""
                        }
                    Button("Add") {
                        guard !newDangerousCommand.isEmpty else { return }
                        sessionManager.addToDangerous(newDangerousCommand)
                        newDangerousCommand = ""
                    }
                    .disabled(newDangerousCommand.isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Flowing tag grid for command lists
    private func commandTagsView(commands: [String], tagColor: Color, onRemove: @escaping (String) -> Void) -> some View {
        let layout = FlowLayout(spacing: 4)
        return layout {
            ForEach(commands, id: \.self) { cmd in
                HStack(spacing: 3) {
                    Text(cmd)
                        .font(.system(.caption2, design: .monospaced))
                    Button(action: { onRemove(cmd) }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(tagColor.opacity(0.12))
                .foregroundColor(tagColor)
                .cornerRadius(4)
            }
        }
    }

    // MARK: - Pending Approvals Section

    @ViewBuilder
    private var pendingApprovalsSection: some View {
        if !sessionManager.pendingToolCalls.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Pending Approvals (\(sessionManager.pendingToolCalls.filter { $0.status == .pending }.count))", systemImage: "exclamationmark.shield")
                        .font(.headline)
                        .foregroundColor(.orange)

                    ForEach(sessionManager.pendingToolCalls.filter { $0.status == .pending }) { call in
                        toolCallRow(call)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func toolCallRow(_ call: ToolCall) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: toolIcon(for: call.tool))
                    .foregroundColor(.orange)
                Text(call.description)
                    .font(.system(.body, design: .monospaced))
                Spacer()
            }

            if let path = call.parameters["path"] {
                Text("Path: \(path)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let command = call.parameters["command"] {
                Text("$ \(command)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let query = call.parameters["query"] {
                Text("Query: \(query)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let url = call.parameters["url"] {
                Text("URL: \(url)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if let content = call.parameters["content"] {
                Text(content.prefix(200) + (content.count > 200 ? "..." : ""))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(5)
            }

            HStack {
                Button("Approve") {
                    sessionManager.approveToolCall(call)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)

                if call.tool == "run_command" {
                    Button("Approve & Always Allow") {
                        sessionManager.approveToolCall(call, alwaysAllow: true)
                    }
                    .buttonStyle(.bordered)
                }

                Button("Reject") {
                    sessionManager.rejectToolCall(call)
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.05))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }

    // MARK: - History Section

    private var historySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Session History", systemImage: "clock")
                        .font(.headline)
                    Spacer()
                    if !sessionManager.executedResults.isEmpty {
                        Button("Clear") {
                            sessionManager.clearHistory()
                        }
                        .font(.caption)
                    }
                }

                if sessionManager.executedResults.isEmpty {
                    Text("No tool calls executed yet")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(sessionManager.executedResults.suffix(20).reversed()) { result in
                        HStack {
                            Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(result.success ? .green : .red)
                                .font(.caption)
                            Text(result.tool)
                                .font(.system(.caption, design: .monospaced))
                            Spacer()
                            if let duration = result.duration {
                                Text(String(format: "%.1fs", duration))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Helpers

    private func toolIcon(for tool: String) -> String {
        switch tool {
        case "read_file": return "doc.text"
        case "write_file": return "doc.text.fill"
        case "edit_file": return "pencil"
        case "list_files": return "folder"
        case "run_command": return "terminal"
        case "web_search": return "magnifyingglass"
        case "web_fetch": return "globe"
        default: return "wrench"
        }
    }
}

// MARK: - Flow Layout (wrapping tag grid)

/// A layout that wraps children into multiple lines, like a text flow.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: maxWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX: CGFloat = bounds.minX
        var currentY: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > bounds.maxX && currentX > bounds.minX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: .unspecified)
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

#endif
