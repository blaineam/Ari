//
//  CodeSessionManager.swift
//  Ari
//
//  Manages agentic code editing sessions — workspace, tool execution, approval flow (macOS only)
//  Each conversation can have its own workspace(s) and code session state.
//  Supports multiple workspaces per conversation, web search/fetch, and MCP tool calls.
//

import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

/// Bookmark resolution options that differ by platform. iOS bookmarks created
/// via UIDocumentPicker are implicitly security-scoped — passing an empty
/// option set is correct. macOS needs the explicit `.withSecurityScope` flag.
fileprivate let _ariBookmarkResolveOptions: URL.BookmarkResolutionOptions = {
    #if os(macOS)
    return .withSecurityScope
    #else
    return []
    #endif
}()

fileprivate let _ariBookmarkCreateOptions: URL.BookmarkCreationOptions = {
    #if os(macOS)
    return .withSecurityScope
    #else
    return []
    #endif
}()

@MainActor
class CodeSessionManager: ObservableObject {
    static let shared = CodeSessionManager()

    /// Posted when user approves tool calls via inline UI or CodeSessionView, triggering execution in ChatView
    static let toolCallsApprovedNotification = Notification.Name("CodeSession_ToolCallsApproved")

    // MARK: - Published State

    /// Whether the code session is active for the CURRENT conversation
    @Published var isActive = false

    /// All workspace URLs for the CURRENT conversation (supports multiple)
    @Published var workspaceURLs: [URL] = []

    @Published var pendingToolCalls: [ToolCall] = []
    @Published var executedResults: [ToolCallResult] = []
    @Published var isExecutingTool = false

    /// Currently active conversation ID for code session
    @Published var activeConversationID: UUID?

    /// Source device ID when this session was activated via remote dispatch (nil = local)
    var remoteDispatchSourceDeviceID: String?

    /// Active remote approval request ID (for polling response)
    var pendingRemoteApprovalID: UUID?

    /// Agentic loop iteration counter (resets on new user message)
    @Published var currentIterationCount: Int = 0
    /// Maximum tool-call iterations before forcing a stop (user-configurable, default 50)
    static var maxAgenticIterations: Int {
        get { UserDefaults.standard.object(forKey: "CodeSession_MaxAgenticIterations") as? Int ?? 50 }
        set { UserDefaults.standard.set(newValue, forKey: "CodeSession_MaxAgenticIterations") }
    }

    /// The running agentic loop task (non-nil while loop is executing — used for stop button and guarding streaming)
    @Published var agenticLoopTask: Task<Void, Never>?

    /// Name of the tool currently executing (for live UI indicator)
    @Published var currentToolName: String?
    /// Human-readable summary of current tool's key parameter
    @Published var currentToolSummary: String?
    /// When the current agentic loop started (for elapsed time)
    @Published var agenticLoopStartTime: Date?

    /// Number of unique files modified this session
    var filesModifiedCount: Int { sessionFilesModified.values.reduce(0, +) }
    /// Number of commands run this session
    var commandsRunCount: Int { sessionCommandsRun.count }
    /// Number of web searches/fetches this session
    var webRequestCount: Int { sessionSearchQueries.count }

    /// A user message injected mid-loop (set when user sends a message while agentic loop is running)
    @Published var pendingInterruptMessage: String?

    /// Set by plan_submit when user approves — ChatView picks this up and writes the plan into conv.messages
    @Published var pendingPlanForHistory: String?

    /// Cancel the running agentic loop and clear the task reference.
    /// Also dismisses any pending question to unblock executeTool.
    func stopAgenticLoop() {
        agenticLoopTask?.cancel()
        agenticLoopTask = nil
        currentToolName = nil
        currentToolSummary = nil
        // Resume any pending question with a cancellation answer so executeTool unblocks
        if let q = pendingQuestion {
            pendingQuestion = nil
            q.continuation.resume(returning: "{\"cancelled\": true, \"reason\": \"Session stopped by user\"}")
        }
    }

    // MARK: - Session Mode (Code vs Plan)

    enum SessionMode: String, CaseIterable {
        case code = "Code Mode"
        case plan = "Plan Mode"
    }

    /// Current session mode — plan mode blocks all write/edit/run operations except .ari/plan.md
    @Published var sessionMode: SessionMode = .code

    // MARK: - LSP Manager

    #if os(macOS)
    /// Real LSP integration — one manager per primary workspace
    private var lspManager: LSPManager?
    #endif

    // MARK: - Agent Question (suspension until user answers)

    /// A question posed by the agent that suspends execution until the user responds.
    struct AgentQuestion: Identifiable {
        let id = UUID()
        /// Each question has display text and an optional list of choices.
        let questions: [(text: String, options: [String])]
        /// Free-text answers typed by the user (one per question).
        var textAnswers: [String]
        /// The continuation to resume once the user submits answers.
        fileprivate let continuation: CheckedContinuation<String, Never>

        init(questions: [(text: String, options: [String])], continuation: CheckedContinuation<String, Never>) {
            self.questions = questions
            self.textAnswers = Array(repeating: "", count: questions.count)
            self.continuation = continuation
        }
    }

    @Published var pendingQuestion: AgentQuestion?

    /// Called by CodeSessionView when the user submits answers to a pending question.
    @MainActor
    func answerQuestion(_ answers: [String]) {
        guard let q = pendingQuestion else { return }
        pendingQuestion = nil
        let answersDict = q.questions.enumerated().map { (i, qa) in
            "\"\(qa.text.prefix(80))\": \"\(answers.indices.contains(i) ? answers[i] : "")\""
        }.joined(separator: ", ")
        q.continuation.resume(returning: "{\(answersDict)}")
    }

    /// Session token/cost metrics
    @Published var sessionMetrics = SessionMetrics()
    /// Retains last session metrics after session ends so UI can still display cost/tokens
    @Published var lastSessionMetrics: SessionMetrics?

    /// Brief feedback message for workspace actions (auto-clears after display)
    struct WorkspaceFeedback: Equatable {
        let message: String
        let isError: Bool
        let id: UUID = UUID() // Ensures each feedback is unique for .onChange
        static func == (lhs: WorkspaceFeedback, rhs: WorkspaceFeedback) -> Bool {
            lhs.id == rhs.id
        }
    }
    @Published var workspaceFeedback: WorkspaceFeedback? = nil

    /// Whether the shell helper script is installed (for unsandboxed command execution)
    @Published var isShellHelperInstalled: Bool = ShellExecutor.isHelperInstalled

    // MARK: - Shell Helper Setup

    /// Install the shell helper script for unsandboxed command execution.
    /// Presents an NSOpenPanel for the user to grant write access to Application Scripts.
    func setupShellHelper() async {
        do {
            try await ShellExecutor.installHelper()
            isShellHelperInstalled = true
            workspaceFeedback = WorkspaceFeedback(message: "Shell access configured successfully", isError: false)
        } catch is CancellationError {
            workspaceFeedback = WorkspaceFeedback(message: "Shell setup cancelled", isError: true)
        } catch {
            workspaceFeedback = WorkspaceFeedback(message: "Shell setup failed: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Private

    /// One WorkspaceManager per workspace URL
    private var workspaceManagers: [URL: WorkspaceManager] = [:]

    /// Look up the WorkspaceManager for a given workspace URL. Returns nil if the
    /// URL isn't an active workspace. Used by ManualEditView so it can read/write
    /// through the same path the AI's tool calls use.
    func workspaceManager(for url: URL) -> WorkspaceManager? {
        return workspaceManagers[url]
    }

    /// One ShellExecutor per workspace URL (uses that workspace as working directory)
    private var shellExecutors: [URL: ShellExecutor] = [:]

    /// Bookmarks per workspace URL, keyed by conversation+url
    private var workspaceBookmarks: [URL: Data] = [:]

    /// Tracks which files have been read and when (relative path → read timestamp).
    /// Used to enforce must-read-before-edit and detect external file modifications.
    private var fileReadTimes: [String: Date] = [:]
    /// Tracks the file modification date at the time of last read (relative path → modDate).
    private var fileModDatesAtRead: [String: Date] = [:]

    /// Recent tool call signatures for doom loop detection (circular buffer, last 10).
    private var recentToolSignatures: [String] = []
    /// Number of consecutive identical tool calls to trigger doom loop intervention.
    /// 5 gives room for legitimate repeated builds (fix → build → fix → build → fix → build)
    /// without false-positives, while still catching true infinite loops.
    let doomLoopThreshold = 5

    /// File version history for undo support
    private let fileVersionStore = FileVersionStore()

    /// Agent-managed todo list (persists within the session, cleared on conversation switch)
    struct TodoItem {
        var text: String
        var done: Bool
    }
    private var todoList: [TodoItem] = []

    /// Session context tracking (metadata for system prompt enrichment)
    private var sessionFilesRead: Set<String> = []
    private var sessionFilesModified: [String: Int] = [:]
    private var sessionCommandsRun: [String] = []
    private var sessionSearchQueries: [String] = []

    /// Tracks which AGENTS.md/CLAUDE.md files have been injected this session (avoids re-injection)
    private var sessionInjectedRulePaths: Set<String> = []

    /// URLSession for web fetching
    private lazy var webSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    private let autoApproveReadsKey = "CodeSession_AutoApproveReads"
    private let autoApproveWorkspaceEditsKey = "CodeSession_AutoApproveWorkspaceEdits"
    private let autoApproveReadCommandsKey = "CodeSession_AutoApproveReadCommands"
    private let autoDiagnosticsKey = "CodeSession_AutoDiagnostics"
    private let autoFormatKey = "CodeSession_AutoFormat"
    private let envProtectionKey = "CodeSession_EnvProtection"

    /// Whether to protect credential files (.env, .pem, .key, etc.) from being read by the LLM
    var envProtection: Bool {
        get { UserDefaults.standard.object(forKey: envProtectionKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: envProtectionKey) }
    }

    /// Whether to auto-approve read-only operations (global preference)
    var autoApproveReads: Bool {
        get { UserDefaults.standard.bool(forKey: autoApproveReadsKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoApproveReadsKey) }
    }

    /// Whether to auto-approve write/edit operations whose paths are
    /// strictly confined within a workspace directory (global preference).
    var autoApproveWorkspaceEdits: Bool {
        get { UserDefaults.standard.bool(forKey: autoApproveWorkspaceEditsKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoApproveWorkspaceEditsKey) }
    }

    /// Whether to auto-approve safe read-only shell commands (ls, git status, etc.)
    var autoApproveReadCommands: Bool {
        get { UserDefaults.standard.bool(forKey: autoApproveReadCommandsKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoApproveReadCommandsKey) }
    }

    /// Whether to automatically run diagnostics (linter/type checker) after edits
    var autoDiagnostics: Bool {
        get { UserDefaults.standard.bool(forKey: autoDiagnosticsKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoDiagnosticsKey) }
    }

    /// Whether to automatically run code formatters (gofmt, prettier, rustfmt, etc.) after edits
    var autoFormat: Bool {
        get { UserDefaults.standard.bool(forKey: autoFormatKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoFormatKey) }
    }

    /// Token/cost tracking for the current session
    struct SessionMetrics {
        var promptTokens: Int = 0
        var completionTokens: Int = 0
        var totalCost: Double = 0.0
        var toolCallCount: Int = 0

        var totalTokens: Int { promptTokens + completionTokens }

        mutating func addUsage(prompt: Int, completion: Int, provider: String, model: String) {
            promptTokens += prompt
            completionTokens += completion
            totalCost += Self.estimateCost(prompt: prompt, completion: completion, provider: provider, model: model)
        }

        // Pricing in $/1M tokens (input, output). Updated March 2026.
        static func estimateCost(prompt: Int, completion: Int, provider: String, model: String) -> Double {
            let m = model.lowercased()
            let (inputRate, outputRate): (Double, Double) = {
                switch provider {
                case "Anthropic":
                    if m.contains("fable") || m.contains("mythos") { return (10.0, 50.0) }
                    // Opus 4.6+ dropped to $5/$25; older Opus was $15/$75
                    if m.contains("opus-4-8") || m.contains("opus-4-7") || m.contains("opus-4-6") { return (5.0, 25.0) }
                    if m.contains("opus-4")   { return (15.0, 75.0) }
                    if m.contains("sonnet-5") { return (3.0, 15.0) }
                    if m.contains("sonnet-4") { return (3.0, 15.0) }
                    if m.contains("haiku-4")  { return (1.0, 5.0) }
                    if m.contains("opus")     { return (15.0, 75.0) }
                    if m.contains("sonnet")   { return (3.0, 15.0) }
                    if m.contains("haiku")    { return (1.0, 5.0) }
                    return (3.0, 15.0) // safe default

                case "OpenAI":
                    // GPT-5 family
                    if m.contains("gpt-5.6-terra") { return (2.5, 15.0) }
                    if m.contains("gpt-5.6-luna") { return (1.0, 6.0) }
                    if m.contains("gpt-5.6")     { return (5.0, 30.0) }
                    if m.contains("gpt-5.5-pro") { return (30.0, 180.0) }
                    if m.contains("gpt-5.5")     { return (3.0, 15.0) }
                    if m.contains("gpt-5.4-pro") { return (6.0, 30.0) }
                    if m.contains("gpt-5.4-mini") { return (0.25, 1.0) }
                    if m.contains("gpt-5.4")     { return (2.5, 15.0) }
                    if m.contains("gpt-5.2")     { return (1.75, 10.0) }
                    if m.contains("gpt-5-mini") || m.contains("gpt-5mini") { return (0.25, 1.0) }
                    if m.contains("gpt-5")    { return (2.5, 10.0) }
                    return (2.5, 10.0)

                case "Grok":
                    if m.contains("grok-4.20") { return (2.0, 6.0) }
                    if m.contains("grok-4.3")  { return (1.25, 2.50) }
                    return (1.25, 2.50)

                case "Gemini":
                    if m.contains("3.1-pro")  { return (1.25, 10.0) }
                    if m.contains("3-flash") || m.contains("3.1-flash") { return (0.075, 0.30) }
                    if m.contains("2.5-pro")  { return (1.25, 10.0) }
                    if m.contains("flash-lite") { return (0.025, 0.10) }
                    if m.contains("flash")    { return (0.075, 0.30) }
                    if m.contains("pro")      { return (1.25, 10.0) }
                    return (0.075, 0.30) // safe default (flash tier)

                default:
                    return (0.0, 0.0) // local / Ollama — free
                }
            }()
            return (Double(prompt) * inputRate / 1_000_000) + (Double(completion) * outputRate / 1_000_000)
        }

        mutating func reset() {
            promptTokens = 0
            completionTokens = 0
            totalCost = 0.0
            toolCallCount = 0
        }
    }

    private init() {
        if !UserDefaults.standard.contains(key: autoApproveReadsKey) {
            UserDefaults.standard.set(true, forKey: autoApproveReadsKey)
        }
        if !UserDefaults.standard.contains(key: autoApproveWorkspaceEditsKey) {
            UserDefaults.standard.set(true, forKey: autoApproveWorkspaceEditsKey)
        }
        if !UserDefaults.standard.contains(key: autoApproveReadCommandsKey) {
            UserDefaults.standard.set(true, forKey: autoApproveReadCommandsKey)
        }
        if !UserDefaults.standard.contains(key: autoDiagnosticsKey) {
            UserDefaults.standard.set(true, forKey: autoDiagnosticsKey)
        }
        if !UserDefaults.standard.contains(key: autoFormatKey) {
            UserDefaults.standard.set(true, forKey: autoFormatKey)
        }
    }

    // MARK: - State Save/Restore (for Remote Dispatch)

    /// Snapshot of CodeSessionManager state for save/restore during remote dispatch
    struct CodeSessionState {
        let isActive: Bool
        let workspaceURLs: [URL]
        let activeConversationID: UUID?
        let workspaceManagers: [URL: WorkspaceManager]
        let shellExecutors: [URL: ShellExecutor]
        let workspaceBookmarks: [URL: Data]
        let pendingToolCalls: [ToolCall]
        let executedResults: [ToolCallResult]
    }

    /// Save the current state so it can be restored after remote dispatch execution
    func saveCurrentState() -> CodeSessionState {
        CodeSessionState(
            isActive: isActive,
            workspaceURLs: workspaceURLs,
            activeConversationID: activeConversationID,
            workspaceManagers: workspaceManagers,
            shellExecutors: shellExecutors,
            workspaceBookmarks: workspaceBookmarks,
            pendingToolCalls: pendingToolCalls,
            executedResults: executedResults
        )
    }

    /// Restore previously saved state (e.g., after remote dispatch execution completes)
    func restoreState(_ state: CodeSessionState) {
        // Stop accessing any workspaces that were set up for the remote dispatch
        for manager in workspaceManagers.values {
            manager.stopAccessing()
        }

        isActive = state.isActive
        workspaceURLs = state.workspaceURLs
        activeConversationID = state.activeConversationID
        workspaceManagers = state.workspaceManagers
        shellExecutors = state.shellExecutors
        workspaceBookmarks = state.workspaceBookmarks
        pendingToolCalls = state.pendingToolCalls
        executedResults = state.executedResults

        // Clear file tracking — restored state is a different context
        clearFileTracking()
        clearSessionTracking()

        // Re-start accessing restored workspaces
        for manager in state.workspaceManagers.values {
            _ = manager.startAccessing()
        }
    }

    /// Activate a temporary code session for specific workspace paths (used by remote dispatch).
    /// Caller should use saveCurrentState() first to preserve existing state.
    func activateForPaths(_ paths: [String]) {
        // Clear current state
        for manager in workspaceManagers.values {
            manager.stopAccessing()
        }
        workspaceManagers.removeAll()
        shellExecutors.removeAll()
        pendingToolCalls.removeAll()
        executedResults.removeAll()
        clearFileTracking()
        clearSessionTracking()
        // Stop accessing any previously activated browsable roots
        for root in activeBrowsableRoots {
            root.stopAccessingSecurityScopedResource()
        }
        activeBrowsableRoots.removeAll()

        // Load browsable roots to gain security-scoped access to workspace paths
        let browsableRoots = AriHelpersRegistry.shared.loadBrowsableRoots()
        print("🛠️ [CodeSession] activateForPaths: \(paths)")
        print("🛠️ [CodeSession] Browsable roots (\(browsableRoots.count)): \(browsableRoots.map { $0.path })")

        var urls: [URL] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            let normalizedPath = path.hasSuffix("/") ? path : path + "/"

            // Try to find a browsable root that covers this path and start its security scope
            var hasAccess = false
            for root in browsableRoots {
                let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
                if normalizedPath.hasPrefix(rootPath) || normalizedPath == rootPath {
                    if root.startAccessingSecurityScopedResource() {
                        activeBrowsableRoots.append(root)
                        hasAccess = true
                        print("🛠️ [CodeSession] Gained access via browsable root: \(root.path)")
                        break
                    } else {
                        print("🛠️ [CodeSession] startAccessingSecurityScopedResource() returned false for root: \(root.path)")
                    }
                }
            }

            // Also try existing code session bookmarks for this path
            if !hasAccess {
                let allBookmarkKeys = UserDefaults.standard.dictionaryRepresentation().keys.filter {
                    $0.hasPrefix("CodeSession_Bookmark_")
                }
                for key in allBookmarkKeys {
                    if let data = UserDefaults.standard.data(forKey: key) {
                        var isStale = false
                        if let bookmarkURL = try? URL(resolvingBookmarkData: data, options: _ariBookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &isStale),
                           !isStale, bookmarkURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                            let manager = WorkspaceManager(url: url, bookmark: data)
                            _ = manager.startAccessing()
                            workspaceManagers[url] = manager
                            shellExecutors[url] = ShellExecutor(workingDirectory: url)
                            urls.append(url)
                            hasAccess = true
                            print("🛠️ [CodeSession] Gained access via existing bookmark for: \(path)")
                            break
                        }
                    }
                }
            }

            if hasAccess && workspaceManagers[url] == nil {
                // We have root-level access, create manager without bookmark
                guard FileManager.default.fileExists(atPath: url.path) else {
                    print("🛠️ [CodeSession] Remote workspace path does not exist locally: \(path)")
                    continue
                }
                let manager = WorkspaceManager(url: url)
                _ = manager.startAccessing()
                workspaceManagers[url] = manager
                shellExecutors[url] = ShellExecutor(workingDirectory: url)
                urls.append(url)
            }

            if !hasAccess {
                print("🛠️ [CodeSession] No security-scoped access for remote path: \(path)")
            }
        }

        workspaceURLs = urls
        isActive = !urls.isEmpty
        isExecutingTool = false
        print("🛠️ [CodeSession] Activated for \(urls.count) remote workspace path(s)")
    }

    /// Add a single workspace path to the active remote dispatch code session.
    /// Reuses browsable root / bookmark resolution logic from activateForPaths.
    func addRemoteWorkspace(path: String) {
        let url = URL(fileURLWithPath: path)

        // Skip if already active
        if workspaceURLs.contains(where: { $0.path == url.path }) {
            print("🛠️ [CodeSession] Workspace already active: \(path)")
            return
        }

        let normalizedPath = path.hasSuffix("/") ? path : path + "/"
        var hasAccess = false

        // Try browsable roots
        let browsableRoots = AriHelpersRegistry.shared.loadBrowsableRoots()
        for root in browsableRoots {
            let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
            if normalizedPath.hasPrefix(rootPath) || normalizedPath == rootPath {
                if root.startAccessingSecurityScopedResource() {
                    activeBrowsableRoots.append(root)
                    hasAccess = true
                    print("🛠️ [CodeSession] Gained access for new workspace via browsable root: \(root.path)")
                    break
                }
            }
        }

        // Try existing bookmarks
        if !hasAccess {
            let allBookmarkKeys = UserDefaults.standard.dictionaryRepresentation().keys.filter {
                $0.hasPrefix("CodeSession_Bookmark_")
            }
            for key in allBookmarkKeys {
                if let data = UserDefaults.standard.data(forKey: key) {
                    var isStale = false
                    if let bookmarkURL = try? URL(resolvingBookmarkData: data, options: _ariBookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &isStale),
                       !isStale, bookmarkURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                        let manager = WorkspaceManager(url: url, bookmark: data)
                        _ = manager.startAccessing()
                        workspaceManagers[url] = manager
                        shellExecutors[url] = ShellExecutor(workingDirectory: url)
                        workspaceURLs.append(url)
                        hasAccess = true
                        isActive = true
                        print("🛠️ [CodeSession] Added workspace via bookmark: \(path)")
                        return
                    }
                }
            }
        }

        if hasAccess && workspaceManagers[url] == nil {
            guard FileManager.default.fileExists(atPath: url.path) else {
                print("🛠️ [CodeSession] Remote workspace path does not exist locally: \(path)")
                return
            }
            let manager = WorkspaceManager(url: url)
            _ = manager.startAccessing()
            workspaceManagers[url] = manager
            shellExecutors[url] = ShellExecutor(workingDirectory: url)
            workspaceURLs.append(url)
            isActive = true
            print("🛠️ [CodeSession] Added workspace via browsable root: \(path)")
        } else if !hasAccess {
            print("🛠️ [CodeSession] No security-scoped access for workspace: \(path)")
        }
    }

