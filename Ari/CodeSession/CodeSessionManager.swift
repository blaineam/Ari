//
//  CodeSessionManager.swift
//  Ari
//
//  Manages agentic code editing sessions — workspace, tool execution, approval flow
//  (macOS: full tools + shell; iOS: native tools only — files, git, browser, no shell).
//  Each conversation can have its own workspace(s) and code session state.
//  Supports multiple workspaces per conversation, subagents, worktrees, and MCP.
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
    @Published var isActive = false {
        didSet {
            guard isActive, !oldValue else { return }
            // A session is what makes the browser_* tools reachable, and
            // browser_screenshot needs the web view to be in a window. Give it
            // one now rather than hoping the user opens the browser sheet first.
            SandboxedBrowserManager.shared.ensureHosted()
        }
    }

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
        get {
            // Prefer live UI settings when available
            let fromStore = UserDefaults.standard.object(forKey: "CodeSession_MaxAgenticIterations") as? Int
            return fromStore ?? 50
        }
        set {
            let clamped = min(500, max(10, newValue))
            UserDefaults.standard.set(clamped, forKey: "CodeSession_MaxAgenticIterations")
        }
    }

    /// Once per user turn: if the model answers without tools, we re-prompt once to force tool use.
    var didToolNudgeThisUserTurn: Bool = false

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
        q.continuation.resume(returning: Self.answersJSON(questions: q.questions.map { String($0.text.prefix(80)) }, answers: answers))
    }

    /// `{"<question>": "<answer>", ...}` with every string JSON-escaped (a typed answer or
    /// a question quoting plan.md can no longer forge quotes or keys). Order is preserved.
    nonisolated static func answersJSON(questions: [String], answers: [String]) -> String {
        func lit(_ s: String) -> String {
            guard let d = try? JSONSerialization.data(withJSONObject: [s], options: []),
                  let t = String(data: d, encoding: .utf8) else { return "\"\"" }
            return String(t.dropFirst().dropLast())   // strip the [ ] of the wrapper array
        }
        let pairs = questions.enumerated().map { (i, q) in
            "\(lit(q)): \(lit(answers.indices.contains(i) ? answers[i] : ""))"
        }
        return "{" + pairs.joined(separator: ", ") + "}"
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

    /// Whether the shell helper script is installed (for Extended mode only)
    @Published var isShellHelperInstalled: Bool = ShellExecutor.isHelperInstalled

    /// On-device sandbox mode (Local Sandbox by default — no helper/infrastructure).
    var sandboxMode: CodeSessionSandboxMode {
        get { CodeSessionSandboxPolicy.mode }
        set { CodeSessionSandboxPolicy.mode = newValue }
    }

    // MARK: - Shell Helper Setup

    /// Install the shell helper script (Application Scripts / NSUserUnixTask).
    /// Presents an NSOpenPanel — user must select the pre-filled Application Scripts folder.
    func setupShellHelper() async {
        let wasUpgrade = ShellExecutor.helperNeedsUpgrade
        do {
            try await ShellExecutor.installHelper()
            // Re-read from disk — only true when the current helper version is present.
            isShellHelperInstalled = ShellExecutor.isHelperInstalled
            if isShellHelperInstalled {
                // The helper is installed but the mode is NOT switched to Extended: that is the unconfined path, and
                // only the person picks it in the sandbox selector (round 20).
                let path = ShellExecutor.helperScriptURL?.path ?? "(unknown path)"
                workspaceFeedback = WorkspaceFeedback(
                    message: wasUpgrade
                        ? "Shell Helper updated. Path: \(path). Try Terminal: echo hello"
                        : "Shell Helper installed. Path: \(path). Try Terminal: echo hello",
                    isError: false
                )
            } else {
                let expected = ShellExecutor.applicationScriptsDirectory?.path
                    ?? "~/Library/Application Scripts/\(Bundle.main.bundleIdentifier ?? "com.blaineam.Ari")"
                workspaceFeedback = WorkspaceFeedback(
                    message: "Helper not detected. In the picker, select exactly: \(expected) — then click Open. Do not pick your project folder.",
                    isError: true
                )
            }
        } catch is CancellationError {
            workspaceFeedback = WorkspaceFeedback(
                message: "Shell setup cancelled. To try again: Code Session settings → Local Sandbox → Setup Shell Helper now.",
                isError: true
            )
        } catch {
            workspaceFeedback = WorkspaceFeedback(
                message: "Shell setup failed: \(error.localizedDescription). Open Code Session settings for step-by-step instructions.",
                isError: true
            )
        }
    }

    /// Refresh helper install flag (e.g. after returning to the settings sheet).
    func refreshShellHelperStatus() {
        isShellHelperInstalled = ShellExecutor.isHelperInstalled
    }

    // MARK: - Private

    /// One WorkspaceManager per workspace URL
    private var workspaceManagers: [URL: WorkspaceManager] = [:]

    /// Stack of isolated worktree roots (implement subagents). Top = active override.
    /// Using a stack allows nested isolation if ever needed; concurrent implement
    /// must still be serialized because tools always see the top of the stack.
    private var isolationStack: [URL] = []
    /// Managers for worktree roots (not listed as user workspaces).
    private var isolatedWorkspaceManagers: [URL: WorkspaceManager] = [:]

    /// Active isolation root (top of stack), if any.
    var isolatedWorkspaceOverride: URL? { isolationStack.last }

    /// When > 0, tools run inside a subagent (research or implement).
    private(set) var subagentDepth: Int = 0
    /// Allowlist for the current subagent depth (nil = parent / unrestricted built-ins).
    ///
    /// Several subagents can run at once (a TaskGroup), so this is NOT one shared variable that each run saves and restores
    /// (round 9: a read-only explore agent could end up running with an implement agent's wider list, or an agent could be
    /// left unrestricted when two runs ended out of order). A call made inside a run's task tree sees exactly that run's list
    /// (a task-local); a call made without that context while any run is active sees the INTERSECTION of every active list.
    var subagentToolAllowlist: Set<String>? {
        if let own = Self.taskSubagentAllowlist { return own }
        guard let first = activeSubagentAllowlists.values.first else { return nil }
        return activeSubagentAllowlists.values.dropFirst().reduce(first) { $0.intersection($1) }
    }
    @TaskLocal static var taskSubagentAllowlist: Set<String>?
    private var activeSubagentAllowlists: [UUID: Set<String>] = [:]
    /// Native API tool definitions for the active subagent Bot turn (Grok/OpenAI).
    var subagentNativeToolsOverride: [[String: Any]]?
    /// Compact system prompt used while a subagent Bot is responding.
    var subagentSystemPromptOverride: String?

    /// Where a subagent started by one conversation's tool call may send its text (round 18).
    /// Rounds 7 to 17 kept this as two variables on the manager that each turn overwrote, so a
    /// private or on-device conversation's subagent could read the provider a cloud conversation had just written (two runs share one manager: the user's
    /// own run and a dispatched one). It is now a task-local set around the tool execution of ONE conversation's turn (`executeApprovedToolCalls` in
    /// ChatView), so a subagent sees only the route of the call tree it was started from. `provider` is nil when that conversation must not cause any
    /// other model call to a cloud provider (its own model is on-device, or it is private); with no route at all (a tool run by the on-device model,
    /// a test) the subagent does not start.
    struct SubagentRoute: Sendable, Equatable {
        let provider: ModelProvider?
        let model: String?
        init(provider: ModelProvider?, model: String) {
            self.provider = provider
            self.model = model.isEmpty ? nil : model
        }
    }
    @TaskLocal static var subagentRoute: SubagentRoute?
    /// The route of the current call tree, readable from any isolation (the manager is main-actor isolated, so reading `subagentRoute` itself is not).
    nonisolated static var currentSubagentRoute: SubagentRoute? { $subagentRoute.get() }

    /// The provider an extra model call made on behalf of a conversation (a subagent, a context summary) may use: the one the conversation itself uses,
    /// and only when that is a hosted or self-hosted model server. nil for an on-device model (local, Apple Intelligence, image tools), for a private
    /// conversation, and when the conversation runs on its local model.
    nonisolated static func derivedCallProvider(lastUsed: ModelProvider, usesSelectedModel: Bool, selectedCloud: ModelProvider, isPrivate: Bool) -> ModelProvider? {
        guard !isPrivate else { return nil }
        let candidate: ModelProvider
        switch lastUsed {
        case .local, .appleIntelligence, .drawThings, .comfyUI, .localAI:
            guard usesSelectedModel else { return nil }
            candidate = selectedCloud
        default:
            candidate = lastUsed
        }
        switch candidate {
        case .local, .appleIntelligence, .drawThings, .comfyUI, .localAI: return nil
        default: return candidate
        }
    }

    /// Round 20: what a person is told in the conversation when a sub-agent or a model-written summary is refused because the conversation is private
    /// or on-device. Fail-closed by design; the text says why and what happens instead.
    enum LocalOnlyNotice: String { case subagents, summary }
    nonisolated static func localOnlyNoticeText(_ kind: LocalOnlyNotice, isPrivate: Bool) -> String {
        let why = isPrivate
            ? "This is a private conversation, and Ari never sends the contents of a private conversation to a cloud model."
            : "This conversation runs on an on-device model, and Ari does not send its contents to a cloud model behind your back."
        switch kind {
        case .subagents:
            return "ℹ️ Sub-agents are off here. \(why) A sub-agent is a separate model call that would carry your files and commands to a cloud provider, so Ari did the work directly with its own tools instead. Use a normal (non-private) conversation with a cloud model if you want sub-agents."
        case .summary:
            return "ℹ️ Long history was shortened on this device without a model summary. \(why) The older turns were replaced by your original request and the files touched, built locally, so some detail from earlier in the session may be missing. Use a normal conversation with a cloud model for model-written summaries."
        }
    }
    private var postedLocalOnlyNotices: Set<String> = []
    /// Append the notice to the active conversation once per kind. Never throws, never calls a model.
    func postLocalOnlyNotice(_ kind: LocalOnlyNotice, conversationID: UUID? = nil) async {
        guard let convID = conversationID ?? activeConversationID else { return }
        let key = convID.uuidString + kind.rawValue
        guard !postedLocalOnlyNotices.contains(key) else { return }
        let isPrivate = ChatModel.shared.privateConversations.contains(where: { $0.id == convID })
        guard var conv = ChatModel.shared.conversations.first(where: { $0.id == convID }) ?? ChatModel.shared.privateConversations.first(where: { $0.id == convID }) else { return }
        postedLocalOnlyNotices.insert(key)
        conv.messages.append(Message(content: Self.localOnlyNoticeText(kind, isPrivate: isPrivate), isCurrentUser: false))
        ChatModel.shared.update(conv)
        if ChatModel.shared.current?.id == conv.id { ChatModel.shared.current = conv; ChatModel.shared.objectWillChange.send() }
    }

    /// What replaces the older turns when they may not be summarised by a model (round 17): the original request and the paths the session touched,
    /// built on this device. Nothing is sent anywhere.
    nonisolated static func deterministicCompactionSummary(dropped: [Chat]) -> String {
        let first = dropped.first(where: { $0.role == .user })?.content ?? ""
        var paths: [String] = []
        var seen = Set<String>()
        for chat in dropped {
            for token in chat.content.split(whereSeparator: { $0.isWhitespace || "\"'`(),;:[]{}<>".contains($0) }) where token.count <= 200 && token.contains("/") {
                let t = String(token)
                guard t.range(of: "^[A-Za-z0-9_./~+@%-]+$", options: .regularExpression) != nil, seen.insert(t).inserted else { continue }
                paths.append(t)
                if paths.count >= 60 { break }
            }
            if paths.count >= 60 { break }
        }
        var out = "Earlier turns of this code session (\(dropped.count) entries) were dropped to fit the context window and were not summarised by a model, because this conversation is on-device or private.\n"
        out += "Original request: \(String(first.prefix(2000)))\n"
        if !paths.isEmpty { out += "Paths seen in earlier tool output: \(paths.joined(separator: ", "))\n" }
        return out
    }

    /// Enter a subagent tool policy context for the duration of `body`.
    func withSubagentContext<T>(
        allowlist: Set<String>,
        systemPrompt: String?,
        nativeTools: [[String: Any]]?,
        _ body: () async throws -> T
    ) async throws -> T {
        subagentDepth += 1
        let token = UUID()
        activeSubagentAllowlists[token] = allowlist
        let prevPrompt = subagentSystemPromptOverride
        let prevTools = subagentNativeToolsOverride
        subagentSystemPromptOverride = systemPrompt
        subagentNativeToolsOverride = nativeTools
        defer {
            subagentDepth = max(0, subagentDepth - 1)
            activeSubagentAllowlists[token] = nil
            subagentSystemPromptOverride = prevPrompt
            subagentNativeToolsOverride = prevTools
        }
        return try await Self.$taskSubagentAllowlist.withValue(allowlist) { try await body() }
    }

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
    let fileVersionStore = FileVersionStore()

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
    lazy var webSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: PublicWebRedirectGuard(), delegateQueue: nil)
    }()

    private let autoApproveReadsKey = "CodeSession_AutoApproveReads"
    private let autoApproveWorkspaceEditsKey = "CodeSession_AutoApproveWorkspaceEdits"
    private let autoApproveReadCommandsKey = "CodeSession_AutoApproveReadCommands"
    private let autoModeKey = "CodeSession_AutoMode"
    private let autoDiagnosticsKey = "CodeSession_AutoDiagnostics"
    private let autoFormatKey = "CodeSession_AutoFormat"
    private let envProtectionKey = "CodeSession_EnvProtection"

    /// Whether to protect credential files (.env, .pem, .key, etc.) from being read by the LLM
    var envProtection: Bool {
        get { UserDefaults.standard.object(forKey: envProtectionKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: envProtectionKey) }
    }

    /// Claude-style auto-approve mode. Smart/Full run the safety verifier; Off uses granular toggles.
    var autoMode: CodeSessionAutoMode {
        get {
            let raw = UserDefaults.standard.string(forKey: autoModeKey) ?? CodeSessionAutoMode.off.rawValue
            return CodeSessionAutoMode(rawValue: raw) ?? .off
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: autoModeKey) }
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

    /// Safety-verifier context built from the live session.
    private var safetyContext: ToolSafetyContext {
        ToolSafetyContext(
            isPathConfined: { [weak self] path in
                self?.isPathStrictlyConfinedToAnyWorkspace(path) ?? false
            },
            isSafeReadOnlyCommand: { [weak self] cmd in
                self?.findShellExecutor()?.isSafeReadOnlyCommand(cmd) ?? false
            },
            isWhitelistedBinary: { [weak self] binary in
                guard let self else { return false }
                #if os(macOS)
                return self.shellExecutors.values.contains { $0.whitelistedCommands.contains(binary) }
                    || ShellExecutor.defaultWhitelist.contains(binary)
                #else
                return false
                #endif
            },
            isDangerousBinary: { [weak self] binary in
                guard let self else { return true }
                #if os(macOS)
                return self.shellExecutors.values.contains { $0.dangerousCommands.contains(binary) }
                    || ShellExecutor.defaultDangerousCommands.contains(binary)
                #else
                return true
                #endif
            },
            envProtection: envProtection,
            openWebBrowsingEnabled: SandboxedBrowserManager.shared.openWebBrowsingEnabled,
            shellConfined: CodeSessionSandboxPolicy.shellIsConfined,
            workspaceRoots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) },
            gitStateUntrusted: GitIntegrity.untrustedReason(roots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) }),
            gitTrustUntrusted: WorkspaceTrust.untrustedReason(roots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) })
        )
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

        // Pricing in $/1M tokens (input, output). Checked against each
        // provider's pricing page 2026-10-22.
        static func estimateCost(prompt: Int, completion: Int, provider: String, model: String) -> Double {
            let m = model.lowercased()
            let (inputRate, outputRate): (Double, Double) = {
                switch provider {
                case "Anthropic":
                    if m.contains("fable") || m.contains("mythos") { return (10.0, 50.0) }
                    // Opus 5.5 is $4/$20; Opus 5 and the 4.5–4.8 line are $5/$25
                    if m.contains("opus-5-5") { return (4.0, 20.0) }
                    if m.contains("opus-5")   { return (5.0, 25.0) }
                    if m.contains("opus-4-8") || m.contains("opus-4-7") || m.contains("opus-4-6") || m.contains("opus-4-5") { return (5.0, 25.0) }
                    if m.contains("opus-4")   { return (15.0, 75.0) }
                    // Sonnet 5 / 5.5 are $2/$10, not the $3/$15 the 4.x line charged.
                    if m.contains("sonnet-5") { return (2.0, 10.0) }
                    if m.contains("sonnet-4") { return (3.0, 15.0) }
                    // Haiku 5.5 is $0.10/$0.50 up to 100K input ($0.50/$2.50 above)
                    if m.contains("haiku-5")  { return (0.10, 0.50) }
                    if m.contains("haiku-4")  { return (1.0, 5.0) }
                    if m.contains("opus")     { return (15.0, 75.0) }
                    if m.contains("sonnet")   { return (3.0, 15.0) }
                    if m.contains("haiku")    { return (1.0, 5.0) }
                    return (3.0, 15.0) // safe default

                case "OpenAI":
                    // GPT-6 family
                    if m.contains("gpt-6-astra") { return (10.0, 50.0) }
                    if m.contains("gpt-6.1-sol") || m.contains("gpt-6-sol") { return (2.0, 10.0) }
                    if m.contains("gpt-6-luna")  { return (0.10, 0.50) }
                    if m.contains("gpt-6")       { return (2.0, 10.0) }
                    // GPT-5 family
                    if m.contains("gpt-5.6-cyber") { return (12.5, 75.0) }
                    if m.contains("gpt-5.6-terra") { return (2.0, 12.0) }
                    if m.contains("gpt-5.6-luna") { return (0.20, 1.20) }
                    if m.contains("gpt-5.6-sol")  { return (4.0, 20.0) }
                    if m.contains("gpt-5.6")     { return (4.0, 20.0) }
                    if m.contains("gpt-5.5-pro") { return (30.0, 180.0) }
                    if m.contains("gpt-5.5")     { return (5.0, 30.0) }
                    if m.contains("gpt-5.4-pro") { return (30.0, 180.0) }
                    if m.contains("gpt-5.4-mini") { return (0.75, 4.50) }
                    if m.contains("gpt-5.4-nano") { return (0.20, 1.25) }
                    if m.contains("gpt-5.4")     { return (2.5, 15.0) }
                    if m.contains("gpt-5.2-pro") { return (21.0, 168.0) }
                    if m.contains("gpt-5.2")     { return (1.75, 14.0) }
                    if m.contains("gpt-5.1")     { return (1.25, 10.0) }
                    if m.contains("gpt-5-mini") || m.contains("gpt-5mini") { return (0.25, 2.0) }
                    if m.contains("gpt-5-nano")  { return (0.05, 0.40) }
                    if m.contains("gpt-5")    { return (1.25, 10.0) }
                    return (2.0, 10.0)

                case "Grok":
                    // Grok 4.5/4.6/4.7: $2/$6 per 1M (long-context tier is higher; estimate uses base)
                    if m.contains("grok-4.7") || m.contains("grok-4.6") || m.contains("grok-4.5") { return (2.0, 6.0) }
                    if m.contains("grok-4.20") { return (1.25, 2.50) }
                    if m.contains("grok-build") { return (1.0, 2.0) }
                    if m.contains("grok-4.3")  { return (1.25, 2.50) }
                    return (2.0, 6.0)

                case "Gemini":
                    // Gemini 4 Argon is $2/$10 introductory, $4/$20 from 2026-12-01
                    if m.contains("gemini-4") { return (2.0, 10.0) }
                    if m.contains("3.1-pro")  { return (2.0, 12.0) }
                    if m.contains("2.5-pro")  { return (1.25, 10.0) }
                    if m.contains("3.5-flash-lite") { return (0.30, 2.50) }
                    if m.contains("flash-lite") { return (0.25, 1.50) }
                    if m.contains("3-flash-preview") { return (0.50, 3.0) }
                    // 3.5–3.8 Flash are $0.75/$3.75 through 2026-12-31, $1.50/$7.50 after
                    if m.contains("flash")    { return (0.75, 3.75) }
                    if m.contains("pro")      { return (2.0, 12.0) }
                    return (0.75, 3.75) // safe default (flash tier)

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

        // Round 17: everything the dispatched run set up goes with it. The sender's device id (left behind it made every later conversation switch
        // return early, so tool calls ran in the old project's folder, and posted every later local approval to that device), its pending approval,
        // the security-scoped browsable roots it opened, and any language server started in its workspace.
        remoteDispatchSourceDeviceID = nil
        pendingRemoteApprovalID = nil
        for root in activeBrowsableRoots { root.stopAccessingSecurityScopedResource() }
        activeBrowsableRoots.removeAll()
        #if os(macOS)
        if let lsp = lspManager {
            Task { await lsp.shutdownAll() }
            lspManager = nil
        }
        #endif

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

    /// A peer-supplied workspace path, made canonical: absolute, no NUL, `..` removed and
    /// symlinks resolved, then refused when it is a protected location (checked on both the
    /// lexical and the resolved form). Every comparison with a browsable root or bookmark
    /// uses this URL, never the raw string, so `<root>/../.ssh` and a symlink inside a
    /// root cannot reach outside what the user granted.
    nonisolated static func resolvedPeerWorkspaceURL(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let lexical = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = lexical.resolvingSymlinksInPath().standardizedFileURL
        guard !isProtectedHandoffLocation(lexical), !isProtectedHandoffLocation(resolved) else { return nil }
        return resolved
    }

    /// True when `path` is `root` or lies inside it, compared by whole path components
    /// (`/a/bc` is not inside `/a/b`) after both are canonicalised.
    nonisolated static func path(_ path: String, isInside root: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let r = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
        if r == "/" { return true }
        return p == r || p.hasPrefix(r + "/")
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
        for rawPath in paths {
            // A dispatched prompt is written by another device: same canonicalisation and
            // protected-folder refusal as the folder link and addRemoteWorkspace.
            guard let url = Self.resolvedPeerWorkspaceURL(rawPath) else {
                print("🛠️ [CodeSession] Refused remote workspace path (not absolute or in a protected location): \(rawPath)")
                continue
            }
            let path = url.path

            // Try to find a browsable root that covers this path and start its security scope
            var hasAccess = false
            for root in browsableRoots {
                if Self.path(path, isInside: root.path) {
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
                           !isStale, bookmarkURL.standardizedFileURL.resolvingSymlinksInPath().path == path {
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
    func addRemoteWorkspace(path rawPath: String) {
        // A remote device names this path. A browsable root of ~ would otherwise
        // let it open ~/.ssh, LaunchAgents or a keychain folder as a workspace,
        // which the local folder-handoff link already refuses; `..` and symlinks are
        // resolved first so neither the protected check nor the root check is dodged.
        guard let url = Self.resolvedPeerWorkspaceURL(rawPath) else {
            print("🛠️ [CodeSession] Refused remote workspace in a protected location: \(rawPath)")
            return
        }
        let path = url.path

        // Skip if already active
        if workspaceURLs.contains(where: { $0.path == url.path }) {
            print("🛠️ [CodeSession] Workspace already active: \(path)")
            return
        }

        var hasAccess = false

        // Try browsable roots
        let browsableRoots = AriHelpersRegistry.shared.loadBrowsableRoots()
        for root in browsableRoots {
            if Self.path(path, isInside: root.path) {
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
                       !isStale, bookmarkURL.standardizedFileURL.resolvingSymlinksInPath().path == path {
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
        // The whole path, not a prefix: sibling folders (~/Projects/a, ~/Projects/b)
        // share their first base64 characters and used to overwrite each other's bookmark.
        let urlHash = url.path.data(using: .utf8)?.base64EncodedString() ?? "unknown"
        return "CodeSession_Bookmark_\(conversationID.uuidString)_\(urlHash)"
    }

    /// Key written by builds that truncated the path hash to 20 characters. Still read as a
    /// fallback so existing sessions restore; only trusted when it resolves to the same folder.
    private func truncatedBookmarkKey(for conversationID: UUID, url: URL) -> String {
        let urlHash = url.path.data(using: .utf8)?.base64EncodedString().prefix(20) ?? "unknown"
        return "CodeSession_Bookmark_\(conversationID.uuidString)_\(urlHash)"
    }

    private func bookmarkData(for conversationID: UUID, url: URL) -> Data? {
        if let data = UserDefaults.standard.data(forKey: bookmarkKey(for: conversationID, url: url)) { return data }
        if let data = UserDefaults.standard.data(forKey: truncatedBookmarkKey(for: conversationID, url: url)) {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: data, options: _ariBookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &stale),
               resolved.standardizedFileURL.path == url.standardizedFileURL.path {
                return data
            }
        }
        return UserDefaults.standard.data(forKey: legacyBookmarkKey(for: conversationID))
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
            let bookmark = bookmarkData(for: conv.id, url: url)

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

    // MARK: - Folder Handoff

    /// Why a folder another app handed over cannot become a workspace. Each
    /// case carries the text shown to the user, so the URL route, the App
    /// Intent and the tests all say the same thing.
    enum FolderHandoffError: Error, LocalizedError, Equatable {
        case notAFileURL
        case notFound(String)
        case notADirectory(String)
        /// The path and the system's reason (errno text), which is what tells a
        /// permission denial from a volume that answers I/O errors.
        case notReadable(String, String)
        /// A system, home-root or credential folder. `ari://code-session` can be
        /// opened by any web page or app, so it may not point a session (whose
        /// agent reads and writes files) at places no project lives.
        case protectedLocation(String)
        /// Code Session is part of Miller Suite (or the Ari unlock).
        case requiresSuite

        var errorDescription: String? {
            switch self {
            case .requiresSuite:
                return String(localized: "Code Session is included with Miller Suite or the Ari unlock. Open Settings, then Miller Suite, to see the options.")
            case .protectedLocation(let path):
                return "\(path) is a system or credentials folder and cannot be opened from a link. Choose it from Code Session's folder picker instead."
            case .notAFileURL:
                return "Only a folder on this Mac or device can be a Code Session workspace."
            case .notFound(let path):
                return "There is no folder at \(path). If it is on the Enter Space volume, make sure the volume is mounted."
            case .notADirectory(let path):
                return "\(path) is a file, not a folder."
            case .notReadable(let path, let reason):
                return "Ari cannot read \(path) (\(reason)). If it is on an external or Enter Space volume, allow Ari under System Settings › Privacy & Security › Files and Folders, then try again."
            }
        }
    }

    /// Folders a link must never open as a workspace: the filesystem roots, the
    /// home folder itself, and anything inside the places keys and keychains
    /// live. A project inside the home folder is fine.
    nonisolated static func isProtectedHandoffLocation(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        // A sandboxed Mac build reports its CONTAINER as the home folder, so the
        // real one (what a bookmark or the shell helper actually reaches) is
        // protected as well; without this `~/.ssh` was only guarded on paper.
        var homes = [URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path]
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let real = URL(fileURLWithPath: String(cString: dir)).resolvingSymlinksInPath().path
            if !homes.contains(real) { homes.append(real) }
        }
        return homes.contains { isProtected(path: path, home: $0) }
    }

    private nonisolated static func isProtected(path: String, home: String) -> Bool {
        let exact: Set<String> = ["/", "/Users", "/Volumes", "/System", "/Library", "/Applications", "/private",
                                  "/etc", "/usr", "/bin", "/sbin", "/var", "/opt", "/tmp", home, home + "/Library",
                                  home + "/.config", home + "/Library/Application Support", home + "/Library/Mobile Documents"]
        if exact.contains(path) { return true }
        let guarded = ["/System", "/etc", "/private/etc", "/usr", "/bin", "/sbin",
                       home + "/.ssh", home + "/.gnupg", home + "/.aws", home + "/.config/gcloud",
                       home + "/.kube", home + "/.docker", home + "/Library/Keychains", home + "/.config/gh",
                       home + "/.config/git", home + "/Library/Messages", home + "/Library/Mail", home + "/Library/Safari",
                       home + "/Library/Cookies", home + "/Library/Group Containers", home + "/Library/Containers",
                       home + "/Library/Application Support/com.apple.TCC",
                       // Persistence: a session pointed here can drop a plist that runs at login.
                       home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons",
                       home + "/Library/Preferences", "/Library/Keychains",
                       home + "/.cargo", home + "/.azure", home + "/.config/rclone", home + "/.claude", home + "/.codex",
                       home + "/.config/op", home + "/.oci", home + "/.terraform.d", home + "/.config/Ari",
                       // Whole trees, not only their roots: every other app's data (browser
                       // profiles with cookies and saved logins, chat and mail stores) lives under
                       // Application Support, and any tool config or token store under ~/.config
                       // and ~/.local; a link or remote device must not open one as a workspace.
                       home + "/Library/Application Support", home + "/.config", home + "/.local",
                       home + "/.npm", home + "/.password-store", home + "/.zsh_sessions", home + "/.1password",
                       home + "/.gem", home + "/.m2", home + "/.gradle", "/Users/Shared"]
        return guarded.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Checks that a handed-over URL names a folder Ari can read. Pure: no
    /// conversation is touched, so it can be exercised on temp directories.
    nonisolated static func validateHandoffFolder(_ url: URL) -> Result<URL, FolderHandoffError> {
        guard url.isFileURL, !url.path.isEmpty else { return .failure(.notAFileURL) }
        let folder = url.standardizedFileURL
        if isProtectedHandoffLocation(folder) { return .failure(.protectedLocation(folder.path)) }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory) else {
            return .failure(.notFound(folder.path))
        }
        guard isDirectory.boolValue else { return .failure(.notADirectory(folder.path)) }
        // An actual listing is what the session will do first, so a mount that
        // answers EIO, or a privacy policy that denies this app the volume,
        // fails here with the system's reason rather than on the first tool
        // call. `isReadableFile` alone answers from permission bits, which say
        // yes to both.
        do {
            _ = try fm.contentsOfDirectory(atPath: folder.path)
        } catch {
            let reason = (error as NSError).userInfo[NSUnderlyingErrorKey].flatMap { ($0 as? NSError)?.localizedDescription }
                ?? error.localizedDescription
            return .failure(.notReadable(folder.path, reason))
        }
        guard fm.isReadableFile(atPath: folder.path) else {
            return .failure(.notReadable(folder.path, "permission denied"))
        }
        return .success(folder)
    }

    /// Opens `url` as the workspace of a NEW Code Session: a fresh conversation
    /// (a new one, or the current one while it is still empty — `ChatModel.add`
    /// decides) named after the folder, selected, with the folder added the same
    /// way the picker adds one (bookmark stored, access started, state saved). An
    /// unreadable folder is reported through `workspaceFeedback` and no
    /// conversation is created.
    ///
    /// The entry point for `ari://code-session?folder=…` and the "Open Folder
    /// in Code Session" intent — the way Enter Space hands a folder over.
    @discardableResult
    func openFolder(_ url: URL, chatModel: ChatModel) -> Result<UUID, FolderHandoffError> {
        guard AriSuite.shared.isPro else {
            workspaceFeedback = WorkspaceFeedback(message: FolderHandoffError.requiresSuite.errorDescription ?? "", isError: true)
            return .failure(.requiresSuite)
        }
        let folder: URL
        switch Self.validateHandoffFolder(url) {
        case .success(let checked):
            folder = checked
        case .failure(let error):
            print("📂 Folder handoff refused: \(error.errorDescription ?? "\(error)")")
            workspaceFeedback = WorkspaceFeedback(message: error.errorDescription ?? "Could not open the folder.", isError: true)
            return .failure(error)
        }

        var conversation = Conversation()
        conversation.title = folder.lastPathComponent
        chatModel.add(conversation)
        // `add` may select an existing empty conversation instead of inserting
        // this one; whichever it chose is the session's home now.
        var created = chatModel.current ?? conversation
        if created.title != folder.lastPathComponent {
            created.title = folder.lastPathComponent
            chatModel.update(created)
        }

        addWorkspace(folder, for: created.id, chatModel: chatModel)
        workspaceFeedback = WorkspaceFeedback(message: "Code Session opened in \(folder.lastPathComponent)", isError: false)
        return .success(created.id)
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
        guard AriSuite.shared.isPro else {
            workspaceFeedback = WorkspaceFeedback(message: FolderHandoffError.requiresSuite.errorDescription ?? "", isError: true)
            return
        }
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

        // If no workspaces left, deactivate (before saving, so the stored flag matches)
        if workspaceURLs.isEmpty {
            isActive = false
        }

        if let convID = activeConversationID {
            UserDefaults.standard.removeObject(forKey: bookmarkKey(for: convID, url: url))
            saveStateToConversation(convID, chatModel: chatModel)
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
        pruneAriWorktreesIfConfigured()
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
        // Subagent worktree isolation — all paths resolve relative to the worktree root.
        if let override = isolationStack.last {
            if let manager = isolatedWorkspaceManagers[override] ?? workspaceManagers[override] {
                return (manager, override)
            }
        }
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

    /// Primary git workspace (first root). Used by parent git tools and implement subagents.
    func primaryGitWorkspaceURL() throws -> URL {
        guard let url = workspaceURLs.first else { throw ToolError.noWorkspace }
        return url
    }

    /// Execute a tool on behalf of a subagent (same pipeline as the parent).
    func executeToolForAgent(_ call: ToolCall) async throws -> String {
        try await executeTool(call)
    }

    /// Run work with file/git tools bound to an isolated worktree directory.
    /// Re-starts security-scoped access on parent workspaces so iOS bookmarks stay live.
    func withIsolatedWorkspace<T>(_ url: URL, _ body: () async throws -> T) async throws -> T {
        // Keep parent security scopes warm (iOS Files provider) while touching children.
        for manager in workspaceManagers.values {
            _ = manager.startAccessing()
        }
        if isolatedWorkspaceManagers[url] == nil {
            // Prefer inheriting parent bookmark when worktree is under a known root
            var bookmark: Data?
            for (root, data) in workspaceBookmarks {
                let rootPath = root.resolvingSymlinksInPath().path
                if url.path.hasPrefix(rootPath) {
                    bookmark = data
                    break
                }
            }
            let manager = WorkspaceManager(url: url, bookmark: bookmark)
            _ = manager.startAccessing()
            // Also startAccessing on the parent folder URL directly
            _ = url.startAccessingSecurityScopedResource()
            isolatedWorkspaceManagers[url] = manager
        } else {
            _ = isolatedWorkspaceManagers[url]?.startAccessing()
        }
        isolationStack.append(url)
        defer {
            if isolationStack.last == url {
                isolationStack.removeLast()
            } else {
                isolationStack.removeAll { $0 == url }
            }
        }
        return try await body()
    }

    /// Find the ShellExecutor for a given workspace URL, or the first available one
    #if os(macOS)
    /// Run a command through the live Terminal console (agent or user). Streams output.
    @discardableResult
    func executeShellStreaming(
        command: String,
        executor: ShellExecutor,
        timeout: TimeInterval,
        skipApproval: Bool,
        source: String
    ) async throws -> ShellExecutor.CommandResult {
        // Agent commands run confined (seatbelt in Local Sandbox mode); what the user types is theirs.
        let confined = source != "user"
        let cwd = executor.currentWorkingDirectory.path
        await MainActor.run {
            TerminalConsole.shared.beginCommand(command, cwd: cwd, executor: executor)
        }
        do {
            let result = try await executor.execute(
                command: command,
                timeout: timeout,
                skipApproval: skipApproval,
                confined: confined,
                onOutput: { chunk, isStderr in
                    Task { @MainActor in
                        TerminalConsole.shared.appendStream(chunk, isStderr: isStderr)
                    }
                }
            )
            await MainActor.run {
                TerminalConsole.shared.finishCommand(exitCode: result.exitCode, duration: result.duration)
            }
            return result
        } catch {
            await MainActor.run {
                TerminalConsole.shared.appendSystem("error: \(error.localizedDescription)")
                TerminalConsole.shared.finishCommand(exitCode: -1, duration: 0)
            }
            throw error
        }
    }

    /// User-typed command from the Terminal sidebar. Hard-blocks only; user is driving.
    func runUserTerminalCommand(_ command: String) async {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let executor = findShellExecutor() else {
            TerminalConsole.shared.appendSystem("No workspace shell available — activate a Code Session workspace first.")
            return
        }
        if TerminalConsole.shared.isRunning {
            TerminalConsole.shared.appendSystem("A command is already running — stop it first.")
            return
        }
        // Hard-block only; interactive terminal is user-initiated.
        if let reason = ShellExecutor.isHardBlocked(trimmed) {
            TerminalConsole.shared.appendSystem("[BLOCKED] \(reason)")
            return
        }
        // Still reject catastrophic escapes, but allow /dev/null etc. via ShellExecutor.
        if let escape = ShellExecutor.detectWorkspaceEscape(command: trimmed, workspace: executor.currentWorkingDirectory.path) {
            TerminalConsole.shared.appendSystem("[BLOCKED] \(escape)")
            return
        }
        // Prefer working helper (outside App Sandbox) — old v1 installs are upgraded in place
        await ShellExecutor.tryUpgradeHelperInPlace()
        if !ShellExecutor.isHelperInstalled {
            TerminalConsole.shared.appendSystem(
                "[tip] Shell Helper not installed — App Sandbox may break many CLIs. Open Code Session settings → Setup Shell Access."
            )
        }
        TerminalConsole.shared.rememberUserCommand(trimmed)
        let modeNote = ShellExecutor.isHelperInstalled
            ? "[shell: helper outside App Sandbox]"
            : "[shell: App Sandbox process — install Shell Helper if commands fail]"
        TerminalConsole.shared.appendSystem(modeNote)
        do {
            _ = try await executeShellStreaming(
                command: trimmed,
                executor: executor,
                timeout: 600,
                skipApproval: true,
                source: "user"
            )
        } catch {
            TerminalConsole.shared.appendSystem(error.localizedDescription)
        }
    }

    func cancelRunningShellCommand() {
        if let executor = findShellExecutor() {
            executor.cancelCurrentCommand()
        }
        TerminalConsole.shared.cancelRunning()
    }
    #endif

    /// Restore a file to a historical before-state from the session timeline (UI / undo).
    /// Writes the snapshot and records a new timeline entry for the restore itself.
    @discardableResult
    func restoreFileVersion(_ version: FileVersion) async -> Bool {
        let path = version.path
        guard let (workspace, _) = findWorkspace(for: path) else { return false }
        do {
            let current: String
            if let full = try? workspace.validatePath(path).path,
               let c = try? String(contentsOfFile: full, encoding: .utf8) {
                current = c
            } else {
                current = ""
            }
            let vid = fileVersionStore.recordBeforeState(
                path: path,
                content: current,
                operation: "restore",
                toolCallID: UUID()
            )
            try workspace.writeFile(relativePath: path, content: version.beforeContent)
            fileVersionStore.recordAfterState(path: path, content: version.beforeContent, versionID: vid)
            recordFileRead(path: path, workspace: workspace)
            sessionFilesModified[path, default: 0] += 1
            return true
        } catch {
            return false
        }
    }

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
    /// Reads a rules file (AGENTS.md, CLAUDE.md) that a cloned repository controls. It is
    /// pasted into the system prompt every turn, so it must be a small regular file that
    /// really lives inside `root`: a git-tracked symlink `AGENTS.md -> ~/.aws/credentials`
    /// (or to a device or FIFO) is skipped, not followed, and the read is capped.
    nonisolated static func readRulesFile(_ url: URL, within root: URL, maxBytes: Int = 64 * 1024) -> String? {
        let fm = FileManager.default
        // attributesOfItem uses lstat: a symlink reports .typeSymbolicLink, not its target.
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= maxBytes else { return nil }
        // A symlinked parent (`.claude -> /elsewhere`) leads out of the root too.
        let realFile = url.resolvingSymlinksInPath().standardizedFileURL.path
        let realRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard realFile == realRoot || realFile.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") else { return nil }
        if ToolSafetyVerifier.isSensitiveCredentialPath(realFile) { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes) else { return nil }
        return String(data: data, encoding: .utf8)
    }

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
            if let content = Self.readRulesFile(path, within: homeDir), !content.isEmpty {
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
                if let content = Self.readRulesFile(path, within: wsURL), !content.isEmpty {
                    rules.append((source: "Project (\(wsURL.lastPathComponent)/\(name))", content: content.trimmingCharacters(in: .whitespacesAndNewlines)))
                    found = true
                    break
                }
            }
            // If not in root, check .claude/ subdirectory
            if !found {
                for name in fileNames {
                    let path = wsURL.appendingPathComponent(".claude").appendingPathComponent(name)
                    if let content = Self.readRulesFile(path, within: wsURL), !content.isEmpty {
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

    /// - Parameter preferNativeTools: When true (Grok/OpenAI code sessions), tool
    ///   schemas are sent via the API `tools` parameter. The prompt skips the huge
    ///   JSON catalog and instructs the model to use native function calling.
    func getSystemPromptAddition(preferNativeTools: Bool = false) -> String {
        guard isActive, !workspaceURLs.isEmpty else { return "" }

        let workspaceList = workspaceURLs.enumerated().map { (i, url) in
            "  \(i + 1). \(url.lastPathComponent)/ (\(url.path))"
        }.joined(separator: "\n")

        let projectRules = loadProjectRules()

        if preferNativeTools {
            return nativeToolsSystemPrompt(
                workspaceList: workspaceList,
                projectRules: projectRules
            )
        }

        // Wrap the entire tool-definitions block in stable begin/end markers
        // so any device that resumes a synced conversation can strip it back
        // out of the persisted history before feeding the local model. The
        // markers are inert plain text — the model ignores them.
        return """

        \(LLM.codeSessionToolsBeginMarker)
        \(mobileCodeSessionBanner())
        You are an AI coding assistant with access to the user's workspace(s):
        \(workspaceList)\(projectRules)

        ## Tool Usage Format

        IMPORTANT: To use a tool, you MUST output a JSON object containing a "tool" field. Example:

        {"tool": "read_file", "path": "src/main.swift"}

        The JSON must be valid and self-contained on its own lines. Each tool call should have the "tool" field first, followed by the tool's parameters. Do NOT wrap tool calls in markdown backticks or code fences.

        CRITICAL: You must ACTUALLY output the JSON tool call — do not just describe what you would do or say "I'll use read_file". You must emit the raw JSON object on its own line. After you emit a tool call, STOP and wait for the result before continuing.

        You MAY emit multiple tool calls in one response when they are independent read-only operations (read_file, list_files, search_files, glob, web_search, web_fetch, git_status, etc.). For writes/edits, prefer one mutating tool per response so the user can approve safely.

        ### Provider-Specific Notes

        Ari primarily parses tool calls from your plain text JSON output. Prefer the JSON format below. If your API also exposes native function calling and Ari has registered tools, native calls are accepted too — but do not invent provider-specific XML wrappers.

        ### Worked Example

        User: "What files are in the project root?"

        Your response (verbatim — note the JSON sits on its own line as plain text, no markdown):

        I'll list the files in the workspace root.
        {"tool": "list_files", "path": "."}

        — STOP HERE after your tool call(s). The next turn will give you the result(s).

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
        \(runCommandToolCatalogSection())\(terminalToolCatalogSection())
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
        Navigate the in-app browser to a URL.

        Allowed targets:
          1. A workspace-relative path: "index.html", "/about.html", "src/page.html".
             The local loopback server is auto-started against the first
             workspace if it isn't running, and the path is served from disk.
             This is the EASIEST way to preview a workspace artifact — DO NOT
             pass file:// URLs (WKWebView rejects them).
          2. Loopback URLs: http://127.0.0.1:PORT, http://localhost:PORT, http://[::1]:PORT.
          3. Trusted-CDN URLs from the allow-list (jsdelivr, unpkg, cdnjs,
             esm.sh, cdn.tailwindcss.com, code.jquery.com, googleapis, etc.).
          4. Public HTTPS websites — only when the user has enabled **Open Web**
             in the Browser panel. Private/LAN hosts (192.168.x, 10.x, etc.) are
             always blocked. Prefer https://. Mutating tools (browser_click,
             browser_type, browser_eval) still require approval under Smart Auto.

        {"tool": "browser_open", "url": "index.html"}                       // preferred — auto-serves from workspace
        {"tool": "browser_open", "url": "/about.html"}                      // same
        {"tool": "browser_open", "url": "http://127.0.0.1:8000"}            // explicit loopback
        {"tool": "browser_open", "url": "http://localhost:3000/about"}      // dev server already running
        {"tool": "browser_open", "url": "https://cdn.jsdelivr.net/npm/react@18"}  // CDN allowed
        {"tool": "browser_open", "url": "https://example.com/docs"}         // Open Web (if enabled)
        - `url` (required): workspace path, loopback URL, trusted CDN, or public HTTPS when Open Web is on.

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

        ### browser_info
        Current page URL, title, readyState, scroll position, canGoBack/canGoForward. Auto-approved.
        {"tool": "browser_info"}

        ### browser_scroll
        Scroll the page. Auto-approved.
        {"tool": "browser_scroll", "direction": "down"}
        {"tool": "browser_scroll", "direction": "up", "amount": "800"}
        {"tool": "browser_scroll", "direction": "top"}
        {"tool": "browser_scroll", "direction": "bottom"}
        {"tool": "browser_scroll", "direction": "#main h2"}   // scroll selector into view
        - `direction` (required): up|down|top|bottom or a CSS selector
        - `amount` (optional): pixels for up/down (default 600)

        ### browser_wait
        Wait for a selector, visible text, or load to finish. Auto-approved.
        {"tool": "browser_wait", "selector": "main h1"}
        {"tool": "browser_wait", "text": "Sign in"}
        {"tool": "browser_wait", "timeout": "12"}
        - `selector` / `text` (optional): wait conditions (at least one recommended)
        - `timeout` (optional): seconds, default 8, max 30

        ### browser_back / browser_forward
        History navigation. Auto-approved.
        {"tool": "browser_back"}
        {"tool": "browser_forward"}

        ### browser_select
        Choose a `<select>` option by value or visible label. REQUIRES APPROVAL.
        {"tool": "browser_select", "selector": "select#country", "value": "us"}
        {"tool": "browser_select", "ref": "ref_7", "label": "United States"}

        ### browser_read_page
        YAML-style accessibility tree of the current page. Interactive elements
        carry a stable `[ref_N]` tag you can pass as `ref` to browser_click,
        browser_type, browser_select, browser_form_input, browser_hover and
        browser_scroll_to — no CSS selector needed. Refs stay valid until the
        page is replaced (navigation/reload). Prefer this over
        browser_get_page_text when you need to ACT on the page; it is the
        cheapest way to find buttons, links and fields. Auto-approved.
        {"tool": "browser_read_page"}
        {"tool": "browser_read_page", "filter": "interactive"}
        {"tool": "browser_read_page", "filter": "all", "max_chars": "20000"}
        - `filter` (optional): "all" (default — headings, text, landmarks, controls, indented by nesting) or "interactive" (flat list of clickable/typable elements only)
        - `max_chars` (optional): output cap, default 50000
        Example output line: `- button "Sign in" [ref_12]` / `- textbox "Email" [ref_4] value="" required`

        ### browser_find
        Case-insensitive search over the accessibility tree (role, name, text,
        href, value). Returns up to 20 matching elements with refs (refs are
        assigned to matches even when they are not interactive, so you can
        browser_scroll_to / browser_hover them). Auto-approved.
        {"tool": "browser_find", "query": "sign in"}
        {"tool": "browser_find", "query": "add to cart"}
        - `query` (required): substring to look for

        ### browser_hover
        Move the pointer over an element (fires pointer/mouse over, enter, move)
        to reveal hover menus, tooltips, and :hover-driven UI. Auto-approved.
        {"tool": "browser_hover", "ref": "ref_5"}
        {"tool": "browser_hover", "selector": "nav .menu-item"}
        - `ref` or `selector` (one required)

        ### browser_form_input
        Set a form control's value directly and fire input/change — works for
        `<input>`, `<textarea>`, `<select>` (by option value or label; JSON array
        or comma list for multi-select), checkbox/radio (`"true"`/`"false"`) and
        contenteditable. Use this to fill fields in one shot; use browser_type
        when the page needs real keystroke events. REQUIRES APPROVAL.
        {"tool": "browser_form_input", "ref": "ref_4", "value": "jane@example.com"}
        {"tool": "browser_form_input", "ref": "ref_9", "value": "true"}            // checkbox on
        {"tool": "browser_form_input", "selector": "select#plan", "value": "pro"}
        - `ref` or `selector` (one required)
        - `value` (required): the value to set (string; "true"/"false" for checkboxes)

        ### browser_key
        Press keys or chords on the focused element: `Enter`, `Tab`, `Escape`,
        `Backspace`, `ArrowDown`, `cmd+a`, `ctrl+Enter`, `shift+Tab`, single
        characters. Space-separate several to press them in sequence. Browser
        default actions are emulated when the page does not handle the key
        (Enter submits a form / activates a button, Tab moves focus, Backspace
        deletes, printable keys insert text, cmd/ctrl+a selects all). Click or
        browser_type into a field first so it has focus. REQUIRES APPROVAL.
        {"tool": "browser_key", "keys": "Enter"}
        {"tool": "browser_key", "keys": "cmd+a Backspace"}
        {"tool": "browser_key", "keys": "ArrowDown", "repeat": "3"}
        - `keys` (required): space-separated key names / chords
        - `repeat` (optional): press the whole sequence N times (1–100)

        ### browser_scroll_to
        Scroll an element into the middle of the viewport by ref or selector. Auto-approved.
        {"tool": "browser_scroll_to", "ref": "ref_31"}
        {"tool": "browser_scroll_to", "selector": "#pricing"}

        ### browser_network_log
        List the page's recent network activity: fetch/XHR calls (captured by an
        injected wrapper, with response bodies for textual content types) plus
        document/frame loads. Use it to see what API calls a page made, their
        status codes and timings. Auto-approved.
        {"tool": "browser_network_log"}
        {"tool": "browser_network_log", "urlPattern": "/api/", "limit": "20"}
        {"tool": "browser_network_log", "clear": "true"}
        - `urlPattern` (optional): substring filter on the URL
        - `limit` (optional): max entries, newest last (default 50, max 200)
        - `clear` (optional): "true" to wipe the buffer after listing

        ### browser_network_body
        Fetch the captured response body of one entry from browser_network_log by id
        (text/JSON/XML/JS only; capped at 64 KB). Auto-approved.
        {"tool": "browser_network_body", "id": "n3_lx8k2a"}
        - `id` (required): entry id from browser_network_log

        ### browser_tabs
        Manage browser tabs so you can keep, say, a dev server and a docs page
        open at once. `create` and `select` make that tab the target of every
        other browser_* tool. Auto-approved (a `url` on create follows browser_open's rules).
        {"tool": "browser_tabs", "action": "list"}
        {"tool": "browser_tabs", "action": "create", "url": "http://localhost:3000"}
        {"tool": "browser_tabs", "action": "select", "tab": "2"}
        {"tool": "browser_tabs", "action": "close", "tab": "tab_3f9a1c2e"}
        - `action` (required): list | create | select | close
        - `tab` (select/close): 1-based index or tab id from list
        - `url` (create, optional): open this URL in the new tab

        ### browser_batch
        Run several browser_* actions in one call, in order, stopping at the
        first failure. Returns each step's result interleaved. Nested batches are
        not allowed. Auto-approved only when every step is auto-approved;
        otherwise the whole batch is held for one approval.
        {"tool": "browser_batch", "actions": [{"tool": "browser_click", "ref": "ref_4"}, {"tool": "browser_type", "ref": "ref_4", "text": "hello"}, {"tool": "browser_key", "keys": "Enter"}, {"tool": "browser_wait", "text": "Saved"}, {"tool": "browser_screenshot"}]}
        - `actions` (required): JSON array of `{"tool": "browser_*", ...params}` objects (max 25)

        ### browser_zoom_region
        Screenshot a rectangle of the viewport (CSS px from the top-left),
        upscaled, to inspect small UI such as icons or tiny text. Saved and
        attached like browser_screenshot. Auto-approved.
        {"tool": "browser_zoom_region", "x": "0", "y": "0", "width": "320", "height": "200"}
        {"tool": "browser_zoom_region", "x": "600", "y": "40", "width": "200", "height": "60", "scale": "3"}
        - `x`, `y`, `width`, `height` (required): region in viewport CSS px
        - `scale` (optional): output magnification 1–4 (default 2)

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
        - Independent read-only tools may be called together; wait for results before writes.
        - For write_file, properly escape newlines (\\n), quotes (\\"), and backslashes (\\\\) in the content field.
        - For edit_file, the search string must match the file content exactly.
        - File paths are relative to the workspace root. If multiple workspaces are available, paths are matched against each workspace in order.
        - Use web_search to find documentation, examples, or solutions. Use web_fetch to read a specific page.
        - Use search_files to find code patterns, function definitions, or usage across the codebase.

        ## Important Guidelines
        - Prefer parallel read-only tool calls when gathering context; use one mutating tool per turn when possible.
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
        Spawn a sub-agent. Two modes:
        - **research** (default): read-only on the shared workspace — explore without cluttering your context.
        - **implement**: creates a git worktree under `.ari/worktrees/<id>` on branch `ari/agent/<id>` so edits do not touch the main working tree. No push/pull from the subagent. You review/merge afterward.
        {"tool": "task", "description": "Find deprecated API usages", "prompt": "Search for oldAPI() and list every file:line.", "mode": "research"}
        {"tool": "task", "description": "Add logging helper", "prompt": "Implement a small Logger wrapper and commit.", "mode": "implement"}
        - `description` (required): short UI label
        - `prompt` (required): full instructions for the sub-agent
        - `mode` (optional): research | implement
        - `branch` / `base_ref` (optional, implement only)
        - Nested task calls are blocked. Prefer research for exploration; implement for multi-file changes you want isolated.

        ### worktree_list / worktree_diff / worktree_merge / worktree_prune
        Manage and review Ari agent worktrees created by implement-mode tasks.
        {"tool": "worktree_list"}
        {"tool": "worktree_diff", "name": "a1b2c3d4"}   // tree-to-tree patch vs base
        {"tool": "worktree_merge", "branch": "ari/agent/a1b2c3d4"}  // merge into main HEAD (approval)
        {"tool": "worktree_prune", "name": "a1b2c3d4"}
        After implement tasks: worktree_diff → worktree_merge (if good) → worktree_prune.

        ### clean_dependencies
        Deletes node_modules, .build, Pods and Carthage/Build folders at the workspace root and one level below it. Takes no arguments. The shell cannot `rm -rf` these folders; this tool shows the person an approval card listing exactly what will be deleted, and only their own approval in the app runs it.
        {"tool": "clean_dependencies"}

        \(lspToolCatalogSection())
        \(localSandboxSection())\(browserCapabilitySection())\(mediaDocumentsSection())\(memoryCapabilitySection())\(sessionMode == .plan ? planModePromptSection() : "")\(mcpToolsPromptSection())\(generateContextSummary())\(platformLimitationsSection())
        \(LLM.codeSessionToolsEndMarker)
        """
    }

    /// Compact system prompt used when tool schemas are sent natively via the API.
    private func nativeToolsSystemPrompt(workspaceList: String, projectRules: String) -> String {
        """

        \(LLM.codeSessionToolsBeginMarker)
        \(mobileCodeSessionBanner())
        You are an AI coding assistant with full agentic tool use inside Ari's GUI code session.
        Workspaces:
        \(workspaceList)\(projectRules)

        ## Tool calling (required for code work)
        Tool definitions are provided by the API `tools` parameter. Prefer native function/tool calling.
        Ari also accepts plain-text JSON tool lines as a fallback, e.g.
        {"tool":"search_files","pattern":"oauth","path":"."}
        {"tool":"read_file","path":"Ari/Cloud/GrokAuthService.swift"}

        **CRITICAL — never only announce plans:**
        - If the user asks about code, auth, bugs, or the workspace, you MUST call tools in THIS response.
        - Do NOT stop after "I'll dig into…" / "I'll inspect…" without a tool call.
        - First step for code questions: search_files / glob / list_files / read_file (often several in parallel).
        - Ari executes tools locally (\(iosNativeExecutionSummary())) and returns results on the next turn — then continue.

        ## Parallelism
        - Call multiple independent read-only tools in one step (read_file, list_files, search_files, glob,
          web_search, web_fetch, git_status, git_log, git_show, git_diff, browser_*, todoread, batch\(iosLspBatchHint())).
        - Prefer one mutating operation per step (write_file, edit_file, multiedit, patch, git write tools\(iosShellMutateHint()))
          so the user can approve safely. batch may only wrap read-only tools.

        ## Hard rules
        - You MUST read a file with read_file before editing or writing it. Blind edits are rejected.
        - edit_file search text must match the file EXACTLY once; copy from read_file output.
        - Prefer edit_file / multiedit / patch over write_file for existing files.
        - Paths are relative to the workspace root (matched across workspaces in order).
        - After tool results arrive, continue until the user's request is fully done.
        - Use todowrite for multi-step work; use question when you need a user decision.
        - Use task mode=research for broad exploration; task mode=implement for isolated multi-file work in a git worktree.
        - After implement tasks, review the returned branch and prune with worktree_prune when done.
        \(localSandboxSection())\(browserCapabilitySection())\(mediaDocumentsSection())\(memoryCapabilitySection())\(sessionMode == .plan ? planModePromptSection() : "")\(mcpToolsPromptSection())\(generateContextSummary())\(platformLimitationsSection())
        \(LLM.codeSessionToolsEndMarker)
        """
    }

    /// Strong iOS banner at the TOP of the prompt so models don't fixate on shell.
    private func mobileCodeSessionBanner() -> String {
        #if os(macOS)
        return ""
        #else
        return """
        ## ⚠️ MOBILE CODE SESSION (iOS) — NATIVE TOOLS ONLY

        You are running on **iPhone/iPad**. There is **no terminal** and **no `run_command`**.
        There is **no `lsp` server**.

        **Do not refuse the user's task.** Complete it with Ari's built-in tools:
        | Need | Use |
        |------|-----|
        | List / find files | `list_files`, `glob` |
        | Search code | `search_files` |
        | Read / edit code | `read_file`, `edit_file`, `multiedit`, `patch`, `write_file` |
        | Git | `git_status`, `git_diff`, `git_log`, `git_show`, `git_add`, `git_commit`, `git_checkout`, `git_stash`, `git_push`, `git_pull` |
        | Docs / images | `document_read`, `document_create`, `image_*` |
        | Web | `web_search`, `web_fetch`, `browser_*` |
        | Memory | `memory_add` / `memory_search` / … |

        **Forbidden:** saying you cannot help without a shell; calling `run_command`, `bash`, `terminal`, or `lsp`.
        If you need diagnostics, re-read files and reason from source + `git_diff` — never invent a shell.

        """
        #endif
    }

    private func iosNativeExecutionSummary() -> String {
        #if os(macOS)
        return "files, shell, git, browser, web, MCP, LSP"
        #else
        return "files, git (in-process), browser, web, documents, images, MCP, memory — NO shell, NO lsp"
        #endif
    }

    private func iosLspBatchHint() -> String {
        #if os(macOS)
        return ", lsp"
        #else
        return ""
        #endif
    }

    private func iosShellMutateHint() -> String {
        #if os(macOS)
        return ", run_command"
        #else
        return ""
        #endif
    }

    private func runCommandToolCatalogSection() -> String {
        #if os(macOS)
        return """

        ### run_command
        Execute a shell command in a workspace directory (macOS only).
        Prefer specialized tools when available (list_files, search_files, git_*, etc.).
        {"tool": "run_command", "command": "ls -la src/", "timeout": "30"}

        """
        #else
        return ""
        #endif
    }

    private func terminalToolCatalogSection() -> String {
        #if os(macOS)
        return """
        ### terminal_open / terminal_send / terminal_key / terminal_read / terminal_list
        A real interactive terminal (the user's login shell in a PTY, visible in the Terminal sidebar).
        Use it for anything long-running or interactive — dev servers, watchers, REPLs, TUIs, `claude`, `npm run dev`, `swift run`, prompts that need answers.
        `run_command` stays the right choice for one-shot commands whose output you just need back.
        {"tool": "terminal_open", "cwd": "."}                                  // → id
        {"tool": "terminal_send", "text": "npm run dev", "wait": "3"}            // types + Enter, returns the screen
        {"tool": "terminal_read", "lines": "40"}                                 // current screen / scrollback tail
        {"tool": "terminal_key", "key": "ctrl-c"}                                // interrupt the foreground program
        {"tool": "terminal_list"}

        """
        #else
        return ""
        #endif
    }

    private func lspToolCatalogSection() -> String {
        #if os(macOS)
        return """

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

        """
        #else
        return ""
        #endif
    }

    /// Live browser capability blurb for every model (prompted or native).
    private func browserCapabilitySection() -> String {
        let openWeb = SandboxedBrowserManager.shared.openWebBrowsingEnabled
        let openLine = openWeb
            ? "Open Web is **ON** — you may browser_open public HTTPS sites. Private/LAN hosts stay blocked."
            : "Open Web is **OFF** — browser_open is limited to workspace paths, loopback, and trusted CDNs. Ask the user to enable Open Web in the Browser panel for public sites."
        return """


        ## In-app browser (all models)
        You control Ari's real embedded browser — not a headless server scrape. Prefer browser_* tools over web_fetch when you need to interact with a page (click, type, scroll, wait) or verify UI.
        \(openLine)
        Typical flow: browser_open → browser_wait → browser_read_page (refs) or browser_find → browser_click / browser_type / browser_form_input / browser_key by ref (approval) → browser_screenshot / browser_read_page again to verify; browser_network_log + browser_console_logs when something misbehaves; browser_batch to chain several steps in one call.
        Mutating tools (click, type, select, form_input, key, eval) require approval under Smart Auto. Reads (read_page, find, get_page_text, info, console/network logs, tabs), scroll, hover, wait, back/forward, screenshot/zoom_region are auto-safe. A browser_batch is auto-safe only when every step in it is.
        """
    }

    /// Explains on-device isolation so the model prefers built-ins over host shell.
    private func localSandboxSection() -> String {
        let mode = CodeSessionSandboxPolicy.mode
        let seatbelt = WorkspaceSeatbelt.isAvailable ? "seatbelt available" : "seatbelt unavailable — Process cwd only"
        switch mode {
        case .localStrict:
            return """


            ## Local Sandbox (on-device, no extra infrastructure)
            Mode: **Local Sandbox** (\(seatbelt)).
            - File tools and git_* stay inside the user-selected workspace (security-scoped).
            - Shell (run_command) runs inside a macOS seatbelt profile: the OS denies writes outside the workspace and temp folders, and denies reading credentials or anything in the home folder except the workspace and toolchain caches. Do not try to read or write elsewhere; use paths inside the workspace.
            - Prefer built-in tools over shell: read_file/edit_file/search_files/git_*/lsp/browser_*.
            - No cloud sandbox or remote agent. Everything runs on this Mac/device.
            - For full Xcode build control, use Xcode MCP (stdio) instead of unrestricted shell.
            """
        case .extended:
            return """


            ## Local Sandbox (Extended)
            Mode: **Extended** — Shell Helper runs commands outside App Sandbox, UNCONFINED, for host CLIs. File tools still path-confined. Still no remote/cloud sandbox.
            Because nothing confines the shell here, only read-only commands inside the workspace run without asking; builds, tests and anything that writes ask the user first. Prefer built-in tools when possible.
            """
        }
    }

    private func mediaDocumentsSection() -> String {
        #if os(macOS)
        return """


        ### Documents, images & light computer control (on-device)
        - `document_read` / `document_create` — PDF, DOCX, XLSX, PPTX, RTF, text (workspace only)
        - `view_image` — LOOK at an image file: it is attached to the conversation and you see it on your next turn. Use this for screenshots, photos, renders and diagrams on disk; never open an image in the browser just to screenshot it.
        - `image_info` / `image_resize` / `image_convert` / `image_adjust` — Core Image edits (workspace only)
        - `app_open` / `reveal_in_finder` — open a file with Preview/Pages/etc. or reveal it in Finder
        Full GUI remote-control of other apps is blocked by App Sandbox. Prefer MCP (e.g. Xcode) for real app automation, or app_open to hand off to a user-facing app.
        """
        #else
        return """


        ### Documents & images (on-device, no shell)
        - `document_read` / `document_create` — PDF, DOCX, XLSX, PPTX, RTF, text (workspace only)
        - `view_image` — LOOK at an image file: it is attached to the conversation and you see it on your next turn. Use this for screenshots, photos, renders and diagrams on disk; never open an image in the browser just to screenshot it.
        - `image_info` / `image_resize` / `image_convert` / `image_adjust` — Core Image edits (workspace only)
        There is no `app_open` / Finder reveal on iOS — keep files in the workspace and use document_/image_ tools.
        """
        #endif
    }

    /// Cross-session memory tools + injected facts for the prompt.
    private func memoryCapabilitySection() -> String {
        let store = SessionMemoryStore.shared
        let paths = workspaceURLs.map(\.path)
        let injected = store.promptAddition(workspacePaths: paths)
        let toolsHelp = """


        ### memory_list / memory_search / memory_add / memory_update / memory_delete
        Durable memory across conversations and app restarts.
        - scope `global`: user preferences, habits, general facts
        - scope `workspace`: project conventions for the current workspace only
        - Never store secrets (API keys, passwords, tokens, private keys)
        {"tool": "memory_add", "content": "User prefers Swift Package Manager over CocoaPods", "scope": "global", "tags": "prefs,swift"}
        {"tool": "memory_add", "content": "This app uses MVVM; networking lives in Services/", "scope": "workspace"}
        {"tool": "memory_search", "query": "swift"}
        {"tool": "memory_list", "scope": "all"}
        {"tool": "memory_delete", "id": "a1b2c3d4"}
        """
        return toolsHelp + injected
    }

    // MARK: - Cross-session memory execution

    private func executeMemoryList(scope: String?) -> String {
        let store = SessionMemoryStore.shared
        let paths = workspaceURLs.map(\.path)
        let scopeFilter = (scope ?? "all").lowercased()
        var items = store.relevant(for: paths, limit: 100)
        switch scopeFilter {
        case "global":
            items = items.filter { $0.scopeEnum == .global }
        case "workspace":
            items = items.filter { $0.scopeEnum == .workspace }
        default:
            break
        }
        if items.isEmpty {
            return "No memories stored yet. Use memory_add to save durable notes."
        }
        return formatMemoryEntries(items)
    }

    private func executeMemorySearch(query: String) -> String {
        let store = SessionMemoryStore.shared
        let paths = workspaceURLs.map(\.path)
        let items = store.entries(matching: query, workspacePaths: paths)
        if items.isEmpty {
            return "No memories matched \"\(query)\"."
        }
        return formatMemoryEntries(items)
    }

    private func executeMemoryAdd(content: String, scope: String?, tags: String?) -> String {
        let store = SessionMemoryStore.shared
        let scopeEnum: SessionMemoryEntry.Scope = (scope?.lowercased() == "workspace") ? .workspace : .global
        let wsPath: String? = scopeEnum == .workspace ? workspaceURLs.first?.path : nil
        if scopeEnum == .workspace && wsPath == nil {
            return "Cannot save workspace memory — no workspace is active. Use scope \"global\" or open a workspace."
        }
        let tagList = (tags ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Light-weight secret guard
        let lower = content.lowercased()
        let secretHints = ["api_key", "apikey", "password", "secret", "token=", "bearer ", "private key", "-----begin"]
        if secretHints.contains(where: { lower.contains($0) }) {
            return "Refused: content looks like a secret. Do not store API keys, passwords, or private keys in memory."
        }
        let entry = store.add(
            content: content,
            scope: scopeEnum,
            workspacePath: wsPath,
            tags: tagList,
            source: "agent"
        )
        return "Saved memory \(SessionMemoryStore.shortID(entry.id)) [\(entry.scope)]: \(entry.content)"
    }

    private func executeMemoryDelete(id: String) -> String {
        let store = SessionMemoryStore.shared
        guard let entry = store.entry(shortID: id) else {
            return "No memory found with id \"\(id)\". Use memory_list to see ids."
        }
        _ = store.delete(id: entry.id)
        return "Deleted memory \(SessionMemoryStore.shortID(entry.id)): \(entry.content)"
    }

    private func executeMemoryUpdate(id: String, content: String?, tags: String?) -> String {
        let store = SessionMemoryStore.shared
        guard let entry = store.entry(shortID: id) else {
            return "No memory found with id \"\(id)\"."
        }
        let tagList: [String]? = tags.map {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let content {
            let lower = content.lowercased()
            let secretHints = ["api_key", "apikey", "password", "secret", "token=", "bearer ", "private key", "-----begin"]
            if secretHints.contains(where: { lower.contains($0) }) {
                return "Refused: content looks like a secret."
            }
        }
        guard let updated = store.update(id: entry.id, content: content, tags: tagList) else {
            return "Update failed."
        }
        return "Updated memory \(SessionMemoryStore.shortID(updated.id)): \(updated.content)"
    }

    private func formatMemoryEntries(_ items: [SessionMemoryEntry]) -> String {
        items.map { e in
            let tags = e.tags.isEmpty ? "" : " tags=\(e.tags.joined(separator: ","))"
            return "• \(SessionMemoryStore.shortID(e.id)) [\(e.scope)]\(tags): \(e.content)"
        }.joined(separator: "\n")
    }

    // MARK: - Document / image / app tools

    private func resolveWorkspaceFile(_ relativePath: String) throws -> (WorkspaceManager, URL) {
        guard let found = findWorkspace(for: relativePath) else {
            throw ToolError.general("File not found in any workspace: \(relativePath)")
        }
        let url = try found.0.validatePath(relativePath)
        return (found.0, url)
    }

    /// The credential protection `read_file` applies, for every other tool that
    /// reads a file by name (`diff_files path1=.env` prints it as a diff,
    /// `document_read` extracts it). `batch` and sub-agents reach these tools
    /// without the verifier, so the check lives here and not only there.
    /// The name the path really resolves to (through a symlink inside the workspace) is a credentials file.
    private func resolvesToSensitivePath(_ path: String) -> Bool {
        workspaceManagers.values.contains { wm in
            guard let real = wm.realRelativePath(path), real != path else { return false }
            return ToolSafetyVerifier.isSensitiveCredentialPath(real) || ToolSafetyVerifier.isSensitiveCredentialPath("/" + real)
        }
    }

    private func refuseProtectedRead(_ path: String) throws {
        guard envProtection, ToolSafetyVerifier.isSensitiveCredentialPath(path) || resolvesToSensitivePath(path) else { return }
        throw ToolError.general("⚠️ Security: '\(path)' may contain credentials. Reading it would expose secrets to the LLM. Disable credential protection in Code Session settings if you need this.")
    }

    /// Writes that turn a later auto-approved command into running a program:
    /// git internals (`.git/config`, a bare repository's files), and a credentials file.
    /// Only the tools that skip the verifier call this (document/image output, sub-agents).
    private func refuseProtectedWrite(_ path: String) throws {
        if ToolSafetyVerifier.touchesGitInternals(path) {
            throw ToolError.general("Refusing to write inside git internals (\(path)): a git config or hook there runs programs. Edit it yourself if you need to.")
        }
        if envProtection, ToolSafetyVerifier.isSensitiveCredentialPath(path) {
            throw ToolError.general("⚠️ Security: '\(path)' is a credentials file and is protected.")
        }
        if PersistenceTargets.relativeWriteNeedsReview(path) {
            throw ToolError.general("Refusing to write a startup, login-item, git-config or ssh file (\(path)): it runs code later. Edit it yourself if you need to.")
        }
    }

    private func executeDocumentRead(path: String) throws -> String {
        try refuseProtectedRead(path)
        let (_, url) = try resolveWorkspaceFile(path)
        return try DocumentToolkit.extractText(from: url)
    }

    private func executeDocumentCreate(path: String, format: String, content: String) throws -> String {
        try refuseProtectedWrite(path)
        if Self.isExecutableToolConfig(path) {
            throw ToolError.general("document_create does not write build or formatter configuration (\(path)); use write_file so it is reviewed.")
        }
        guard isPathStrictlyConfinedToAnyWorkspace(path) else {
            throw ToolError.general("Path not confined to workspace: \(path)")
        }
        // validatePath works for new files too
        guard let found = findWorkspace(for: path) else {
            throw ToolError.noWorkspace
        }
        let url = try found.0.validatePath(path)
        try DocumentToolkit.createDocument(at: url, format: format, content: content)
        return "Created \(path) (\(format), \(content.utf8.count) bytes content)"
    }

    private func executeImageInfo(path: String) throws -> String {
        let (_, url) = try resolveWorkspaceFile(path)
        return try ImageToolkit.info(at: url)
    }

    /// LOOK at an image: decode it, cap its longest edge, and attach the
    /// picture itself to the conversation so the model sees it next turn.
    ///
    /// Before this, the only way a model could see a file on disk was to open
    /// it in the sandboxed browser and take a screenshot of it — three tool
    /// calls, a WebView, and a picture of a picture.
    private func executeViewImage(path: String, maxDimension: Int?) async throws -> String {
        // A workspace path is the normal case. An absolute path to a file the
        // user pointed at is allowed too — that call is not auto-approved
        // (see ToolApprovalPolicy), so the user has already said yes.
        let url: URL
        if let (_, resolved) = try? resolveWorkspaceFile(path) {
            url = resolved
        } else {
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), FileManager.default.fileExists(atPath: expanded) else {
                throw ToolError.general("File not found in any workspace: \(path)")
            }
            url = URL(fileURLWithPath: expanded)
        }

        let prepared = try ImageToolkit.viewablePNG(at: url, maxDimension: maxDimension ?? 1536)
        let name = url.lastPathComponent
        let scaled = max(prepared.width, prepared.height) > (maxDimension ?? 1536)
        let detail = "\(name) — \(prepared.width)×\(prepared.height) \(prepared.sourceFormat)"
            + (scaled ? " (downsampled for viewing)" : "")
        return await attachImagePNG(
            prepared.data,
            toolName: "view_image",
            caption: detail,
            subject: path,
            modelName: "Ari view_image"
        )
    }

    private func executeImageResize(path: String, output: String?, width: Int?, height: Int?) throws -> String {
        let (_, src) = try resolveWorkspaceFile(path)
        let outRel: String
        if let output, !output.isEmpty {
            outRel = output
        } else {
            let base = (path as NSString).deletingPathExtension
            let ext = (path as NSString).pathExtension
            outRel = "\(base)_resized.\(ext.isEmpty ? "png" : ext)"
        }
        try refuseProtectedWrite(outRel)
        guard isPathStrictlyConfinedToAnyWorkspace(outRel) else {
            throw ToolError.general("Path not confined to workspace: \(outRel)")
        }
        guard let found = findWorkspace(for: outRel) else { throw ToolError.noWorkspace }
        let dest = try found.0.validatePath(outRel)
        try ImageToolkit.resize(at: src, width: width, height: height, output: dest)
        return "Resized \(path) → \(outRel)"
    }

    private func executeImageConvert(path: String, output: String) throws -> String {
        let (_, src) = try resolveWorkspaceFile(path)
        try refuseProtectedWrite(output)
        guard isPathStrictlyConfinedToAnyWorkspace(output) else {
            throw ToolError.general("Path not confined to workspace: \(output)")
        }
        guard let found = findWorkspace(for: output) else { throw ToolError.noWorkspace }
        let dest = try found.0.validatePath(output)
        try ImageToolkit.convert(at: src, output: dest)
        return "Converted \(path) → \(output)"
    }

    private func executeImageAdjust(path: String, output: String?, brightness: Double, contrast: Double) throws -> String {
        let (_, src) = try resolveWorkspaceFile(path)
        let outRel: String
        if let output, !output.isEmpty {
            outRel = output
        } else {
            let base = (path as NSString).deletingPathExtension
            let ext = (path as NSString).pathExtension
            outRel = "\(base)_adjusted.\(ext.isEmpty ? "png" : ext)"
        }
        try refuseProtectedWrite(outRel)
        guard isPathStrictlyConfinedToAnyWorkspace(outRel) else {
            throw ToolError.general("Path not confined to workspace: \(outRel)")
        }
        guard let found = findWorkspace(for: outRel) else { throw ToolError.noWorkspace }
        let dest = try found.0.validatePath(outRel)
        try ImageToolkit.adjust(at: src, brightness: brightness, contrast: contrast, output: dest)
        return "Adjusted \(path) → \(outRel) (brightness=\(brightness), contrast=\(contrast))"
    }

    #if os(macOS)
    // MARK: - Interactive terminal tools

    /// Pick the terminal a tool call refers to: by id prefix, else the most
    /// recently opened live terminal tab, else the selected non-agent tab.
    @MainActor
    private func resolveTerminal(idParam: String?) -> TerminalSessionItem? {
        let store = TerminalSessionStore.shared
        let candidates = store.sessions.filter { !$0.isPrimary }
        if let idParam, !idParam.isEmpty {
            let needle = idParam.lowercased()
            return candidates.first { $0.id.uuidString.lowercased().hasPrefix(needle) }
        }
        if let selected = store.selected, !selected.isPrimary, selected.pty.isAlive { return selected }
        return candidates.last(where: { $0.pty.isAlive }) ?? candidates.last
    }

    @MainActor
    private func openTerminal(cwd: String?) throws -> TerminalSessionItem {
        var directory = workspaceURLs.first ?? FileManager.default.homeDirectoryForCurrentUser
        if let cwd, !cwd.isEmpty, cwd != "." {
            if cwd.hasPrefix("/") {
                directory = URL(fileURLWithPath: cwd)
            } else if let root = workspaceURLs.first {
                directory = root.appendingPathComponent(cwd).standardizedFileURL
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
                throw ToolError.invalidParameter("cwd", "directory not found: \(cwd)")
            }
        }
        let item = TerminalSessionStore.shared.addSession()
        // Start now with a sane default size; the view resizes it once laid out.
        try item.pty.start(workspace: directory, cols: 120, rows: 40)
        NotificationCenter.default.post(name: TerminalConsole.activityNotification, object: nil)
        return item
    }

    private func terminalSummary(_ item: TerminalSessionItem) async -> String {
        await MainActor.run {
            let p = item.pty
            let state = p.isAlive ? "alive" : "exited(\(p.exitStatus.map(String.init) ?? "?"))"
            let title = p.title.isEmpty ? item.title : p.title
            return "\(item.id.uuidString.prefix(8))  \(title)  cwd=\(p.cwdDisplay)  \(state)  \(p.cols)x\(p.rows)  via=\(p.backend?.rawValue.components(separatedBy: " (").first ?? "-")"
        }
    }

    private func executeTerminalTool(_ call: ToolCall) async throws -> String {
        switch call.tool {
        case "terminal_list":
            let items = await MainActor.run { TerminalSessionStore.shared.sessions.filter { !$0.isPrimary } }
            if items.isEmpty { return "No interactive terminals open. Use terminal_open." }
            var lines: [String] = []
            for item in items { lines.append(await terminalSummary(item)) }
            return lines.joined(separator: "\n")

        case "terminal_open":
            let item = try await MainActor.run { try openTerminal(cwd: call.parameters["cwd"]) }
            try? await Task.sleep(nanoseconds: 800_000_000)
            let screen = await MainActor.run { item.pty.screenText(maxLines: 20) }
            return "Opened terminal \(item.id.uuidString.prefix(8)) (\(await terminalSummary(item)))\n\n\(screen)"

        case "terminal_read":
            guard let item = await MainActor.run(body: { resolveTerminal(idParam: call.parameters["id"]) }) else {
                return "No interactive terminal open. Use terminal_open first."
            }
            let lines = Int(call.parameters["lines"] ?? "60") ?? 60
            let text = await MainActor.run { item.pty.screenText(maxLines: max(1, min(lines, 500))) }
            return "[terminal \(item.id.uuidString.prefix(8)) · \(await terminalSummary(item))]\n\(text)"

        case "terminal_send", "terminal_key":
            var item = await MainActor.run(body: { resolveTerminal(idParam: call.parameters["id"]) })
            if item == nil || item?.pty.isAlive == false {
                guard call.parameters["id"] == nil || item == nil else {
                    return "Terminal \(call.parameters["id"] ?? "") has exited. Open a new one with terminal_open."
                }
                item = try await MainActor.run { try openTerminal(cwd: nil) }
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            guard let item else { return "Could not open a terminal." }
            let before = await MainActor.run { item.pty.outputSequence }
            if call.tool == "terminal_send" {
                guard let text = call.parameters["text"] else { throw ToolError.missingParameter("text") }
                let enter = (call.parameters["enter"] ?? "true").lowercased() != "false"
                await MainActor.run {
                    item.pty.write(text)
                    if enter { item.pty.sendKey("enter") }
                }
                sessionCommandsRun.append("[terminal] " + String(text.prefix(100)))
            } else {
                guard let key = call.parameters["key"] else { throw ToolError.missingParameter("key") }
                let ok = await MainActor.run { item.pty.sendKey(key) }
                if !ok { throw ToolError.invalidParameter("key", "unknown key '\(key)'") }
            }
            // Give the program time to react, but return early once output settles.
            let maxWait = min(max(Double(call.parameters["wait"] ?? "1") ?? 1, 0.2), 30)
            let deadline = Date().addingTimeInterval(maxWait)
            var lastSeq = before
            var quietTicks = 0
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 150_000_000)
                let seq = await MainActor.run { item.pty.outputSequence }
                if seq == lastSeq { quietTicks += 1 } else { quietTicks = 0; lastSeq = seq }
                if seq != before && quietTicks >= 3 { break }
            }
            let text = await MainActor.run { item.pty.screenText(maxLines: 40) }
            return "[terminal \(item.id.uuidString.prefix(8)) · \(await terminalSummary(item))]\n\(text)"

        default:
            throw ToolError.unknownTool(call.tool)
        }
    }
    #endif

    /// Calls a person approved (the card's Approve, the banner). A call that ran without this was judged by the verifier alone.
    private var userApprovedCallIDs: Set<UUID> = []
    /// Round 12: git cards built while a "git state changed" report existed, with the report generations they showed. Only such a card, approved by
    /// the person in this app (not a remote or bulk approval), acknowledges those reports, and only those.
    private var approvalLedger = ApprovalLedger<HeldGitCard>()
    /// Round 20: `clean_dependencies` cards. The plan the person saw, and whether they approved it in THIS app (not bulk, not remote).
    private var cleanPlans: [UUID: DependencyCleaner.Plan] = [:]
    private var cleanApprovedCallIDs: Set<UUID> = []
    /// Round 13: a card for a git call that was held, with what it SHOWED: the integrity-report generations and the workspace layout fingerprints
    /// (workspace trust). Approving it acknowledges and trusts exactly those, and the executor re-checks them against the state at run time.
    struct HeldGitCard: Equatable {
        var generations: [String: Int]
        var trustFingerprints: [String: String]
    }
    /// Calls a person approved in THIS app (the card's Approve button). Remote, notification and bulk approvals are not in it: they never
    /// release a git hold, and never trust a workspace (round 13).

    /// Round 13: the explicit local decision "git may run programs in this workspace as its repository is now" (a settings switch or button calls
    /// this; the git card's Approve does the same for the layout it showed). Never called from a remote, Shortcut, dispatch or peer path.
    func trustGitInCurrentWorkspaces() {
        let roots = workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) }
        WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: roots))
    }

    /// Round 20: the per-folder switch. Called ONLY from `GitTrustSwitch` (a Toggle the person flips in this app, after its confirmation dialog).
    /// No remote, Shortcut, dispatch, peer, bulk-approval or model-driven path calls these; `scripts/harness/run_approval.sh` and the trust harness cover
    /// the decision, and `testGitTrustSwitchIsTheOnlyCallerOfTrustAPIs` fails the build of the tests if a second caller appears.
    func trustGit(inWorkspace url: URL) {
        let root = WorkspaceSeatbelt.realPath(url.path)
        WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root]))
        objectWillChange.send()
    }
    func revokeGitTrust(inWorkspace url: URL) {
        WorkspaceTrust.revoke(root: WorkspaceSeatbelt.realPath(url.path))
        objectWillChange.send()
    }
    /// nil when git is trusted in this folder, otherwise why not (names the folder).
    func gitTrustReason(inWorkspace url: URL) -> String? {
        WorkspaceTrust.untrustedReason(roots: [WorkspaceSeatbelt.realPath(url.path)])
    }

    /// Whether git is trusted in every current workspace folder (a settings switch shows this).
    var isGitTrustedInCurrentWorkspaces: Bool {
        WorkspaceTrust.untrustedReason(roots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) }) == nil
    }

    private func currentHeldGitCard() -> HeldGitCard {
        let roots = workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) }
        return HeldGitCard(generations: GitIntegrity.untrustedGenerations(roots: roots), trustFingerprints: WorkspaceTrust.untrustedFingerprints(roots: roots))
    }

    private func executeAppOpen(path: String?, url: String?, app: String?, callID: UUID? = nil) throws -> String {
        #if os(macOS)
        if let path, !path.isEmpty {
            let (_, fileURL) = try resolveWorkspaceFile(path)
            // Round 11: the verifier judged the file when the call was classified, and a call earlier in the same turn (`cp scripts/build
            // notes.txt`) may have turned it into a program since. Re-judge the real file now; only a person's approval opens it.
            // Round 12: also when an app is named (`app_open x.command app=Terminal` runs the file); only a person's approval opens such a file.
            if !(callID.map { userApprovedCallIDs.contains($0) } ?? false),
               ToolSafetyVerifier.opensAsProgram(fileURL.path) || ToolSafetyVerifier.opensAsProgramOnDisk(fileURL.path, roots: [""]) {
                throw ToolError.general("app_open refused: \(path) can run as a program (executable, symlink, bundle or a type that is not a plain document). Ask the user to approve it.")
            }
            return try AppLaunchToolkit.open(pathOrURL: fileURL.path, app: app)
        }
        if let url, !url.isEmpty {
            guard url.lowercased().hasPrefix("https://") || url.lowercased().hasPrefix("http://") else {
                throw ToolError.general("app_open url must be http(s)")
            }
            return try AppLaunchToolkit.open(pathOrURL: url, app: app)
        }
        throw ToolError.missingParameter("path or url")
        #else
        throw ToolError.general("app_open is macOS-only. Use document_read / image_* tools on iOS.")
        #endif
    }

    private func executeRevealInFinder(path: String) throws -> String {
        #if os(macOS)
        let (_, fileURL) = try resolveWorkspaceFile(path)
        return try AppLaunchToolkit.revealInFinder(path: fileURL.path)
        #else
        throw ToolError.general("reveal_in_finder is macOS-only")
        #endif
    }

    /// Per-platform "what's available" footer appended to the tool catalog so
    /// the model doesn't waste turns calling tools the host platform can't
    /// execute. Updated whenever the iOS shell / git surface changes.
    private func platformLimitationsSection() -> String {
        #if os(macOS)
        return ""
        #else
        // Banner already leads the prompt; restate briefly at the end as a hard stop.
        return """


        ### Platform reminder: iOS (final)
        - **Never** call `run_command` or `lsp` — they are not available and must not be retried.
        - Full native surface works: files, git_*, browser_*, web_*, document_*, image_*, memory_*, batch, task, skills.
        - Git writes work in-process (no shell). Use HTTPS remotes + Git Settings PAT on iOS.
        - Keep working until the user task is done using only native tools.
        """
        #endif
    }

    /// Helpful redirect when a model still calls shell/lsp on iOS.
    private func iosUnavailableToolRedirect(tool: String, attempted: String) -> String {
        """
        [iOS mobile Code Session] `\(tool)` is not available — there is no shell/LSP on iPhone/iPad.
        Do **not** retry \(tool). Do **not** refuse the task.

        Continue with native tools instead:
        - Files: list_files, glob, search_files, read_file, edit_file, multiedit, patch, write_file
        - Git: git_status, git_diff, git_log, git_show, git_add, git_commit, git_checkout, git_stash, git_push, git_pull
        - Docs/images: document_read, document_create, view_image (see an image), image_info, image_resize, image_convert, image_adjust
        - Web/browser: web_search, web_fetch, browser_*
        - Memory: memory_list, memory_search, memory_add

        Attempted: \(attempted)
        Pick the closest native tool and continue.
        """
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
    func mcpToolsPromptSection() -> String {
        MCPManager.codeAgentPromptSection(MCPManager.shared.allTools)
    }

    // MARK: - Tool Call Processing

    /// Whether the last parse truncated multiple tool calls to one
    private var didTruncateToolCalls: Bool = false
    /// Whether a doom loop was detected on the last parse
    var didDetectDoomLoop: Bool = false

    /// Parse tool calls from LLM output and queue them.
    /// Allows parallel read-only tools (up to `CodeSessionNativeTools.maxParallelToolCalls`).
    /// Mutating tools are limited to one per response, with any preceding read-only calls kept.
    func parseAndQueueToolCalls(from output: String) -> [ToolCall] {
        var calls = ToolCallParser.parse(from: output)
        let maxParallel = CodeSessionNativeTools.maxParallelToolCalls

        if calls.count > 1 {
            let allNonMutating = calls.allSatisfy { $0.isReadOnly || $0.tool == "todowrite" || $0.tool == "batch" || $0.tool == "question" }
            if allNonMutating {
                if calls.count > maxParallel {
                    print("🛠️ [CodeSession] Truncating \(calls.count) read-only tool calls to \(maxParallel)")
                    didTruncateToolCalls = true
                    calls = Array(calls.prefix(maxParallel))
                } else {
                    didTruncateToolCalls = false
                    print("🛠️ [CodeSession] Accepting \(calls.count) parallel read-only tool calls")
                }
            } else {
                // Keep leading read-only calls, then the first mutating call.
                var kept: [ToolCall] = []
                for call in calls {
                    let nonMutating = call.isReadOnly || call.tool == "todowrite" || call.tool == "batch" || call.tool == "question"
                    if nonMutating {
                        if kept.count < maxParallel {
                            kept.append(call)
                        }
                    } else {
                        kept.append(call)
                        break
                    }
                }
                if kept.count < calls.count {
                    print("🛠️ [CodeSession] Truncating \(calls.count) tool calls to \(kept.count) (reads + first mutation)")
                    didTruncateToolCalls = true
                } else {
                    didTruncateToolCalls = false
                }
                calls = kept
            }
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

        let mode = autoMode
        let context = safetyContext

        for call in calls {
            var queued = call
            let verdict = ToolSafetyVerifier.evaluate(call, mode: mode, context: context)
            queued.safetyNote = verdict.reason
            if call.tool == "clean_dependencies" {
                // Always a card, in every mode, listing exactly what will be deleted (round 20).
                let plan = DependencyCleaner.plan(roots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) })
                if cleanPlans.count > 50 { cleanPlans.removeAll(); cleanApprovedCallIDs.removeAll() }
                cleanPlans[call.id] = plan
                queued.safetyNote = DependencyCleaner.describe(plan)
                pendingToolCalls.append(queued)
                continue
            }

            #if os(iOS)
            // Shell/LSP don't exist on iPhone — auto-approve so executeTool can return
            // the native-tools redirect immediately instead of blocking the agent loop
            // on a useless approval card.
            if call.tool == "run_command" || call.tool == "lsp" || call.tool.hasPrefix("terminal_") {
                queued.status = .approved
                queued.safetyNote = "iOS: unavailable tool — will redirect to native alternatives"
                pendingToolCalls.append(queued)
                print("🛠️ [CodeSession] iOS auto-approved \(call.tool) for native-tool redirect")
                continue
            }
            #endif

            // Round 12: one hold for every mode. The Off-mode toggles below used to auto-approve `git_status`/`git_diff` and read-only shell git
            // without consulting the verdict, so the hold applied in Smart/Full only (the default mode is Off).
            if let hold = ToolSafetyVerifier.gitHoldReason(call, context: context) {
                if case .blocked(let why) = verdict { queued.safetyNote = hold + " | " + why } else { queued.safetyNote = hold }
                approvalLedger.hold(call.id, card: currentHeldGitCard())
                print("🛠️ [CodeSession] Holding \(call.tool) for approval — untrusted git state")
                pendingToolCalls.append(queued)
                continue
            }

            switch mode {
            case .smart, .full:
                // Claude-style: trust the verifier. Blocked still needs a human look.
                if case .safe = verdict {
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto Mode \(mode.title): approved \(call.tool) — \(verdict.reason)")
                } else if case .blocked = verdict {
                    print("🛠️ [CodeSession] Auto Mode blocked \(call.tool) — \(verdict.reason)")
                } else {
                    print("🛠️ [CodeSession] Auto Mode holding \(call.tool) for approval — \(verdict.reason)")
                }

            case .off:
                // Granular toggles only (legacy path). Verifier note still attached for UI.
                if case .blocked = verdict {
                    // Hard blocks (destructive patterns, force push, credential files)
                    // are never waved through by a toggle.
                    print("🛠️ [CodeSession] Hard-blocked \(call.tool) — held for approval: \(verdict.reason)")
                } else if autoApproveReads && call.isReadOnly {
                    queued.status = .approved
                } else if autoApproveWorkspaceEdits && ["write_file", "edit_file", "multiedit", "undo_edit"].contains(call.tool) {
                    if let path = call.parameters["path"],
                       isPathStrictlyConfinedToAnyWorkspace(path),
                       !ToolSafetyVerifier.holdsWriteForReview(path) {
                        queued.status = .approved
                        print("🛠️ [CodeSession] Auto-approved \(call.tool) — path '\(path)' is strictly confined")
                    } else if call.tool == "undo_edit" && call.parameters["path"] == nil {
                        queued.status = .approved
                        print("🛠️ [CodeSession] Auto-approved undo_edit (no path — most recent file)")
                    } else {
                        print("🛠️ [CodeSession] Manual approval required for \(call.tool) — path not strictly confined")
                    }
                } else if autoApproveWorkspaceEdits && call.tool == "patch" {
                    // Every path the patch names, `new_path` of a rename included, and a
                    // delete/rename/move always asks (it can turn `notes.txt` into `build.rs`).
                    if let targets = ToolSafetyVerifier.patchTargets(call), !targets.structural, !targets.paths.isEmpty,
                       targets.paths.allSatisfy({ isPathStrictlyConfinedToAnyWorkspace($0) && !ToolSafetyVerifier.holdsWriteForReview($0) }) {
                        queued.status = .approved
                        print("🛠️ [CodeSession] Auto-approved patch — all \(targets.paths.count) paths confined")
                    } else {
                        print("🛠️ [CodeSession] Manual approval required for patch — renames, deletes or unconfined paths")
                    }
                } else if call.tool == "todowrite" {
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved todowrite (in-memory only)")
                } else if ["memory_list", "memory_search"].contains(call.tool) {
                    // Reading the saved notes. Round 10: adding, changing and deleting a note are NOT auto-approved here (they
                    // were, in this branch only, so the default Off mode let a fetched page plant a standing "instruction" in
                    // every later session's prompt, or erase the user's own notes); they follow the verifier (always ask).
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved \(call.tool) (cross-session memory read)")
                } else if autoApproveReadCommands && call.tool == "run_command",
                          let cmd = call.parameters["command"],
                          // Every simple command the shell would run must be read-only,
                          // not just the first word: `ls && node x.js`, `cat f | sh`,
                          // `ls $(...)` and `cat f > ~/.zshrc` all begin with `ls`/`cat`.
                          ToolSafetyVerifier.isReadOnlyShellCommand(cmd, context: context) {
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved safe read-only command: \(cmd.prefix(80))")
                }
            }

            pendingToolCalls.append(queued)
        }
        return calls
    }

    /// Turn on Smart Auto Mode and immediately re-evaluate any pending tool calls.
    /// Safe ones approve; others stay pending with an updated safety note.
    func enableSmartAutoAndReevaluatePending() {
        autoMode = .smart
        let context = safetyContext
        var approvedAny = false
        for i in pendingToolCalls.indices {
            guard pendingToolCalls[i].status == .pending else { continue }
            // Round 20: a clean_dependencies card keeps its list of folders; it is never waved through here.
            if pendingToolCalls[i].tool == "clean_dependencies" { continue }
            let verdict = ToolSafetyVerifier.evaluate(pendingToolCalls[i], mode: .smart, context: context)
            pendingToolCalls[i].safetyNote = verdict.reason
            if case .safe = verdict {
                pendingToolCalls[i].status = .approved
                approvedAny = true
                print("🛠️ [CodeSession] Smart Auto (enabled mid-session): approved \(pendingToolCalls[i].tool) — \(verdict.reason)")
            }
        }
        if approvedAny {
            NotificationCenter.default.post(name: Self.toolCallsApprovedNotification, object: nil)
        }
    }

    /// Approve a pending tool call
    /// `bulk` is true for the "Approve All" button (round 14): one click on a batch must not trust a repository or acknowledge a git report the
    /// person never looked at, so a bulk approval releases a held git call NO more than a remote approval does (the call is refused at the
    /// executor and the model is told to ask again; the person approves its card on its own).
    func approveToolCall(_ call: ToolCall, alwaysAllow: Bool = false, bulk: Bool = false) {
        if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
            pendingToolCalls[index].status = .approved
            // Round 12: the set was never pruned; keep only ids that are still on the board once it grows.
            if userApprovedCallIDs.count > 500 { let live = Set(pendingToolCalls.map(\.id)); userApprovedCallIDs.formIntersection(live) }
            userApprovedCallIDs.insert(call.id)
            if !bulk, call.tool == "clean_dependencies", cleanPlans[call.id] != nil { cleanApprovedCallIDs.insert(call.id) }
            // Rounds 12-14: the decision lives in ApprovalLedger (pure; executed by scripts/harness/run_approval.sh). Acknowledging reports and trusting
            // layouts happen only for a non-bulk, local approval of a card built under the hold, and only for what that card showed.
            approvalLedger.approve(id: call.id, tool: call.tool, isGitInvocation: ToolSafetyVerifier.isGitInvocation(call), bulk: bulk,
                                   liveIDs: Set(pendingToolCalls.map(\.id)),
                                   acknowledge: { GitIntegrity.acknowledge(generations: $0.generations) },
                                   trust: { WorkspaceTrust.trust(fingerprints: $0.trustFingerprints) })

            if alwaysAllow, call.tool == "run_command", let cmd = call.parameters["command"],
               let binary = Self.alwaysAllowableBinary(forCommand: cmd) {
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
            userApprovedCallIDs.insert(pendingToolCalls[i].id)
            if alwaysAllow, pendingToolCalls[i].tool == "run_command",
               let cmd = pendingToolCalls[i].parameters["command"] {
                // This path also serves a remote or notification "Always": it never whitelists
                // a program that runs whatever it is handed (a shell, an interpreter, curl,
                // env, sudo), which would make every later command auto-approved.
                if let binary = Self.alwaysAllowableBinary(forCommand: cmd) {
                    for executor in shellExecutors.values {
                        executor.whitelistCommand(binary)
                    }
                }
            }
        }
        if alwaysAllow {
            autoApproveReads = true
            autoApproveWorkspaceEdits = true
            autoApproveReadCommands = true
            // "Always allow" from the notification path escalates into Smart Auto
            // so subsequent safe ops keep flowing without another prompt.
            if autoMode == .off {
                autoMode = .smart
            }
        }
        NotificationCenter.default.post(name: Self.toolCallsApprovedNotification, object: nil)
    }

    nonisolated static func isArbitraryExecutionBinary(_ binary: String) -> Bool {
        let name = ((binary as NSString).lastPathComponent).lowercased()
        let exact: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "env", "sudo", "su", "doas", "xargs",
                                  "node", "nodejs", "deno", "bun", "ruby", "perl", "php", "lua", "osascript", "curl", "wget", "nc",
                                  "ncat", "ssh", "scp", "eval", "exec", "command", "builtin", "nohup", "time", "timeout", "watch",
                                  "open", "screen", "tmux", "script", "expect",
                                  // Writers and system tools: whitelisting one makes `rm -rf x`, `security dump-keychain`,
                                  // `defaults write`, `launchctl load` or `tar xf` run unasked.
                                  "rm", "mv", "ln", "dd", "chmod", "chown", "chgrp", "launchctl", "defaults", "security", "tar", "zip",
                                  "unzip", "ditto", "rsync", "sqlite3", "kill", "pkill", "killall", "cp", "install", "tee", "truncate",
                                  "shred", "diskutil", "hdiutil", "crontab", "at", "pbcopy", "say", "source", "pushd", "popd", "cd"]
        return exact.contains(name) || name.hasPrefix("python")
    }

    /// The program an "Always allow" would whitelist for this command, or nil when it must not be whitelisted: the first
    /// word as the shell reads it, never a path (`./run.sh`, `/tmp/x`), an `env` assignment (`X=1 sh`), a flag, or any
    /// program that runs what it is handed or writes what it is told to.
    nonisolated static func alwaysAllowableBinary(forCommand command: String) -> String? {
        guard let first = ShellWords.split(command.trimmingCharacters(in: .whitespacesAndNewlines))?.first, !first.expands else { return nil }
        let binary = first.text
        guard !binary.isEmpty, !binary.contains("/"), !binary.contains("="), !binary.hasPrefix("."), !binary.hasPrefix("-"),
              !binary.hasPrefix("~") else { return nil }
        return isArbitraryExecutionBinary(binary) ? nil : binary
    }

    /// Programs a REMOTE control may add to the whitelist: ones that only read.
    nonisolated static let remoteWhitelistable: Set<String> = ["ls", "cat", "grep", "rg", "wc", "head", "tail", "diff", "file", "which",
                                                               "pwd", "date", "echo", "stat", "du", "df", "tree", "uniq", "cut", "tr", "basename", "dirname"]
    nonisolated static func isRemoteWhitelistable(_ binary: String) -> Bool { remoteWhitelistable.contains(binary) }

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

    /// Execute approved tool calls and return results.
    /// Consecutive read-only tools (including `task mode=research`) run in a TaskGroup;
    /// mutating tools and `task mode=implement` always run serially (isolation override is single-slot).
    func executeApprovedToolCalls() async -> [ToolCallResult] {
        var results: [ToolCallResult] = []
        isExecutingTool = true

        let approved = pendingToolCalls.filter { $0.status == .approved }
        var index = 0

        while index < approved.count {
            // Gather a maximal prefix of parallel-safe (read-only) calls
            var parallelBatch: [ToolCall] = []
            while index < approved.count, approved[index].isReadOnly {
                parallelBatch.append(approved[index])
                index += 1
            }

            if parallelBatch.count > 1 {
                let batchResults = await executeReadOnlyBatchInParallel(parallelBatch)
                for result in batchResults {
                    executedResults.append(result)
                    results.append(result)
                }
            } else if parallelBatch.count == 1 {
                let result = await executeSingleApprovedCall(parallelBatch[0], attachTruncationNote: true)
                executedResults.append(result)
                results.append(result)
            }

            // Next mutating call (if any)
            if index < approved.count, !approved[index].isReadOnly {
                let result = await executeSingleApprovedCall(approved[index], attachTruncationNote: true)
                executedResults.append(result)
                results.append(result)
                index += 1
            }
        }

        pendingToolCalls.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .rejected }
        isExecutingTool = false
        return results
    }

    /// Parallel path for independent read-only tools / research tasks.
    /// Research `task` tools run as concurrent child tasks so their cloud LLM
    /// rounds overlap; pure file/web tools also fan out. Implement is never here
    /// (`isReadOnly` is false for implement).
    private func executeReadOnlyBatchInParallel(_ calls: [ToolCall]) async -> [ToolCallResult] {
        for call in calls {
            if let i = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
                pendingToolCalls[i].status = .executing
            }
        }
        currentToolName = "parallel"
        currentToolSummary = "\(calls.count) read-only tools"

        // Prefer true concurrency for multi-task research: unstructured Tasks
        // that hop back to MainActor only around shared state / tool execution.
        var indexed: [(Int, ToolCallResult)] = []
        await withTaskGroup(of: (Int, ToolCallResult).self) { group in
            for (i, call) in calls.enumerated() {
                if call.tool == "task" {
                    // Each research subagent is its own async unit — network I/O
                    // overlaps even though CodeSessionManager is MainActor.
                    group.addTask {
                        let result = await self.executeSingleApprovedCall(call, attachTruncationNote: false)
                        return (i, result)
                    }
                } else {
                    group.addTask {
                        let result = await self.executeSingleApprovedCall(call, attachTruncationNote: false)
                        return (i, result)
                    }
                }
            }
            for await pair in group {
                indexed.append(pair)
            }
        }
        indexed.sort { $0.0 < $1.0 }
        currentToolName = nil
        currentToolSummary = nil

        var out = indexed.map(\.1)
        if didTruncateToolCalls, let last = out.indices.last, out[last].success {
            let r = out[last]
            out[last] = ToolCallResult(
                toolCallID: r.toolCallID,
                tool: r.tool,
                success: r.success,
                output: r.output + "\n\n[Note: Some additional tool calls from your response were deferred. Independent read-only tools may be parallelized; keep mutations to one step at a time.]",
                duration: r.duration,
                paramSummary: r.paramSummary
            )
            didTruncateToolCalls = false
        }
        return out
    }

    private func executeSingleApprovedCall(_ call: ToolCall, attachTruncationNote: Bool) async -> ToolCallResult {
        if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
            pendingToolCalls[index].status = .executing
        }

        currentToolName = call.tool
        currentToolSummary = call.description

        let startTime = Date()
        let humanDescription = call.description
        var result: ToolCallResult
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

        if attachTruncationNote, didTruncateToolCalls, result.success {
            result = ToolCallResult(
                toolCallID: result.toolCallID,
                tool: result.tool,
                success: result.success,
                output: result.output + "\n\n[Note: Some additional tool calls from your response were deferred. Independent read-only tools may be parallelized; keep mutations to one step at a time.]",
                duration: result.duration,
                paramSummary: result.paramSummary
            )
            didTruncateToolCalls = false
        }
        return result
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
        // Round 12: the last place the git hold is enforced, for every route that reaches the executor (an approval given before the report
        // appeared, a sub-agent, a batch child, a toggle). A git call runs while the git state is untrusted only when a person approved the card
        // that was built for it under the hold.
        // Round 13: the card must have been approved in this app, and what the person saw (report generations, workspace layouts) must still be
        // what exists now; otherwise a newer report or a changed repository between the approval and the run would ride on the old approval.
        if let hold = ToolSafetyVerifier.gitHoldReason(call, context: safetyContext) {
            guard approvalLedger.mayRunHeld(call.id, current: currentHeldGitCard()) else {
                throw ToolError.general("[\(call.tool) held] \(hold). Ask the user to review the repository, then retry the git command so a fresh approval card is shown.")
            }
        }
        // Subagent allowlist — research/implement must not escape their tool policy
        // (also covers nested batch tools).
        if subagentDepth > 0, let allow = subagentToolAllowlist, !allow.contains(call.tool) {
            throw ToolError.general(
                "[\(call.tool) blocked] Not allowed in the current subagent. Permitted: \(allow.sorted().joined(separator: ", "))"
            )
        }

        // A sub-agent's fetches never pass an approval card either: an address that can carry data is refused there (round 20).
        if subagentDepth > 0, call.tool == "web_fetch", ToolCall.fetchURLCanCarryData(call.parameters["url"] ?? "") {
            throw ToolError.general("[web_fetch blocked] A sub-agent may fetch plain page addresses only (no query string, fragment, credentials, port or long path). Ask the main session to fetch this address; it shows you a card.")
        }

        // A sub-agent's writes never pass the verifier (no approval card, no `.git`
        // hold), so the holds that matter for what a later auto-approved command runs
        // are enforced here: its isolated worktree's `.git` file and any git config
        // it could plant (`gitdir: ./x` then `git status` from the parent session).
        if subagentDepth > 0, ["write_file", "edit_file", "multiedit", "patch", "undo_edit"].contains(call.tool) {
            var paths: [String] = []
            if let p = call.parameters["path"] { paths.append(p) }
            if call.tool == "patch" {
                // The executor's lenient parser accepts what strict JSON rejects, so
                // anything the strict reader cannot take apart is refused here.
                guard let targets = ToolSafetyVerifier.patchTargets(call) else {
                    throw ToolError.general("[patch blocked] A sub-agent's patch must be well-formed JSON with a string path for every change.")
                }
                paths += targets.paths
            }
            for p in paths {
                try refuseProtectedWrite(p)
                // The agent's worktree is merged into the real tree and tools run there:
                // it must not write what decides which program a build or formatter runs.
                if Self.isExecutableToolConfig(p) {
                    throw ToolError.general("Refusing to write \(p) from a sub-agent: it decides which program the build tools run. Ask the user to change it.")
                }
            }
        }

        // MARK: Plan Mode guard — read-only allowlist (only .ari/plan.md may be written)
        // An allowlist, not a block list: undo_edit, document_create, image_*, git_add/commit/
        // checkout/push, terminal_send/key/open, app_open, worktree_merge/prune and MCP tools
        // all change something, and Smart/Full auto-approve would have run them.
        if sessionMode == .plan {
            let planFileTools: Set<String> = ["write_file", "edit_file", "multiedit"]
            let planSafeTools: Set<String> = ["todowrite", "todoread", "plan_submit", "question",
                                              "memory_add", "memory_update", "memory_delete"]
            let isPlanFile = call.parameters["path"] == ".ari/plan.md"
            let allowed = call.isReadOnly || planSafeTools.contains(call.tool)
                || call.tool == "lsp"
                || call.tool == "web_fetch"   // a data-carrying address is not read-only, but its own card gates it
                || (planFileTools.contains(call.tool) && isPlanFile)
                || (call.tool == "task" && SubAgentMode.parse(call.parameters["mode"]) != .implement)
            if !allowed {
                return "⚠️ Plan Mode: '\(call.tool)' is blocked. Only read operations and writing to '.ari/plan.md' are permitted. Write your plan to '.ari/plan.md', then use 'plan_submit' when ready to implement."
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
                if isSensitive || ToolSafetyVerifier.isSensitiveCredentialPath(path) || resolvesToSensitivePath(path) {
                    #if os(macOS)
                    return "⚠️ Security: '\(path)' may contain credentials. Reading it would expose secrets to the LLM. Use 'run_command' with 'grep' to read only specific non-sensitive lines, or disable credential protection in Code Session settings."
                    #else
                    return "⚠️ Security: '\(path)' may contain credentials. Reading it would expose secrets to the LLM. Ask the user for the specific non-sensitive values you need, or disable credential protection in Code Session settings."
                    #endif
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
                    // Round 20: the same vetted reader as the root rules (regular file, inside the workspace, not a
                    // credential path, size-capped), and the text is capped, so a nested rules file that is a symlink to
                    // a secret cannot be pulled into the prompt.
                    if let (_, rulesRoot) = findWorkspace(for: rulesPath),
                       let rawRules = Self.readRulesFile(rulesRoot.appendingPathComponent(rulesPath), within: rulesRoot) {
                        let rulesContent = String(rawRules.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8000))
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

            // No-op write detection: skip if content is identical.
            // Compare against the raw file, not readFile's numbered view:
            // that view is paginated at 500 lines, which hid the real length
            // of big files from both checks below.
            if workspace.fileExists(relativePath: path) {
                if let rawExisting = try? workspace.readRawFile(relativePath: path) {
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

            // Record version history before writing (for undo + session timeline diffs)
            let trackKey = trackingKey(for: path)
            var versionID: UUID?
            if workspace.fileExists(relativePath: path) {
                if let fullPath = try? workspace.validatePath(path).path,
                   let oldContent = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                    versionID = fileVersionStore.recordBeforeState(
                        path: trackKey,
                        content: oldContent,
                        operation: "write_file",
                        toolCallID: call.id
                    )
                }
            } else {
                versionID = fileVersionStore.recordBeforeState(
                    path: trackKey,
                    content: "",
                    operation: "write_file",
                    toolCallID: call.id
                )
            }

            try workspace.writeFile(relativePath: path, content: content)
            if let versionID {
                fileVersionStore.recordAfterState(path: trackKey, content: content, versionID: versionID)
            }
            let writtenLines = content.components(separatedBy: "\n").count
            // Update tracking: record as if we just read the file (we know its contents now)
            recordFileRead(path: path, workspace: workspace)
            let key = trackKey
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

            // Record version history before editing (for undo + session timeline diffs)
            let trackKey = trackingKey(for: path)
            var versionID: UUID?
            if let fullPath = try? workspace.validatePath(path).path,
               let oldContent = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                versionID = fileVersionStore.recordBeforeState(
                    path: trackKey,
                    content: oldContent,
                    operation: "edit_file",
                    toolCallID: call.id
                )
            }

            do {
                let (_, newContent) = try workspace.editFile(relativePath: path, search: search, replace: replace)
                if let versionID {
                    fileVersionStore.recordAfterState(path: trackKey, content: newContent, versionID: versionID)
                }
                let lineCount = newContent.components(separatedBy: "\n").count
                // Update tracking: the file was just modified, record new mod date
                recordFileRead(path: path, workspace: workspace)
                let key = trackKey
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
            #if os(iOS)
            // Never fail the agent loop with "no shell" — redirect to native tools.
            return iosUnavailableToolRedirect(tool: "run_command", attempted: command)
            #else
            guard let executor = findShellExecutor() else {
                throw ToolError.noShellExecutor
            }
            let timeout = TimeInterval(call.parameters["timeout"] ?? "30") ?? 30
            let result = try await executeShellStreaming(
                command: command,
                executor: executor,
                timeout: min(timeout, 300),
                skipApproval: true, // already approved via tool pipeline
                source: "agent"
            )
            sessionCommandsRun.append(String(command.prefix(100)))

            var output = result.stdout
            // Round 10: `git log -p --all`, `git show HEAD`, `git diff HEAD~1` are auto-approved reads that print the content of
            // every file in the patch, a committed .env or key included (the git_diff and git_show tools redact those; the shell
            // route did not). Patch sections that name a credential file are replaced by a marker here too.
            if envProtection, Self.commandMentionsGit(command) { output = Self.filterGitOutput(output, envProtection: true) }
            if !result.stderr.isEmpty {
                output += "\n[stderr]\n\(result.stderr)"
            }
            if result.exitCode != 0 {
                output += "\n[exit code: \(result.exitCode)]"
            }
            return output
            #endif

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
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            return try await executeBrowserClick(target)

        case "browser_type":
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            guard let text = call.parameters["text"] else {
                throw ToolError.missingParameter("text")
            }
            return try await executeBrowserType(
                target,
                text: text,
                submit: call.parameters["submit"] == "true"
            )

        case "browser_read_page":
            return try await executeBrowserReadPage(
                filter: call.parameters["filter"] ?? "all",
                maxChars: call.parameters["max_chars"].flatMap(Int.init) ?? 50_000
            )

        case "browser_find":
            guard let query = call.parameters["query"], !query.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ToolError.missingParameter("query")
            }
            return try await executeBrowserFind(query: query)

        case "browser_hover":
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            return try await executeBrowserHover(target)

        case "browser_form_input":
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            guard let value = call.parameters["value"] else {
                throw ToolError.missingParameter("value")
            }
            return try await executeBrowserFormInput(target, value: value)

        case "browser_key":
            guard let keys = call.parameters["keys"] ?? call.parameters["key"] ?? call.parameters["text"],
                  !keys.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ToolError.missingParameter("keys (e.g. \"Enter\", \"cmd+a Backspace\")")
            }
            return try await executeBrowserKey(keys: keys, repeatCount: call.parameters["repeat"].flatMap(Int.init) ?? 1)

        case "browser_scroll_to":
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            return try await executeBrowserScrollTo(target)

        case "browser_network_log":
            return executeBrowserNetworkLog(
                urlPattern: call.parameters["urlPattern"] ?? call.parameters["url_pattern"] ?? call.parameters["pattern"],
                limit: call.parameters["limit"].flatMap(Int.init) ?? 50,
                clear: call.parameters["clear"] == "true"
            )

        case "browser_network_body":
            guard let id = call.parameters["id"] ?? call.parameters["requestId"] else {
                throw ToolError.missingParameter("id")
            }
            return executeBrowserNetworkBody(id: id)

        case "browser_tabs":
            return try await executeBrowserTabs(
                action: (call.parameters["action"] ?? "list").lowercased(),
                tab: call.parameters["tab"] ?? call.parameters["tabId"] ?? call.parameters["id"],
                url: call.parameters["url"]
            )

        case "browser_batch":
            guard let actions = call.parameters["actions"] ?? call.parameters["calls"] else {
                throw ToolError.missingParameter("actions (JSON array of browser_* calls)")
            }
            return try await executeBrowserBatch(actionsJSON: actions)

        case "browser_zoom_region":
            guard let x = call.parameters["x"].flatMap(Double.init),
                  let y = call.parameters["y"].flatMap(Double.init),
                  let w = call.parameters["width"].flatMap(Double.init),
                  let h = call.parameters["height"].flatMap(Double.init) else {
                throw ToolError.missingParameter("x, y, width, height (numbers in CSS px)")
            }
            return try await executeBrowserZoomRegion(
                rect: CGRect(x: x, y: y, width: w, height: h),
                scale: call.parameters["scale"].flatMap(Double.init) ?? 2
            )

        case "browser_info":
            return try await executeBrowserInfo()

        case "browser_scroll":
            guard let direction = call.parameters["direction"] ?? call.parameters["selector"] ?? call.parameters["ref"] else {
                throw ToolError.missingParameter("direction (up|down|top|bottom or CSS selector)")
            }
            let amount = call.parameters["amount"].flatMap(Double.init) ?? 600
            return try await executeBrowserScroll(direction: direction, amount: amount)

        case "browser_wait":
            return try await executeBrowserWait(
                selector: call.parameters["selector"],
                text: call.parameters["text"],
                timeout: call.parameters["timeout"].flatMap(Double.init) ?? 8
            )

        case "browser_back":
            return try await executeBrowserBack()

        case "browser_forward":
            return try await executeBrowserForward()

        case "browser_select":
            guard let target = browserTarget(call) else {
                throw ToolError.missingParameter("selector or ref")
            }
            return try await executeBrowserSelect(
                target,
                value: call.parameters["value"],
                label: call.parameters["label"]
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
            let multiKey = trackingKey(for: path)
            let multiVID = fileVersionStore.recordBeforeState(
                path: multiKey,
                content: originalContent,
                operation: "multiedit",
                toolCallID: call.id
            )

            try workspace.writeFile(relativePath: path, content: content)
            fileVersionStore.recordAfterState(path: multiKey, content: content, versionID: multiVID)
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

        case "memory_list":
            return executeMemoryList(scope: call.parameters["scope"])

        case "memory_search":
            guard let query = call.parameters["query"] else {
                throw ToolError.missingParameter("query")
            }
            return executeMemorySearch(query: query)

        case "memory_add":
            guard let content = call.parameters["content"] else {
                throw ToolError.missingParameter("content")
            }
            return executeMemoryAdd(
                content: content,
                scope: call.parameters["scope"],
                tags: call.parameters["tags"]
            )

        case "memory_delete":
            guard let id = call.parameters["id"] else {
                throw ToolError.missingParameter("id")
            }
            return executeMemoryDelete(id: id)

        case "memory_update":
            guard let id = call.parameters["id"] else {
                throw ToolError.missingParameter("id")
            }
            return executeMemoryUpdate(
                id: id,
                content: call.parameters["content"],
                tags: call.parameters["tags"]
            )

        case "document_read":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try executeDocumentRead(path: path)

        case "document_create":
            guard let path = call.parameters["path"],
                  let format = call.parameters["format"],
                  let content = call.parameters["content"] else {
                throw ToolError.missingParameter("path, format, content")
            }
            return try executeDocumentCreate(path: path, format: format, content: content)

        case "image_info":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try executeImageInfo(path: path)

        case "view_image":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try await executeViewImage(
                path: path,
                maxDimension: call.parameters["max_dimension"].flatMap(Int.init)
            )

        case "image_resize":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try executeImageResize(
                path: path,
                output: call.parameters["output"],
                width: call.parameters["width"].flatMap(Int.init),
                height: call.parameters["height"].flatMap(Int.init)
            )

        case "image_convert":
            guard let path = call.parameters["path"],
                  let output = call.parameters["output"] else {
                throw ToolError.missingParameter("path, output")
            }
            return try executeImageConvert(path: path, output: output)

        case "image_adjust":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try executeImageAdjust(
                path: path,
                output: call.parameters["output"],
                brightness: Double(call.parameters["brightness"] ?? "0") ?? 0,
                contrast: Double(call.parameters["contrast"] ?? "0") ?? 0
            )

        case "terminal_list", "terminal_open", "terminal_read", "terminal_send", "terminal_key":
            #if os(iOS)
            return iosUnavailableToolRedirect(tool: call.tool, attempted: call.parameters["text"] ?? call.parameters["key"] ?? "")
            #else
            return try await executeTerminalTool(call)
            #endif

        case "app_open":
            return try executeAppOpen(
                path: call.parameters["path"],
                url: call.parameters["url"],
                app: call.parameters["app"],
                callID: call.id
            )

        case "reveal_in_finder":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            return try executeRevealInFinder(path: path)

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
            var allowedBatchTools: Set<String> = [
                "read_file", "list_files", "search_files", "glob", "web_search", "web_fetch",
                "browser_get_page_text", "browser_info", "browser_console_logs", "browser_screenshot",
                "browser_read_page", "browser_find", "browser_network_log", "browser_network_body", "browser_tabs",
                "git_status", "git_diff", "git_log", "git_show"
            ]
            // Inside a subagent, only tools that appear in BOTH the batch baseline and the
            // subagent allowlist may run (no browser from implement/research agents).
            if subagentDepth > 0, let allow = subagentToolAllowlist {
                allowedBatchTools = allowedBatchTools.intersection(allow)
            }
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
                let sub = ToolCall(tool: toolName, parameters: params)
                // The whole batch was approved as read-only. A step that is not read-only
                // (a tab opened with an address is a navigation) never rides in on it.
                guard sub.isReadOnly else {
                    throw ToolError.general("Batch call \(i+1) (\(toolName)) is not read-only here; call it on its own so it is reviewed.")
                }
                subCalls.append(sub)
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
               let content = try? workspace.readRawFile(relativePath: ".ari/plan.md") {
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
            // `answer` is the JSON-ish dict from answerQuestion — it echoes the question text
            // ("...will be implemented...") before the chosen option, so only the option counts.
            // Exact match on the one offered option. A free-text answer (the user may type
            // instead of picking) such as "do not implement this" must never switch modes.
            let chosen = (try? JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: String])?.values.first
            if chosen == "Yes, implement it!" {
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
            // research (default, read-only) or implement (git worktree isolation).
            // {"tool":"task","description":"…","prompt":"…","mode":"research|implement"}
            guard let taskDesc = call.parameters["description"],
                  let taskPrompt = call.parameters["prompt"] else {
                throw ToolError.missingParameter("description and prompt")
            }
            let spec = SubAgentSpec.from(
                parameters: call.parameters,
                description: taskDesc,
                prompt: taskPrompt
            )
            return try await SubAgentRunner.run(spec: spec, manager: self)

        case "worktree_list":
            return try await executeWorktreeList()

        case "clean_dependencies":
            guard cleanApprovedCallIDs.contains(call.id), let planned = cleanPlans[call.id] else { throw DependencyCleaner.CleanError.notApproved }
            cleanApprovedCallIDs.remove(call.id); cleanPlans[call.id] = nil
            return DependencyCleaner.execute(approved: planned.items, roots: workspaceURLs.map { WorkspaceSeatbelt.realPath($0.path) })

        case "worktree_prune":
            guard let name = call.parameters["name"] ?? call.parameters["id"] else {
                throw ToolError.missingParameter("name")
            }
            let force = (call.parameters["force"] ?? "true").lowercased() != "false"
            return try await executeWorktreePrune(name: name, force: force)

        case "worktree_diff":
            guard let name = call.parameters["name"]
                    ?? call.parameters["branch"]
                    ?? call.parameters["id"] else {
                throw ToolError.missingParameter("name or branch")
            }
            let base = call.parameters["base_ref"] ?? call.parameters["base"] ?? "HEAD"
            return try await executeWorktreeDiff(nameOrBranch: name, baseRef: base)

        case "worktree_merge":
            // Merge an implement-agent branch into the main workspace HEAD (requires approval).
            guard isolationStack.isEmpty else {
                throw ToolError.general("worktree_merge must run on the main workspace, not inside an implement worktree.")
            }
            guard let name = call.parameters["name"]
                    ?? call.parameters["branch"]
                    ?? call.parameters["id"] else {
                throw ToolError.missingParameter("name or branch")
            }
            let message = call.parameters["message"]
            return try await executeWorktreeMerge(nameOrBranch: name, message: message)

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
                // A skill is a folder name, never a path: `../../Documents/x` would
                // read some other folder's SKILL.md and list its files.
                guard !id.isEmpty, !id.contains("/"), !id.contains("\\"), id != ".", id != "..", !id.contains("\0") else {
                    return "Skill '\(id)' not found. Use skill list to see available skills."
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
            let attempted = [
                call.parameters["operation"],
                call.parameters["path"],
                call.parameters["query"]
            ].compactMap { $0 }.joined(separator: " ")
            return iosUnavailableToolRedirect(
                tool: "lsp",
                attempted: attempted.isEmpty ? "(no params)" : attempted
            )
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
        // A language server runs project code. The main loop asks first; a subagent never gets that question,
        // so it does not get the tool.
        if subagentDepth > 0 {
            throw ToolError.general("lsp is not available to subagents: a language server runs project code and needs the user's approval.")
        }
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
            // `lsp` is auto-approved as read-only, so it may only look at files
            // inside a workspace (an absolute path elsewhere is not a workspace file).
            let real = URL(fileURLWithPath: resolved).resolvingSymlinksInPath().path
            let inside = workspaceURLs.contains { ws in
                let root = ws.resolvingSymlinksInPath().path
                return real == root || real.hasPrefix(root + "/")
            }
            guard inside else { throw ToolError.general("lsp path is outside the workspace: \(path)") }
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
                guard let lineStr = call.parameters["line"], let line = Self.lspPosition(lineStr) else {
                    throw ToolError.missingParameter("line (0-based)")
                }
                let ch = Self.lspPosition(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.hover(path: absolutePath, line: line, character: ch)

            case "definition":
                guard let lineStr = call.parameters["line"], let line = Self.lspPosition(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Self.lspPosition(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.definition(path: absolutePath, line: line, character: ch)

            case "references":
                guard let lineStr = call.parameters["line"], let line = Self.lspPosition(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Self.lspPosition(call.parameters["character"] ?? "0") ?? 0
                return try await lsp.references(path: absolutePath, line: line, character: ch)

            case "implementations":
                guard let lineStr = call.parameters["line"], let line = Self.lspPosition(lineStr) else {
                    throw ToolError.missingParameter("line")
                }
                let ch = Self.lspPosition(call.parameters["character"] ?? "0") ?? 0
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

    /// A line or character number from a model's tool call (round 17): 0...10,000,000, else nil. The LSP layer adds 1 to it for display, so
    /// `9223372036854775807` trapped (arithmetic overflow) and killed the app after the person approved what looked like a plain hover.
    nonisolated static func lspPosition(_ raw: String) -> Int? {
        guard let v = Int(raw.trimmingCharacters(in: .whitespaces)), (0...10_000_000).contains(v) else { return nil }
        return v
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
    private static let builtInTools = ["read_file", "write_file", "edit_file", "list_files", "run_command", "terminal_list", "terminal_open", "terminal_read", "terminal_send", "terminal_key", "web_search", "web_fetch", "search_files", "diff_files", "git_diff", "git_status", "git_log", "git_show", "git_add", "git_commit", "git_checkout", "git_stash", "git_push", "git_pull", "browser_open", "browser_screenshot", "browser_get_page_text", "browser_info", "browser_scroll", "browser_wait", "browser_back", "browser_forward", "browser_select", "browser_eval", "browser_console_logs", "browser_resize", "browser_zoom", "browser_click", "browser_type", "browser_read_page", "browser_find", "browser_hover", "browser_form_input", "browser_key", "browser_scroll_to", "browser_network_log", "browser_network_body", "browser_tabs", "browser_batch", "browser_zoom_region", "undo_edit", "patch", "multiedit", "glob", "todoread", "todowrite", "memory_list", "memory_search", "memory_add", "memory_delete", "memory_update", "document_read", "document_create", "image_info", "image_resize", "image_convert", "image_adjust", "app_open", "reveal_in_finder", "question", "batch", "plan_submit", "skill", "task", "lsp", "worktree_list", "worktree_prune", "worktree_diff", "worktree_merge", "clean_dependencies"]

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
                // Validate new path is within workspace, and apply the same write
                // refusals as write_file to the destination (a rename IS a write there).
                _ = try workspace.validatePath(newPath)
                try refuseProtectedWrite(newPath)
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
                let vid = fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch", toolCallID: toolCallID)
                try workspace.writeFile(relativePath: v.path, content: newContent)
                fileVersionStore.recordAfterState(path: key, content: newContent, versionID: vid)
                recordFileRead(path: v.path, workspace: workspace)
                sessionFilesModified[key, default: 0] += 1
                let lineCount = newContent.components(separatedBy: "\n").count
                let fmt = await runFormatter(for: v.path, workspace: workspace)
                results.append("  ✓ edited \(v.path) (\(lineCount) lines)\(fmt)")

            case .delete(let workspace, let oldContent):
                let vid = fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch-delete", toolCallID: toolCallID)
                let fileURL = try workspace.validatePath(v.path)
                try FileManager.default.removeItem(at: fileURL)
                fileVersionStore.recordAfterState(path: key, content: "", versionID: vid)
                sessionFilesModified[key, default: 0] += 1
                results.append("  ✓ deleted \(v.path)")

            case .rename(let workspace, let newPath):
                let srcURL = try workspace.validatePath(v.path)
                let dstURL = try workspace.validatePath(newPath)
                // Record old content for undo
                let oldContent = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
                let vid = fileVersionStore.recordBeforeState(path: key, content: oldContent, operation: "patch-rename", toolCallID: toolCallID)
                // Renaming into a folder that doesn't exist yet must not fail
                // halfway through an already-applied patch.
                try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: srcURL, to: dstURL)
                fileVersionStore.recordAfterState(path: key, content: oldContent, versionID: vid)
                sessionFilesModified[key, default: 0] += 1
                // The destination is what now exists on disk: count it as written so a
                // rename onto a tool-config name stands the formatter/diagnostics down.
                sessionFilesModified[trackingKey(for: newPath), default: 0] += 1
                results.append("  ✓ renamed \(v.path) → \(newPath)")
            }
        }

        return "Patch applied successfully (\(validated.count) operation(s)):\n" + results.joined(separator: "\n")
    }

    // MARK: - Glob Tool

    /// Execute a glob pattern search across workspace(s), returning matching files sorted by modification date.
    private func executeGlob(pattern: String, basePath: String?) async throws -> String {
        // Determine where to search. `path` scopes the walk to that folder;
        // the pattern is matched relative to it (or to the workspace root),
        // and results are always reported relative to the workspace root.
        var searchRoots: [(dir: URL, wsURL: URL)] = []
        if let base = basePath, let (ws, _) = findWorkspace(for: base) {
            let cleaned = base.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let dir = (cleaned.isEmpty || cleaned == ".") ? ws.workspaceURL : try ws.validatePath(cleaned)
            searchRoots = [(dir, ws.workspaceURL)]
        } else {
            searchRoots = workspaceManagers.map { ($0.key, $0.key) }
        }

        guard !searchRoots.isEmpty else {
            throw ToolError.noWorkspace
        }

        var matches: [(path: String, modDate: Date)] = []

        for (dir, wsURL) in searchRoots {
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: dir,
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

                func relative(to root: URL) -> String {
                    var p = fileURL.path
                    if p.hasPrefix(root.path) {
                        p = String(p.dropFirst(root.path.count))
                        if p.hasPrefix("/") { p = String(p.dropFirst()) }
                    }
                    return p
                }
                let relativePath = relative(to: wsURL)
                let relativeToDir = relative(to: dir)

                // Match relative to the search folder or the workspace root
                let hits = [relativeToDir, relativePath].contains { candidate in
                    regex.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) != nil
                }
                if hits {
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
            // Absolute path — try to make it relative to a workspace or active worktree
            let roots = [isolatedWorkspaceOverride].compactMap { $0 } + workspaceURLs
            for url in roots {
                let wsPath = url.path
                if p.hasPrefix(wsPath) {
                    p = String(p.dropFirst(wsPath.count))
                    while p.hasPrefix("/") { p = String(p.dropFirst()) }
                    break
                }
            }
        }
        // Isolate implement-subagent reads/writes from the parent tree's tracking keys
        if let o = isolationStack.last {
            return "wt:\(o.lastPathComponent):\(p)"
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

    // MARK: - Worktree tools (parent agent)

    private func executeWorktreeList() async throws -> String {
        let url = try primaryGitWorkspaceURL()
        let trees = try GitService.shared.listAriWorktrees(at: url)
        if trees.isEmpty {
            return "No Ari agent worktrees under \(GitService.ariWorktreesRelativePath)/."
        }
        return trees.map { info in
            let branch = info.branch.map { " branch=\($0)" } ?? ""
            return "- \(info.name)\(branch)\n  \(info.path)"
        }.joined(separator: "\n")
    }

    private func executeWorktreePrune(name: String, force: Bool) async throws -> String {
        let url = try primaryGitWorkspaceURL()
        return try GitService.shared.removeWorktree(at: url, name: name, force: force, deleteAgentBranch: true)
    }

    private func executeWorktreeDiff(nameOrBranch: String, baseRef: String) async throws -> String {
        let url = try primaryGitWorkspaceURL()
        do {
            return try GitService.shared.worktreeDiff(at: url, branchOrName: nameOrBranch, baseRef: baseRef)
        } catch {
            return "[worktree_diff failed] \(error.localizedDescription)"
        }
    }

    private func executeWorktreeMerge(nameOrBranch: String, message: String?) async throws -> String {
        let url = try primaryGitWorkspaceURL()
        do {
            return try GitService.shared.mergeAgentBranch(at: url, branchOrName: nameOrBranch, message: message)
        } catch {
            return "[worktree_merge failed] \(error.localizedDescription)"
        }
    }

    /// Prune Ari worktrees on session deactivate when the setting is on.
    func pruneAriWorktreesIfConfigured() {
        guard SubAgentPreferences.pruneOnDeactivate else {
            return
        }
        guard let url = workspaceURLs.first else { return }
        let trees = (try? GitService.shared.listAriWorktrees(at: url)) ?? []
        for t in trees {
            _ = try? GitService.shared.removeWorktree(at: url, name: t.name, force: true)
        }
        for manager in isolatedWorkspaceManagers.values {
            manager.stopAccessing()
        }
        isolatedWorkspaceManagers.removeAll()
        isolationStack.removeAll()
        subagentDepth = 0
        activeSubagentAllowlists.removeAll()
        subagentNativeToolsOverride = nil
        subagentSystemPromptOverride = nil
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
        didToolNudgeThisUserTurn = false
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
        case "browser_scroll":
            return call.parameters["direction"] ?? call.parameters["selector"]
        case "browser_wait":
            return call.parameters["selector"] ?? call.parameters["text"].map { String($0.prefix(40)) }
        case "browser_select", "browser_click", "browser_type":
            return call.parameters["selector"]
        case "browser_eval":
            return call.parameters["js"].map { String($0.prefix(50)) }
        case "browser_console_logs":
            return call.parameters["level"]
        case "memory_add":
            return call.parameters["content"].map { String($0.prefix(50)) }
        case "memory_search":
            return call.parameters["query"]
        case "memory_delete", "memory_update":
            return call.parameters["id"]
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

    /// Test seam: when set, the post-edit formatter and diagnostics hooks run their
    /// shell command through this closure instead of the workspace ShellExecutor
    /// (which on iOS is an unavailable stub). Nil in production.
    var auxCommandRunnerOverride: ((String) async throws -> ShellExecutor.CommandResult)?

    private func auxCommandRunner() -> ((String) async throws -> ShellExecutor.CommandResult)? {
        if let override = auxCommandRunnerOverride { return override }
        guard let executor = findShellExecutor() else { return nil }
        return { command in try await executor.execute(command: command, timeout: 15, skipApproval: true) }
    }

    /// Run language-specific diagnostics after an edit/write. Returns diagnostics output or empty string.
    /// Project files that decide what a build tool, formatter or linter RUNS: `Package.swift`,
    /// `build.rs`, a prettier/eslint plugin list, a rubocop `require`, a Makefile. The
    /// post-edit formatter and diagnostics run unattended after an auto-approved workspace
    /// edit, so once the session has written one of these they would be running a program
    /// the agent chose (write `.prettierrc` plus a plugin, then edit any `.md`).
    nonisolated static func isExecutableToolConfig(_ path: String) -> Bool {
        let name = ((path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent).lowercased()
        if name.hasPrefix(".prettierrc") || name.hasPrefix("prettier.config") || name.hasPrefix(".eslintrc")
            || name.hasPrefix("eslint.config") || name.hasPrefix(".rubocop") || name.hasPrefix("tsconfig")
            || name.hasPrefix("jsconfig") || name.hasPrefix(".swiftformat") || name.hasPrefix(".npmrc") || name.hasPrefix(".yarnrc") {
            return true
        }
        let exact: Set<String> = ["package.swift", "package.json", "cargo.toml", "build.rs", "makefile", "gnumakefile",
                                  "go.mod", "go.work", "pyproject.toml", "setup.py", "setup.cfg", "conftest.py", "gemfile",
                                  "rakefile", ".ruff.toml", "ruff.toml", "rustfmt.toml", ".rustfmt.toml", "build.gradle", "pom.xml"]
        if exact.contains(name) { return true }
        // Build systems, IDE project files and test/bundler configs that a build or test runner executes
        // (a name list is only defence in depth: auto-approved builds now run inside the seatbelt).
        for suffix in [".mk", ".ninja", ".pbxproj", ".xcscheme", ".xcconfig", ".csproj", ".fsproj", ".vbproj", ".props",
                       ".targets", ".sln", ".gradle", ".gradle.kts", ".cmake", ".bzl", ".bazel", ".podspec"]
            where name.hasSuffix(suffix) { return true }
        for prefix in ["cmakelists", "pytest.ini", "tox.ini", "noxfile", ".mocharc", "jest.config", "vitest.config",
                       "vite.config", "webpack.config", "rollup.config", "esbuild.config", "karma.conf", "playwright.config",
                       "cypress.config", "gulpfile", "gruntfile", "justfile", "taskfile", "directory.build", "nuget.config",
                       ".pre-commit-config", "lefthook", "podfile", "fastfile", "build.xml", "tsup.config", "next.config",
                       "nuxt.config", "svelte.config", "astro.config", "metro.config", "craco.config"]
            where name.hasPrefix(prefix) { return true }
        if name.hasSuffix(".config.js") || name.hasSuffix(".config.cjs") || name.hasSuffix(".config.mjs") || name.hasSuffix(".config.ts") { return true }
        if name.hasPrefix(".swift-format") || name.hasPrefix("babel.config") || name.hasPrefix(".babelrc")
            || name.hasPrefix("mise.") || name.hasPrefix(".mise.") || name == ".tool-versions" || name == ".envrc"
            || name.hasPrefix("bunfig") || name.hasPrefix("deno.json") || name == ".pnp.cjs" || name == ".pnp.loader.mjs" {
            return true
        }
        // `npx prettier` / `npx tsc` run whatever sits in node_modules, a venv or a
        // vendored bundle: the post-edit formatter would run code the agent wrote there.
        let parts = path.replacingOccurrences(of: "\\", with: "/").lowercased().split(separator: "/").map(String.init)
        if parts.contains(where: { ["node_modules", ".yarn", "venv", ".venv", "site-packages", ".bundle", "vendor", ".husky", ".githooks", ".xcodeproj"].contains($0) || $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) {
            return true
        }
        // SwiftPM build-tool plugins and macros live in these folders.
        let lowered = path.lowercased()
        return lowered.hasPrefix("plugins/") || lowered.contains("/plugins/") || lowered.contains(".cargo/")
    }

    /// Whether this session has written a file `isExecutableToolConfig` names.
    private var sessionWroteToolConfig: Bool {
        sessionFilesModified.keys.contains { Self.isExecutableToolConfig(Self.untrackedPath($0)) }
    }

    /// `trackingKey` prefixes an implement sub-agent's files with `wt:<name>:`; the
    /// config-name check must see the real relative path, not `wt:ab12:build.rs`.
    nonisolated static func untrackedPath(_ key: String) -> String {
        guard key.hasPrefix("wt:") else { return key }
        let rest = key.dropFirst(3)
        guard let colon = rest.firstIndex(of: ":") else { return key }
        return String(rest[rest.index(after: colon)...])
    }

    private func runDiagnostics(for path: String, workspace: WorkspaceManager) async -> String {
        guard autoDiagnostics else { return "" }
        guard !Self.isExecutableToolConfig(path), !sessionWroteToolConfig else { return "" }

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
        guard let runAux = auxCommandRunner() else { return "" }

        // Only checks that run no project code. `swift build`, `cargo check`, `npx tsc` and
        // `go vet ./...` execute the repository's own build scripts, plugins and
        // node_modules, which in a freshly cloned repo is code the user never reviewed,
        // run here without approval. Those stay behind the normal command approval.
        let command: String
        switch ext {
        case "swift":
            guard let fullPath = try? workspace.validatePath(path).path else { return "" }
            command = "swiftc -typecheck \(ShellQuote.single(fullPath)) 2>&1 | tail -20"
        case "py":
            guard let fullPath = try? workspace.validatePath(path).path else { return "" }
            // -I: no current directory on sys.path and no PYTHON* variables, so a
            // `py_compile.py` or `sitecustomize.py` in the project cannot run.
            command = "python3 -I -m py_compile \(ShellQuote.single(fullPath)) 2>&1"
        default:
            return "" // No diagnostics for this file type
        }

        do {
            let result = try await runAux(command)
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
        guard !Self.isExecutableToolConfig(path), !sessionWroteToolConfig else { return "" }

        let ext = (path as NSString).pathExtension.lowercased()
        guard let runAux = auxCommandRunner(),
              let fullPath = try? workspace.validatePath(path).path else { return "" }

        let command: String
        let formatterName: String

        switch ext {
        case "go":
            command = "gofmt -w \(ShellQuote.single(fullPath)) 2>&1"
            formatterName = "gofmt"
        case "rs":
            command = "rustfmt \(ShellQuote.single(fullPath)) 2>&1"
            formatterName = "rustfmt"
        case "py":
            // Try ruff first (fast), fall back to black
            command = "ruff format \(ShellQuote.single(fullPath)) 2>&1 || black \(ShellQuote.single(fullPath)) 2>&1"
            formatterName = "ruff/black"
        // No prettier or rubocop: `npx prettier` runs the project's node_modules and
        // `.prettierrc.js` plugins, rubocop loads `require:` files from `.rubocop.yml`.
        // The formatters left read their config but never execute it.
        case "swift":
            command = "swiftformat \(ShellQuote.single(fullPath)) 2>&1"
            formatterName = "swiftformat"
        case "sh", "bash":
            command = "shfmt -w \(ShellQuote.single(fullPath)) 2>&1"
            formatterName = "shfmt"
        default:
            return "" // No formatter for this type
        }

        do {
            let result = try await runAux(command)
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

        // Find which server has this tool (names are unique across servers:
        // MCPManager.refreshAllTools keeps only the first-configured server's copy).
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
    func parseSearchResults(html: String) -> String {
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

    /// Lets web_fetch tests read a loopback fixture server. Honoured only under XCTest.
    nonisolated(unsafe) static var testAllowsLoopbackFetch = false
    /// XCTest only: serve `web_fetch` from the stubbed `webSession` (set by the tests that stub it), instead of the pinned client.
    nonisolated(unsafe) static var testServesFetchFromWebSession = false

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

        // web_fetch is auto-approved as read-only, so it may only reach the
        // public web (see SandboxedBrowserManager.webFetchRefusal); redirects
        // are re-checked by PublicWebRedirectGuard.
        // The test seam only exists inside an XCTest host, so the shipping app
        // can never be told to skip the check.
        let testLoopback = Self.testAllowsLoopbackFetch && AriScreenshotMode.isRunningTests
            && SandboxedBrowserManager.isLoopback(url)
        if !testLoopback,
           let refusal = await Task.detached(operation: { SandboxedBrowserManager.webFetchRefusal(for: url) }).value {
            throw ToolError.webError(refusal)
        }

        // Round 20: DNS pinning. The name is resolved ONCE, every address is vetted, and the connection goes to the vetted address itself (TLS is
        // checked against the host name), so a DNS answer that flips between the check and the connection cannot reach a private address. Redirects
        // are followed by hand and every hop is resolved, vetted and pinned again. Only the first 1.5 MB is kept; nothing past 16 MB is read.
        let fetched: PinnedHTTPResponse
        do {
            // Test seam (XCTest hosts only): a test that stubs `webSession` with a URLProtocol and has not asked for the loopback server is served
            // by that stub, as before; the shipping app never takes this branch.
            if AriScreenshotMode.isRunningTests, !Self.testAllowsLoopbackFetch, Self.testServesFetchFromWebSession {
                var request = URLRequest(url: url)
                request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
                let (stubData, stubResponse) = try await webSession.data(for: request)
                fetched = PinnedHTTPResponse(status: (stubResponse as? HTTPURLResponse)?.statusCode ?? 0, headers: [:], body: stubData, url: url,
                                             truncated: false, connectedAddress: "stub")
            } else {
            fetched = try await PinnedHTTPClient.get(url, userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
                                                     keepBytes: Self.webFetchMaxBytes, drainLimit: Self.webFetchDrainLimit,
                                                     timeout: 30, allowLoopback: testLoopback)
            }
        } catch {
            throw ToolError.webError(error.localizedDescription)
        }
        guard (200...299).contains(fetched.status) else {
            throw ToolError.webError("HTTP \(fetched.status)")
        }
        let data = fetched.body

        // Lossy UTF-8: the 1.5 MB cut can land inside a multi-byte character.
        let html = String(decoding: data, as: UTF8.self)

        // Off the main actor, on a bounded input: the conversions are regex passes and
        // must not be able to freeze the UI on a hostile page.
        let asText = format == "text"
        let text = await Task.detached(priority: .userInitiated) {
            let bounded = Self.boundHTMLForConversion(html)
            return asText ? Self.stripHTML(bounded) : Self.htmlToMarkdown(bounded)
        }.value

        // Truncate to reasonable length for LLM context
        let maxLength = 12000
        if text.count > maxLength {
            return String(text.prefix(maxLength)) + "\n\n[Content truncated at \(maxLength) characters. Use web_search to find more specific pages.]"
        }

        return text
    }

    nonisolated static let webFetchMaxBytes = 1_500_000
    nonisolated static let webFetchDrainLimit = 16_000_000
    nonisolated static let webFetchMaxConvertChars = 100_000

    /// Linear pre-pass for `web_fetch`: cuts script/style/nav-like blocks with plain
    /// substring searches (no backtracking; an unclosed block drops the rest), then caps
    /// the length so the regex conversions after it stay cheap whatever the page holds.
    nonisolated static func boundHTMLForConversion(_ html: String) -> String {
        var text = String(html.prefix(webFetchMaxBytes))
        for tag in ["script", "style", "noscript", "nav", "footer", "header", "aside"] {
            var out = ""
            var pos = text.startIndex
            while let open = text.range(of: "<" + tag, options: .caseInsensitive, range: pos..<text.endIndex) {
                // `<navigation>` or `<header-x>` are other tags: need a delimiter after the name.
                let after = open.upperBound
                if after < text.endIndex, !(text[after] == ">" || text[after] == "/" || text[after].isWhitespace) {
                    out += text[pos..<after]; pos = after; continue
                }
                out += text[pos..<open.lowerBound]
                if let close = text.range(of: "</" + tag, options: .caseInsensitive, range: open.upperBound..<text.endIndex),
                   let gt = text.range(of: ">", range: close.upperBound..<text.endIndex) {
                    pos = gt.upperBound
                } else {
                    pos = text.endIndex   // unclosed: drop the remainder
                }
            }
            if pos < text.endIndex { out += text[pos...] }
            text = out
        }
        return String(text.prefix(webFetchMaxConvertChars))
    }

    /// Convert HTML to Markdown preserving structure better than plain text stripping
    nonisolated private static func htmlToMarkdown(_ html: String) -> String {
        var text = html

        // Remove script, style, nav, footer, header blocks
        for tag in ["script", "style", "nav", "footer", "header", "aside", "noscript"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)(?:\\s[^>]*)?>[\\s\\S]*?</\(tag)>", options: .caseInsensitive) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            }
        }

        // Convert headings
        for (h, prefix) in [("h1", "#"), ("h2", "##"), ("h3", "###"), ("h4", "####"), ("h5", "#####"), ("h6", "######")] {
            if let regex = try? NSRegularExpression(pattern: "<\(h)(?:\\s[^>]*)?>(.*?)</\(h)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\(prefix) $1\n")
            }
        }

        // Convert bold / strong
        for tag in ["strong", "b"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)(?:\\s[^>]*)?>(.*?)</\(tag)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "**$1**")
            }
        }

        // Convert italic / em
        for tag in ["em", "i"] {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)(?:\\s[^>]*)?>(.*?)</\(tag)>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "*$1*")
            }
        }

        // Convert links: <a href="url">text</a> → [text](url)
        if let regex = try? NSRegularExpression(pattern: #"<a\s[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[$2]($1)")
        }

        // Convert inline code
        if let regex = try? NSRegularExpression(pattern: "<code>(.*?)</code>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "`$1`")
        }

        // Convert pre blocks to fenced code blocks
        if let regex = try? NSRegularExpression(pattern: "<pre(?:\\s[^>]*)?>(.*?)</pre>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n```\n$1\n```\n")
        }

        // Convert list items
        if let regex = try? NSRegularExpression(pattern: "<li(?:\\s[^>]*)?>(.*?)</li>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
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
    nonisolated private static func stripHTML(_ html: String) -> String {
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
            // One forward pass into a new string (a replaceSubrange per match is quadratic).
            let matches = numEntityRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            var rebuilt = ""
            var cursor = text.startIndex
            for match in matches {
                guard let fullRange = Range(match.range, in: text), fullRange.lowerBound >= cursor else { continue }
                rebuilt += text[cursor..<fullRange.lowerBound]
                if let numRange = Range(match.range(at: 1), in: text),
                   let codePoint = Int(text[numRange]),
                   let scalar = UnicodeScalar(codePoint) {
                    rebuilt.append(Character(scalar))
                } else {
                    rebuilt += text[fullRange]
                }
                cursor = fullRange.upperBound
            }
            rebuilt += text[cursor...]
            text = rebuilt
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

        if Self.isCatastrophicRegex(pattern) {
            throw ToolError.webError("Pattern refused: nested or repeated unbounded quantifiers (or backreferences) can make the search run for hours. Use a simpler pattern.")
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            throw ToolError.webError("Invalid regex pattern: \(pattern)")
        }

        var results: [String] = []
        let fm = FileManager.default
        let searchDeadline = Date().addingTimeInterval(Self.searchTotalBudget)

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

            // Credential files by name, and any file that is really somewhere else: a
            // symlink in a cloned repository (`docs/notes.txt -> ~/.ssh/id_rsa`) is read
            // through by `contents(atPath:)`, which read_file's path check would refuse.
            if envProtection && ToolSafetyVerifier.isSensitiveCredentialPath(filePath) { continue }
            if (try? fm.attributesOfItem(atPath: fullPath))?[.type] as? FileAttributeType == .typeSymbolicLink {
                let relativeToWorkspace = (path as NSString).appendingPathComponent(filePath)
                guard workspace.isPathStrictlyConfined(relativeToWorkspace) else { continue }
            }

            // Size from the file's attributes first: a multi-gigabyte file is never read.
            guard let size = (try? fm.attributesOfItem(atPath: fullPath))?[.size] as? NSNumber,
                  size.intValue < 2_000_000 else { continue } // Skip files > 2MB
            // Skip binary files (check first few bytes)
            guard let data = fm.contents(atPath: fullPath),
                  data.count < 2_000_000,
                  let content = String(data: data, encoding: .utf8) else { continue }

            // Search line by line
            let lines = content.components(separatedBy: "\n")
            for (lineNum, rawLine) in lines.enumerated() {
                guard results.count < maxResults else { break }
                // A minified bundle is one huge line; bound what the matcher sees per line.
                let line = rawLine.count > 4000 ? String(rawLine.prefix(4000)) : rawLine
                // The matcher is stopped by a deadline: the heuristic above cannot see every shape that backtracks
                // exponentially (`(a|aa)+$`), and this runs on the main actor.
                guard let hit = Self.firstMatchWithin(regex, line, seconds: Self.searchLineBudget) else {
                    throw ToolError.webError("Pattern refused: it takes too long to match (catastrophic backtracking). Use a simpler pattern.")
                }
                if Date() > searchDeadline {
                    throw ToolError.webError("Search stopped: it ran past \(Int(Self.searchTotalBudget)) seconds. Narrow the path or the pattern.")
                }
                if hit {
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

    /// `(a|aa)+`, `(a|a)*`, `(.|\\s)*`, `(\\w|\\d)+`, `(|a)+`: a group that is repeated and whose alternatives can begin the same
    /// way (the same first character, an empty branch, or a branch that starts with a wildcard or a class). A quantifier
    /// over such a group backtracks exponentially. Disjoint branches (`(foo|bar)+`, `(ab|cd)*`) are fine.
    nonisolated static func hasRepeatedOverlappingAlternation(_ pattern: String) -> Bool {
        let chars = Array(pattern.lowercased())
        struct Group { var starts: [String] = []; var overlap = false; var atStart = true; var alternatives = 1 }
        var stack: [Group] = []
        var i = 0
        func noteStart(_ token: String) {
            guard !stack.isEmpty, stack[stack.count - 1].atStart else { return }
            stack[stack.count - 1].atStart = false
            let wild = token == "." || token == "[" || token == "(" || ["\\w", "\\s", "\\d", "\\b"].contains(token)
            if wild || stack[stack.count - 1].starts.contains(token) { stack[stack.count - 1].overlap = true }
            stack[stack.count - 1].starts.append(token)
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                noteStart(String(chars[i...i + 1])); i += 2; continue
            }
            if c == "[" {
                noteStart("[")
                i += 1
                if i < chars.count, chars[i] == "^" { i += 1 }
                if i < chars.count, chars[i] == "]" { i += 1 }
                while i < chars.count, chars[i] != "]" { if chars[i] == "\\" { i += 1 }; i += 1 }
                i += 1; continue
            }
            switch c {
            case "(":
                noteStart("(")
                stack.append(Group())
                i += 1
                if i < chars.count, chars[i] == "?" { i += 1; while i < chars.count, ":=!<>".contains(chars[i]) { i += 1 } }
                continue
            case "|":
                if !stack.isEmpty {
                    if stack[stack.count - 1].atStart { stack[stack.count - 1].overlap = true } // an empty branch
                    stack[stack.count - 1].atStart = true
                    stack[stack.count - 1].alternatives += 1
                }
            case ")":
                guard let g = stack.popLast() else { break }
                var overlap = g.overlap
                if g.atStart && g.alternatives > 1 { overlap = true }
                if g.alternatives > 1, overlap, i + 1 < chars.count, "*+{".contains(chars[i + 1]) { return true }
            case "*", "+", "?", "{", "^", "$":
                break
            default:
                noteStart(String(c))
            }
            i += 1
        }
        return false
    }

    nonisolated static let searchLineBudget: TimeInterval = 0.25
    nonisolated static let searchTotalBudget: TimeInterval = 20

    /// Whether `regex` matches `line`, or nil when it ran past `seconds` (the matcher is asked to stop through
    /// ICU's progress callback, so an exponential pattern cannot hold the caller).
    nonisolated static func firstMatchWithin(_ regex: NSRegularExpression, _ line: String, seconds: TimeInterval) -> Bool? {
        let deadline = Date().addingTimeInterval(seconds)
        var found = false, timedOut = false
        regex.enumerateMatches(in: line, options: [.reportProgress], range: NSRange(line.startIndex..., in: line)) { match, flags, stop in
            if flags.contains(.progress) {
                if Date() > deadline { timedOut = true; stop.pointee = true }
                return
            }
            if match != nil { found = true; stop.pointee = true }
        }
        return timedOut ? nil : found
    }

    /// Heuristic for patterns that backtrack catastrophically on the search_files line
    /// matcher (`(a+)+$`, `(.*)*`, backreferences) or stack many unbounded
    /// quantifiers. The search runs on the main actor with no deadline, so these are
    /// refused up front rather than allowed to freeze the app.
    nonisolated static func isCatastrophicRegex(_ pattern: String) -> Bool {
        if pattern.count > 400 { return true }
        if hasRepeatedOverlappingAlternation(pattern) { return true }
        let chars = Array(pattern)
        var unbounded = 0
        // Per open group: did it contain an unbounded quantifier?
        var groupHasQuant: [Bool] = []
        var i = 0
        var inClass = false
        while i < chars.count {
            let c = chars[i]
            if c == "\\" {
                if i + 1 < chars.count, chars[i + 1].isNumber, chars[i + 1] != "0" { return true } // backreference
                i += 2; continue
            }
            if inClass { if c == "]" { inClass = false }; i += 1; continue }
            switch c {
            case "[": inClass = true
            case "(": groupHasQuant.append(false)
            case "*", "+", "{":
                var unboundedQuant = c != "{"
                if c == "{" {
                    // {n,} or {n,m} with a large m
                    var j = i + 1; var body = ""
                    while j < chars.count, chars[j] != "}" { body.append(chars[j]); j += 1 }
                    let parts = body.split(separator: ",", omittingEmptySubsequences: false)
                    if parts.count == 2 { unboundedQuant = parts[1].isEmpty || (Int(parts[1]) ?? 0) > 50 }
                    else { unboundedQuant = false }
                }
                if unboundedQuant {
                    unbounded += 1
                    if !groupHasQuant.isEmpty { groupHasQuant[groupHasQuant.count - 1] = true }
                }
            case ")":
                let hadQuant = groupHasQuant.popLast() ?? false
                if hadQuant, !groupHasQuant.isEmpty { groupHasQuant[groupHasQuant.count - 1] = true }
                // `(a+)+`, `(.*)*`, `(x+y?){2,}`: a repeated group that repeats inside.
                if i + 1 < chars.count, ["*", "+", "{"].contains(chars[i + 1]), hadQuant { return true }
            default: break
            }
            i += 1
        }
        return unbounded > 6
    }

    // MARK: - Diff Files

    nonisolated static let diffMaxCells = 4_000_000

    /// Generate a unified diff between two files or between a file and provided content
    private func executeDiffFiles(path1: String, path2: String?, content: String?) throws -> String {
        guard let (workspace, _) = findWorkspace(for: path1) else {
            throw ToolError.noWorkspace
        }

        try refuseProtectedRead(path1)
        if let path2 { try refuseProtectedRead(path2) }
        // Raw contents: readFile's "N\t" line-number prefixes would make
        // every line after an insertion look changed.
        let content1 = try workspace.readRawFile(relativePath: path1)
        let content2: String

        if let path2 = path2 {
            guard let (workspace2, _) = findWorkspace(for: path2) else {
                throw ToolError.noWorkspace
            }
            content2 = try workspace2.readRawFile(relativePath: path2)
        } else if let provided = content {
            content2 = provided
        } else {
            throw ToolError.missingParameter("path2 or content")
        }

        let lines1 = content1.components(separatedBy: "\n")
        let lines2 = content2.components(separatedBy: "\n")

        // The LCS table is (m+1)x(n+1) Ints: two 50k-line files need ~20 GB.
        guard lines1.count <= Self.diffMaxCells / max(1, lines2.count) else {
            throw ToolError.general("Files are too large to diff here (\(lines1.count) x \(lines2.count) lines). Use git_diff or run `diff` for large files.")
        }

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
        do { return Self.filterGitOutput(try GitService.shared.diff(at: url, ref: ref, staged: staged, path: path), envProtection: envProtection) }
        catch { return "[git_diff failed] \(error.localizedDescription)" }
    }

    /// Whether a `diff --git a/<name> b/<name>` (or `--cc` / `--combined <name>`) header names a credential file. The name
    /// is repository-relative, and the directory rules in `isSensitiveCredentialPath` (`.aws/`, `.config/gcloud/`,
    /// `.ssh/`, `library/messages/`) match only behind a `/`, so `.aws/sso/cache/a.json` passed (round 9): each name is
    /// tested as written and with a leading slash, with git's quoting (`"a/x y"`) removed.
    nonisolated static func diffHeaderNamesCredentialFile(_ line: String) -> Bool {
        var rest = line
        for prefix in ["diff --git ", "diff --cc ", "diff --combined "] where rest.hasPrefix(prefix) { rest = String(rest.dropFirst(prefix.count)); break }
        rest = rest.replacingOccurrences(of: "\"", with: "")
        var names: [String] = []
        if line.hasPrefix("diff --git ") {
            // `a/<name> b/<name>`: both sides, whichever way the separator falls in a name with spaces.
            names += rest.components(separatedBy: " b/").map { $0.hasPrefix("a/") ? String($0.dropFirst(2)) : $0 }
            names.append(rest)
        } else {
            names.append(rest)
        }
        return names.contains { ToolSafetyVerifier.isSensitiveCredentialPath($0) || ToolSafetyVerifier.isSensitiveCredentialPath("/" + $0) }
    }

    /// Whether a shell command text runs `git` as a word (`git log`, `cd x && git show`, `env X=1 git diff`).
    nonisolated static func commandMentionsGit(_ command: String) -> Bool {
        command.range(of: #"(^|[\s;&|(`$])git(\s|$)"#, options: .regularExpression) != nil
    }

    /// git_diff / git_show print file CONTENT, so they are a second way to read `.env` and
    /// key files that read_file refuses (`git_show ref=<commit that added id_rsa>`). Patch
    /// sections for credential paths are replaced by a marker, and the total is capped.
    nonisolated static func filterGitOutput(_ text: String, envProtection: Bool, maxBytes: Int = 200_000) -> String {
        var out = ""
        var skipping = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("diff --") {
                skipping = false
                if envProtection, diffHeaderNamesCredentialFile(line) {
                    skipping = true
                    out += line + "\n[redacted: credential file]\n"
                    continue
                }
            }
            if !skipping { out += line + "\n" }
            if out.utf8.count > maxBytes {
                return String(out.prefix(maxBytes)) + "\n[output truncated]"
            }
        }
        return out.hasSuffix("\n") ? String(out.dropLast()) : out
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

    /// Workspace URL used for libgit2 ops. Subagent implement mode overrides to the worktree.
    private func gitWorkspaceURL() throws -> URL {
        if let override = isolationStack.last {
            return override
        }
        return try primaryGitWorkspaceURL()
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
        do { return Self.filterGitOutput(try GitService.shared.show(at: url, ref: ref, path: path), envProtection: envProtection) }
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
    // Tools that drive the in-app browser. Navigation is gated by
    // SandboxedBrowserManager: loopback + trusted CDNs always; public HTTPS
    // only when the user enables Open Web. Private/LAN hosts stay blocked.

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
        let openWeb = await MainActor.run { agentBrowser.openWebBrowsingEnabled }
        let ok = await MainActor.run { agentBrowser.load(trimmed) }
        if !ok {
            let reason = SandboxedBrowserManager.rejectionReason(for: trimmed, openWebEnabled: openWeb)
            return "[browser_open] rejected: \(trimmed). \(reason). Always allowed: loopback + trusted CDNs. Public HTTPS requires Open Web (Browser panel)."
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
        // The first page of a session can take longer than the usual four seconds while WebKit starts.
        await agentBrowser.waitForPageLoad(timeoutSeconds: 15)
        let title = await MainActor.run { agentBrowser.pageTitle }
        return "Loaded \(trimmed)" + (title.isEmpty ? "" : " — title: \(title)")
    }

    private func executeBrowserScreenshot() async throws -> String {
        // Defensive: if a navigation is still mid-flight (common when the
        // AI fires browser_open immediately followed by browser_screenshot),
        // wait until WebKit finishes loading first. Otherwise the snapshot
        // captures a blank or half-rendered page and the model invents
        // content for it.
        await agentBrowser.waitForPageLoad()

        // Bound takeSnapshot — WKWebView can silently never call its
        // completion handler if the webview isn't hosted in a window yet
        // (e.g. user invoked browser_screenshot before opening the Code
        // Session sheet). Wrap with a 5s timeout so the agentic loop
        // surfaces a clear failure instead of hanging forever on
        // "Running code session...".
        let base64: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.agentBrowser.screenshotPNGBase64() }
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
        return await attachBrowserPNG(base64: base64, toolName: "browser_screenshot", caption: "Screenshot")
    }

    /// Persist a browser PNG to GeneratedImages and attach it to the active
    /// conversation as an assistant image message (vision models get the
    /// bytes next turn). Falls back to an inline data URL if saving fails.
    private func attachBrowserPNG(base64: String, toolName: String, caption: String) async -> String {
        guard let pngData = Data(base64Encoded: base64) else {
            return "[\(toolName)] failed: produced base64 was not valid PNG data"
        }
        let pageURL = await MainActor.run { agentBrowser.currentURL }
        return await attachImagePNG(
            pngData,
            toolName: toolName,
            caption: "\(caption) of \(pageURL.isEmpty ? "the sandboxed browser" : pageURL)",
            subject: pageURL.isEmpty ? "(no URL)" : pageURL,
            modelName: "Ari Sandboxed Browser",
            marker: "screenshot saved"
        )
    }

    /// Attach an image to the active conversation as an assistant image
    /// message, so a vision model is handed the actual pixels on its next turn
    /// (see `ChatView.extractImageAttachmentFilenames`, which reads the marker
    /// out of this result) and the picture persists in the transcript instead
    /// of a multi-megabyte data URL.
    ///
    /// Shared by `browser_screenshot` and `view_image`; falls back to an
    /// inline data URL if the file can't be saved.
    private func attachImagePNG(
        _ pngData: Data,
        toolName: String,
        caption: String,
        subject: String,
        modelName: String,
        marker: String = "image saved"
    ) async -> String {
        let filename: String? = await MainActor.run {
            let isPrivate = self.activeConversationID.flatMap { convID in
                ChatModel.shared.privateConversations.first(where: { $0.id == convID })
            } != nil
            do {
                return try ImageEncryptionHelper.shared.saveGeneratedImage(
                    data: pngData,
                    isPrivate: isPrivate,
                    userPrompt: "\(toolName) of \(subject)",
                    modelName: modelName
                )
            } catch {
                print("⚠️ \(toolName): failed to persist PNG: \(error)")
                return nil
            }
        }

        if let filename = filename {
            await MainActor.run {
                guard let convID = self.activeConversationID,
                      var conv = ChatModel.shared.conversations.first(where: { $0.id == convID })
                        ?? ChatModel.shared.privateConversations.first(where: { $0.id == convID })
                else { return }
                var msg = Message(
                    content: "🖼 \(caption)",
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
            return "[\(marker): \(filename) (~\(kb) KB) — already attached to the conversation. Do not re-include the image data in your reply; the user can see it inline.]"
        }

        // Save failed — fall back to inline data URL so the AI still has
        // SOMETHING visual to reason about. Downstream renderers (the
        // DataURLImageProvider) will display it.
        return "![\(toolName)](data:image/png;base64,\(pngData.base64EncodedString()))"
    }

    private func executeBrowserGetPageText() async throws -> String {
        let text = await agentBrowser.pageText()
        if text.isEmpty {
            return "[browser_get_page_text] empty — no page loaded or document.body has no text yet"
        }
        // Cap at 20k chars so the LLM context isn't blown out by a huge page.
        if text.count > 20_000 {
            return String(text.prefix(20_000)) + "\n\n[truncated at 20000 chars]"
        }
        return text
    }

    private func executeBrowserInfo() async throws -> String {
        await agentBrowser.pageInfo()
    }

    private func executeBrowserScroll(direction: String, amount: Double) async throws -> String {
        await agentBrowser.scroll(direction: direction, amount: amount)
    }

    private func executeBrowserWait(selector: String?, text: String?, timeout: Double) async throws -> String {
        await agentBrowser.waitFor(selector: selector, text: text, timeoutSeconds: timeout)
    }

    private func executeBrowserBack() async throws -> String {
        let ok = await MainActor.run { () -> Bool in
            let m = agentBrowser
            guard m.webView.canGoBack else { return false }
            m.goBack()
            return true
        }
        if !ok { return "[browser_back] nothing to go back to" }
        await agentBrowser.waitForPageLoad()
        let url = await MainActor.run { agentBrowser.currentURL }
        return "Back → \(url.isEmpty ? "(unknown URL)" : url)"
    }

    private func executeBrowserForward() async throws -> String {
        let ok = await MainActor.run { () -> Bool in
            let m = agentBrowser
            guard m.webView.canGoForward else { return false }
            m.goForward()
            return true
        }
        if !ok { return "[browser_forward] nothing to go forward to" }
        await agentBrowser.waitForPageLoad()
        let url = await MainActor.run { agentBrowser.currentURL }
        return "Forward → \(url.isEmpty ? "(unknown URL)" : url)"
    }

    private func executeBrowserSelect(_ target: SandboxedBrowserManager.ElementTarget, value: String?, label: String?) async throws -> String {
        if (value == nil || value?.isEmpty == true) && (label == nil || label?.isEmpty == true) {
            throw ToolError.missingParameter("value or label")
        }
        let r = await agentBrowser.selectOption(target, value: value, label: label)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "NOT_FOUND": return "[browser_select] No element matched \(target.label)"
        case "NOT_SELECT": return "[browser_select] \(target.label) is not a <select> — use browser_form_input or browser_click for custom dropdowns"
        case "OPTION_NOT_FOUND": return "[browser_select] no option matched value/label in \(target.label)"
        default: return r
        }
    }

    private func executeBrowserEval(js: String) async throws -> String {
        let result = await agentBrowser.eval(js)
        return result.isEmpty ? "(no return value)" : result
    }

    private func executeBrowserConsoleLogs(level: String?, clear: Bool) -> String {
        let mgr = agentBrowser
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
            agentBrowser.setRequestedSize(width: nil, height: nil)
            return "Reset browser size to user-controlled (drag handle)."
        }
        agentBrowser.setRequestedSize(width: width, height: height)
        let s = agentBrowser.requestedSize ?? .zero
        return "Resized browser to \(Int(s.width)) × \(Int(s.height))."
    }

    private func executeBrowserZoom(scale: Double) async throws -> String {
        let mgr = agentBrowser
        let result = await mgr.setZoom(scale)
        return "Zoom: \(String(format: "%.0f%%", mgr.zoom * 100)) (\(result))"
    }

    /// The tab the agent is currently driving (`browser_tabs` can repoint it).
    private var agentBrowser: SandboxedBrowserManager { SandboxedBrowserManager.agentTarget }

    /// Element target from `ref` (preferred) or `selector` parameters.
    private func browserTarget(_ call: ToolCall) -> SandboxedBrowserManager.ElementTarget? {
        SandboxedBrowserManager.ElementTarget.from(selector: call.parameters["selector"], ref: call.parameters["ref"])
    }

    private static let refHint = " (refs come from browser_read_page / browser_find and reset when the page navigates)"

    private func executeBrowserClick(_ target: SandboxedBrowserManager.ElementTarget) async throws -> String {
        let r = await agentBrowser.click(target)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "CLICKED": return "Clicked \(target.label)"
        case "NOT_FOUND": return "[browser_click] No element matched \(target.label)\(Self.refHint)"
        default: return "[browser_click] \(r)"
        }
    }

    private func executeBrowserType(_ target: SandboxedBrowserManager.ElementTarget, text: String, submit: Bool) async throws -> String {
        let r = await agentBrowser.type(target, text: text, submit: submit)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "TYPED": return submit ? "Typed into \(target.label) and submitted form" : "Typed into \(target.label)"
        case "NOT_FOUND": return "[browser_type] No element matched \(target.label)\(Self.refHint)"
        case "NOT_TYPABLE": return "[browser_type] \(target.label) is not an input, textarea or contenteditable — try browser_form_input or browser_click"
        default: return "[browser_type] \(r)"
        }
    }

    private func executeBrowserHover(_ target: SandboxedBrowserManager.ElementTarget) async throws -> String {
        let r = await agentBrowser.hover(target)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "NOT_FOUND": return "[browser_hover] No element matched \(target.label)\(Self.refHint)"
        default: return r.hasPrefix("HOVERED") ? "Hovered \(target.label) at \(r.dropFirst(8))" : "[browser_hover] \(r)"
        }
    }

    private func executeBrowserScrollTo(_ target: SandboxedBrowserManager.ElementTarget) async throws -> String {
        let r = await agentBrowser.scrollTo(target)
        switch r.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "NOT_FOUND": return "[browser_scroll_to] No element matched \(target.label)\(Self.refHint)"
        default: return r.hasPrefix("SCROLLED") ? "Scrolled \(target.label) into view — viewport rect \(r.dropFirst(9))" : "[browser_scroll_to] \(r)"
        }
    }

    private func executeBrowserFormInput(_ target: SandboxedBrowserManager.ElementTarget, value: String) async throws -> String {
        let r = await agentBrowser.formInput(target, value: value)
        let t = r.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if t == "NOT_FOUND" { return "[browser_form_input] No element matched \(target.label)\(Self.refHint)" }
        if t.hasPrefix("SET:") { return "Set \(target.label) → \(t.dropFirst(4))" }
        return "[browser_form_input] \(r)"
    }

    private func executeBrowserKey(keys: String, repeatCount: Int) async throws -> String {
        let chords = keys.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init).filter { !$0.isEmpty }
        guard !chords.isEmpty else { throw ToolError.missingParameter("keys") }
        let times = max(1, min(repeatCount, 100))
        var sequence: [String] = []
        for _ in 0..<times { sequence.append(contentsOf: chords) }
        guard sequence.count <= 400 else { throw ToolError.invalidParameter("repeat", "too many key presses (\(sequence.count)); keep keys × repeat ≤ 400") }
        let r = await agentBrowser.pressKeys(sequence)
        return r.hasPrefix("KEYS:") ? "Pressed \(r.dropFirst(5))" : "[browser_key] \(r)"
    }

    private func executeBrowserReadPage(filter: String, maxChars: Int) async throws -> String {
        await agentBrowser.waitForPageLoad()
        let mode = filter.lowercased() == "interactive" ? "interactive" : "all"
        let raw = await agentBrowser.readPage(filter: mode, maxChars: maxChars)
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tree = obj["tree"] as? String else {
            return "[browser_read_page] failed: \(raw.isEmpty ? "no page loaded — call browser_open first" : raw)"
        }
        let title = obj["title"] as? String ?? ""
        let url = obj["url"] as? String ?? ""
        let nodes = (obj["nodes"] as? NSNumber)?.intValue ?? 0
        let shown = (obj["shown"] as? NSNumber)?.intValue ?? 0
        let refs = (obj["refs"] as? NSNumber)?.intValue ?? 0
        var out = "# \(title.isEmpty ? "(untitled)" : title) — \(url)\n# mode=\(mode) nodes=\(nodes) shown=\(shown) interactive=\(refs)"
        if tree.isEmpty {
            return out + "\n(no \(mode == "interactive" ? "interactive " : "")elements found — page may be empty or still rendering; try browser_wait then retry)"
        }
        out += "\n" + tree
        if (obj["truncated"] as? Bool) == true {
            out += "\n[truncated at \(max(500, maxChars)) chars — raise max_chars, use filter=interactive, or browser_find]"
        }
        return out
    }

    private func executeBrowserFind(query: String) async throws -> String {
        await agentBrowser.waitForPageLoad()
        let raw = await agentBrowser.findElements(query: query, limit: 20)
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let matches = obj["matches"] as? [[String: Any]] else {
            return "[browser_find] failed: \(raw.isEmpty ? "no page loaded — call browser_open first" : raw)"
        }
        let total = (obj["total"] as? NSNumber)?.intValue ?? 0
        if matches.isEmpty {
            return "[browser_find] no elements match \"\(query)\" (searched \(total) nodes). Try a shorter query or browser_read_page."
        }
        let lines = matches.compactMap { m -> String? in
            guard let line = m["line"] as? String else { return nil }
            return "- " + line
        }
        return "\(matches.count) match\(matches.count == 1 ? "" : "es") for \"\(query)\"\(matches.count >= 20 ? " (showing first 20)" : ""):\n" + lines.joined(separator: "\n")
    }

    private func executeBrowserNetworkLog(urlPattern: String?, limit: Int, clear: Bool) -> String {
        let mgr = agentBrowser
        var entries = mgr.networkLog
        if let p = urlPattern?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            entries = entries.filter { $0.url.localizedCaseInsensitiveContains(p) }
        }
        let cap = max(1, min(limit, 200))
        let shown = Array(entries.suffix(cap))
        if clear { mgr.clearNetworkLog() }
        if shown.isEmpty {
            return "(no network entries\(urlPattern.map { " matching \"\($0)\"" } ?? "") — fetch/XHR calls are captured from page load onward; reload with browser_open to capture a page's initial requests)"
        }
        func fmtSize(_ n: Int) -> String {
            if n < 0 { return "?" }
            if n < 1024 { return "\(n)B" }
            return "\(n / 1024)KB"
        }
        let rows = shown.map { e -> String in
            let status = e.status == 0 ? (e.error != nil ? "ERR" : "—") : String(e.status)
            let body = e.body != nil ? " body✓" : ""
            let err = e.error.map { " error=\($0.prefix(80))" } ?? ""
            return "\(e.id)  \(status)  \(e.method)  \(e.type)  \(fmtSize(e.size))  \(e.durationMs)ms  \(e.url)\(body)\(err)"
        }
        return "id  status  method  type  size  time  url   (\(shown.count) of \(entries.count)\(clear ? ", buffer cleared" : ""); body✓ = browser_network_body available)\n" + rows.joined(separator: "\n")
    }

    private func executeBrowserNetworkBody(id: String) -> String {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = agentBrowser.networkLog.first(where: { $0.id == key }) else {
            return "[browser_network_body] no captured entry with id \(key) — call browser_network_log for current ids (the buffer keeps the last \(SandboxedBrowserManager.networkLogCap) entries)"
        }
        guard let body = entry.body, !body.isEmpty else {
            return "[browser_network_body] no body captured for \(key) (\(entry.type) \(entry.method) \(entry.url), status \(entry.status), content-type \"\(entry.contentType)\") — only textual fetch/XHR responses are captured"
        }
        var out = "\(entry.method) \(entry.url) → \(entry.status) \(entry.contentType) (\(body.count) chars\(entry.bodyTruncated ? ", truncated at \(SandboxedBrowserManager.networkBodyCap)" : ""))\n"
        out += body
        return out
    }

    private func executeBrowserTabs(action: String, tab: String?, url: String?) async throws -> String {
        let store = BrowserTabStore.shared
        func describe() -> String {
            store.tabs.enumerated().map { i, t in
                let m = t.manager
                var marks: [String] = []
                if m === SandboxedBrowserManager.agentTarget { marks.append("agent") }
                if t.id == store.selectedID { marks.append("visible") }
                let url = m.currentURL.isEmpty ? "(blank)" : m.currentURL
                return "\(i + 1). [\(store.shortID(t))] \(t.title) — \(url)" + (marks.isEmpty ? "" : "  (\(marks.joined(separator: ", ")))")
            }.joined(separator: "\n")
        }
        switch action {
        case "list", "":
            return describe()
        case "create", "new", "open":
            let t = store.addTab()
            SandboxedBrowserManager.agentTarget = t.manager
            var out = "Created \(store.shortID(t)); it is now the agent's target tab."
            if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                out += "\n" + (try await executeBrowserOpen(url: url))
            }
            return out + "\n\n" + describe()
        case "select", "switch", "focus":
            guard let t = store.tab(matching: tab) else {
                throw ToolError.invalidParameter("tab", "no tab matches \"\(tab ?? "")\". Tabs:\n\(describe())")
            }
            store.select(t.id)
            SandboxedBrowserManager.agentTarget = t.manager
            return "Selected \(store.shortID(t)) — \(t.manager.currentURL.isEmpty ? "(blank)" : t.manager.currentURL)\n\n\(describe())"
        case "close":
            guard let t = store.tab(matching: tab) else {
                throw ToolError.invalidParameter("tab", "no tab matches \"\(tab ?? "")\". Tabs:\n\(describe())")
            }
            if t.manager.isPrimary {
                return "[browser_tabs] the primary tab cannot be closed — select another tab or navigate it instead.\n\n\(describe())"
            }
            store.closeTab(t.id)
            return "Closed \(store.shortID(t)).\n\n\(describe())"
        default:
            throw ToolError.invalidParameter("action", "expected list | create | select | close")
        }
    }

    /// Result strings our browser tools use to signal failure (they never throw
    /// for page-level problems so the model can read the reason).
    nonisolated static func isBrowserFailureResult(_ r: String) -> Bool {
        let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("[browser_") || t.hasPrefix("timeout after") || t.hasPrefix("[JS error]")
    }

    /// Parse a browser_batch `actions` array into ToolCalls. Shared with the
    /// safety verifier so approval is decided on the same steps that run.
    nonisolated static func parseBrowserBatch(_ json: String) -> [ToolCall]? {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        func flatten(_ v: Any) -> String {
            if let s = v as? String { return s }
            if let b = v as? Bool { return b ? "true" : "false" }
            if let n = v as? NSNumber { return n.stringValue }
            if JSONSerialization.isValidJSONObject(v),
               let d = try? JSONSerialization.data(withJSONObject: v),
               let s = String(data: d, encoding: .utf8) { return s }
            return String(describing: v)
        }
        return arr.map { dict in
            var name = (dict["tool"] as? String) ?? (dict["name"] as? String) ?? ""
            if !name.hasPrefix("browser_") && !name.isEmpty { name = "browser_" + name }
            let source = (dict["input"] as? [String: Any]) ?? (dict["params"] as? [String: Any]) ?? (dict["parameters"] as? [String: Any]) ?? dict
            var params: [String: String] = [:]
            for (k, v) in source where !["tool", "name", "input", "params", "parameters"].contains(k) {
                params[k] = flatten(v)
            }
            return ToolCall(tool: name, parameters: params)
        }
    }

    private func executeBrowserBatch(actionsJSON: String) async throws -> String {
        guard let steps = Self.parseBrowserBatch(actionsJSON) else {
            throw ToolError.invalidParameter("actions", "must be a JSON array of {\"tool\": \"browser_*\", ...} objects")
        }
        guard !steps.isEmpty else { return "browser_batch: no actions provided." }
        guard steps.count <= 25 else { throw ToolError.invalidParameter("actions", "max 25 steps per batch (got \(steps.count))") }
        var results: [String] = []
        for (i, step) in steps.enumerated() {
            let label = "[\(i + 1)/\(steps.count)] \(step.tool) \(step.description)"
            if step.tool == "browser_batch" {
                results.append("\(label)\n[browser_batch] nested batches are not allowed — stopped; \(steps.count - i - 1) remaining step(s) skipped.")
                break
            }
            guard step.tool.hasPrefix("browser_"), Self.builtInTools.contains(step.tool) else {
                results.append("\(label)\n[browser_batch] '\(step.tool)' is not a browser tool — stopped; \(steps.count - i - 1) remaining step(s) skipped.")
                break
            }
            do {
                let r = try await executeTool(step)
                results.append("\(label)\n\(r)")
                if Self.isBrowserFailureResult(r) {
                    results.append("Stopped at step \(i + 1); \(steps.count - i - 1) remaining step(s) skipped.")
                    break
                }
            } catch {
                results.append("\(label)\n[error] \(error.localizedDescription)\nStopped at step \(i + 1); \(steps.count - i - 1) remaining step(s) skipped.")
                break
            }
        }
        return results.joined(separator: "\n---\n")
    }

    private func executeBrowserZoomRegion(rect: CGRect, scale: Double) async throws -> String {
        guard rect.width >= 4, rect.height >= 4 else {
            throw ToolError.invalidParameter("width/height", "region must be at least 4×4 CSS px")
        }
        await agentBrowser.waitForPageLoad()
        let base64: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.agentBrowser.screenshotPNGBase64(rect: rect, scale: scale) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let base64 else {
            let bounds = agentBrowser.webView.bounds
            return "[browser_zoom_region] failed: could not snapshot \(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))×\(Int(rect.height)) — the viewport is \(Int(bounds.width))×\(Int(bounds.height)) CSS px; keep the region inside it (browser_info reports innerHeight)."
        }
        let r = await attachBrowserPNG(base64: base64, toolName: "browser_zoom_region",
                                       caption: "Zoomed region \(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))×\(Int(rect.height)) ×\(String(format: "%.1f", max(0.5, min(scale, 4))))")
        return r
    }

    /// Generate a unified diff output between two arrays of lines
    private func generateUnifiedDiff(oldLines: [String], newLines: [String], oldName: String, newName: String, contextLines: Int) -> String {
        // LCS table
        let m = oldLines.count
        let n = newLines.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        if m > 0 && n > 0 {
            for i in 1...m {
                for j in 1...n {
                    dp[i][j] = oldLines[i - 1] == newLines[j - 1]
                        ? dp[i - 1][j - 1] + 1
                        : max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }

        // Backtrack to operations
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
            } else {
                ops.append(.delete(oldLines[i - 1]))
                i -= 1
            }
        }
        ops.reverse()

        // Old/new line counts consumed before each op → real hunk line numbers.
        var oldBefore: [Int] = [], newBefore: [Int] = []
        var o = 0, nw = 0
        for op in ops {
            oldBefore.append(o); newBefore.append(nw)
            switch op {
            case .equal: o += 1; nw += 1
            case .delete: o += 1
            case .insert: nw += 1
            }
        }

        let changeIndices = ops.indices.filter { if case .equal = ops[$0] { return false }; return true }
        guard let firstChange = changeIndices.first else { return "" }

        // Group changes whose gap of unchanged lines is small enough to share context.
        var groups: [(first: Int, last: Int)] = []
        var groupStart = firstChange, prev = firstChange
        for idx in changeIndices.dropFirst() {
            if idx - prev - 1 > contextLines * 2 {
                groups.append((groupStart, prev))
                groupStart = idx
            }
            prev = idx
        }
        groups.append((groupStart, prev))

        var output = "--- \(oldName)\n+++ \(newName)\n"
        for g in groups {
            let lo = max(0, g.first - contextLines)
            let hi = min(ops.count - 1, g.last + contextLines)
            var lines: [String] = []
            var oldCount = 0, newCount = 0
            for k in lo...hi {
                switch ops[k] {
                case .equal(let l): lines.append(" \(l)"); oldCount += 1; newCount += 1
                case .delete(let l): lines.append("-\(l)"); oldCount += 1
                case .insert(let l): lines.append("+\(l)"); newCount += 1
                }
            }
            let oldStart = oldCount == 0 ? oldBefore[lo] : oldBefore[lo] + 1
            let newStart = newCount == 0 ? newBefore[lo] : newBefore[lo] + 1
            output += "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@\n"
            output += lines.joined(separator: "\n") + "\n"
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
    case invalidParameter(String, String)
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
        case .invalidParameter(let name, let why):
            return "Invalid parameter '\(name)': \(why)"
        case .unknownTool(let tool, let suggestion):
            #if os(macOS)
            let availableTools = "read_file, write_file, edit_file, list_files, run_command, web_search, web_fetch, search_files, diff_files, git_diff, git_status, git_log, git_show, git_add, git_commit, git_checkout, git_stash, git_push, git_pull, browser_open, browser_screenshot, browser_get_page_text, browser_info, browser_scroll, browser_wait, browser_back, browser_forward, browser_select, browser_eval, browser_console_logs, browser_resize, browser_zoom, browser_click, browser_type, browser_read_page, browser_find, browser_hover, browser_form_input, browser_key, browser_scroll_to, browser_network_log, browser_network_body, browser_tabs, browser_batch, browser_zoom_region, undo_edit, patch, multiedit, glob, todoread, todowrite, memory_list, memory_search, memory_add, memory_delete, memory_update, document_read, document_create, view_image, image_info, image_resize, image_convert, image_adjust, app_open, reveal_in_finder, lsp, batch, skill, task"
            #else
            let availableTools = "read_file, write_file, edit_file, list_files, web_search, web_fetch, search_files, diff_files, git_diff, git_status, git_log, git_show, git_add, git_commit, git_checkout, git_stash, git_push, git_pull, browser_open, browser_screenshot, browser_get_page_text, browser_info, browser_scroll, browser_wait, browser_back, browser_forward, browser_select, browser_eval, browser_console_logs, browser_resize, browser_zoom, browser_click, browser_type, browser_read_page, browser_find, browser_hover, browser_form_input, browser_key, browser_scroll_to, browser_network_log, browser_network_body, browser_tabs, browser_batch, browser_zoom_region, undo_edit, patch, multiedit, glob, todoread, todowrite, memory_list, memory_search, memory_add, memory_delete, memory_update, document_read, document_create, view_image, image_info, image_resize, image_convert, image_adjust, batch, skill, task — no shell (run_command) or lsp on iOS"
            #endif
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
