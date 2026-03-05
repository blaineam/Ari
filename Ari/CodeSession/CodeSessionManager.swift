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
#endif

#if os(macOS)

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

    /// One ShellExecutor per workspace URL (uses that workspace as working directory)
    private var shellExecutors: [URL: ShellExecutor] = [:]

    /// Bookmarks per workspace URL, keyed by conversation+url
    private var workspaceBookmarks: [URL: Data] = [:]

    /// URLSession for web fetching
    private lazy var webSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    private let autoApproveReadsKey = "CodeSession_AutoApproveReads"
    private let autoApproveWorkspaceEditsKey = "CodeSession_AutoApproveWorkspaceEdits"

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

    private init() {
        if !UserDefaults.standard.contains(key: autoApproveReadsKey) {
            UserDefaults.standard.set(true, forKey: autoApproveReadsKey)
        }
        if !UserDefaults.standard.contains(key: autoApproveWorkspaceEditsKey) {
            UserDefaults.standard.set(true, forKey: autoApproveWorkspaceEditsKey)
        }
    }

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
    func switchToConversation(_ conversation: Conversation?) {
        // Stop accessing all old workspaces
        for manager in workspaceManagers.values {
            manager.stopAccessing()
        }

        // Clear transient state
        pendingToolCalls.removeAll()
        executedResults.removeAll()
        isExecutingTool = false
        workspaceManagers.removeAll()
        shellExecutors.removeAll()
        workspaceBookmarks.removeAll()

        guard let conv = conversation else {
            isActive = false
            workspaceURLs = []
            activeConversationID = nil
            return
        }

        activeConversationID = conv.id
        isActive = conv.codeSessionIsActive

        // Restore workspaces from conversation paths
        let paths = conv.codeSessionWorkspacePaths
        var restoredURLs: [URL] = []

        for path in paths {
            let url = URL(fileURLWithPath: path)
            // Try new key first, then legacy key
            let bookmark = UserDefaults.standard.data(forKey: bookmarkKey(for: conv.id, url: url))
                ?? UserDefaults.standard.data(forKey: legacyBookmarkKey(for: conv.id))

            if let bookmark = bookmark {
                if restoreWorkspace(from: bookmark, expectedURL: url) {
                    restoredURLs.append(url)
                } else {
                    restoredURLs.append(url) // Show path even if access failed
                }
            } else {
                restoredURLs.append(url) // Path set but no bookmark
            }
        }

        workspaceURLs = restoredURLs
        print("📂 Code session switched to conversation \(conv.id): active=\(isActive), workspaces=\(workspaceURLs.map(\.lastPathComponent))")
    }

    // MARK: - Workspace Management

    /// Select a workspace folder to ADD to the current conversation via NSOpenPanel
    func selectWorkspace(for conversationID: UUID, chatModel: ChatModel) {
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
                options: .withSecurityScope,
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
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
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
        isActive = false
        pendingToolCalls.removeAll()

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

    // MARK: - System Prompt

    func getSystemPromptAddition() -> String {
        guard isActive, !workspaceURLs.isEmpty else { return "" }

        let workspaceList = workspaceURLs.enumerated().map { (i, url) in
            "  \(i + 1). \(url.lastPathComponent)/ (\(url.path))"
        }.joined(separator: "\n")

        return """

        You are an AI coding assistant with access to the user's workspace(s):
        \(workspaceList)

        ## Tool Usage Format

        IMPORTANT: To use a tool, you MUST output a JSON object containing a "tool" field. Example:

        {"tool": "read_file", "path": "src/main.swift"}

        The JSON must be valid and self-contained on its own lines. Each tool call should have the "tool" field first, followed by the tool's parameters. Do NOT wrap tool calls in markdown backticks or code fences.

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

        ## Rules
        - Always explain what you're about to do before using a tool.
        - Use one tool at a time and wait for the result before proceeding.
        - For write_file, properly escape newlines (\\n), quotes (\\"), and backslashes (\\\\) in the content field.
        - For edit_file, the search string must match the file content exactly.
        - File paths are relative to the workspace root. If multiple workspaces are available, paths are matched against each workspace in order.
        - Use web_search to find documentation, examples, or solutions. Use web_fetch to read a specific page.
        - Use search_files to find code patterns, function definitions, or usage across the codebase.
        \(mcpToolsPromptSection())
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

    /// Parse tool calls from LLM output and queue them.
    func parseAndQueueToolCalls(from output: String) -> [ToolCall] {
        let calls = ToolCallParser.parse(from: output)
        for call in calls {
            var queued = call

            if autoApproveReads && call.isReadOnly {
                queued.status = .approved
            } else if autoApproveWorkspaceEdits && (call.tool == "write_file" || call.tool == "edit_file") {
                if let path = call.parameters["path"],
                   isPathStrictlyConfinedToAnyWorkspace(path) {
                    queued.status = .approved
                    print("🛠️ [CodeSession] Auto-approved \(call.tool) — path '\(path)' is strictly confined")
                } else {
                    print("🛠️ [CodeSession] Manual approval required for \(call.tool) — path not strictly confined")
                }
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

    /// Execute approved tool calls and return results
    func executeApprovedToolCalls() async -> [ToolCallResult] {
        var results: [ToolCallResult] = []
        isExecutingTool = true

        let approved = pendingToolCalls.filter { $0.status == .approved }

        for call in approved {
            if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
                pendingToolCalls[index].status = .executing
            }

            let startTime = Date()
            var result: ToolCallResult

            do {
                let output = try await executeTool(call)
                result = ToolCallResult(
                    toolCallID: call.id,
                    tool: call.tool,
                    success: true,
                    output: output,
                    duration: Date().timeIntervalSince(startTime)
                )
            } catch {
                result = ToolCallResult(
                    toolCallID: call.id,
                    tool: call.tool,
                    success: false,
                    output: "",
                    error: error.localizedDescription,
                    duration: Date().timeIntervalSince(startTime)
                )
            }

            if let index = pendingToolCalls.firstIndex(where: { $0.id == call.id }) {
                pendingToolCalls[index].status = result.success ? .completed : .failed
            }

            executedResults.append(result)
            results.append(result)
        }

        pendingToolCalls.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .rejected }
        isExecutingTool = false
        return results
    }

    private func executeTool(_ call: ToolCall) async throws -> String {
        switch call.tool {
        case "read_file":
            guard let path = call.parameters["path"] else {
                throw ToolError.missingParameter("path")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }
            let startLine = call.parameters["start_line"].flatMap { Int($0) }
            let endLine = call.parameters["end_line"].flatMap { Int($0) }
            return try workspace.readFile(relativePath: path, startLine: startLine, endLine: endLine)

        case "write_file":
            guard let path = call.parameters["path"],
                  let content = call.parameters["content"] else {
                throw ToolError.missingParameter("path and content")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }
            try workspace.writeFile(relativePath: path, content: content)
            return "File written successfully: \(path)"

        case "edit_file":
            guard let path = call.parameters["path"],
                  let search = call.parameters["search"],
                  let replace = call.parameters["replace"] else {
                throw ToolError.missingParameter("path, search, and replace")
            }
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }
            let (_, newContent) = try workspace.editFile(relativePath: path, search: search, replace: replace)
            let lineCount = newContent.components(separatedBy: "\n").count
            return "File edited successfully: \(path) (\(lineCount) lines)"

        case "list_files":
            let path = call.parameters["path"] ?? "."
            let recursive = call.parameters["recursive"] == "true"
            guard let (workspace, _) = findWorkspace(for: path) else {
                throw ToolError.noWorkspace
            }
            let files = try workspace.listFiles(relativePath: path, recursive: recursive)
            return files.map { info in
                let prefix = info.isDirectory ? "📁 " : "   "
                let size = info.isDirectory ? "" : " (\(ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)))"
                return "\(prefix)\(info.relativePath)\(size)"
            }.joined(separator: "\n")

        case "run_command":
            guard let command = call.parameters["command"] else {
                throw ToolError.missingParameter("command")
            }
            guard let executor = findShellExecutor() else {
                throw ToolError.noShellExecutor
            }
            let timeout = TimeInterval(call.parameters["timeout"] ?? "30") ?? 30
            let result = try await executor.execute(command: command, timeout: min(timeout, 300))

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
            return try await executeWebSearch(query: query)

        case "web_fetch":
            guard let urlString = call.parameters["url"] else {
                throw ToolError.missingParameter("url")
            }
            return try await executeWebFetch(urlString: urlString)

        case "search_files":
            guard let pattern = call.parameters["pattern"] else {
                throw ToolError.missingParameter("pattern")
            }
            let searchPath = call.parameters["path"] ?? "."
            let filePattern = call.parameters["file_pattern"]
            let maxResults = Int(call.parameters["max_results"] ?? "50") ?? 50
            return try executeSearchFiles(pattern: pattern, path: searchPath, filePattern: filePattern, maxResults: maxResults)

        case "diff_files":
            guard let path1 = call.parameters["path1"] else {
                throw ToolError.missingParameter("path1")
            }
            let path2 = call.parameters["path2"]
            let content = call.parameters["content"]
            return try executeDiffFiles(path1: path1, path2: path2, content: content)

        default:
            // Check if it's an MCP tool call (prefixed with "mcp:")
            if call.tool.hasPrefix("mcp:") {
                let mcpToolName = String(call.tool.dropFirst(4))
                return try await executeMCPTool(toolName: mcpToolName, parameters: call.parameters)
            }
            throw ToolError.unknownTool(call.tool)
        }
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

    /// Fetch a web page and return its text content (HTML stripped)
    private func executeWebFetch(urlString: String) async throws -> String {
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

        // Strip HTML tags and decode entities to get plain text
        let text = stripHTML(html)

        // Truncate to reasonable length for LLM context
        let maxLength = 12000
        if text.count > maxLength {
            return String(text.prefix(maxLength)) + "\n\n[Content truncated at \(maxLength) characters. Use web_search to find more specific pages.]"
        }

        return text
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
    case unknownTool(String)
    case noShellExecutor
    case noWorkspace
    case webError(String)
    case mcpToolError(String)

    var errorDescription: String? {
        switch self {
        case .missingParameter(let params):
            return "Missing required parameter(s): \(params)"
        case .unknownTool(let tool):
            return "Unknown tool: \(tool)"
        case .noShellExecutor:
            return "Shell executor not available"
        case .noWorkspace:
            return "No workspace available — select a workspace folder first"
        case .webError(let msg):
            return "Web error: \(msg)"
        case .mcpToolError(let msg):
            return "MCP tool error: \(msg)"
        }
    }
}

// MARK: - UserDefaults Extension

private extension UserDefaults {
    func contains(key: String) -> Bool {
        object(forKey: key) != nil
    }
}

#endif