    /// Browsable roots currently being accessed for remote dispatch workspaces
    private var activeBrowsableRoots: [URL] = []

    // MARK: - Per-Conversation State Management

    /// Bookmark key for a specific conversation + workspace URL combo
    private func bookmarkKey(for conversationID: UUID, url: URL) -> String {
        let urlHash = url.path.data(using: .utf8)?.base64EncodedString().prefix(20) ?? "unknown"
        return "CodeSession_Bookmark_\(conversationID.uuidString)_\(urlHash)"
    }

    /// Legacy bookmark key (single workspace per conversation — for migration)
    private func legacyBookmarkKey(for conversationID: UUID) -> String {
        "CodeSession_Bookmark_\(conversationID.uuidString)"
    }

    /// Switch to a new conversation — save old state, load new state.
    /// Skips if a remote dispatch is actively using the code session to prevent
    /// UI navigation from tearing down the remote dispatch's workspace access.
    func switchToConversation(_ conversation: Conversation?) {
        // Don't tear down the code session if a remote dispatch is actively executing
        if remoteDispatchSourceDeviceID != nil {
            print("📂 switchToConversation skipped — remote dispatch is active for conversation \(activeConversationID?.uuidString ?? "nil")")
            return
        }

        // Stop accessing all old workspaces
        for manager in workspaceManagers.values {
            manager.stopAccessing()
        }

        // Shut down any running LSP servers
        #if os(macOS)
        if let lsp = lspManager {
            Task { await lsp.shutdownAll() }
            lspManager = nil
        }
        #endif

        // Clear transient state
        pendingToolCalls.removeAll()
        executedResults.removeAll()
        isExecutingTool = false
        workspaceManagers.removeAll()
        shellExecutors.removeAll()
        workspaceBookmarks.removeAll()
        clearFileTracking()
        clearSessionTracking()

        guard let conv = conversation else {
            isActive = false
            workspaceURLs = []
            activeConversationID = nil
            return
        }

        activeConversationID = conv.id

        // Restore workspaces from conversation paths
        let paths = conv.codeSessionWorkspacePaths
        var restoredURLs: [URL] = []
        var hasValidBookmark = false

        for path in paths {
            let url = URL(fileURLWithPath: path)
            // Try new key first, then legacy key
            let bookmark = UserDefaults.standard.data(forKey: bookmarkKey(for: conv.id, url: url))
                ?? UserDefaults.standard.data(forKey: legacyBookmarkKey(for: conv.id))

            if let bookmark = bookmark {
                if restoreWorkspace(from: bookmark, expectedURL: url) {
                    restoredURLs.append(url)
                    hasValidBookmark = true
                } else {
                    restoredURLs.append(url) // Show path even if access failed
                }
            } else {
                restoredURLs.append(url) // Path set but no bookmark
            }
        }

        workspaceURLs = restoredURLs

        // Only mark active if the conversation flag is set AND this device actually
        // has security-scoped bookmarks for the workspace(s). Bookmarks are device-
        // local (not synced via iCloud), so their presence proves the session was
        // started on THIS device. Without this check, a remotely-dispatched session's
        // persisted codeSessionIsActive flag would cause every device to show the bar.
        isActive = conv.codeSessionIsActive && hasValidBookmark

        print("📂 Code session switched to conversation \(conv.id): active=\(isActive), workspaces=\(workspaceURLs.map(\.lastPathComponent))")
    }

    // MARK: - Workspace Management

    /// Select a workspace folder to ADD to the current conversation.
    /// macOS: NSOpenPanel inline. iOS: posts a notification consumed by the
    /// view layer (UIKit pickers can't be presented from a non-View context).
    func selectWorkspace(for conversationID: UUID, chatModel: ChatModel) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "Select Workspace for Code Session"
        panel.message = "Choose project folder(s) Ari will read/write files in"

        if let lastURL = workspaceURLs.last {
            panel.directoryURL = lastURL
        }

        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, !panel.urls.isEmpty else { return }
                for url in panel.urls {
                    self?.addWorkspace(url, for: conversationID, chatModel: chatModel)
                }
            }
        }
        #else
        NotificationCenter.default.post(
            name: .ariRequestWorkspacePickerIOS,
            object: nil,
            userInfo: ["conversationID": conversationID]
        )
        #endif
    }

    /// Add a workspace URL to the current conversation
    func addWorkspace(_ url: URL, for conversationID: UUID, chatModel: ChatModel) {
        // Don't add duplicates
        guard !workspaceURLs.contains(where: { $0.path == url.path }) else {
            print("📂 Workspace already added: \(url.path)")
            workspaceFeedback = WorkspaceFeedback(message: "Workspace already added: \(url.lastPathComponent)", isError: false)
            return
        }

        // Create security-scoped bookmark
        do {
            let bookmark = try url.bookmarkData(
                options: _ariBookmarkCreateOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            workspaceBookmarks[url] = bookmark
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey(for: conversationID, url: url))
        } catch {
            print("⚠️ Could not create security-scoped bookmark: \(error)")
            workspaceFeedback = WorkspaceFeedback(message: "Bookmark failed for \(url.lastPathComponent) — access may not persist", isError: true)
        }

        let manager = WorkspaceManager(url: url, bookmark: workspaceBookmarks[url])
        _ = manager.startAccessing()
        workspaceManagers[url] = manager
        shellExecutors[url] = ShellExecutor(workingDirectory: url)
        workspaceURLs.append(url)
        isActive = true
        activeConversationID = conversationID

        saveStateToConversation(conversationID, chatModel: chatModel)

        // Check if shell helper is installed — if not, prompt setup automatically
        if !ShellExecutor.isHelperInstalled {
            workspaceFeedback = WorkspaceFeedback(message: "Added workspace: \(url.lastPathComponent). Setting up shell access...", isError: false)
            print("📂 Workspace added for conversation \(conversationID): \(url.path)")
            Task {
                await setupShellHelper()
            }
        } else {
            workspaceFeedback = WorkspaceFeedback(message: "Added workspace: \(url.lastPathComponent)", isError: false)
            print("📂 Workspace added for conversation \(conversationID): \(url.path)")
        }
    }

    /// Remove a workspace URL from the current conversation
    func removeWorkspace(_ url: URL, chatModel: ChatModel) {
        workspaceManagers[url]?.stopAccessing()
        workspaceManagers.removeValue(forKey: url)
        shellExecutors.removeValue(forKey: url)
        workspaceBookmarks.removeValue(forKey: url)
        workspaceURLs.removeAll { $0.path == url.path }

        if let convID = activeConversationID {
            UserDefaults.standard.removeObject(forKey: bookmarkKey(for: convID, url: url))
            saveStateToConversation(convID, chatModel: chatModel)
        }

        // If no workspaces left, deactivate
        if workspaceURLs.isEmpty {
            isActive = false
        }

        workspaceFeedback = WorkspaceFeedback(message: "Removed workspace: \(url.lastPathComponent)", isError: false)
        print("📂 Workspace removed: \(url.path)")
    }

    /// Restore a workspace from a security-scoped bookmark. Returns true if successful.
    @discardableResult
    private func restoreWorkspace(from bookmark: Data, expectedURL: URL) -> Bool {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: _ariBookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            print("⚠️ Could not resolve workspace bookmark for \(expectedURL.lastPathComponent)")
            return false
        }

        if isStale {
            print("⚠️ Workspace bookmark is stale for \(expectedURL.lastPathComponent), needs re-selection")
            return false
        }

        workspaceBookmarks[url] = bookmark
        let manager = WorkspaceManager(url: url, bookmark: bookmark)
        _ = manager.startAccessing()
        workspaceManagers[url] = manager
        shellExecutors[url] = ShellExecutor(workingDirectory: url)
        return true
    }

    /// Deactivate the code session for the current conversation
    func deactivateWorkspace(chatModel: ChatModel) {
        for manager in workspaceManagers.values {
            manager.stopAccessing()
        }
        // Release any browsable root access gained for remote dispatch
        for root in activeBrowsableRoots {
            root.stopAccessingSecurityScopedResource()
        }
        activeBrowsableRoots.removeAll()
        #if os(macOS)
        if let lsp = lspManager {
            Task { await lsp.shutdownAll() }
            lspManager = nil
        }
        #endif
        isActive = false
        pendingToolCalls.removeAll()
        remoteDispatchSourceDeviceID = nil
        pendingRemoteApprovalID = nil

        if let convID = activeConversationID {
            saveStateToConversation(convID, chatModel: chatModel)
        }

        workspaceFeedback = WorkspaceFeedback(message: "Code session deactivated", isError: false)
        print("📂 Code session deactivated")
    }

    /// Activate the code session (workspaces already set)
    func activateSession(chatModel: ChatModel) {
        guard !workspaceURLs.isEmpty else { return }
        isActive = true

        if let convID = activeConversationID {
            saveStateToConversation(convID, chatModel: chatModel)
        }
    }

    /// Save current state back to the conversation in ChatModel
    func saveStateToConversation(_ conversationID: UUID, chatModel: ChatModel) {
        let paths = workspaceURLs.map(\.path)

        if var conv = chatModel.conversations.first(where: { $0.id == conversationID }) {
            conv.codeSessionWorkspacePaths = paths
            conv.codeSessionIsActive = isActive
            chatModel.update(conv)
        } else if var conv = chatModel.privateConversations.first(where: { $0.id == conversationID }) {
            conv.codeSessionWorkspacePaths = paths
            conv.codeSessionIsActive = isActive
            chatModel.update(conv)
        }
    }

    // MARK: - Workspace Lookup

    /// Read the plan file (.ari/plan.md) from the workspace, if present. Returns nil if not found.
    func readPlanFileContent() -> String? {
        for url in workspaceURLs {
            if let manager = workspaceManagers[url],
               let content = try? manager.readFile(relativePath: ".ari/plan.md"),
               !content.isEmpty {
                return content
            }
        }
        return nil
    }

    /// Find the WorkspaceManager that contains a given relative path.
    /// Checks each workspace in order and returns the first one that can validate the path.
    private func findWorkspace(for relativePath: String) -> (WorkspaceManager, URL)? {
        for url in workspaceURLs {
            if let manager = workspaceManagers[url] {
                // Check if the path is valid within this workspace
                if (try? manager.validatePath(relativePath)) != nil {
                    return (manager, url)
                }
            }
        }
        // If no workspace matched, use the first one as default
        if let firstURL = workspaceURLs.first, let manager = workspaceManagers[firstURL] {
            return (manager, firstURL)
        }
        return nil
    }

    /// Find the ShellExecutor for a given workspace URL, or the first available one
    private func findShellExecutor(for workspaceURL: URL? = nil) -> ShellExecutor? {
        if let url = workspaceURL, let executor = shellExecutors[url] {
            return executor
        }
        return shellExecutors.values.first
    }

    /// Check if a path is strictly confined within ANY of the workspaces
    func isPathStrictlyConfinedToAnyWorkspace(_ relativePath: String) -> Bool {
        for manager in workspaceManagers.values {
            if manager.isPathStrictlyConfined(relativePath) {
                return true
            }
        }
        return false
    }

    // MARK: - Command Whitelist Management (global preferences)

    var whitelistedCommands: [String] {
        Array(shellExecutors.values.first?.whitelistedCommands ?? ShellExecutor.defaultWhitelist).sorted()
    }

    var dangerousCommands: [String] {
        Array(shellExecutors.values.first?.dangerousCommands ?? ShellExecutor.defaultDangerousCommands).sorted()
    }

    func addToWhitelist(_ command: String) {
        let binary = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !binary.isEmpty else { return }
        for executor in shellExecutors.values {
            executor.whitelistedCommands.insert(binary)
            executor.dangerousCommands.remove(binary)
        }
        objectWillChange.send()
    }

    func removeFromWhitelist(_ command: String) {
        for executor in shellExecutors.values {
            executor.whitelistedCommands.remove(command)
        }
        objectWillChange.send()
    }

    func addToDangerous(_ command: String) {
        let binary = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !binary.isEmpty else { return }
        for executor in shellExecutors.values {
            executor.dangerousCommands.insert(binary)
            executor.whitelistedCommands.remove(binary)
        }
        objectWillChange.send()
    }

    func removeDangerous(_ command: String) {
        for executor in shellExecutors.values {
            executor.dangerousCommands.remove(command)
        }
        objectWillChange.send()
    }

    func resetCommandLists() {
        for executor in shellExecutors.values {
            executor.whitelistedCommands = ShellExecutor.defaultWhitelist
            executor.dangerousCommands = ShellExecutor.defaultDangerousCommands
        }
        objectWillChange.send()
    }

    // MARK: - Project Rules Loading (AGENTS.md / CLAUDE.md)

    /// Load project and global rules from AGENTS.md or CLAUDE.md files.
    /// Checks (in order): workspace root, workspace parent, and user home directory.
    /// Returns injected rules section or empty string if no files found.
    private func loadProjectRules() -> String {
        let fileNames = ["AGENTS.md", "CLAUDE.md", "agents.md", "claude.md", ".agents.md", ".claude.md"]
        _ = FileManager.default

        var rules: [(source: String, content: String)] = []

        // Check home directory for global rules
        // homeDirectoryForCurrentUser is macOS-only; iOS lacks a user home concept
        // — fall back to the app's Documents container so global-rules behaves
        // consistently across platforms (the iOS user can still drop files there).
        #if os(macOS)
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        #else
        let homeDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory())
        #endif
        for name in fileNames {
            let path = homeDir.appendingPathComponent(name)
            if let content = try? String(contentsOf: path, encoding: .utf8), !content.isEmpty {
                rules.append((source: "Global (~/" + name + ")", content: content.trimmingCharacters(in: .whitespacesAndNewlines)))
                break // Only load first matching global rules file
            }
        }

        // Check each workspace root (and parent directory) for project rules
        for wsURL in workspaceURLs {
            var found = false
            // Check workspace root
            for name in fileNames {
                let path = wsURL.appendingPathComponent(name)
                if let content = try? String(contentsOf: path, encoding: .utf8), !content.isEmpty {
                    rules.append((source: "Project (\(wsURL.lastPathComponent)/\(name))", content: content.trimmingCharacters(in: .whitespacesAndNewlines)))
                    found = true
                    break
                }
            }
            // If not in root, check .claude/ subdirectory
            if !found {
                for name in fileNames {
                    let path = wsURL.appendingPathComponent(".claude").appendingPathComponent(name)
                    if let content = try? String(contentsOf: path, encoding: .utf8), !content.isEmpty {
                        rules.append((source: "Project (.claude/\(name))", content: content.trimmingCharacters(in: .whitespacesAndNewlines)))
                        break
                    }
                }
            }
        }

        guard !rules.isEmpty else { return "" }

        var section = "\n\n## Project Rules\n"
        section += "The following rules were loaded from project/global configuration files. Follow them carefully:\n"
        for rule in rules {
            let truncated = rule.content.count > 8000 ? String(rule.content.prefix(8000)) + "\n[...truncated...]" : rule.content
            section += "\n### \(rule.source)\n\(truncated)\n"
        }
        return section
    }

    // MARK: - System Prompt

    func getSystemPromptAddition() -> String {
        guard isActive, !workspaceURLs.isEmpty else { return "" }

        let workspaceList = workspaceURLs.enumerated().map { (i, url) in
            "  \(i + 1). \(url.lastPathComponent)/ (\(url.path))"
        }.joined(separator: "\n")

        let projectRules = loadProjectRules()

        // Wrap the entire tool-definitions block in stable begin/end markers
        // so any device that resumes a synced conversation can strip it back
        // out of the persisted history before feeding the local model. The
        // markers are inert plain text — the model ignores them.
        return """

        \(LLM.codeSessionToolsBeginMarker)
        You are an AI coding assistant with access to the user's workspace(s):
        \(workspaceList)\(projectRules)

        ## Tool Usage Format

        IMPORTANT: To use a tool, you MUST output a JSON object containing a "tool" field. Example:

        {"tool": "read_file", "path": "src/main.swift"}

        The JSON must be valid and self-contained on its own lines. Each tool call should have the "tool" field first, followed by the tool's parameters. Do NOT wrap tool calls in markdown backticks or code fences.

        CRITICAL: You must ACTUALLY output the JSON tool call — do not just describe what you would do or say "I'll use read_file". You must emit the raw JSON object on its own line. After you emit a tool call, STOP and wait for the result before continuing. Do not output multiple tool calls at once.

        ### Provider-Specific Notes

        Your provider's API may have a native "function calling" or "tool use" feature. DO NOT use it here. Ari does not send tool definitions via the API tools parameter — it parses tool calls out of your plain text output. Always emit tool calls as the JSON format shown above, directly in your normal text response. Never wrap them in `<tool_call>`, `<function_call>`, `functionCall:`, `tool_calls:[...]`, or any provider-specific tagging.

        ### Worked Example

        User: "What files are in the project root?"

        Your response (verbatim — note the JSON sits on its own line as plain text, no markdown):

        I'll list the files in the workspace root.
        {"tool": "list_files", "path": "."}

        — STOP HERE. Do NOT continue narrating, do NOT add a second tool call, do NOT explain what you'll do next. The next turn will give you the result, and you can decide what to do then.

        ## Available Tools

        ### read_file
        Read the contents of a file. The path is relative to a workspace root.
        {"tool": "read_file", "path": "relative/path/to/file"}
        {"tool": "read_file", "path": "relative/path/to/file", "start_line": 10, "end_line": 50}
        - `path` (required): file path relative to workspace root
        - `start_line` (optional): first line number to read (1-based). If omitted, reads from the beginning
        - `end_line` (optional): last line number to read (1-based, inclusive). If omitted, reads to the end
        - Output includes line numbers for reference. Large files (>500 lines) are automatically paginated — use start_line/end_line to read specific sections

        ### write_file
        Write content to a file (creates or overwrites). Properly escape the content as a JSON string.
        {"tool": "write_file", "path": "relative/path/to/file", "content": "file contents here with \\n for newlines"}

        ### edit_file
        Apply a targeted search-and-replace edit to a file.
        {"tool": "edit_file", "path": "relative/path/to/file", "search": "exact text to find", "replace": "replacement text"}

        ### list_files
        List files in a directory.
        {"tool": "list_files", "path": "relative/path", "recursive": "false"}

        ### run_command
        Execute a shell command in a workspace directory.
        {"tool": "run_command", "command": "ls -la src/", "timeout": "30"}

        ### web_search
        Search the web for information. Returns top results with titles, URLs, and snippets.
        {"tool": "web_search", "query": "swift async await best practices"}

        ### web_fetch
        Fetch the contents of a web page. Returns the page text (HTML tags stripped).
        {"tool": "web_fetch", "url": "https://example.com/docs"}

        ### search_files
        Search for a text pattern (regex) across files in the workspace. Returns matching lines with file paths and line numbers.
        {"tool": "search_files", "pattern": "func viewDidLoad", "path": ".", "file_pattern": "*.swift"}
        - `pattern` (required): regex pattern to search for
        - `path` (optional): directory to search in, relative to workspace root (default: ".")
        - `file_pattern` (optional): glob pattern to filter files (e.g., "*.swift", "*.ts")
        - `max_results` (optional): maximum number of results to return (default: "50")

        ### diff_files
        Show differences between two files or between a file and a string. Returns a unified diff format.
        {"tool": "diff_files", "path1": "src/old.swift", "path2": "src/new.swift"}
        {"tool": "diff_files", "path1": "src/file.swift", "content": "expected content to diff against"}
        - `path1` (required): path to the first file (relative to workspace)
        - `path2` (optional): path to the second file. If omitted, use `content` instead
        - `content` (optional): string content to diff against path1. Used when path2 is not provided

        ### git_diff
        Show git diff output for the current workspace. Returns a unified diff with per-file changes, rendered as a visual diff in the UI.
        {"tool": "git_diff"}
        {"tool": "git_diff", "ref": "main"}
        {"tool": "git_diff", "staged": "true"}
        {"tool": "git_diff", "ref": "main..feature-branch", "path": "src/"}
        - `ref` (optional): git ref to compare against — branch name, commit SHA, range (e.g. "main..HEAD", "HEAD~3"). Default: unstaged working tree changes
        - `staged` (optional): "true" to show staged (index) changes instead of unstaged. Default: "false"
        - `path` (optional): limit diff to a specific file or directory path

        ### git_status
        Short-format git status with branch info. Auto-approved (read-only).
        {"tool": "git_status"}

        ### git_log
        One-line commit log. Auto-approved (read-only).
        {"tool": "git_log"}
        {"tool": "git_log", "limit": "10"}
        {"tool": "git_log", "ref": "feature/foo", "path": "src/"}
        - `limit` (optional): max commits to show (default 20, capped at 200)
        - `ref` (optional): branch / commit to log from
        - `path` (optional): limit log to a path

        ### git_show
        Show a specific commit with stat + patch. Auto-approved (read-only).
        {"tool": "git_show", "ref": "HEAD~1"}
        {"tool": "git_show", "ref": "abc123", "path": "src/foo.swift"}
        - `ref` (required): commit ref to show
        - `path` (optional): limit to a path

        ### git_add
        Stage a file or directory. REQUIRES APPROVAL.
        {"tool": "git_add", "path": "src/foo.swift"}
        {"tool": "git_add", "path": "."}
        - `path` (required): path to stage (relative to workspace root)

        ### git_commit
        Create a commit. REQUIRES APPROVAL.
        {"tool": "git_commit", "message": "Fix off-by-one in tokenizer"}
        {"tool": "git_commit", "message": "...", "add_all": "true"}
        {"tool": "git_commit", "message": "...", "amend": "true"}
        - `message` (required): commit message
        - `add_all` (optional): "true" to `-a` (stage all tracked changes) before committing
        - `amend` (optional): "true" to amend the previous commit instead of creating a new one

        ### git_checkout
        Switch branches or create a new one. REQUIRES APPROVAL.
        {"tool": "git_checkout", "ref": "main"}
        {"tool": "git_checkout", "ref": "feature/new-thing", "create_branch": "true"}
        - `ref` (required): branch or commit to check out
        - `create_branch` (optional): "true" to create a new branch instead of switching to an existing one

        ### git_stash
        Stash, pop, list, apply, or drop a stash. REQUIRES APPROVAL (except `list`, which is read-only).
        {"tool": "git_stash"}                              // = push
        {"tool": "git_stash", "action": "push", "message": "WIP"}
        {"tool": "git_stash", "action": "pop"}
        {"tool": "git_stash", "action": "list"}
        {"tool": "git_stash", "action": "apply"}
        {"tool": "git_stash", "action": "drop"}
        - `action` (optional): "push" (default), "pop", "list", "apply", "drop"
        - `message` (optional): only used for `push`

        ### git_push
        Push to a remote. REQUIRES APPROVAL.
        {"tool": "git_push"}
        {"tool": "git_push", "remote": "origin", "branch": "main"}
        {"tool": "git_push", "remote": "origin", "branch": "feature/x", "set_upstream": "true"}
        {"tool": "git_push", "force": "true"}
        - `remote` (optional): remote name
        - `branch` (optional): branch to push
        - `set_upstream` (optional): "true" to `--set-upstream` on first push of a branch
        - `force` (optional): "true" to force-push (prepends `+` to the refspec). DANGEROUS — overwrites remote history. The user has to approve this just like any other write.

        ### git_pull
        Pull from a remote. REQUIRES APPROVAL.
        {"tool": "git_pull"}
        {"tool": "git_pull", "rebase": "true"}
        {"tool": "git_pull", "remote": "origin", "branch": "main", "rebase": "true"}
        - `remote` (optional): remote name
        - `branch` (optional): branch to pull
        - `rebase` (optional): "true" to use `--rebase` instead of merge

        ### browser_open
        Navigate the in-app sandboxed browser to a URL.

        Allowed targets:
          1. A workspace-relative path: "index.html", "/about.html", "src/page.html".
             The local loopback server is auto-started against the first
             workspace if it isn't running, and the path is served from disk.
             This is the EASIEST way to preview a workspace artifact — DO NOT
             pass file:// URLs (WKWebView rejects them).
          2. Loopback URLs: http://127.0.0.1:PORT, http://localhost:PORT, http://[::1]:PORT.
          3. Trusted-CDN URLs from the allow-list (jsdelivr, unpkg, cdnjs,
             esm.sh, cdn.tailwindcss.com, code.jquery.com, googleapis, etc.).
             For loading external libraries inside a loopback page.

        {"tool": "browser_open", "url": "index.html"}                       // preferred — auto-serves from workspace
        {"tool": "browser_open", "url": "/about.html"}                      // same
        {"tool": "browser_open", "url": "http://127.0.0.1:8000"}            // explicit loopback
        {"tool": "browser_open", "url": "http://localhost:3000/about"}      // dev server already running
        {"tool": "browser_open", "url": "https://cdn.jsdelivr.net/npm/react@18"}  // CDN allowed
        - `url` (required): workspace-relative path, loopback URL, or trusted CDN URL.

        ### browser_screenshot
        Capture the current page in the sandboxed browser as a PNG.
        - The screenshot is **saved to disk and automatically attached to the
          conversation as an image** — the user sees it inline in chat.
        - If you are a vision-capable model (Claude, GPT-5, Gemini, Opus 4.x,
          Sonnet 4.x, Grok-4.x, Gemma-4, Qwen-VL, etc.), the screenshot PNG
          bytes are **passed to your NEXT turn as a real vision input**, NOT
          just as text. Reason from the pixels you'll actually see, not from
          the filename marker.
        - You receive a SHORT confirmation string with the saved filename and
          size. DO NOT re-emit the image bytes in your reply; the user can
          already see it.
        - Auto-approved (read-only).
        {"tool": "browser_screenshot"}

        ### browser_get_page_text
        Extract visible text content (`document.body.innerText`) from the loaded
        page in the sandboxed browser. Auto-approved (read-only).
        {"tool": "browser_get_page_text"}

        ### browser_eval
        Run a JavaScript snippet against the current page in the sandboxed browser.
        Returns the stringified result. REQUIRES APPROVAL (JS can mutate page state).
        {"tool": "browser_eval", "js": "document.querySelectorAll('a').length"}
        {"tool": "browser_eval", "js": "document.querySelector('button').click(); 'clicked'"}
        - `js` (required): JavaScript expression or block

        ### browser_console_logs
        Return the captured `console.log/warn/error/info` messages from the page.
        Auto-approved (read-only).
        {"tool": "browser_console_logs"}
        {"tool": "browser_console_logs", "level": "error"}
        {"tool": "browser_console_logs", "clear": "true"}
        - `level` (optional): filter to a single level (log, warn, error, info)
        - `clear` (optional): "true" to wipe the buffer after returning entries

        ### browser_resize
        Pin the sandboxed browser's WebView to a specific pixel size. Useful for
        responsive-breakpoint screenshots. Pass `reset: "true"` to release back
        to the user-controlled height. Auto-approved (visual only).
        {"tool": "browser_resize", "width": "375", "height": "812"}     // iPhone 13 mini
        {"tool": "browser_resize", "width": "1280", "height": "800"}    // common desktop
        {"tool": "browser_resize", "reset": "true"}
        - `width` (optional): clamped 200–2400
        - `height` (optional): clamped 150–2000
        - `reset` (optional): "true" to clear AI-pinned size and restore the user's drag-handle height

        ### browser_zoom
        Set the page zoom level in the sandboxed browser. Applied via
        `document.documentElement.style.zoom` so it works on both macOS and iOS.
        Auto-approved (visual only).
        {"tool": "browser_zoom", "scale": "1.5"}      // 150%
        {"tool": "browser_zoom", "scale": "0.75"}     // 75%
        - `scale` (required): float clamped 0.25–5.0

        ### browser_click
        Click an element by CSS selector. Dispatches a real `MouseEvent` so
        React/Vue/etc. listeners fire — not just `.click()`. REQUIRES APPROVAL.
        {"tool": "browser_click", "selector": "button[type=submit]"}
        {"tool": "browser_click", "selector": "#login-btn"}
        - `selector` (required): CSS selector

        ### browser_type
        Type text into an input or textarea by CSS selector. Uses the React-
        compatible value setter + dispatches input + change events so framework
        state stays in sync. Optionally submits the surrounding form afterward.
        REQUIRES APPROVAL.
        {"tool": "browser_type", "selector": "input[name=email]", "text": "test@example.com"}
        {"tool": "browser_type", "selector": "textarea#prompt", "text": "Hello world", "submit": "true"}
        - `selector` (required): CSS selector for an `<input>` or `<textarea>`
        - `text` (required): text to type
        - `submit` (optional): "true" to call `form.requestSubmit()` after typing

        ### undo_edit
        Revert a file to its state before the last edit or write operation.
        {"tool": "undo_edit", "path": "relative/path/to/file"}
        {"tool": "undo_edit"}
        - `path` (optional): file to undo. If omitted, reverts the most recently modified file
        - Only works for files modified during this session. Multiple undos are supported (stack-based)

        ### patch
        Apply multiple search-and-replace edits across one or more files atomically. All changes are validated first — if any fail, none are applied.
        {"tool": "patch", "changes": [{"path": "src/a.swift", "search": "old code", "replace": "new code"}, {"path": "src/b.swift", "search": "old code", "replace": "new code"}]}
        - `changes` (required): JSON array of objects, each with `path`, `search`, and `replace`
        - All files must have been read first (must-read-before-edit applies)
        - Each search string must match exactly once in its file

        ## Rules
        - Always explain what you're about to do before using a tool.
        - Use one tool at a time and wait for the result before proceeding.
        - For write_file, properly escape newlines (\\n), quotes (\\"), and backslashes (\\\\) in the content field.
        - For edit_file, the search string must match the file content exactly.
        - File paths are relative to the workspace root. If multiple workspaces are available, paths are matched against each workspace in order.
        - Use web_search to find documentation, examples, or solutions. Use web_fetch to read a specific page.
        - Use search_files to find code patterns, function definitions, or usage across the codebase.

        ## Important Guidelines
        - Use one tool at a time and wait for the result before proceeding. Do not emit multiple tool calls in a single response.
        - **You MUST read a file with read_file before editing or writing to it.** The system enforces this — blind edits will be rejected.
        - For edit_file: Copy the EXACT text from read_file output for the "search" field, including all whitespace and indentation. Do not guess or reformat.
        - The edit_file "search" string must match EXACTLY ONE location in the file. If your search matches multiple places, include more surrounding context to make it unique.
        - After 3 consecutive read_file calls without making changes, you should begin editing. Do not read indefinitely.
        - If edit_file fails with "search string not found", re-read the specific lines around your target and copy the exact text.
        - If a file was modified externally since you last read it, you will be asked to re-read it before editing. This prevents overwriting other changes.
        - Prefer edit_file over write_file for existing files. write_file replaces the ENTIRE file contents — only use it for new files or complete rewrites.
        - Always verify your changes after editing by reading the modified section.
        - Use undo_edit to revert changes when needed. Each file maintains a version stack.
        - Use patch for atomic multi-file changes that must all succeed or all fail.
        - Use multiedit when you need to make multiple targeted edits to a single file atomically.
        - Use glob to discover files matching a pattern (e.g., all Swift files, all test files).
        - Use todoread/todowrite to maintain a task list for complex multi-step work.

        ### multiedit
        Apply multiple search-and-replace edits to a single file atomically. All edits are validated first — if any fail, none are applied. Edits are applied sequentially (each sees the result of the previous).
        {"tool": "multiedit", "path": "src/file.swift", "edits": [{"search": "old code 1", "replace": "new code 1"}, {"search": "old code 2", "replace": "new code 2"}]}
        - `path` (required): file to edit (must have been read first)
        - `edits` (required): JSON array of {search, replace} objects applied in order

        ### glob
        Find files matching a glob pattern, sorted by modification date (newest first).
        {"tool": "glob", "pattern": "**/*.swift"}
        {"tool": "glob", "pattern": "src/**/*.ts", "path": "src/"}
        - `pattern` (required): glob pattern (supports **, *, ?, {a,b} alternatives)
        - `path` (optional): base directory to search in (defaults to all workspaces)

        ### todoread
        Read the current agent todo list for this session.
        {"tool": "todoread"}

        ### todowrite
        Write or update the agent todo list. Use this to track tasks in complex multi-step work.
        {"tool": "todowrite", "todos": [{"text": "Read the main file", "done": true}, {"text": "Fix the bug in parser", "done": false}]}
        - `todos` (required): JSON array of {text, done} objects replacing the entire list

        ### question
        Pause execution and ask the user one or more questions. Execution resumes when the user answers.
        {"tool": "question", "questions": [{"text": "Which approach do you prefer?", "options": ["Refactor in place", "New file"]}, {"text": "Should I add tests?", "options": ["Yes", "No"]}]}
        - `questions` (required): JSON array of objects, each with `text` (string) and optional `options` (string array)
        - Returns a JSON object with question texts as keys and user answers as values
        - Use when you need user input to proceed (architecture choices, confirmation, clarification)

        ### batch
        Execute multiple read-only tool calls in parallel. Returns all results combined.
        {"tool": "batch", "calls": [{"tool": "read_file", "path": "a.swift"}, {"tool": "read_file", "path": "b.swift"}, {"tool": "search_files", "pattern": "TODO"}]}
        - `calls` (required): JSON array of tool call objects (each needs "tool" + its parameters)
        - Only read-only tools are allowed: read_file, list_files, search_files, glob, web_search, web_fetch
        - Results are returned in the same order as the input calls
        - Use to gather information from multiple files/sources efficiently in one step

        ### skill
        List or load agent skills — reusable instruction sets for common tasks.
        {"tool": "skill", "action": "list"}
        {"tool": "skill", "action": "load", "id": "my-skill"}
        - `action` (required): "list" to see available skills, "load" to read a skill's instructions
        - `id` (required for load): the skill directory name

        ### task
        Spawn a focused read-only sub-agent to research or analyse something without cluttering your context.
        {"tool": "task", "description": "Find all usages of deprecated API", "prompt": "Search for calls to oldAPI() and return every file and line number."}
        - `description` (required): a short label for the task (shown in the UI)
        - `prompt` (required): the complete instructions for the sub-agent — be specific
        - The sub-agent can use: read_file, list_files, search_files, glob, web_search, web_fetch, batch
        - Write operations (write_file, edit_file, run_command, etc.) are NOT available to the sub-agent
        - Results are returned as a formatted string when the sub-agent finishes (max 10 iterations)
        - Use for broad searches or analysis tasks so your own context stays focused on the implementation

        ### lsp
        Query a real Language Server Protocol (LSP) server for semantic code intelligence.
        Servers start automatically for Swift, Go, Python, TypeScript/JavaScript, Rust, Ruby, C/C++, Lua, JSON, and YAML.
        {"tool": "lsp", "operation": "hover", "path": "src/main.swift", "line": 42, "character": 15}
        {"tool": "lsp", "operation": "diagnostics", "path": "src/main.swift"}
        {"tool": "lsp", "operation": "definition", "path": "src/Parser.swift", "line": 88, "character": 20}
        {"tool": "lsp", "operation": "references", "path": "src/Model.swift", "line": 12, "character": 8}
        {"tool": "lsp", "operation": "implementations", "path": "Sources/Protocol.swift", "line": 5, "character": 12}
        {"tool": "lsp", "operation": "symbols", "path": "src/ViewController.swift"}
        {"tool": "lsp", "operation": "workspace_symbols", "query": "NetworkManager"}

        Operations:
        - `diagnostics` — all errors/warnings for a file (richer than running swift build)
        - `hover` — type info and documentation at a specific cursor position (line/character are 0-based)
        - `definition` — jump to where a symbol is defined
        - `references` — find all usages of a symbol
        - `implementations` — find concrete implementations of a protocol/interface
        - `symbols` — list all functions, classes, properties in a file
        - `workspace_symbols` — search for any symbol by name across the whole workspace
        \(sessionMode == .plan ? planModePromptSection() : "")\(mcpToolsPromptSection())\(generateContextSummary())\(platformLimitationsSection())
        \(LLM.codeSessionToolsEndMarker)
        """
    }

    /// Per-platform "what's available" footer appended to the tool catalog so
    /// the model doesn't waste turns calling tools the host platform can't
    /// execute. Updated whenever the iOS shell / git surface changes.
    private func platformLimitationsSection() -> String {
        #if os(macOS)
        return ""
        #else
        return """


        ### Platform: iOS
        You're running on iOS. Exactly two tools are unavailable here — do
        NOT call them; use the listed substitute instead:
        - `run_command` → there is no shell on iOS. For "list files" use
          `list_files`, for "find file by name" use `glob`, for "search file
          content" use `search_files`. For every git task use the in-process
          `git_*` tools (they don't depend on a shell).
        - `lsp` → no language server daemon on iOS. Read code via
          `read_file` + `search_files`; use git_diff for change inspection.

        Everything else works the same as macOS, including all git writes:
        `git_add`, `git_commit` (including `amend: "true"`), `git_checkout`
        (including `create_branch: "true"`), `git_stash` (push/pop/list/apply/
        drop), `git_push` (including `force: "true"`), `git_pull`. Auth
        flows through saved HTTPS Personal Access Tokens via Git Settings;
        SSH remotes need an HTTPS alternative on iOS since there's no
        ssh-agent.

        All `browser_*` tools (open, screenshot, get_page_text, eval, click,
        type, resize, zoom, console_logs) and the local HTTP server work
        identically. File ops, web tools, search tools — identical.
        """
        #endif
    }

    /// Additional system prompt section injected when Plan Mode is active
    private func planModePromptSection() -> String {
        """

        ## ⚠️ Plan Mode Active
        You are currently in PLAN MODE. Write operations are blocked. Your task is to create a detailed implementation plan:
        1. Read the relevant files using read_file, list_files, search_files
        2. Write your complete plan to '.ari/plan.md' using write_file
        3. Refine the plan as needed with edit_file on '.ari/plan.md'
        4. When the plan is complete, call plan_submit to review it with the user

        ### plan_submit
        Submit the plan for user review and switch to Code Mode.
        {"tool": "plan_submit"}
        - No parameters needed
        - Presents the plan content to the user for approval
        - If approved: switches to Code Mode and returns the plan as implementation instructions
        - If rejected: stays in Plan Mode for further refinement
        """
    }

    /// Generate MCP tools section for system prompt
    private func mcpToolsPromptSection() -> String {
        let mcpManager = MCPManager.shared
        guard !mcpManager.allTools.isEmpty else { return "" }

        var section = "\n\n### MCP Tools (External)\n"
        section += "These tools are provided by connected MCP servers. Prefix the tool name with \"mcp:\" to use them.\n"

        for discovered in mcpManager.allTools {
            let tool = discovered.tool
            section += "\n#### mcp:\(tool.name) (\(discovered.serverName))\n"
            if let desc = tool.description {
                section += "\(desc)\n"
            }
            section += "{\"tool\": \"mcp:\(tool.name)\""
            if let schema = tool.inputSchema, let props = schema.properties {
                for (key, prop) in props {
                    let example = prop.type == "number" ? "0" : "\"\""
                    section += ", \"\(key)\": \(example)"
                }
            }
            section += "}\n"
        }

        return section
    }

    // MARK: - Tool Call Processing

    /// Whether the last parse truncated multiple tool calls to one
    private var didTruncateToolCalls: Bool = false
    /// Whether a doom loop was detected on the last parse
    var didDetectDoomLoop: Bool = false

    /// Parse tool calls from LLM output and queue them.
    /// Enforces single tool call per response to prevent cascade issues (Opus 75-call floods, Grok multi-call chaos).
    func parseAndQueueToolCalls(from output: String) -> [ToolCall] {
        var calls = ToolCallParser.parse(from: output)

        // Enforce single tool call per response
        if calls.count > 1 {
            print("🛠️ [CodeSession] Truncating \(calls.count) tool calls to 1 (single-call enforcement)")
            didTruncateToolCalls = true
            calls = [calls[0]]
        } else {
            didTruncateToolCalls = false
        }

        // Doom loop detection: if the last N calls are all identical, the model is stuck
        if let first = calls.first {
            let sig = doomLoopSignature(for: first)
            recentToolSignatures.append(sig)
            if recentToolSignatures.count > 10 { recentToolSignatures.removeFirst() }

            let recentN = recentToolSignatures.suffix(doomLoopThreshold)
            if recentN.count == doomLoopThreshold && Set(recentN).count == 1 {
                print("🛠️ [CodeSession] ⚠️ DOOM LOOP detected — last \(doomLoopThreshold) calls identical: \(sig)")
                didDetectDoomLoop = true
                // Don't queue any tool calls — force a stop
                return []
            } else {
                didDetectDoomLoop = false
            }
        }

        for call in calls {
            var queued = call

            if autoApproveReads && call.isReadOnly {
                queued.status = .approved
            } else if autoApproveWorkspaceEdits && ["write_file", "edit_file", "multiedit", "undo_edit"].contains(call.tool) {
                if let path = call.parameters["path"],
                   isPathStrictlyConfinedToAnyWorkspace(path) {
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved \(call.tool) — path '\(path)' is strictly confined")
                } else if call.tool == "undo_edit" && call.parameters["path"] == nil {
                    // undo_edit with no path (undo most recent) is always safe within session
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved undo_edit (no path — most recent file)")
                } else {
                    print("🛠️ [CodeSession] Manual approval required for \(call.tool) — path not strictly confined")
                }
            } else if autoApproveWorkspaceEdits && call.tool == "patch" {
                // patch: auto-approve if ALL changed paths are confined
                if let changesJSON = call.parameters["changes"],
                   let data = changesJSON.data(using: .utf8),
                   let changes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    let paths = changes.compactMap { $0["path"] as? String }
                    if !paths.isEmpty && paths.allSatisfy({ isPathStrictlyConfinedToAnyWorkspace($0) }) {
                        queued.status = .approved
                        print("🛠️ [CodeSession] Auto-approved patch — all \(paths.count) paths confined")
                    } else {
                        print("🛠️ [CodeSession] Manual approval required for patch — some paths not confined")
                    }
                }
            } else if call.tool == "todowrite" {
                // todowrite only modifies an in-memory list — always auto-approve
                queued.status = .approved
                print("🛠️ [CodeSession] Auto-approved todowrite (in-memory only)")
            } else if autoApproveReadCommands && call.tool == "run_command",
                      let cmd = call.parameters["command"],
                      let executor = findShellExecutor(),
                      executor.isSafeReadOnlyCommand(cmd) {
                queued.status = .approved
                print("🛠️ [CodeSession] Auto-approved safe read-only command: \(cmd.prefix(80))")
            }

            pendingToolCalls.append(queued)
        }
        return calls
    }

    /// Approve a pending tool call
    func approveToolCall(_ call: ToolCall, alwaysAllow: Bool = false) {
        if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
            pendingToolCalls[index].status = .approved

            if alwaysAllow, call.tool == "run_command", let cmd = call.parameters["command"] {
                let binary = cmd.components(separatedBy: .whitespaces).first ?? cmd
                for executor in shellExecutors.values {
                    executor.whitelistCommand(binary)
                }
            }

            NotificationCenter.default.post(name: Self.toolCallsApprovedNotification, object: nil)
        }
    }

    /// Reject a pending tool call
    func rejectToolCall(_ call: ToolCall) {
        if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
            pendingToolCalls[index].status = .rejected
        }
    }

    /// Approve ALL pending tool calls at once (used by notification action buttons).
    /// If `alwaysAllow` is true, also whitelists run_command binaries and enables all auto-approve
    /// settings so future tool calls don't need approval.
    func approveAllPendingCalls(alwaysAllow: Bool = false) {
        for i in pendingToolCalls.indices {
            guard pendingToolCalls[i].status == .pending else { continue }
            pendingToolCalls[i].status = .approved
            if alwaysAllow, pendingToolCalls[i].tool == "run_command",
               let cmd = pendingToolCalls[i].parameters["command"] {
                let binary = cmd.components(separatedBy: .whitespaces).first ?? cmd
                for executor in shellExecutors.values {
                    executor.whitelistCommand(binary)
                }
            }
        }
        if alwaysAllow {
            autoApproveReads = true
            autoApproveWorkspaceEdits = true
            autoApproveReadCommands = true
        }
        NotificationCenter.default.post(name: Self.toolCallsApprovedNotification, object: nil)
    }

    /// Reject ALL pending tool calls and cancel the active agentic loop.
    func rejectAllPendingCalls() {
        for i in pendingToolCalls.indices {
            if pendingToolCalls[i].status == .pending {
                pendingToolCalls[i].status = .rejected
            }
        }
        agenticLoopTask?.cancel()
        agenticLoopTask = nil
    }

    /// Execute approved tool calls and return results
    func executeApprovedToolCalls() async -> [ToolCallResult] {
        var results: [ToolCallResult] = []
        isExecutingTool = true

        let approved = pendingToolCalls.filter { $0.status == .approved }

        for call in approved {
            if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
                pendingToolCalls[index].status = .executing
            }

            _ = Self.toolParamSummary(call)
            currentToolName = call.tool
            // Use the full human-readable description as the status text (e.g. "Read src/main.swift", "Run: swift build")
            currentToolSummary = call.description

            let startTime = Date()
            var result: ToolCallResult

            // Human-readable description used in both the live banner and history (e.g. "Read src/main.swift")
            let humanDescription = call.description
            do {
                let output = try await executeWithRetry(call)
                result = ToolCallResult(
                    toolCallID: call.id,
                    tool: call.tool,
                    success: true,
                    output: output,
                    duration: Date().timeIntervalSince(startTime),
                    paramSummary: humanDescription
                )
            } catch {
                result = ToolCallResult(
                    toolCallID: call.id,
                    tool: call.tool,
                    success: false,
                    output: "",
                    error: error.localizedDescription,
                    duration: Date().timeIntervalSince(startTime),
                    paramSummary: humanDescription
                )
            }

            currentToolName = nil
            currentToolSummary = nil

            if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
                pendingToolCalls[index].status = result.success ? .completed : .failed
            }

            // Append truncation note if we discarded extra tool calls from this response
            if didTruncateToolCalls && result.success {
                result = ToolCallResult(
                    toolCallID: result.toolCallID,
                    tool: result.tool,
                    success: result.success,
                    output: result.output + "\n\n[Note: Additional tool calls were found in your response but only the first was executed. Please proceed one tool at a time and wait for each result.]",
                    duration: result.duration,
                    paramSummary: result.paramSummary
                )
                didTruncateToolCalls = false
            }

            executedResults.append(result)
            results.append(result)
        }

        pendingToolCalls.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .rejected }
        isExecutingTool = false
        return results
    }

    /// Execute a tool call with automatic retry on transient thrown errors (network timeouts, connection resets).
    /// Only web_fetch/web_search retry based on output content — run_command never does (build output
    /// can legitimately mention "timeout" and we must not re-run commands silently).
    private func executeWithRetry(_ call: ToolCall, maxRetries: Int = 2) async throws -> String {
        // run_command is excluded from output-content retry — shell output is too noisy
        // (build logs, package downloads, etc. can legitimately contain "timeout")
        let outputRetryTools: Set<String> = ["web_fetch", "web_search"]
        let errorRetryTools:  Set<String> = ["web_fetch", "web_search", "lsp"]

        var lastError: Error?
        for attempt in 0...maxRetries {
            do {
                let output = try await executeTool(call)
                // For web tools only: retry on timeout result strings, but only check a small prefix
                // to avoid scanning potentially large HTML/JSON responses
                if outputRetryTools.contains(call.tool) && attempt < maxRetries {
                    let prefix = String(output.prefix(200)).lowercased()
                    if prefix.hasPrefix("error:") && (prefix.contains("timed out") || prefix.contains("connection reset")) {
                        print("🔄 [\(call.tool)] Transient error in output, retrying (attempt \(attempt + 1)/\(maxRetries))…")
                        let delay = UInt64(Double(attempt + 1) * 1_000_000_000)
                        try? await Task.sleep(nanoseconds: delay)
                        continue
                    }
                }
                return output
            } catch {
                lastError = error
                let desc = error.localizedDescription.lowercased()
                let isRetryable = errorRetryTools.contains(call.tool) && (
                    desc.contains("timeout") || desc.contains("timed out") ||
                    desc.contains("network") || desc.contains("connection reset") ||
                    desc.contains("connection lost") || desc.contains("could not connect")
                )
                if isRetryable && attempt < maxRetries {
                    print("🔄 [\(call.tool)] Error: \(error.localizedDescription) — retrying (attempt \(attempt + 1)/\(maxRetries))…")
                    let delay = UInt64(Double(attempt + 1) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: delay)
                } else {
                    throw error
                }
            }
        }
        throw lastError ?? ToolError.general("Max retries exceeded for \(call.tool)")
    }

    private func executeTool(_ call: ToolCall) async throws -> String {
        // MARK: Plan Mode guard — block destructive tools (only .ari/plan.md writes allowed)
        if sessionMode == .plan {
            let blockedInPlan: Set<String> = ["write_file", "edit_file", "multiedit", "patch", "run_command"]
            if blockedInPlan.contains(call.tool) {
                let isPlanFile = call.parameters["path"] == ".ari/plan.md"
                if !isPlanFile {
                    return "⚠️ Plan Mode: '\(call.tool)' is blocked. Only read operations and writing to '.ari/plan.md' are permitted. Write your plan to '.ari/plan.md', then use 'plan_submit' when ready to implement."
                }
            }
        }

        switch call.tool {
        case "read_file":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }

            // .env / credential protection — block reading sensitive files if enabled
            if envProtection {
                let filename = (path as NSString).lastPathComponent
                let sensitivePatterns = [".env", "*.pem", "*.key", "*.p12", "*.pfx", "*.crt", "*.cer"]
                let isSensitive = sensitivePatterns.contains(where: { pattern in
                    if pattern == filename { return true }
                    if pattern.hasPrefix("*.") {
                        let ext = String(pattern.dropFirst(2))
                        return filename.hasSuffix(".\(ext)")
                    }
                    if pattern == ".env" && (filename == ".env" || filename.hasPrefix(".env.")) { return true }
                    return false
                })
                if isSensitive {
                    return "⚠️ Security: '\(path)' may contain credentials. Reading it would expose secrets to the LLM. Use 'run_command' with 'grep' to read only specific non-sensitive lines, or disable credential protection in Code Session settings."
                }
            }

            let startLine = call.parameters["start_line"].flatMap { Int($0) }
            let endLine = call.parameters["end_line"].flatMap { Int($0) }
            var result = try workspace.readFile(relativePath: path, startLine: startLine, endLine: endLine)
            // Track file read for must-read-before-edit and staleness detection
            recordFileRead(path: path, workspace: workspace)
            sessionFilesRead.insert(trackingKey(for: path))

            // Per-directory AGENTS.md / CLAUDE.md injection — walk up from file's directory to workspace root
            let fileDir = (path as NSString).deletingLastPathComponent
            let searchDir = fileDir.isEmpty ? "." : fileDir
            var dirStack: [String] = []
            // Build list of dirs from workspace root down to file's parent
            let components = searchDir.components(separatedBy: "/").filter { !$0.isEmpty && $0 != "." }
            for i in 0...components.count {
                let dir = i == 0 ? "." : components.prefix(i).joined(separator: "/")
                dirStack.append(dir)
            }
            for dir in dirStack {
                for rulesFile in ["AGENTS.md", "CLAUDE.md"] {
                    let rulesPath = dir == "." ? rulesFile : "\(dir)/\(rulesFile)"
                    let rulesKey = trackingKey(for: rulesPath)
                    guard !sessionInjectedRulePaths.contains(rulesKey) else { continue }
                    if let (rulesWorkspace, _) = findWorkspace(for: rulesPath),
                       let rulesContent = try? rulesWorkspace.readFile(relativePath: rulesPath) {
                        sessionInjectedRulePaths.insert(rulesKey)
                        let dirName = dir == "." ? workspaceURLs.first?.lastPathComponent ?? "workspace" : dir
                        result += "\n\n[Project Rules from \(dirName)/\(rulesFile)]\n\(rulesContent)\n[End Project Rules]"
                    }
                }
            }

            return result

        case "write_file":
            guard let path = call.parameters["path"],
                  let content = call.parameters["content"] else {
                throw ToolError.missingParameter("path and content")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }

            // Must-read-before-edit: require reading existing files before overwriting
            if !hasBeenRead(path, workspace: workspace) {
                throw ToolError.mustReadBeforeEdit(path: path)
            }

            // Staleness detection: check if file changed since last read
            if let stale = checkStaleness(path, workspace: workspace) {
                let fmt = ISO8601DateFormatter()
                throw ToolError.staleFileContent(
                    path: path,
                    readAt: fmt.string(from: stale.readAt),
                    modifiedAt: fmt.string(from: stale.modifiedAt)
                )
            }

            // No-op write detection: skip if content is identical
            if workspace.fileExists(relativePath: path) {
                if let existingContent = try? workspace.readFile(relativePath: path) {
                    // readFile returns formatted "lineNum\tcontent" — extract raw content for comparison
                    let rawExisting = existingContent.components(separatedBy: "\n")
                        .compactMap { line -> String? in
                            if let tabIdx = line.firstIndex(of: "\t") {
                                return String(line[line.index(after: tabIdx)...])
                            }
                            return nil
                        }
                        .joined(separator: "\n")
                    if rawExisting == content {
                        throw ToolError.noOpWrite(path: path)
                    }

                    // Clobber protection: prevent accidental file destruction
                    let existingLineCount = rawExisting.components(separatedBy: "\n").count
                    let newLineCount = content.components(separatedBy: "\n").count
                    if existingLineCount > 100 && newLineCount < existingLineCount / 2 {
                        throw ToolError.clobberProtection(
                            path: path,
                            existingLines: existingLineCount,
                            newLines: newLineCount
                        )
                    }
                }
            }

            // Record version history before writing (for undo support)
            if workspace.fileExists(relativePath: path) {
                if let fullPath = try? workspace.validatePath(path).path,
                   let oldContent = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                    fileVersionStore.recordBeforeState(
                        path: trackingKey(for: path),
                        content: oldContent,
                        operation: "write_file",
                        toolCallID: call.id
                    )
                }
            }

            try workspace.writeFile(relativePath: path, content: content)
            let writtenLines = content.components(separatedBy: "\n").count
            // Update tracking: record as if we just read the file (we know its contents now)
            recordFileRead(path: path, workspace: workspace)
            let key = trackingKey(for: path)
            sessionFilesModified[key, default: 0] += 1

            var result = "File written successfully: \(path) (\(writtenLines) lines)"
            // Notify LSP that file was saved
            #if os(macOS)
            lspManager?.notifyFileSaved(path: workspace.workspaceURL.appendingPathComponent(path).standardized.path)
            #endif
            // Run formatter then diagnostics
            let formatted = await runFormatter(for: path, workspace: workspace)
            result += formatted
            let diagnostics = await runDiagnostics(for: path, workspace: workspace)
            result += diagnostics
            return result

        case "edit_file":
            guard let path = call.parameters["path"],
                  let search = call.parameters["search"],
                  let replace = call.parameters["replace"] else {
                throw ToolError.missingParameter("path, search, and replace")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }

            // Must-read-before-edit: require reading files before editing
            if !hasBeenRead(path, workspace: workspace) {
                throw ToolError.mustReadBeforeEdit(path: path)
            }

            // Staleness detection: check if file changed since last read
            if let stale = checkStaleness(path, workspace: workspace) {
                let fmt = ISO8601DateFormatter()
                throw ToolError.staleFileContent(
                    path: path,
                    readAt: fmt.string(from: stale.readAt),
                    modifiedAt: fmt.string(from: stale.modifiedAt)
                )
            }

            // Record version history before editing (for undo support)
            if let fullPath = try? workspace.validatePath(path).path,
               let oldContent = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                fileVersionStore.recordBeforeState(
                    path: trackingKey(for: path),
                    content: oldContent,
                    operation: "edit_file",
                    toolCallID: call.id
                )
            }

            do {
                let (_, newContent) = try workspace.editFile(relativePath: path, search: search, replace: replace)
                let lineCount = newContent.components(separatedBy: "\n").count
                // Update tracking: the file was just modified, record new mod date
                recordFileRead(path: path, workspace: workspace)
                let key = trackingKey(for: path)
                sessionFilesModified[key, default: 0] += 1

                var result = "File edited successfully: \(path) (\(lineCount) lines)"
                // Run formatter then diagnostics
                let formatted = await runFormatter(for: path, workspace: workspace)
                result += formatted
                let diagnostics = await runDiagnostics(for: path, workspace: workspace)
                result += diagnostics
                return result
            } catch let error as WorkspaceError {
                switch error {
                case .searchStringNotFound(_, _):
                    let contextHint = findSimilarLines(in: workspace, path: path, search: search)
                    throw ToolError.editSearchFailed(
                        path: path,
                        searchPreview: String(search.prefix(100)),
                        hint: contextHint
                    )
                case .ambiguousEditMatch(let occurrences, _):
                    throw ToolError.ambiguousEdit(
                        path: path,
                        occurrences: occurrences,
                        searchPreview: String(search.prefix(100))
                    )
                default:
                    throw error
                }
            }

        case "list_files":
            let path = call.parameters["path"] ?? "."
            let recursive = call.parameters["recursive"] == "true"
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }
            let files = try workspace.listFiles(relativePath: path, recursive: recursive)
            if files.isEmpty { return "(empty directory)" }
            // Render as a tree structure
            let basePath = path == "." ? "" : path
            var lines: [String] = []
            // Collect all relative-to-path entries, sorted
            let sorted = files.sorted { $0.relativePath < $1.relativePath }
            // Build a simple depth-indented tree
            for info in sorted {
                let rel = basePath.isEmpty ? info.relativePath : String(info.relativePath.dropFirst(min(basePath.count + 1, info.relativePath.count)))
                let depth = rel.components(separatedBy: "/").count - 1
                let indent = String(repeating: "  ", count: depth)
                let name = info.name + (info.isDirectory ? "/" : "")
                let size = info.isDirectory ? "" : "  (\(ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)))"
                lines.append("\(indent)\(name)\(size)")
            }
            return lines.joined(separator: "\n")

        case "run_command":
            guard let command = call.parameters["command"] else {
                throw ToolError.missingParameter("command")
            }
            guard let executor = findShellExecutor() else {
                throw ToolError.noShellExecutor
            }
            let timeout = TimeInterval(call.parameters["timeout"] ?? "30") ?? 30
            let result = try await executor.execute(command: command, timeout: min(timeout, 300))
            sessionCommandsRun.append(String(command.prefix(100)))

            var output = result.stdout
            if !result.stderr.isEmpty {
                output += "\n[stderr]\n\(result.stderr)"
            }
            if result.exitCode != 0 {
                output += "\n[exit code: \(result.exitCode)]"
            }
            return output

        case "web_search":
            guard let query = call.parameters["query"] else {
                throw ToolError.missingParameter("query")
            }
            sessionSearchQueries.append(query)
            return try await executeWebSearch(query: query)

        case "web_fetch":
            guard let urlString = call.parameters["url"] else {
                throw ToolError.missingParameter("url")
            }
            let fetchFormat = call.parameters["format"] ?? "markdown"
            return try await executeWebFetch(urlString: urlString, format: fetchFormat)

        case "search_files":
            guard let pattern = call.parameters["pattern"] else {
                throw ToolError.missingParameter("pattern")
            }
            let searchPath = call.parameters["path"] ?? "."
            let filePattern = call.parameters["file_pattern"]
            let maxResults = Int(call.parameters["max_results"] ?? "50") ?? 50
            sessionSearchQueries.append(pattern)
            return try executeSearchFiles(pattern: pattern, path: searchPath, filePattern: filePattern, maxResults: maxResults)

        case "diff_files":
            guard let path1 = call.parameters["path1"] else {
                throw ToolError.missingParameter("path1")
            }
            let path2 = call.parameters["path2"]
            let content = call.parameters["content"]
            return try executeDiffFiles(path1: path1, path2: path2, content: content)

        case "git_diff":
            return try await executeGitDiff(
                ref: call.parameters["ref"],
                staged: call.parameters["staged"] == "true",
                path: call.parameters["path"]
            )

        case "git_status":
            return try await executeGitStatus()

        case "git_log":
            return try await executeGitLog(
                limit: call.parameters["limit"],
                path: call.parameters["path"],
                ref: call.parameters["ref"]
            )

        case "git_show":
            guard let ref = call.parameters["ref"] else {
                throw ToolError.missingParameter("ref")
            }
            return try await executeGitShow(ref: ref, path: call.parameters["path"])

        case "git_add":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            sessionFilesModified[trackingKey(for: path), default: 0] += 1
            return try await executeGitAdd(path: path)

        case "git_commit":
            guard let message = call.parameters["message"] else {
                throw ToolError.missingParameter("message")
            }
            return try await executeGitCommit(
                message: message,
                addAll: call.parameters["add_all"] == "true",
                amend: call.parameters["amend"] == "true"
            )

        case "git_checkout":
            guard let ref = call.parameters["ref"] else {
                throw ToolError.missingParameter("ref")
            }
            return try await executeGitCheckout(
                ref: ref,
                createBranch: call.parameters["create_branch"] == "true"
            )

        case "git_stash":
            return try await executeGitStash(
                action: call.parameters["action"] ?? "push",
                message: call.parameters["message"]
            )

        case "git_push":
            return try await executeGitPush(
                remote: call.parameters["remote"],
                branch: call.parameters["branch"],
                setUpstream: call.parameters["set_upstream"] == "true",
                force: call.parameters["force"] == "true"
            )

        case "git_pull":
            return try await executeGitPull(
                remote: call.parameters["remote"],
                branch: call.parameters["branch"],
                rebase: call.parameters["rebase"] == "true"
            )

        case "browser_open":
            guard let url = call.parameters["url"] else {
                throw ToolError.missingParameter("url")
            }
            return try await executeBrowserOpen(url: url)

        case "browser_screenshot":
            return try await executeBrowserScreenshot()

        case "browser_get_page_text":
            return try await executeBrowserGetPageText()

        case "browser_eval":
            guard let js = call.parameters["js"] else {
                throw ToolError.missingParameter("js")
            }
            return try await executeBrowserEval(js: js)

        case "browser_console_logs":
            return executeBrowserConsoleLogs(
                level: call.parameters["level"],
                clear: call.parameters["clear"] == "true"
            )

        case "browser_resize":
            return executeBrowserResize(
                width: call.parameters["width"].flatMap(Double.init),
                height: call.parameters["height"].flatMap(Double.init),
                reset: call.parameters["reset"] == "true"
            )

        case "browser_zoom":
            guard let scaleStr = call.parameters["scale"], let scale = Double(scaleStr) else {
                throw ToolError.missingParameter("scale (e.g. 1.5 for 150%)")
            }
            return try await executeBrowserZoom(scale: scale)

        case "browser_click":
            guard let selector = call.parameters["selector"] else {
                throw ToolError.missingParameter("selector")
            }
            return try await executeBrowserClick(selector: selector)

        case "browser_type":
            guard let selector = call.parameters["selector"],
                  let text = call.parameters["text"] else {
                throw ToolError.missingParameter("selector, text")
            }
            return try await executeBrowserType(
                selector: selector,
                text: text,
                submit: call.parameters["submit"] == "true"
            )

        case "undo_edit":
            let path = call.parameters["path"]
            // If path specified, undo that file. Otherwise, undo the most recent edit across all files.
            let targetPath: String
            if let p = path {
                targetPath = trackingKey(for: p)
            } else {
                // Find the most recently modified file in version store
                guard let mostRecent = fileVersionStore.trackedPaths.compactMap({ p in
                    fileVersionStore.lastVersion(for: p).map { (p, $0.timestamp) }
                }).max(by: { $0.1 < $1.1 }) else {
                    throw ToolError.noVersionHistory(path: "any file")
                }
                targetPath = mostRecent.0
            }

            guard let version = fileVersionStore.popLastVersion(for: targetPath) else {
                throw ToolError.noVersionHistory(path: targetPath)
            }

            // Find workspace and write the old content back
            guard let (workspace, _) = findWorkspace(for: targetPath) else {
                throw ToolError.noWorkspace
            }

            try workspace.writeFile(relativePath: targetPath, content: version.content)
            recordFileRead(path: targetPath, workspace: workspace)
            let remaining = fileVersionStore.versionCount(for: targetPath)
            return "Undo successful: reverted '\(targetPath)' to state before \(version.operation) (timestamp: \(version.timestamp)). \(remaining) more undo(s) available for this file."

        case "patch":
            // Multi-file patch: {"tool": "patch", "changes": [{"path": "...", "search": "...", "replace": "..."}, ...]}
            guard let changesJSON = call.parameters["changes"] else {
                throw ToolError.missingParameter("changes (array of {path, search, replace})")
            }
            return try await executePatch(changesJSON: changesJSON, toolCallID: call.id)

        case "multiedit":
            // Multiple sequential edits to a single file atomically.
            // {"tool": "multiedit", "path": "src/file.swift", "edits": [{"search": "old1", "replace": "new1"}, {"search": "old2", "replace": "new2"}]}
            guard let path = call.parameters["path"],
                  let editsJSON = call.parameters["edits"] else {
                throw ToolError.missingParameter("path and edits (array of {search, replace})")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }

            // Must-read-before-edit
            if !hasBeenRead(path, workspace: workspace) {
                throw ToolError.mustReadBeforeEdit(path: path)
            }

            // Staleness check
            if let stale = checkStaleness(path, workspace: workspace) {
                let fmt = ISO8601DateFormatter()
                throw ToolError.staleFileContent(
                    path: path,
                    readAt: fmt.string(from: stale.readAt),
                    modifiedAt: fmt.string(from: stale.modifiedAt)
                )
            }

            // Parse edits array
            guard let editsData = editsJSON.data(using: .utf8),
                  let editsArray = try? JSONSerialization.jsonObject(with: editsData) as? [[String: String]] else {
                throw ToolError.missingParameter("edits must be a valid JSON array of {search, replace} objects")
            }

            // Read current file content
            guard let fullPath = try? workspace.validatePath(path).path,
                  let originalContent = try? String(contentsOfFile: fullPath, encoding: .utf8) else {
                throw ToolError.webError("Could not read file: \(path)")
            }

            // Phase 1: Validate all edits against current content sequentially
            var content = originalContent
            struct EditResult { let search: String; let replace: String }
            var validEdits: [EditResult] = []

            for (i, edit) in editsArray.enumerated() {
                guard let search = edit["search"], let replace = edit["replace"] else {
                    throw ToolError.missingParameter("Edit \(i + 1) missing 'search' or 'replace'")
                }
                let occurrences = content.components(separatedBy: search).count - 1
                if occurrences == 0 {
                    let contextHint = findSimilarLines(in: workspace, path: path, search: search)
                    throw ToolError.editSearchFailed(
                        path: path,
                        searchPreview: "Edit \(i + 1): \(String(search.prefix(80)))",
                        hint: contextHint
                    )
                }
                if occurrences > 1 {
                    throw ToolError.ambiguousEdit(
                        path: path,
                        occurrences: occurrences,
                        searchPreview: "Edit \(i + 1): \(String(search.prefix(80)))"
                    )
                }
                // Apply to running content for sequential validation
                content = content.replacingOccurrences(of: search, with: replace)
                validEdits.append(EditResult(search: search, replace: replace))
            }

            // Phase 2: All validated — record version and write final content
            fileVersionStore.recordBeforeState(
                path: trackingKey(for: path),
                content: originalContent,
                operation: "multiedit",
                toolCallID: call.id
            )

            try workspace.writeFile(relativePath: path, content: content)
            recordFileRead(path: path, workspace: workspace)
            sessionFilesModified[trackingKey(for: path), default: 0] += 1

            let lineCount = content.components(separatedBy: "\n").count
            var result = "Multi-edit applied successfully: \(path) (\(validEdits.count) edits, \(lineCount) lines)"
            let formatted = await runFormatter(for: path, workspace: workspace)
            result += formatted
            let diagnostics = await runDiagnostics(for: path, workspace: workspace)
            result += diagnostics
            return result

        case "glob":
            // Pattern-based file discovery sorted by modification time.
            // {"tool": "glob", "pattern": "**/*.swift", "path": "src/"}
            guard let pattern = call.parameters["pattern"] else {
                throw ToolError.missingParameter("pattern (e.g., '**/*.swift', 'src/**/*.ts')")
            }
            return try await executeGlob(pattern: pattern, basePath: call.parameters["path"])

        case "todoread":
            // Read the session's agent todo list.
            // {"tool": "todoread"}
            return todoList.isEmpty
                ? "No todos yet. Use todowrite to create a task list."
                : "Current todos:\n" + todoList.enumerated().map { "  \($0.offset + 1). [\($0.element.done ? "x" : " ")] \($0.element.text)" }.joined(separator: "\n")

        case "todowrite":
            // Write/update the session's agent todo list.
            // {"tool": "todowrite", "todos": "[{\"text\": \"task 1\", \"done\": false}, ...]"}
            guard let todosJSON = call.parameters["todos"] else {
                throw ToolError.missingParameter("todos (JSON array of {text, done} objects)")
            }
            guard let data = todosJSON.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw ToolError.missingParameter("todos must be a valid JSON array")
            }
            todoList = arr.compactMap { obj -> TodoItem? in
                guard let text = obj["text"] as? String else { return nil }
                let done = obj["done"] as? Bool ?? false
                return TodoItem(text: text, done: done)
            }
            let summary = todoList.map { "  [\($0.done ? "x" : " ")] \($0.text)" }.joined(separator: "\n")
            return "Todo list updated (\(todoList.count) items):\n\(summary)"

        case "question":
            // Suspend execution and ask the user one or more questions via the CodeSessionView UI.
            // {"tool": "question", "questions": [{"text": "Which approach?", "options": ["Refactor", "New file"]}]}
            guard let questionsJSON = call.parameters["questions"] else {
                throw ToolError.missingParameter("questions (JSON array of {text, options?} objects)")
            }
            guard let data = questionsJSON.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw ToolError.missingParameter("questions must be a valid JSON array")
            }
            let parsedQs: [(text: String, options: [String])] = arr.compactMap { obj in
                guard let text = obj["text"] as? String else { return nil }
                let opts = obj["options"] as? [String] ?? []
                return (text: text, options: opts)
            }
            guard !parsedQs.isEmpty else {
                throw ToolError.missingParameter("questions array must have at least one question")
            }
            // Suspend until the user answers in CodeSessionView
            let answersJSON = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                let q = AgentQuestion(questions: parsedQs, continuation: continuation)
                Task { @MainActor in
                    self.pendingQuestion = q
                }
            }
            return answersJSON

        case "batch":
            // Execute multiple read-only tool calls in parallel.
            // {"tool": "batch", "calls": [{"tool": "read_file", "path": "a.swift"}, {"tool": "read_file", "path": "b.swift"}]}
            guard let callsJSON = call.parameters["calls"] else {
                throw ToolError.missingParameter("calls (array of tool call objects)")
            }
            guard let data = callsJSON.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw ToolError.missingParameter("calls must be a valid JSON array")
            }
            let allowedBatchTools: Set<String> = ["read_file", "list_files", "search_files", "glob", "web_search", "web_fetch"]
            var subCalls: [ToolCall] = []
            for (i, callDict) in arr.enumerated() {
                guard let toolName = callDict["tool"] as? String else {
                    throw ToolError.missingParameter("Batch call \(i+1) missing 'tool' field")
                }
                guard allowedBatchTools.contains(toolName) else {
                    throw ToolError.general("Batch only supports read-only tools. '\(toolName)' is not allowed. Permitted: \(allowedBatchTools.sorted().joined(separator: ", "))")
                }
                var params: [String: String] = [:]
                for (k, v) in callDict where k != "tool" {
                    params[k] = "\(v)"
                }
                subCalls.append(ToolCall(tool: toolName, parameters: params))
            }
            guard !subCalls.isEmpty else { return "batch: no calls provided." }
            // Execute in parallel using structured concurrency
            var indexedResults = [(Int, String)]()
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                for (i, subCall) in subCalls.enumerated() {
                    group.addTask { [self] in
                        let result = try await self.executeTool(subCall)
                        return (i, result)
                    }
                }
                for try await pair in group {
                    indexedResults.append(pair)
                }
            }
            indexedResults.sort { $0.0 < $1.0 }
            return indexedResults.map { (idx, res) in
                "[\(subCalls[idx].tool) \(subCalls[idx].parameters["path"] ?? subCalls[idx].parameters["pattern"] ?? "#\(idx+1)")]\n\(res)"
            }.joined(separator: "\n---\n")

        case "plan_submit":
            // Submit the current plan and switch from Plan Mode to Code Mode.
            // {"tool": "plan_submit"}
            guard sessionMode == .plan else {
                return "plan_submit is only available in Plan Mode. Switch to Plan Mode first."
            }
            // Read the plan file
            let planContent: String
            if let (workspace, _) = findWorkspace(for: ".ari/plan.md"),
               let content = try? workspace.readFile(relativePath: ".ari/plan.md") {
                planContent = content
            } else {
                return "No plan found at '.ari/plan.md'. Write your plan there first, then call plan_submit."
            }
            // Ask the user to confirm switching to Code Mode
            let preview = String(planContent.prefix(800)) + (planContent.count > 800 ? "\n...(truncated)" : "")
            let answer = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                let q = AgentQuestion(
                    questions: [(
                        text: "Plan ready! Here's what will be implemented:\n\n\(preview)\n\nSwitch to Code Mode and start implementing?",
                        options: ["Yes, implement it!", "No, keep refining"]
                    )],
                    continuation: continuation
                )
                Task { @MainActor in
                    self.pendingQuestion = q
                }
            }
            if answer.contains("Yes") || answer.contains("implement") {
                await MainActor.run {
                    self.sessionMode = .code
                    // Signal ChatView to write the plan into conv.messages as a visible message
                    self.pendingPlanForHistory = planContent
                }
                return "Plan accepted! Switched to Code Mode. Now implement the plan."
            } else {
                return "Keeping Plan Mode. Continue refining '.ari/plan.md' and call plan_submit again when ready."
            }

        case "task":
            // Spawn a read-only sub-agent to research a specific question and return the findings.
            // {"tool": "task", "description": "Find all usages of deprecated API", "prompt": "Search for..."}
            guard let taskDesc = call.parameters["description"],
                  let taskPrompt = call.parameters["prompt"] else {
                throw ToolError.missingParameter("description and prompt")
            }
            return try await executeSubAgent(description: taskDesc, prompt: taskPrompt)

        case "skill":
            // List or load agent skills from ~/Library/Application Support/Ari/Skills/
            // {"tool": "skill", "action": "list"}
            // {"tool": "skill", "action": "load", "id": "my-skill"}
            let action = call.parameters["action"] ?? "list"
            let skillsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Ari/Skills")
            guard let dir = skillsDir else { return "Skills directory unavailable." }

            if action == "list" {
                guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else {
                    return "No skills found. Create skill directories in \(dir.path)"
                }
                let skills = entries.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }.compactMap { skillDir -> String? in
                    let skillMD = skillDir.appendingPathComponent("SKILL.md")
                    guard let content = try? String(contentsOf: skillMD, encoding: .utf8) else { return nil }
                    let firstLine = content.components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
                    return "- **\(skillDir.lastPathComponent)**: \(firstLine.trimmingCharacters(in: .init(charactersIn: "#").union(.whitespaces)))"
                }
                if skills.isEmpty { return "No skills installed. Add skill directories with SKILL.md to \(dir.path)" }
                return "## Available Skills\n" + skills.joined(separator: "\n")
            } else if action == "load" {
                guard let id = call.parameters["id"] else {
                    throw ToolError.missingParameter("id (skill name)")
                }
                let skillDir = dir.appendingPathComponent(id)
                let skillMD = skillDir.appendingPathComponent("SKILL.md")
                guard let content = try? String(contentsOf: skillMD, encoding: .utf8) else {
                    return "Skill '\(id)' not found or missing SKILL.md. Use skill list to see available skills."
                }
                // Also list associated files
                let otherFiles = (try? FileManager.default.contentsOfDirectory(atPath: skillDir.path))?.filter { $0 != "SKILL.md" } ?? []
                var result = "## Skill: \(id)\n\n\(content)"
                if !otherFiles.isEmpty {
                    result += "\n\n## Associated Files\n" + otherFiles.map { "- \($0)" }.joined(separator: "\n")
                }
                return result
            } else {
                return "skill: unknown action '\(action)'. Use 'list' or 'load'."
            }

        case "lsp":
            #if os(macOS)
            return try await executeLSP(call: call)
            #else
            return "lsp tool is only available on macOS."
            #endif

        default:
            // Check if it's an MCP tool call (prefixed with "mcp:")
            if call.tool.hasPrefix("mcp:") {
                let mcpToolName = String(call.tool.dropFirst(4))
                return try await executeMCPTool(toolName: mcpToolName, parameters: call.parameters)
            }
            // Suggest the closest known tool name
            let suggestion = Self.findClosestKnownTool(to: call.tool)
            throw ToolError.unknownTool(call.tool, suggestion: suggestion)
        }
    }

    #if os(macOS)
    /// Execute an LSP operation for the `lsp` tool, with a hard timeout so a
    /// slow/hanging language server (e.g. sourcekit-lsp indexing a large project)
    /// cannot freeze the entire agentic loop.
    private func executeLSP(call: ToolCall) async throws -> String {
        // Normalize tool aliases — LLMs sometimes call "lsp_diagnostics" instead of lsp+operation
        var operation = call.parameters["operation"] ?? ""
        let toolName = call.tool.lowercased()
        if operation.isEmpty {
            // Infer operation from tool name suffixes like "lsp_diagnostics", "lsp_hover", etc.
            let aliases: [String: String] = [
                "lsp_diagnostics": "diagnostics", "lsp_hover": "hover",
                "lsp_definition": "definition",   "lsp_references": "references",
                "lsp_symbols": "symbols",         "lsp_implementations": "implementations",
                "lsp_workspace_symbols": "workspace_symbols"
            ]
            if let inferred = aliases[toolName] {
                operation = inferred
            } else {
                throw ToolError.missingParameter("operation (e.g. diagnostics, hover, definition, references, symbols)")
            }
        }

        guard let path = call.parameters["path"] ?? workspaceURLs.first.map({ _ in "" }) else {
            throw ToolError.missingParameter("path (required for all operations except workspace_symbols)")
        }

        // Resolve the full absolute path
        let absolutePath: String
        if operation == "workspace_symbols" {
            absolutePath = ""
        } else {
            guard !path.isEmpty else { throw ToolError.missingParameter("path") }
            var resolved = path
            for workspaceURL in workspaceURLs {
                let candidate = workspaceURL.appendingPathComponent(path).path
                if FileManager.default.fileExists(atPath: candidate) {
                    resolved = candidate
                    break
                }
            }
            absolutePath = resolved
        }

        // Lazy-initialize LSP manager
        if lspManager == nil, let primaryWorkspace = workspaceURLs.first {
            lspManager = LSPManager(workspaceURL: primaryWorkspace)
        }
        guard let lsp = lspManager else { throw ToolError.noWorkspace }

        // All LSP calls go through a hard 25-second timeout.
        // sourcekit-lsp can take 10-20s on a cold start (project indexing);
        // subsequent calls are fast. Without this, one slow startup hangs the loop forever.
        return try await withLSPTimeout(25) {
            switch operation {
            case "diagnostics":
                return try await lsp.diagnostics(path: absolutePath)

            case "hover":
                guard let lineStr = call.parameters["line"], let line = Int(lineStr) else {
                    throw ToolError.missingParameter("line (0-based)")
                }
                let ch = Int(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.hover(path: absolutePath, line: line, character: ch)

            case "definition":
                guard let lineStr = call.parameters["line"], let line = Int(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Int(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.definition(path: absolutePath, line: line, character: ch)

            case "references":
                guard let lineStr = call.parameters["line"], let line = Int(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Int(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.references(path: absolutePath, line: line, character: ch)

            case "implementations":
                guard let lineStr = call.parameters["line"], let line = Int(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Int(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.implementations(path: absolutePath, line: line, character: ch)

            case "symbols":
                return try await lsp.documentSymbols(path: absolutePath)

            case "workspace_symbols":
                guard let query = call.parameters["query"] else {
                    throw ToolError.missingParameter("query")
                }
                return try await lsp.workspaceSymbols(query: query)

            default:
                return "lsp: unknown operation '\(operation)'. Valid: diagnostics, hover, definition, references, implementations, symbols, workspace_symbols"
            }
        }
    }

    /// Run an async closure with a hard timeout. Cancels the operation if it exceeds `seconds`.
    /// Returns the operation result, or throws an error if the timeout fires first.
    private func withLSPTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ToolError.general(
                    "LSP timed out after \(Int(seconds))s — the language server may still be indexing. " +
                    "Try again in a moment, or run diagnostics via 'run_command' instead (e.g. swift build)."
                )
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
    #endif

    // MARK: - Unknown Tool Suggestion

    /// Known built-in tool names for similarity matching at the executor level
    private static let builtInTools = ["read_file", "write_file", "edit_file", "list_files", "run_command", "web_search", "web_fetch", "search_files", "diff_files", "git_diff", "git_status", "git_log", "git_show", "git_add", "git_commit", "git_checkout", "git_stash", "git_push", "git_pull", "browser_open", "browser_screenshot", "browser_get_page_text", "browser_eval", "browser_console_logs", "browser_resize", "browser_zoom", "browser_click", "browser_type", "undo_edit", "patch", "multiedit", "glob", "todoread", "todowrite", "question", "batch", "plan_submit", "skill", "task", "lsp"]

    /// Find the closest known tool name to an unknown tool, using Levenshtein distance.
    /// Returns the suggested tool name, or nil if nothing is close enough.
    static func findClosestKnownTool(to name: String) -> String? {
        let lower = name.lowercased()
        var bestTool: String? = nil
        var bestDist = Int.max

        for tool in builtInTools {
            let dist = levenshtein(lower, tool)
            if dist < bestDist {
                bestDist = dist
                bestTool = tool
            }
        }

        // Also check MCP tools
        let mcpManager = MCPManager.shared
        for discovered in mcpManager.allTools {
            let mcpName = "mcp:\(discovered.tool.name)"
            let dist = levenshtein(lower, mcpName.lowercased())
            if dist < bestDist {
                bestDist = dist
                bestTool = mcpName
            }
        }

        // Threshold: allow up to 40% of the longer string length
        guard let tool = bestTool else { return nil }
        let maxLen = max(name.count, tool.count)
        let threshold = max(2, Int(Double(maxLen) * 0.4))
        return bestDist <= threshold ? tool : nil
    }

    /// Levenshtein edit distance between two strings
    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        let m = a.count, n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }

    // MARK: - Patch Tool (Multi-File Edit)

    /// Parse the JSON array of changes for the `patch` tool.
    ///
    /// Two-pass strategy:
    ///   1. `JSONSerialization` — works when the content is properly escaped.
    ///   2. Brace-counting fallback — handles malformed JSON where search/replace strings
    ///      contain literal unescaped `"` characters (common when LLMs embed code).
    ///      Each extracted object is JSON-parsed individually; if that also fails we use
    ///      regex field-extraction as a last resort.
    ///
    /// In both passes, `old_str`/`new_str`/`search_string`/`replace_string` are accepted
    /// as aliases for the canonical `search`/`replace` keys.
    private func parsePatchChanges(_ changesJSON: String) -> [[String: Any]]? {
        // --- Pass 1: well-formed JSON ---
        if let data = changesJSON.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            return arr.map { normalizePatchChangeKeys($0) }
        }

        // --- Pass 2: brace-count each object, then JSON-parse or regex-extract it ---
        guard let arrayStart = changesJSON.firstIndex(of: "[") else { return nil }
        var results: [[String: Any]] = []
        var pos = changesJSON.index(after: arrayStart)

        while pos < changesJSON.endIndex {
            // Skip whitespace and commas between objects
            while pos < changesJSON.endIndex && (changesJSON[pos].isWhitespace || changesJSON[pos] == ",") {
                pos = changesJSON.index(after: pos)
            }
            guard pos < changesJSON.endIndex else { break }
            if changesJSON[pos] == "]" { break }
            guard changesJSON[pos] == "{" else { pos = changesJSON.index(after: pos); continue }

            // Walk to matching "}"
            var depth = 0
            var end = pos
            while end < changesJSON.endIndex {
                switch changesJSON[end] {
                case "{": depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 { end = changesJSON.index(after: end) }
                default: break
                }
                if depth == 0 { break }
                end = changesJSON.index(after: end)
            }

            let objectStr = String(changesJSON[pos..<end])
            pos = end

            // Try standard JSON on the individual object first
            if let data = objectStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                results.append(normalizePatchChangeKeys(obj))
                continue
            }

            // Last resort: regex field extraction on the object string
            var obj: [String: Any] = [:]
            if let path = extractPatchField("path", from: objectStr) {
                obj["path"] = path
            }
            if let type_ = extractPatchField("type", from: objectStr) {
                obj["type"] = type_
            }
            if let newPath = extractPatchField("new_path", from: objectStr) {
                obj["new_path"] = newPath
            }
            // Search: try each alias in order, using "between" extraction to capture multi-line content
            let searchKeys  = ["search", "old_str", "search_string", "original"]
            let replaceKeys = ["replace", "new_str", "replace_string", "replacement"]
            outer: for sk in searchKeys {
                for rk in replaceKeys {
                    if let v = extractPatchFieldBetween(sk, andNext: rk, from: objectStr) {
                        obj["search"] = v; break outer
                    }
                }
            }
            // Replace: last value in the object
            for rk in replaceKeys {
                if let v = extractPatchLastField(rk, from: objectStr) {
                    obj["replace"] = v; break
                }
            }

            if obj["path"] != nil { results.append(obj) }
        }

        return results.isEmpty ? nil : results
    }

    /// Rename old_str/new_str/search_string/replace_string keys to search/replace in a change dict.
    private func normalizePatchChangeKeys(_ d: [String: Any]) -> [String: Any] {
        var result = d
        let searchAliases  = ["old_str", "search_string", "original"]
        let replaceAliases = ["new_str", "replace_string", "replacement"]
        for alias in searchAliases where result["search"] == nil {
            if let v = result[alias] { result["search"] = v; result.removeValue(forKey: alias) }
        }
        for alias in replaceAliases where result["replace"] == nil {
            if let v = result[alias] { result["replace"] = v; result.removeValue(forKey: alias) }
        }
        return result
    }

    /// Extract a simple quoted string field (safe for path/type — no multi-line values).
    private func extractPatchField(_ name: String, from text: String) -> String? {
        let pattern = #""\#(name)"\s*:\s*"((?:[^"\\]|\\.)*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n",  with: "\n")
            .replacingOccurrences(of: "\\t",  with: "\t")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Extract the value of `name` field assuming the next JSON key is `nextName`.
    /// Captures multi-line/unescaped content by finding the boundary between the two keys.
    private func extractPatchFieldBetween(_ name: String, andNext nextName: String, from text: String) -> String? {
        let startPattern = #""\#(name)"\s*:\s*""#
        let endPattern   = #""\s*,\s*"\#(nextName)"\s*:"#
        guard let startRegex = try? NSRegularExpression(pattern: startPattern),
              let endRegex   = try? NSRegularExpression(pattern: endPattern),
              let startMatch = startRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let startRange = Range(startMatch.range, in: text) else { return nil }
        let tail = String(text[startRange.upperBound...])
        guard let endMatch = endRegex.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
              let endRange  = Range(endMatch.range, in: tail) else { return nil }
        var value = String(tail[tail.startIndex..<endRange.lowerBound])
        if value.hasSuffix("\"") { value = String(value.dropLast()) }
        return value
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n",  with: "\n")
            .replacingOccurrences(of: "\\t",  with: "\t")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Extract the last quoted string field named `name` (used for the replace/new_str value
    /// which appears last in a change object and has no following key as a boundary).
    private func extractPatchLastField(_ name: String, from text: String) -> String? {
        let pattern = #""\#(name)"\s*:\s*""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let matchRange = Range(match.range, in: text) else { return nil }
        let remaining = String(text[matchRange.upperBound...])
        // Work backwards from closing "} to find the string boundary
        if let lastBrace = remaining.lastIndex(of: "}") {
            var end = lastBrace
            while end > remaining.startIndex {
                let prev = remaining.index(before: end)
                if remaining[prev].isWhitespace || remaining[prev].isNewline { end = prev }
                else if remaining[prev] == "\"" { end = prev; break }
                else { break }
            }
            return String(remaining[remaining.startIndex..<end])
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n",  with: "\n")
                .replacingOccurrences(of: "\\t",  with: "\t")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return nil
    }

    /// Execute a multi-file patch atomically. Two-phase: validate all, then apply all.
    private func executePatch(changesJSON: String, toolCallID: UUID) async throws -> String {
        // Parse the changes array — robust to malformed JSON and old_str/new_str aliases
        guard let changesArray = parsePatchChanges(changesJSON), !changesArray.isEmpty else {
            throw ToolError.missingParameter("changes must be a non-empty JSON array of {path, search, replace} objects")
        }

        enum PatchChangeKind {
            case edit(search: String, replace: String)
            case delete
            case rename(newPath: String)
        }

        struct PatchChange {
            let path: String
            let kind: PatchChangeKind
        }

        // Parse changes (supporting edit, delete, rename)
        var changes: [PatchChange] = []
        for (i, change) in changesArray.enumerated() {
            guard let path = change["path"] as? String else {
                throw ToolError.missingParameter("changes[\(i)] must have a path field")
            }
            let type = change["type"] as? String ?? "edit"
            switch type {
            case "delete":
                changes.append(PatchChange(path: path, kind: .delete))
            case "rename", "move":
                guard let newPath = change["new_path"] as? String else {
                    throw ToolError.missingParameter("changes[\(i)] rename requires new_path field")
                }
                changes.append(PatchChange(path: path, kind: .rename(newPath: newPath)))
            default: // "edit"
                // search/replace already normalized from old_str/new_str by parsePatchChanges
                guard let search = change["search"] as? String,
                      let replace = change["replace"] as? String else {
                    throw ToolError.missingParameter("changes[\(i)] must have search and replace fields (or old_str/new_str)")
                }
                changes.append(PatchChange(path: path, kind: .edit(search: search, replace: replace)))
            }
        }

        // Phase 1: Validate all changes
        enum ValidatedKind {
            case edit(workspace: WorkspaceManager, oldContent: String, newContent: String)
            case delete(workspace: WorkspaceManager, oldContent: String)
            case rename(workspace: WorkspaceManager, newPath: String)
        }
        struct ValidatedChange {
            let path: String
            let kind: ValidatedKind
        }
        var validated: [ValidatedChange] = []

        for change in changes {
            guard let (workspace, _) = findWorkspace(for: change.path) else {
                throw ToolError.noWorkspace
            }

            switch change.kind {
            case .delete:
                let fullPath = try workspace.validatePath(change.path).path
                let oldContent = (try? String(contentsOfFile: fullPath, encoding: .utf8)) ?? ""
                validated.append(ValidatedChange(path: change.path, kind: .delete(workspace: workspace, oldContent: oldContent)))

            case .rename(let newPath):
                // Validate new path is within workspace
                _ = try workspace.validatePath(newPath)
                validated.append(ValidatedChange(path: change.path, kind: .rename(workspace: workspace, newPath: newPath)))

            case .edit(let search, let replace):
                // Must-read-before-edit
                if !hasBeenRead(change.path, workspace: workspace) {
                    throw ToolError.mustReadBeforeEdit(path: change.path)
                }

                guard let fullPath = try? workspace.validatePath(change.path).path,
                      let currentContent = try? String(contentsOfFile: fullPath, encoding: .utf8) else {
                    throw ToolError.webError("Could not read file: \(change.path)")
                }

                // Verify search matches exactly once
                let occurrences = currentContent.components(separatedBy: search).count - 1
                if occurrences == 0 {
                    let contextHint = findSimilarLines(in: workspace, path: change.path, search: search)
                    throw ToolError.editSearchFailed(
                        path: change.path,
                        searchPreview: String(search.prefix(100)),
                        hint: "In patch change for '\(change.path)': \(contextHint)"
                    )
                }
                if occurrences > 1 {
                    throw ToolError.ambiguousEdit(
                        path: change.path,
                        occurrences: occurrences,
                        searchPreview: String(search.prefix(100))
                    )
                }

                let newContent = currentContent.replacingOccurrences(of: search, with: replace)
                validated.append(ValidatedChange(path: change.path, kind: .edit(workspace: workspace, oldContent: currentContent, newContent: newContent)))
            }
        }

        // Phase 2: Apply all changes atomically
        var results: [String] = []
        for v in validated {
            let key = trackingKey(for: v.path)
            switch v.kind {
            case .edit(let workspace, let oldContent, let newContent):
                fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch", toolCallID: toolCallID)
                try workspace.writeFile(relativePath: v.path, content: newContent)
                recordFileRead(path: v.path, workspace: workspace)
                sessionFilesModified[key, default: 0] += 1
                let lineCount = newContent.components(separatedBy: "\n").count
                let fmt = await runFormatter(for: v.path, workspace: workspace)
                results.append("  ✓ edited \(v.path) (\(lineCount) lines)\(fmt)")

            case .delete(let workspace, let oldContent):
                fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch-delete", toolCallID: toolCallID)
                let fileURL = try workspace.validatePath(v.path)
                try FileManager.default.removeItem(at: fileURL)
                sessionFilesModified[key, default: 0] += 1
                results.append("  ✓ deleted \(v.path)")

            case .rename(let workspace, let newPath):
                let srcURL = try workspace.validatePath(v.path)
                let dstURL = try workspace.validatePath(newPath)
                // Record old content for undo
                let oldContent = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
                fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch-rename", toolCallID: toolCallID)
                try FileManager.default.moveItem(at: srcURL, to: dstURL)
                sessionFilesModified[key, default: 0] += 1
                results.append("  ✓ renamed \(v.path) → \(newPath)")
            }
        }

        return "Patch applied successfully (\(validated.count) operation(s)):\n" + results.joined(separator: "\n")
    }

    // MARK: - Glob Tool

    /// Execute a glob pattern search across workspace(s), returning matching files sorted by modification date.
    private func executeGlob(pattern: String, basePath: String?) async throws -> String {
        // Determine which workspace to search
        let searchWorkspaces: [(WorkspaceManager, URL)]
        if let base = basePath, let (ws, _) = findWorkspace(for: base) {
            searchWorkspaces = [(ws, ws.workspaceURL)]
        } else {
            searchWorkspaces = workspaceManagers.map { ($0.value, $0.key) }
        }

        guard !searchWorkspaces.isEmpty else {
            throw ToolError.noWorkspace
        }

        var matches: [(path: String, modDate: Date)] = []

        for (_, wsURL) in searchWorkspaces {
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: wsURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            // Convert glob pattern to regex
            // Support ** (any path), * (filename wildcard), ? (single char)
            let regexPattern = globToRegex(pattern)
            guard let regex = try? NSRegularExpression(pattern: regexPattern, options: .caseInsensitive) else {
                throw ToolError.webError("Invalid glob pattern: \(pattern)")
            }

            while let fileURL = enumerator.nextObject() as? URL {
                guard let isRegular = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile,
                      isRegular == true else { continue }

                // Get path relative to workspace
                var relativePath = fileURL.path
                if relativePath.hasPrefix(wsURL.path) {
                    relativePath = String(relativePath.dropFirst(wsURL.path.count))
                    if relativePath.hasPrefix("/") { relativePath = String(relativePath.dropFirst()) }
                }

                // Check if it matches the glob pattern
                let range = NSRange(relativePath.startIndex..., in: relativePath)
                if regex.firstMatch(in: relativePath, range: range) != nil {
                    let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                    matches.append((path: relativePath, modDate: modDate))
                }
            }
        }

        // Sort by modification date, newest first
        matches.sort { $0.modDate > $1.modDate }

        if matches.isEmpty {
            return "No files matching '\(pattern)' found."
        }

        let maxResults = 100
        let displayed = matches.prefix(maxResults)
        var output = "Files matching '\(pattern)' (\(matches.count) found, sorted by modification date):\n"
        output += displayed.map { "  \($0.path)" }.joined(separator: "\n")
        if matches.count > maxResults {
            output += "\n  ... and \(matches.count - maxResults) more"
        }
        return output
    }

    /// Convert a glob pattern to a regex pattern.
    /// Supports: ** (any path segments), * (any filename chars), ? (single char), {a,b} (alternatives)
    private func globToRegex(_ glob: String) -> String {
        var result = "^"
        var i = glob.startIndex

        while i < glob.endIndex {
            let c = glob[i]
            switch c {
            case "*":
                let next = glob.index(after: i)
                if next < glob.endIndex && glob[next] == "*" {
                    // ** matches any path including slashes
                    result += ".*"
                    i = glob.index(after: next)
                    // Consume optional trailing slash
                    if i < glob.endIndex && glob[i] == "/" {
                        i = glob.index(after: i)
                    }
                    continue
                } else {
                    // * matches any non-slash chars
                    result += "[^/]*"
                }
            case "?":
                result += "[^/]"
            case ".": result += "\\."
            case "(": result += "\\("
            case ")": result += "\\)"
            case "[": result += "["
            case "]": result += "]"
            case "{":
                // {a,b,c} → (a|b|c)
                result += "("
                i = glob.index(after: i)
                while i < glob.endIndex && glob[i] != "}" {
                    if glob[i] == "," {
                        result += "|"
                    } else {
                        result += String(glob[i])
                    }
                    i = glob.index(after: i)
                }
                result += ")"
            case "}": break // handled above
            default:
                result += NSRegularExpression.escapedPattern(for: String(c))
            }
            i = glob.index(after: i)
        }

        result += "$"
        return result
    }

    // MARK: - Edit Error Helpers

    /// Find lines in the file that are similar to the search string, to help the LLM correct its search.
    private func findSimilarLines(in workspace: WorkspaceManager, path: String, search: String) -> String {
        guard let content = try? workspace.readFile(relativePath: path) else {
            return "Could not read file to provide context."
        }

        // readFile output has "lineNum\tcontent" format — extract just the content lines
        let fileLines = content.components(separatedBy: "\n").compactMap { line -> (Int, String)? in
            if let tabIdx = line.firstIndex(of: "\t"),
               let lineNum = Int(line[line.startIndex..<tabIdx]) {
                return (lineNum, String(line[line.index(after: tabIdx)...]))
            }
            return nil
        }

        let searchLines = search.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard let firstSearchLine = searchLines.first, firstSearchLine.count >= 5 else {
            return "Search string is too short to find similar lines. Use read_file to see the file contents."
        }

        // Find lines containing a substring of the first search line
        let searchSubstring = String(firstSearchLine.prefix(40))
        var matches: [(lineNum: Int, line: String)] = []

        for (lineNum, line) in fileLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains(searchSubstring) || (searchSubstring.count > 15 && trimmed.contains(String(searchSubstring.prefix(20)))) {
                matches.append((lineNum, trimmed))
            }
        }

        let top = matches.prefix(5)

        if top.isEmpty {
            return "No similar lines found. Try using read_file to see the current file contents."
        }

        return "Similar lines found in \(path):\n" +
            top.map { "  Line \($0.lineNum): \($0.line.prefix(120))" }.joined(separator: "\n") +
            "\nUse read_file with start_line/end_line to see the exact content around these lines."
    }

    // MARK: - File Tracking Helpers

    /// Get the modification date of a file on disk.
    private func fileModificationDate(for workspace: WorkspaceManager, relativePath: String) -> Date? {
        guard let url = try? workspace.validatePath(relativePath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        return modDate
    }

    /// Canonical key for file tracking: resolved to workspace-relative path.
    /// Normalizes leading "./", backslashes, and absolute paths for consistent keying.
    private func trackingKey(for path: String) -> String {
        // Normalize backslashes to forward slashes (Windows paths)
        var p = path.replacingOccurrences(of: "\\", with: "/")
        // Strip leading "./"
        while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
        if p.hasPrefix("/") {
            // Absolute path — try to make it relative to a workspace
            for url in workspaceURLs {
                let wsPath = url.path
                if p.hasPrefix(wsPath) {
                    p = String(p.dropFirst(wsPath.count))
                    while p.hasPrefix("/") { p = String(p.dropFirst()) }
                    break
                }
            }
        }
        return p
    }

    /// Record that a file was successfully read, capturing the timestamp and on-disk mod date.
    private func recordFileRead(path: String, workspace: WorkspaceManager) {
        let key = trackingKey(for: path)
        fileReadTimes[key] = Date()
        if let modDate = fileModificationDate(for: workspace, relativePath: path) {
            fileModDatesAtRead[key] = modDate
        }
    }

    /// Check must-read-before-edit: returns true if the file has been read.
    /// For new files (that don't exist yet), returns true — no need to read before creating.
    private func hasBeenRead(_ path: String, workspace: WorkspaceManager) -> Bool {
        let key = trackingKey(for: path)
        if fileReadTimes[key] != nil { return true }
        // New files don't need to be read first
        return !workspace.fileExists(relativePath: path)
    }

    /// Check if a file has been modified externally since it was last read.
    /// Returns the stale info if the file is stale, nil if it's fresh.
    private func checkStaleness(_ path: String, workspace: WorkspaceManager) -> (readAt: Date, modifiedAt: Date)? {
        let key = trackingKey(for: path)
        guard let readTime = fileReadTimes[key],
              let modDateAtRead = fileModDatesAtRead[key],
              let currentModDate = fileModificationDate(for: workspace, relativePath: path) else {
            return nil
        }
        // If the file's mod date has changed since we recorded it, it's stale
        if currentModDate > modDateAtRead && currentModDate > readTime {
            return (readAt: readTime, modifiedAt: currentModDate)
        }
        return nil
    }

    /// Clear all file tracking state (for conversation switches, state restore, etc.)
    private func clearFileTracking() {
        fileReadTimes.removeAll()
        fileModDatesAtRead.removeAll()
    }

    // MARK: - Sub-Agent (task tool)

    /// Run a lightweight read-only sub-agent to research a question and return findings.
    /// The sub-agent uses the same cloud model as the parent but is restricted to read-only tools.
    private func executeSubAgent(description: String, prompt: String) async throws -> String {
        guard !workspaceURLs.isEmpty else {
            throw ToolError.noWorkspace
        }
        let workspaceList = workspaceURLs.enumerated().map { (i, url) in
            "  \(i + 1). \(url.lastPathComponent)/ (\(url.path))"
        }.joined(separator: "\n")

        // Restricted system prompt for the sub-agent
        let systemPrompt = """
        You are a research sub-agent. Your ONLY task is: \(description)

        You have READ-ONLY access to the workspace(s):
        \(workspaceList)

        ## Available Tools (read-only)
        {"tool": "read_file", "path": "relative/path/to/file"}
        {"tool": "list_files", "path": ".", "recursive": "false"}
        {"tool": "search_files", "pattern": "regex", "path": ".", "file_pattern": "*.swift"}
        {"tool": "glob", "pattern": "**/*.swift"}
        {"tool": "web_search", "query": "search query"}
        {"tool": "web_fetch", "url": "https://example.com"}
        {"tool": "batch", "calls": [{"tool": "read_file", "path": "..."}, ...]}

        ## Rules
        - You CANNOT write, edit, delete, or run commands. Read-only tools only.
        - Respond with a final answer (no tool calls) once you have enough information.
        - Be concise and focused. Maximum 10 iterations.
        - Output your tool call as a JSON object on its own line.
        """

        let fullFirstPrompt = systemPrompt + "\n\n## Task\n" + prompt

        // Create a fresh cloud Bot (no UI subscriptions — purely background)
        let subBot = Bot(nil, false, nil, false, history: [], forceCloudModel: true)

        let readOnlyTools: Set<String> = ["read_file", "list_files", "search_files", "glob", "web_search", "web_fetch", "batch"]
        var currentInput = fullFirstPrompt
        var iterations = 0
        let maxIterations = 10

        while iterations < maxIterations {
            guard !Task.isCancelled else {
                return "[Task '\(description)' was cancelled]"
            }

            #if os(macOS)
            await subBot.respond(to: currentInput, with: [NSImage](), conversationID: nil)
            #else
            await subBot.respond(to: currentInput, with: [UIImage](), conversationID: nil)
            #endif

            guard !Task.isCancelled else {
                return "[Task '\(description)' was cancelled]"
            }

            let response: String = {
                let out = subBot.selectedModelClient.output
                return !out.isEmpty ? out : subBot.response
            }()

            let toolCalls = ToolCallParser.parse(from: response)
            if toolCalls.isEmpty {
                // Final answer — no more tool calls
                return "[Task: \(description)]\n\(response)\n[End Task]"
            }

            // Execute read-only tool calls (first one only — sub-agents run serially)
            var results: [String] = []
            for toolCall in toolCalls.prefix(1) {
                if !readOnlyTools.contains(toolCall.tool) {
                    results.append("[\(toolCall.tool) blocked] Sub-agents may only use read-only tools.")
                } else {
                    do {
                        let result = try await executeTool(toolCall)
                        results.append("[\(toolCall.tool) result]\n\(result)")
                    } catch {
                        results.append("[\(toolCall.tool) error]\n\(error.localizedDescription)")
                    }
                }
            }

            currentInput = results.joined(separator: "\n---\n")
            iterations += 1
        }

        // Hit iteration limit
        let partial = {
            let out = subBot.selectedModelClient.output
            return !out.isEmpty ? out : subBot.response
        }()
        return "[Task: \(description)]\nSub-agent reached \(maxIterations) iterations. Partial findings:\n\(partial)\n[End Task]"
    }

    /// Clear all session context tracking (for conversation switches)
    private func clearSessionTracking() {
        sessionFilesRead.removeAll()
        sessionFilesModified.removeAll()
        sessionCommandsRun.removeAll()
        sessionSearchQueries.removeAll()
        sessionInjectedRulePaths.removeAll()
        fileVersionStore.clear()
        currentIterationCount = 0
        currentToolName = nil
        currentToolSummary = nil
        agenticLoopStartTime = nil
        // Preserve final metrics so UI can display cost/tokens after session ends
        if sessionMetrics.totalTokens > 0 {
            lastSessionMetrics = sessionMetrics
        }
        sessionMetrics.reset()
        recentToolSignatures.removeAll()
        didDetectDoomLoop = false
        todoList.removeAll()
        agenticLoopTask?.cancel()
        agenticLoopTask = nil
        pendingInterruptMessage = nil
        // Dismiss any pending question and cancel its continuation
        if let q = pendingQuestion {
            pendingQuestion = nil
            q.continuation.resume(returning: "{\"cancelled\": true, \"reason\": \"Session ended\"}")
        }
        sessionMode = .code
    }

    /// Generate a compact signature for a tool call, used for doom loop detection.
    /// Two calls with identical signatures are considered "the same call".
    private func doomLoopSignature(for call: ToolCall) -> String {
        let sortedParams = call.parameters
            .filter { $0.key != "content" } // ignore content — write_file content differs
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value.prefix(80))" }
            .joined(separator: ",")
        return "\(call.tool)|\(sortedParams)"
    }

    // MARK: - Iteration Tracking

    /// Increment the agentic loop iteration count. Returns true if still within limits.
    func incrementIteration() -> Bool {
        currentIterationCount += 1
        sessionMetrics.toolCallCount += 1
        return currentIterationCount <= Self.maxAgenticIterations
    }

    /// Reset the iteration counter and doom loop detector (called when user sends a new message)
    func resetIterationCount() {
        currentIterationCount = 0
        recentToolSignatures.removeAll()
        didDetectDoomLoop = false
    }

    /// Whether the agentic loop has exceeded max iterations
    var isAtIterationLimit: Bool {
        currentIterationCount >= Self.maxAgenticIterations
    }

    // MARK: - Session Context

    /// Generate a context summary of what has happened in the current session.
    /// Injected into the system prompt when there's significant session history.
    func generateContextSummary() -> String {
        var parts: [String] = []

        if !sessionFilesRead.isEmpty {
            let sorted = sessionFilesRead.sorted()
            let display = sorted.count > 10 ? sorted.prefix(10) + ["... and \(sorted.count - 10) more"] : sorted.map { $0 }
            parts.append("Files read: \(display.joined(separator: ", "))")
        }

        if !sessionFilesModified.isEmpty {
            let summary = sessionFilesModified.sorted(by: { $0.key < $1.key }).map { "\($0.key) (\($0.value)x)" }
            parts.append("Files modified: \(summary.joined(separator: ", "))")
        }

        if !sessionCommandsRun.isEmpty {
            let recent = sessionCommandsRun.suffix(5).map { String($0.prefix(60)) }
            parts.append("Recent commands: \(recent.joined(separator: "; "))")
        }

        if !sessionSearchQueries.isEmpty {
            let recent = sessionSearchQueries.suffix(3)
            parts.append("Recent searches: \(recent.joined(separator: "; "))")
        }

        if fileVersionStore.totalVersionCount > 0 {
            parts.append("Undo available: \(fileVersionStore.totalVersionCount) version(s) across \(fileVersionStore.trackedPaths.count) file(s)")
        }

        if parts.isEmpty { return "" }

        return "\n\n## Session Context\n" + parts.joined(separator: "\n")
    }

    // MARK: - Tool Param Summary

    /// Generate a concise human-readable summary of a tool call's key parameter (for live UI display).
    static func toolParamSummary(_ call: ToolCall) -> String? {
        switch call.tool {
        case "read_file", "write_file", "edit_file", "list_files", "undo_edit", "diff_files", "git_diff", "git_add", "git_show":
            return call.parameters["path"].map { URL(fileURLWithPath: $0).lastPathComponent }
        case "git_commit":
            return call.parameters["message"].map { String($0.prefix(50)) }
        case "git_checkout":
            return call.parameters["ref"].map { String($0.prefix(40)) }
        case "git_stash":
            return call.parameters["action"]
        case "git_log":
            return call.parameters["limit"].map { "last \($0)" }
        case "browser_open":
            return call.parameters["url"].map { String($0.prefix(60)) }
        case "browser_eval":
            return call.parameters["js"].map { String($0.prefix(50)) }
        case "browser_console_logs":
            return call.parameters["level"]
        case "run_command":
            return call.parameters["command"].map { String($0.prefix(60)) }
        case "web_search":
            return call.parameters["query"].map { String($0.prefix(50)) }
        case "web_fetch":
            return call.parameters["url"].map { URL(string: $0)?.host ?? String($0.prefix(50)) }
        case "search_files":
            return call.parameters["pattern"].map { "pattern: \($0.prefix(40))" }
        case "glob":
            return call.parameters["pattern"]
        case "patch", "multiedit":
            if let changes = call.parameters["changes"] {
                let count = changes.components(separatedBy: "\"path\"").count - 1
                return "\(max(1, count)) file\(count == 1 ? "" : "s")"
            }
            return nil
        case "task":
            return call.parameters["description"].map { String($0.prefix(50)) }
        case "lsp":
            let op = call.parameters["operation"] ?? "?"
            let path = call.parameters["path"].map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            return "\(op): \(path)".trimmingCharacters(in: .whitespaces)
        default:
            return call.parameters.values.first.map { String($0.prefix(50)) }
        }
    }

    // MARK: - Diagnostics

    /// Run language-specific diagnostics after an edit/write. Returns diagnostics output or empty string.
    private func runDiagnostics(for path: String, workspace: WorkspaceManager) async -> String {
        guard autoDiagnostics else { return "" }

        #if os(macOS)
        // Prefer LSP diagnostics when a server is already running for this file type.
        // Use a short 10s timeout — auto-diagnostics are best-effort and must never block the loop.
        if let lsp = lspManager, let absolutePath = try? workspace.validatePath(path).path,
           lsp.hasRunningServer(for: absolutePath) {
            let diagResult = try? await withLSPTimeout(10) { try await lsp.diagnostics(path: absolutePath) }
            if let result = diagResult {
                return "\n\n[Diagnostics]\n\(result)\n[End Diagnostics]"
            }
        }
        #endif

        let ext = (path as NSString).pathExtension.lowercased()
        guard let executor = findShellExecutor() else { return "" }

        let command: String
        switch ext {
        case "swift":
            // Check if there's a Package.swift (SPM project)
            let wsPath = workspace.workspaceURL.path
            let hasPackageSwift = FileManager.default.fileExists(atPath: (wsPath as NSString).appendingPathComponent("Package.swift"))
            if hasPackageSwift {
                command = "cd \(wsPath) && swift build 2>&1 | tail -20"
            } else {
                // Try swiftc typecheck on the single file
                guard let fullPath = try? workspace.validatePath(path).path else { return "" }
                command = "swiftc -typecheck \(fullPath) 2>&1 | tail -20"
            }
        case "ts", "tsx":
            command = "cd \(workspace.workspaceURL.path) && npx tsc --noEmit 2>&1 | head -20"
        case "py":
            guard let fullPath = try? workspace.validatePath(path).path else { return "" }
            command = "python3 -m py_compile \(fullPath) 2>&1"
        case "go":
            command = "cd \(workspace.workspaceURL.path) && go vet ./... 2>&1 | head -20"
        case "rs":
            command = "cd \(workspace.workspaceURL.path) && cargo check 2>&1 | tail -20"
        default:
            return "" // No diagnostics for this file type
        }

        do {
            let result = try await executor.execute(command: command, timeout: 15, skipApproval: true)
            let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if output.isEmpty && result.exitCode == 0 {
                return "\n\n[Diagnostics: No issues found]"
            } else if !output.isEmpty {
                let truncated = String(output.prefix(2000))
                return "\n\n[Diagnostics]\n\(truncated)\n[End Diagnostics]"
            }
        } catch {
            // Silent failure — diagnostics are best-effort
            print("🛠️ [CodeSession] Diagnostics failed for \(path): \(error.localizedDescription)")
        }
        return ""
    }

    // MARK: - Code Formatter

    /// Run an in-place code formatter on a file after writing or editing.
    /// Returns a brief status string to append to the tool result, or empty if disabled/unsupported.
    private func runFormatter(for path: String, workspace: WorkspaceManager) async -> String {
        guard autoFormat else { return "" }

        let ext = (path as NSString).pathExtension.lowercased()
        guard let executor = findShellExecutor(),
              let fullPath = try? workspace.validatePath(path).path else { return "" }

        let command: String
        let formatterName: String

        switch ext {
        case "go":
            command = "gofmt -w \(fullPath) 2>&1"
            formatterName = "gofmt"
        case "rs":
            command = "rustfmt \(fullPath) 2>&1"
            formatterName = "rustfmt"
        case "py":
            // Try ruff first (fast), fall back to black
            command = "ruff format \(fullPath) 2>&1 || black \(fullPath) 2>&1"
            formatterName = "ruff/black"
        case "js", "jsx", "ts", "tsx", "css", "scss", "json", "yaml", "yml", "md":
            let wsPath = workspace.workspaceURL.path
            command = "cd \(wsPath) && npx prettier --write \(fullPath) 2>&1"
            formatterName = "prettier"
        case "swift":
            command = "swiftformat \(fullPath) 2>&1"
            formatterName = "swiftformat"
        case "rb":
            command = "rubocop --auto-correct \(fullPath) 2>&1 | tail -5"
            formatterName = "rubocop"
        case "sh", "bash":
            command = "shfmt -w \(fullPath) 2>&1"
            formatterName = "shfmt"
        default:
            return "" // No formatter for this type
        }

        do {
            let result = try await executor.execute(command: command, timeout: 15, skipApproval: true)
            if result.exitCode == 0 {
                return "\n[Formatted with \(formatterName)]"
            } else if result.exitCode == 127 {
                // Command not found — formatter not installed, skip silently
                return ""
            } else {
                let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !stderr.isEmpty {
                    return "\n[Formatter (\(formatterName)) warnings: \(String(stderr.prefix(300)))]"
                }
            }
        } catch {
            // Silent failure — formatting is best-effort
            print("🛠️ [CodeSession] Formatter failed for \(path): \(error.localizedDescription)")
        }
        return ""
    }

    // MARK: - MCP Tool Execution

    private func executeMCPTool(toolName: String, parameters: [String: String]) async throws -> String {
        let mcpManager = MCPManager.shared

        // Find which server has this tool
        guard let discovered = mcpManager.allTools.first(where: { $0.tool.name == toolName }) else {
            throw ToolError.unknownTool("mcp:\(toolName) — tool not found on any connected MCP server")
        }

        // Convert string parameters to Any for MCP call
        var args: [String: Any] = [:]
        for (key, value) in parameters where key != "tool" && key != "server" {
            // Try to parse as number or bool, otherwise keep as string
            if let intVal = Int(value) {
                args[key] = intVal
            } else if let doubleVal = Double(value) {
                args[key] = doubleVal
            } else if value == "true" {
                args[key] = true
            } else if value == "false" {
                args[key] = false
            } else {
                args[key] = value
            }
        }

        let result = try await mcpManager.callTool(
            serverID: discovered.serverID,
            toolName: toolName,
            arguments: args
        )

        // Format result content
        let textParts = result.content.compactMap { $0.textValue }
        let output = textParts.joined(separator: "\n")

        if result.isError {
            throw ToolError.mcpToolError(output)
        }

        return output.isEmpty ? "Tool completed successfully" : output
    }

    // MARK: - Web Search & Fetch

    /// Execute a web search using DuckDuckGo HTML search
    private func executeWebSearch(query: String) async throws -> String {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        guard let url = URL(string: "https://html.duckduckgo.com/html/?q=\(encoded)") else {
            throw ToolError.webError("Invalid search query")
        }

        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await webSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw ToolError.webError("Search request failed")
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw ToolError.webError("Could not decode search results")
        }

        // Parse DuckDuckGo HTML results
        return parseSearchResults(html: html)
    }

    /// Parse DuckDuckGo HTML search results into a readable format
    private func parseSearchResults(html: String) -> String {
        var results: [String] = []

        // Extract result blocks — DuckDuckGo uses <a class="result__a" for links
        // and <a class="result__snippet" for snippets
        let linkPattern = #"<a[^>]*class="result__a"[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#
        let snippetPattern = #"<a[^>]*class="result__snippet"[^>]*>(.*?)</a>"#

        guard let linkRegex = try? NSRegularExpression(pattern: linkPattern, options: .dotMatchesLineSeparators),
              let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: .dotMatchesLineSeparators) else {
            return "Could not parse search results"
        }

        let linkMatches = linkRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        let snippetMatches = snippetRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))

        for (i, linkMatch) in linkMatches.prefix(8).enumerated() {
            guard let urlRange = Range(linkMatch.range(at: 1), in: html),
                  let titleRange = Range(linkMatch.range(at: 2), in: html) else { continue }

            let url = String(html[urlRange])
            let title = String(html[titleRange]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&#x27;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"")

            var snippet = ""
            if i < snippetMatches.count {
                if let snippetRange = Range(snippetMatches[i].range(at: 1), in: html) {
                    snippet = String(html[snippetRange]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                        .replacingOccurrences(of: "&amp;", with: "&")
                        .replacingOccurrences(of: "&lt;", with: "<")
                        .replacingOccurrences(of: "&gt;", with: ">")
                        .replacingOccurrences(of: "&#x27;", with: "'")
                        .replacingOccurrences(of: "&quot;", with: "\"")
                }
            }

            results.append("\(i + 1). \(title)\n   URL: \(url)\n   \(snippet)")
        }

        if results.isEmpty {
            return "No search results found."
        }

        return "Search Results:\n\n" + results.joined(separator: "\n\n")
    }

    /// Fetch a web page and return its content as markdown or plain text
    private func executeWebFetch(urlString: String, format: String = "markdown") async throws -> String {
        // Ensure it has a scheme
        var finalURLString = urlString
        if !finalURLString.hasPrefix("http://") && !finalURLString.hasPrefix("https://") {
            finalURLString = "https://" + finalURLString
        }

        guard let url = URL(string: finalURLString) else {
            throw ToolError.webError("Invalid URL: \(urlString)")
        }

        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await webSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ToolError.webError("No HTTP response")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw ToolError.webError("HTTP \(httpResponse.statusCode)")
        }

        guard let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .ascii) else {
            throw ToolError.webError("Could not decode response")
        }

        let text: String
        if format == "text" {
            text = stripHTML(html)
        } else {
            // Default: convert HTML to Markdown
            text = htmlToMarkdown(html)
        }

        // Truncate to reasonable length for LLM context
        let maxLength = 12000
        if text.count > maxLength {
            return String(text.prefix(maxLength)) + "\n\n[Content truncated at \(maxLength) characters. Use web_search to find more specific pages.]"
        }

        return text
    }

    /// Convert HTML to Markdown preserving structure better than plain text stripping
    private func htmlToMarkdown(_ html: String) -> String {
        var text = html

        // Remove script, style, nav, footer, header blocks
        for tag in ["script", "style", "nav", "footer", "header", "aside", "noscript"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>", options: .caseInsensitive) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            }
        }

        // Convert headings
        for (h, prefix) in [("h1", "#"), ("h2", "##"), ("h3", "###"), ("h4", "####"), ("h5", "#####"), ("h6", "######")] {
            if let regex = try? NSRegularExpression(pattern: "<\(h)[^>]*>(.*?)</\(h)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\(prefix) $1\n")
            }
        }

        // Convert bold / strong
        for tag in ["strong", "b"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)[^>]*>(.*?)</\(tag)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "**$1**")
            }
        }

        // Convert italic / em
        for tag in ["em", "i"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)[^>]*>(.*?)</\(tag)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "*$1*")
            }
        }

        // Convert links: <a href="url">text</a> → [text](url)
        if let regex = try? NSRegularExpression(pattern: #"<a[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[$2]($1)")
        }

        // Convert inline code
        if let regex = try? NSRegularExpression(pattern: "<code>(.*?)</code>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "`$1`")
        }

        // Convert pre blocks to fenced code blocks
        if let regex = try? NSRegularExpression(pattern: "<pre[^>]*>(.*?)</pre>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n```\n$1\n```\n")
        }

        // Convert list items
        if let regex = try? NSRegularExpression(pattern: "<li[^>]*>(.*?)</li>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n- $1")
        }

        // Convert <p> and <br> to newlines
        text = text.replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
        if let regex = try? NSRegularExpression(pattern: "</p>|</div>|</li>|</h[1-6]>", options: .caseInsensitive) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n")
        }

        // Strip remaining HTML tags
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode HTML entities
        text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Collapse more than 2 consecutive blank lines
        if let regex = try? NSRegularExpression(pattern: "\n{3,}", options: []) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\n")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strip HTML tags and decode common entities, returning plain text
    private func stripHTML(_ html: String) -> String {
        var text = html

        // Remove script and style blocks entirely
        if let scriptRegex = try? NSRegularExpression(pattern: "<script[^>]*>[\\s\\S]*?</script>", options: .caseInsensitive) {
            text = scriptRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        if let styleRegex = try? NSRegularExpression(pattern: "<style[^>]*>[\\s\\S]*?</style>", options: .caseInsensitive) {
            text = styleRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }

        // Replace block tags with newlines
        let blockTags = ["br", "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr", "dt", "dd", "blockquote", "section", "article", "header", "footer", "nav"]
        for tag in blockTags {
            text = text.replacingOccurrences(of: "<\(tag)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
            text = text.replacingOccurrences(of: "</\(tag)>", with: "\n", options: .caseInsensitive)
        }

        // Strip remaining HTML tags
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>") {
            text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }

        // Decode common HTML entities
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: "&lt;", with: "<")
        text = text.replacingOccurrences(of: "&gt;", with: ">")
        text = text.replacingOccurrences(of: "&quot;", with: "\"")
        text = text.replacingOccurrences(of: "&#x27;", with: "'")
        text = text.replacingOccurrences(of: "&apos;", with: "'")
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&#39;", with: "'")

        // Decode numeric HTML entities
        if let numEntityRegex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let matches = numEntityRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                if let numRange = Range(match.range(at: 1), in: text),
                   let codePoint = Int(text[numRange]),
                   let scalar = UnicodeScalar(codePoint) {
                    if let fullRange = Range(match.range, in: text) {
                        text.replaceSubrange(fullRange, with: String(Character(scalar)))
                    }
                }
            }
        }

        // Collapse multiple whitespace/newlines
        if let wsRegex = try? NSRegularExpression(pattern: "[ \\t]+") {
            text = wsRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        if let nlRegex = try? NSRegularExpression(pattern: "\\n{3,}") {
            text = nlRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\n")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Search Files

    /// Search for a regex pattern across workspace files, similar to grep
    private func executeSearchFiles(pattern: String, path: String, filePattern: String?, maxResults: Int) throws -> String {
        guard let (workspace, _) = findWorkspace(for: path) else {
            throw ToolError.noWorkspace
        }

        let searchDir = try workspace.validatePath(path).path
        guard FileManager.default.fileExists(atPath: searchDir) else {
            throw ToolError.webError("Directory not found: \(path)")
        }

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            throw ToolError.webError("Invalid regex pattern: \(pattern)")
        }

        var results: [String] = []
        let fm = FileManager.default

        // Recursively find files
        guard let enumerator = fm.enumerator(atPath: searchDir) else {
            throw ToolError.webError("Could not enumerate directory: \(path)")
        }

        while let filePath = enumerator.nextObject() as? String {
            guard results.count < maxResults else { break }

            // Skip hidden files and common non-code directories
            let components = filePath.components(separatedBy: "/")
            if components.contains(where: { $0.hasPrefix(".") || ["node_modules", "build", "DerivedData", ".git", "__pycache__"].contains($0) }) {
                continue
            }

            // Apply file pattern filter if provided
            if let glob = filePattern {
                let fileName = (filePath as NSString).lastPathComponent
                let globPattern = glob.replacingOccurrences(of: ".", with: "\\.").replacingOccurrences(of: "*", with: ".*")
                if let globRegex = try? NSRegularExpression(pattern: "^\(globPattern)$"),
                   globRegex.firstMatch(in: fileName, range: NSRange(fileName.startIndex..., in: fileName)) == nil {
                    continue
                }
            }

            let fullPath = (searchDir as NSString).appendingPathComponent(filePath)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else { continue }

            // Skip binary files (check first few bytes)
            guard let data = fm.contents(atPath: fullPath),
                  data.count < 2_000_000, // Skip files > 2MB
                  let content = String(data: data, encoding: .utf8) else { continue }

            // Search line by line
            let lines = content.components(separatedBy: "\n")
            for (lineNum, line) in lines.enumerated() {
                guard results.count < maxResults else { break }
                if regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    results.append("\(filePath):\(lineNum + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        if results.isEmpty {
            return "No matches found for '\(pattern)'\(filePattern.map { " in \($0) files" } ?? "")"
        }

        var output = "Found \(results.count) match\(results.count == 1 ? "" : "es")"
        if results.count >= maxResults {
            output += " (limit reached, showing first \(maxResults))"
        }
        output += ":\n\n"
        output += results.joined(separator: "\n")
        return output
    }

    // MARK: - Diff Files

    /// Generate a unified diff between two files or between a file and provided content
    private func executeDiffFiles(path1: String, path2: String?, content: String?) throws -> String {
        guard let (workspace, _) = findWorkspace(for: path1) else {
            throw ToolError.noWorkspace
        }

        let content1 = try workspace.readFile(relativePath: path1)
        let content2: String

        if let path2 = path2 {
            guard let (workspace2, _) = findWorkspace(for: path2) else {
                throw ToolError.noWorkspace
            }
            content2 = try workspace2.readFile(relativePath: path2)
        } else if let provided = content {
            content2 = provided
        } else {
            throw ToolError.missingParameter("path2 or content")
        }

        let lines1 = content1.components(separatedBy: "\n")
        let lines2 = content2.components(separatedBy: "\n")

        // Simple line-by-line diff using LCS (longest common subsequence)
        let diff = generateUnifiedDiff(
            oldLines: lines1,
            newLines: lines2,
            oldName: path1,
            newName: path2 ?? "(provided content)",
            contextLines: 3
        )

        return diff.isEmpty ? "Files are identical" : diff
    }

    /// Execute git diff in the workspace directory
    private func executeGitDiff(ref: String?, staged: Bool, path: String?) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.diff(at: url, ref: ref, staged: staged, path: path) }
        catch { return "[git_diff failed] \(error.localizedDescription)" }
    }

    // MARK: - Git Tooling (D)
    //
    // These wrap the system `git` binary through the existing ShellExecutor so the
    // App Sandbox helper path is honored. The dispatcher above gates writes through
    // the same pendingToolCalls approval flow as run_command — read-only ops
    // (git_status, git_log, git_show) are auto-approvable; modifying ops require
    // explicit user confirmation. Implementations are deliberately thin: each one
    // builds a git invocation, runs it, and returns a paginated stdout/stderr blob.

    /// Friendly mapping of common git failure exit codes → an explanation the LLM can act on.
    private func annotateGitFailure(_ result: ShellExecutor.CommandResult, action: String) -> String {
        var note = "[\(action) failed — exit \(result.exitCode)]\n"
        if !result.stderr.isEmpty { note += result.stderr + "\n" }
        if result.stderr.contains("not a git repository") {
            note += "Hint: this directory is not a git repository. Run `git_init`-equivalent via run_command, or pick a different workspace.\n"
        }
        if result.stderr.contains("Authentication failed") || result.stderr.contains("could not read Username") {
            note += "Hint: git authentication failed. Configure credentials (e.g. SSH key or `git config credential.helper`) outside Ari.\n"
        }
        if result.stderr.contains("rejected") && result.stderr.contains("non-fast-forward") {
            note += "Hint: remote has changes you don't. Run git_pull --rebase, resolve conflicts, then git_push again.\n"
        }
        return note
    }

    /// Workspace URL used for libgit2 ops. We pick the first workspace; the AI
    /// is encouraged to be explicit if a session has multiple.
    private func gitWorkspaceURL() throws -> URL {
        guard let url = workspaceURLs.first else { throw ToolError.noWorkspace }
        return url
    }

    private func executeGitStatus() async throws -> String {
        let url = try gitWorkspaceURL()
        do {
            return try GitService.shared.status(at: url)
        } catch {
            return "[git_status failed] \(error.localizedDescription)"
        }
    }

    private func executeGitLog(limit: String?, path: String?, ref: String?) async throws -> String {
        let url = try gitWorkspaceURL()
        let n = Int(limit ?? "20") ?? 20
        do { return try GitService.shared.log(at: url, limit: n, path: path, ref: ref) }
        catch { return "[git_log failed] \(error.localizedDescription)" }
    }

    private func executeGitShow(ref: String, path: String?) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.show(at: url, ref: ref, path: path) }
        catch { return "[git_show failed] \(error.localizedDescription)" }
    }

    private func executeGitAdd(path: String) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.add(at: url, path: path) }
        catch { return "[git_add failed] \(error.localizedDescription)" }
    }

    private func executeGitCommit(message: String, addAll: Bool, amend: Bool) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.commit(at: url, message: message, addAll: addAll, amend: amend) }
        catch { return "[git_commit failed] \(error.localizedDescription)" }
    }

    private func executeGitCheckout(ref: String, createBranch: Bool) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.checkout(at: url, ref: ref, createBranch: createBranch) }
        catch { return "[git_checkout failed] \(error.localizedDescription)" }
    }

    private func executeGitStash(action: String, message: String?) async throws -> String {
        let url = try gitWorkspaceURL()
        do { return try GitService.shared.stash(at: url, action: action, message: message) }
        catch { return "[git_stash failed] \(error.localizedDescription)" }
    }

    private func executeGitPush(remote: String?, branch: String?, setUpstream: Bool, force: Bool) async throws -> String {
        let url = try gitWorkspaceURL()
        do {
            return try await GitService.shared.push(at: url, remoteName: remote, branch: branch, force: force)
        } catch {
            return "[git_push failed] \(error.localizedDescription)"
        }
    }

    private func executeGitPull(remote: String?, branch: String?, rebase: Bool) async throws -> String {
        let url = try gitWorkspaceURL()
        do {
            return try await GitService.shared.pull(at: url, remoteName: remote, branch: branch, rebase: rebase)
        } catch {
            return "[git_pull failed] \(error.localizedDescription)"
        }
    }

    // MARK: - Sandboxed Browser Tooling (E)
    //
    // Tools that drive the in-app loopback-only browser. All URL navigation
    // goes through SandboxedBrowserManager which rejects anything that isn't
    // 127.0.0.1, ::1, or localhost. The AI cannot use these to reach the
    // open internet.

    private func executeBrowserOpen(url: String) async throws -> String {
        var requested = url.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. file:// URLs are blocked by WKWebView's loopback policy.
        //    If the file:// path is INSIDE a workspace, convert it to a
        //    relative path so the auto-start-server branch can serve it.
        if requested.lowercased().hasPrefix("file://"),
           let fileURL = URL(string: requested) {
            let filePath = fileURL.path
            for ws in workspaceURLs {
                let wsPath = ws.path
                if filePath == wsPath || filePath.hasPrefix(wsPath + "/") {
                    let rel = filePath == wsPath
                        ? ""
                        : String(filePath.dropFirst(wsPath.count + 1))
                    requested = "/" + rel
                    break
                }
            }
        }

        // 2. Bare workspace-relative paths (e.g. "index.html", "/index.html",
        //    "src/index.html"). Anything without a scheme is treated as a
        //    workspace path and routed through the loopback server.
        let lowered = requested.lowercased()
        let hasScheme = lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
        let needsServer = !hasScheme

        // 3. Auto-start the loopback server when we have a workspace and it
        //    isn't already running. NWListener.start is async (the state
        //    update handler fires .ready later), so we MUST wait for the
        //    listener to actually bind before constructing the URL —
        //    otherwise the very first browser_open after auto-start fails
        //    while the listener is still spinning up.
        let port: UInt16? = await {
            let server = await MainActor.run { LocalHTTPServer.shared }
            if await MainActor.run(body: { server.isRunning }) {
                return await MainActor.run { server.boundPort }
            }
            guard let first = self.workspaceURLs.first else { return nil }
            return await server.startAndWaitForReady(port: 0, servingRoot: first)
        }()
        if needsServer {
            guard let port = port else {
                return "[browser_open] could not start the loopback server. Add a workspace first (drop a folder onto the chat or use the Code Session sheet), then retry."
            }
            let path = requested.hasPrefix("/") ? requested : "/" + requested
            requested = "http://127.0.0.1:\(port)\(path)"
        }

        let trimmed = requested
        let ok = await MainActor.run { SandboxedBrowserManager.shared.load(trimmed) }
        if !ok {
            return "[browser_open] rejected: \(trimmed). Allowed: loopback (http://127.0.0.1, http://localhost, http://[::1]) and the trusted-CDN allow-list (jsdelivr, unpkg, cdnjs, esm.sh, tailwind, jquery, googleapis, etc.)."
        }
        // Announce to any chat UI listening that the agent has navigated the
        // sandboxed browser — ChatView auto-reveals the Browser sidebar panel
        // on this so the user can see what the bot is looking at without
        // having to manually toggle it on. UserInfo carries the loaded URL.
        await MainActor.run {
            NotificationCenter.default.post(
                name: .ariAgentOpenedBrowser,
                object: nil,
                userInfo: ["url": trimmed]
            )
        }
        // Wait until WebKit actually finishes loading the page before
        // returning. Otherwise the very next tool call (often
        // browser_screenshot) fires against a half-rendered page and the
        // model ends up describing visuals that aren't actually there.
        // `waitForPageLoad` is @MainActor + async; awaiting it directly
        // hops to the main actor for the property reads.
        await SandboxedBrowserManager.shared.waitForPageLoad()
        let title = await MainActor.run { SandboxedBrowserManager.shared.pageTitle }
        return "Loaded \(trimmed)" + (title.isEmpty ? "" : " — title: \(title)")
    }

    private func executeBrowserScreenshot() async throws -> String {
        // Defensive: if a navigation is still mid-flight (common when the
        // AI fires browser_open immediately followed by browser_screenshot),
        // wait until WebKit finishes loading first. Otherwise the snapshot
        // captures a blank or half-rendered page and the model invents
        // content for it.
        await SandboxedBrowserManager.shared.waitForPageLoad()

        // Bound takeSnapshot — WKWebView can silently never call its
        // completion handler if the webview isn't hosted in a window yet
        // (e.g. user invoked browser_screenshot before opening the Code
        // Session sheet). Wrap with a 5s timeout so the agentic loop
        // surfaces a clear failure instead of hanging forever on
        // "Running code session...".
        let base64: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { await SandboxedBrowserManager.shared.screenshotPNGBase64() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let base64 = base64 else {
            return "[browser_screenshot] failed: WebView could not produce a snapshot. Open the Code Session sidebar (which hosts the browser) before calling browser_screenshot, OR call browser_open first to load a page."
        }
        guard let pngData = Data(base64Encoded: base64) else {
            return "[browser_screenshot] failed: produced base64 was not valid PNG data"
        }

        // Save the PNG to GeneratedImages and inject it as an assistant
        // Message attachment so the screenshot persists in the conversation
        // transcript instead of bloating the tool-result text with a
        // multi-megabyte data URL.
        let (filename, pageURL): (String?, String) = await MainActor.run {
            let url = SandboxedBrowserManager.shared.currentURL
            let isPrivate = self.activeConversationID.flatMap { convID in
                ChatModel.shared.privateConversations.first(where: { $0.id == convID })
            } != nil
            do {
                let name = try ImageEncryptionHelper.shared.saveGeneratedImage(
                    data: pngData,
                    isPrivate: isPrivate,
                    userPrompt: "browser_screenshot of \(url.isEmpty ? "(no URL)" : url)",
                    modelName: "Ari Sandboxed Browser"
                )
                return (name, url)
            } catch {
                print("⚠️ browser_screenshot: failed to persist PNG: \(error)")
                return (nil, url)
            }
        }

        if let filename = filename {
            await MainActor.run {
                guard let convID = self.activeConversationID,
                      var conv = ChatModel.shared.conversations.first(where: { $0.id == convID })
                        ?? ChatModel.shared.privateConversations.first(where: { $0.id == convID })
                else { return }
                var msg = Message(
                    content: "🖼 Screenshot of \(pageURL.isEmpty ? "the sandboxed browser" : pageURL)",
                    isCurrentUser: false
                )
                msg.imageFilename = filename
                conv.messages.append(msg)
                ChatModel.shared.update(conv)
                if ChatModel.shared.current?.id == conv.id {
                    ChatModel.shared.current = conv
                }
            }
            let kb = max(1, pngData.count / 1024)
            return "[screenshot saved: \(filename) (~\(kb) KB) — already attached to the conversation. Do not re-include the image data in your reply; the user can see it inline.]"
        }

        // Save failed — fall back to inline data URL so the AI still has
        // SOMETHING visual to reason about. Downstream renderers (the
        // DataURLImageProvider) will display it.
        return "![browser_screenshot](data:image/png;base64,\(base64))"
    }

    private func executeBrowserGetPageText() async throws -> String {
        let text = await SandboxedBrowserManager.shared.pageText()
        if text.isEmpty {
            return "[browser_get_page_text] empty — no page loaded or document.body has no text yet"
        }
        // Cap at 20k chars so the LLM context isn't blown out by a huge page.
        if text.count > 20_000 {
            return String(text.prefix(20_000)) + "\n\n[truncated at 20000 chars]"
        }
        return text
    }

    private func executeBrowserEval(js: String) async throws -> String {
        let result = await SandboxedBrowserManager.shared.eval(js)
        return result.isEmpty ? "(no return value)" : result
    }

    private func executeBrowserConsoleLogs(level: String?, clear: Bool) -> String {
        let mgr = SandboxedBrowserManager.shared
        let entries: [SandboxedBrowserManager.ConsoleEntry]
        if let lvl = level, !lvl.isEmpty {
            entries = mgr.consoleLog.filter { $0.level == lvl }
        } else {
            entries = mgr.consoleLog
        }
        let body = entries.suffix(100).map { "[\($0.level)] \($0.text)" }.joined(separator: "\n")
        if clear { mgr.clearConsole() }
        return body.isEmpty ? "(no console messages)" : body
    }

    private func executeBrowserResize(width: Double?, height: Double?, reset: Bool) -> String {
        if reset || (width == nil && height == nil) {
            SandboxedBrowserManager.shared.setRequestedSize(width: nil, height: nil)
            return "Reset browser size to user-controlled (drag handle)."
        }
        SandboxedBrowserManager.shared.setRequestedSize(width: width, height: height)
        let s = SandboxedBrowserManager.shared.requestedSize ?? .zero
        return "Resized browser to \(Int(s.width)) × \(Int(s.height))."
    }

    private func executeBrowserZoom(scale: Double) async throws -> String {
        let mgr = SandboxedBrowserManager.shared
        let result = await mgr.setZoom(scale)
        return "Zoom: \(String(format: "%.0f%%", mgr.zoom * 100)) (\(result))"
    }

    private func executeBrowserClick(selector: String) async throws -> String {
        let r = await SandboxedBrowserManager.shared.click(selector: selector)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "CLICKED": return "Clicked \(selector)"
        case "NOT_FOUND": return "[browser_click] No element matched selector: \(selector)"
        default: return "[browser_click] \(r)"
        }
    }

    private func executeBrowserType(selector: String, text: String, submit: Bool) async throws -> String {
        let r = await SandboxedBrowserManager.shared.type(selector: selector, text: text, submit: submit)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "TYPED": return submit ? "Typed into \(selector) and submitted form" : "Typed into \(selector)"
        case "NOT_FOUND": return "[browser_type] No element matched selector: \(selector)"
        default: return "[browser_type] \(r)"
        }
    }

    /// Generate a unified diff output between two arrays of lines
    private func generateUnifiedDiff(oldLines: [String], newLines: [String], oldName: String, newName: String, contextLines: Int) -> String {
        // Compute LCS table
        let m = oldLines.count
        let n = newLines.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)

        for i in 1...max(m, 1) {
            for j in 1...max(n, 1) {
                if i <= m && j <= n && oldLines[i - 1] == newLines[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1] + 1
                } else {
                    dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }

        // Backtrack to find operations
        enum DiffOp { case equal(String), delete(String), insert(String) }
        var ops: [DiffOp] = []
        var i = m, j = n
        while i > 0 || j > 0 {
            if i > 0 && j > 0 && oldLines[i - 1] == newLines[j - 1] {
                ops.append(.equal(oldLines[i - 1]))
                i -= 1; j -= 1
            } else if j > 0 && (i == 0 || dp[i][j - 1] >= dp[i - 1][j]) {
                ops.append(.insert(newLines[j - 1]))
                j -= 1
            } else if i > 0 {
                ops.append(.delete(oldLines[i - 1]))
                i -= 1
            }
        }
        ops.reverse()

        // Format as unified diff with context
        var output = "--- \(oldName)\n+++ \(newName)\n"
        var hunks: [(start: Int, lines: [String])] = []
        var currentHunk: [String] = []
        var hunkStart = 0
        var inChange = false
        var lastChangeEnd = -1

        for (idx, op) in ops.enumerated() {
            switch op {
            case .equal(let line):
                let distToLastChange = idx - lastChangeEnd
                if inChange && distToLastChange <= contextLines * 2 {
                    currentHunk.append(" \(line)")
                } else if inChange {
                    // End current hunk
                    for trailing in max(0, lastChangeEnd + 1)...min(idx - 1, lastChangeEnd + contextLines) {
                        if trailing < ops.count, case .equal(let l) = ops[trailing] {
                            currentHunk.append(" \(l)")
                        }
                    }
                    hunks.append((start: hunkStart, lines: currentHunk))
                    currentHunk = []
                    inChange = false
                }
            case .delete(let line):
                if !inChange {
                    inChange = true
                    hunkStart = max(0, idx - contextLines)
                    // Add leading context
                    for ctx in hunkStart..<idx {
                        if case .equal(let l) = ops[ctx] {
                            currentHunk.append(" \(l)")
                        }
                    }
                }
                currentHunk.append("-\(line)")
                lastChangeEnd = idx
            case .insert(let line):
                if !inChange {
                    inChange = true
                    hunkStart = max(0, idx - contextLines)
                    for ctx in hunkStart..<idx {
                        if case .equal(let l) = ops[ctx] {
                            currentHunk.append(" \(l)")
                        }
                    }
                }
                currentHunk.append("+\(line)")
                lastChangeEnd = idx
            }
        }

        if inChange && !currentHunk.isEmpty {
            hunks.append((start: hunkStart, lines: currentHunk))
        }

        if hunks.isEmpty { return "" }

        for hunk in hunks {
            let deletes = hunk.lines.filter { $0.hasPrefix("-") }.count
            let inserts = hunk.lines.filter { $0.hasPrefix("+") }.count
            let context = hunk.lines.filter { $0.hasPrefix(" ") }.count
            output += "@@ -\(hunk.start + 1),\(deletes + context) +\(hunk.start + 1),\(inserts + context) @@\n"
            output += hunk.lines.joined(separator: "\n") + "\n"
        }

        let totalDeletes = ops.filter { if case .delete = $0 { return true }; return false }.count
        let totalInserts = ops.filter { if case .insert = $0 { return true }; return false }.count
        output += "\n\(totalDeletes) deletion\(totalDeletes == 1 ? "" : "s"), \(totalInserts) insertion\(totalInserts == 1 ? "" : "s")"

        return output
    }

    // MARK: - Computed Properties

    var hasPendingApprovals: Bool {
        pendingToolCalls.contains { $0.status == .pending }
    }

    var hasApprovedCalls: Bool {
        pendingToolCalls.contains { $0.status == .approved }
    }

    /// Convenience: first workspace URL (for backward compatibility)
    var workspaceURL: URL? {
        workspaceURLs.first
    }

    func clearHistory() {
        executedResults.removeAll()
        pendingToolCalls.removeAll()
    }
}

// MARK: - Errors

enum ToolError: LocalizedError {
    case missingParameter(String)
    case unknownTool(String, suggestion: String? = nil)
    case noShellExecutor
    case noWorkspace
    case webError(String)
    case mcpToolError(String)
    case clobberProtection(path: String, existingLines: Int, newLines: Int)
    case editSearchFailed(path: String, searchPreview: String, hint: String)
    case mustReadBeforeEdit(path: String)
    case staleFileContent(path: String, readAt: String, modifiedAt: String)
    case noOpWrite(path: String)
    case ambiguousEdit(path: String, occurrences: Int, searchPreview: String)
    case noVersionHistory(path: String)
    case bannedCommand(command: String, reason: String)
    case general(String)

    var errorDescription: String? {
        switch self {
        case .missingParameter(let params):
            return "Missing required parameter(s): \(params)"
        case .unknownTool(let tool, let suggestion):
            let availableTools = "read_file, write_file, edit_file, list_files, run_command, web_search, web_fetch, search_files, diff_files, git_diff, git_status, git_log, git_show, git_add, git_commit, git_checkout, git_stash, git_push, git_pull, browser_open, browser_screenshot, browser_get_page_text, browser_eval, browser_console_logs, browser_resize, browser_zoom, browser_click, browser_type, undo_edit, patch, multiedit, glob, todoread, todowrite"
            if let suggestion = suggestion {
                return "Unknown tool '\(tool)'. Did you mean '\(suggestion)'? Available tools: \(availableTools)"
            }
            return "Unknown tool '\(tool)'. Available tools: \(availableTools)"
        case .noShellExecutor:
            return "Shell executor not available"
        case .noWorkspace:
            return "No workspace available — select a workspace folder first"
        case .webError(let msg):
            return "Web error: \(msg)"
        case .mcpToolError(let msg):
            return "MCP tool error: \(msg)"
        case .clobberProtection(let path, let existingLines, let newLines):
            return "Refusing to write \(path): new content (\(newLines) lines) is significantly shorter than the existing file (\(existingLines) lines). This would likely destroy existing code. Use edit_file for targeted changes instead of rewriting the entire file."
        case .editSearchFailed(let path, let searchPreview, let hint):
            return "Search string not found in '\(path)'. Your search text '\(searchPreview)...' does not match the file content exactly (even after whitespace normalization).\n\(hint)"
        case .mustReadBeforeEdit(let path):
            return "You must read '\(path)' with read_file before editing or writing to it. This ensures you have the current file contents and can provide accurate search strings."
        case .staleFileContent(let path, let readAt, let modifiedAt):
            return "File '\(path)' has been modified externally since you last read it (read at: \(readAt), modified at: \(modifiedAt)). Please re-read the file with read_file to get the current contents before editing."
        case .noOpWrite(let path):
            return "Write to '\(path)' skipped: the new content is identical to the existing file contents. No changes were needed."
        case .ambiguousEdit(let path, let occurrences, let searchPreview):
            return "Edit rejected for '\(path)': the search string '\(searchPreview)...' matches \(occurrences) locations in the file. Provide a more specific (longer or more unique) search string that matches exactly one location, or include surrounding context lines to disambiguate."
        case .noVersionHistory(let path):
            return "No version history available for '\(path)'. Undo is only available for files that were previously edited or written during this session."
        case .bannedCommand(let command, let reason):
            return "Command blocked: '\(command)' — \(reason)"
        case .general(let message):
            return message
        }
    }
}

// MARK: - UserDefaults Extension

private extension UserDefaults {
    func contains(key: String) -> Bool {
        object(forKey: key) != nil
    }
}

// MARK: - Notifications (iOS workspace picker bridge)

extension Notification.Name {
    /// Posted by CodeSessionManager when iOS code needs the view layer to
    /// present a UIDocumentPicker (UIKit pickers can't be presented from a
    /// non-View context). The iOS CodeSessionView observes this.
    static let ariRequestWorkspacePickerIOS = Notification.Name("AriRequestWorkspacePickerIOS")

    /// Posted when the agentic loop calls browser_open. ChatView listens
    /// to auto-reveal the Browser panel of the code-session sidebar so the
    /// user can see what the bot just navigated to.
    /// userInfo: ["url": String]
    static let ariAgentOpenedBrowser = Notification.Name("AriAgentOpenedBrowser")
}
