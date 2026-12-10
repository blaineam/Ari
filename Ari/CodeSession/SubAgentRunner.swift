//
//  SubAgentRunner.swift
//  Ari
//
//  Multi-agent Code Session helpers:
//  - research: fast read-only subagent on the shared workspace
//  - implement: writable subagent isolated in a git worktree under
//    `.ari/worktrees/<id>` on a private `ari/agent/*` branch
//
//  No auto-merge and no push from implement agents — parent/user reviews.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Spec / state

enum SubAgentMode: String, Sendable {
    case research
    case implement

    static func parse(_ raw: String?) -> SubAgentMode {
        switch (raw ?? "research").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "implement", "impl", "write", "code", "worktree":
            return .implement
        default:
            return .research
        }
    }
}

struct SubAgentSpec: Sendable {
    var description: String
    var prompt: String
    var mode: SubAgentMode
    var branch: String?
    var baseRef: String?
    var maxIterations: Int

    static func from(parameters: [String: String], description: String, prompt: String) -> SubAgentSpec {
        let mode = SubAgentMode.parse(parameters["mode"])
        let defaultMax = mode == .implement ? 25 : 10
        let requested = Int(parameters["max_iterations"] ?? "") ?? defaultMax
        let cap = mode == .implement ? 40 : 15
        return SubAgentSpec(
            description: description,
            prompt: prompt,
            mode: mode,
            branch: parameters["branch"],
            baseRef: parameters["base_ref"] ?? parameters["baseRef"],
            maxIterations: min(max(1, requested), cap)
        )
    }
}

struct SubAgentRunState: Identifiable, Sendable {
    enum Status: String, Sendable {
        case running, completed, failed, cancelled
    }

    struct Step: Identifiable, Sendable {
        let id: UUID
        let tool: String
        let summary: String
        let success: Bool
    }

    let id: UUID
    var description: String
    var mode: SubAgentMode
    var status: Status
    var worktreePath: String?
    var branch: String?
    var currentTool: String?
    var iteration: Int
    var lastError: String?
    /// Recent nested tool steps (capped) for UI.
    var steps: [Step]
}

// MARK: - Registry (UI)

@MainActor
final class SubAgentRegistry: ObservableObject {
    static let shared = SubAgentRegistry()

    @Published private(set) var active: [SubAgentRunState] = []

    private init() {}

    @discardableResult
    func begin(description: String, mode: SubAgentMode, worktreePath: String? = nil, branch: String? = nil) -> UUID {
        let id = UUID()
        active.insert(
            SubAgentRunState(
                id: id,
                description: description,
                mode: mode,
                status: .running,
                worktreePath: worktreePath,
                branch: branch,
                currentTool: nil,
                iteration: 0,
                lastError: nil,
                steps: []
            ),
            at: 0
        )
        // Cap published list
        if active.count > 12 { active = Array(active.prefix(12)) }
        return id
    }

    func update(_ id: UUID, tool: String?, iteration: Int) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        active[i].currentTool = tool
        active[i].iteration = iteration
    }

    func appendStep(_ id: UUID, tool: String, summary: String, success: Bool) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        active[i].steps.append(
            SubAgentRunState.Step(id: UUID(), tool: tool, summary: summary, success: success)
        )
        if active[i].steps.count > 12 {
            active[i].steps = Array(active[i].steps.suffix(12))
        }
    }

    func finish(_ id: UUID, status: SubAgentRunState.Status, error: String? = nil) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        active[i].status = status
        active[i].currentTool = nil
        active[i].lastError = error
        // Drop finished rows after a short while from the "active" strip — keep for a bit for UI
        let snapshot = id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            active.removeAll { $0.id == snapshot && $0.status != .running }
        }
    }

    var runningCount: Int { active.filter { $0.status == .running }.count }

    var runningImplementCount: Int {
        active.filter { $0.status == .running && $0.mode == .implement }.count
    }
}

// MARK: - Preferences

enum SubAgentPreferences {
    static let pruneOnDeactivateKey = "CodeSession_PruneWorktreesOnDeactivate"
    static let maxImplementKey = "CodeSession_MaxImplementSubagents"
    static let maxResearchKey = "CodeSession_MaxResearchSubagents"
    /// Upper bound for concurrent implement subagents (isolated worktrees).
    static let maxImplementCap = 8
    static let maxResearchCap = 12

    static var pruneOnDeactivate: Bool {
        get {
            if UserDefaults.standard.object(forKey: pruneOnDeactivateKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: pruneOnDeactivateKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: pruneOnDeactivateKey) }
    }

    static var maxConcurrentImplement: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: maxImplementKey)
            if v <= 0 { return 2 }
            return min(maxImplementCap, max(1, v))
        }
        set { UserDefaults.standard.set(min(maxImplementCap, max(1, newValue)), forKey: maxImplementKey) }
    }

    static var maxConcurrentResearch: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: maxResearchKey)
            if v <= 0 { return 4 }
            return min(maxResearchCap, max(1, v))
        }
        set { UserDefaults.standard.set(min(maxResearchCap, max(1, newValue)), forKey: maxResearchKey) }
    }

    /// Short setup walkthrough for the Code Session settings UI.
    static var setupWalkthrough: String {
        """
        How multi-agent works in Ari
        1. Keep a Code Session active on a git workspace.
        2. Ask the model to use the `task` tool (can fire several in one turn for parallel work):
           • mode=research — read-only exploration of the main tree (up to \(maxResearchCap) concurrent)
           • mode=implement — writes in an isolated worktree under .ari/worktrees/ (up to \(maxImplementCap) concurrent)
        3. Raise the concurrent sliders below when you want more agents at once.
        4. Watch live agents in the Activity sidebar “Agents” strip.
        5. Review implement branches, merge with worktree_merge (approval), then worktree_prune.

        Parallelism: read-only tools + research tasks fan out in a TaskGroup. Implement agents run concurrently up to the slider, each in its own worktree. The parent chat is still turn-based after the batch finishes.
        """
    }
}

// MARK: - Observable numeric settings (SwiftUI-bindable)

/// Published store for Code Session number fields. Static UserDefaults alone
/// does not invalidate views — steppers looked stuck without this.
@MainActor
final class CodeSessionNumericSettings: ObservableObject {
    static let shared = CodeSessionNumericSettings()

    @Published var maxImplement: Int {
        didSet {
            let clamped = min(SubAgentPreferences.maxImplementCap, max(1, maxImplement))
            if maxImplement != clamped { maxImplement = clamped; return }
            UserDefaults.standard.set(clamped, forKey: SubAgentPreferences.maxImplementKey)
        }
    }

    @Published var maxResearch: Int {
        didSet {
            let clamped = min(SubAgentPreferences.maxResearchCap, max(1, maxResearch))
            if maxResearch != clamped { maxResearch = clamped; return }
            UserDefaults.standard.set(clamped, forKey: SubAgentPreferences.maxResearchKey)
        }
    }

    @Published var maxAgenticIterations: Int {
        didSet {
            let clamped = min(500, max(10, maxAgenticIterations))
            if maxAgenticIterations != clamped {
                maxAgenticIterations = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "CodeSession_MaxAgenticIterations")
        }
    }

    @Published var pruneOnDeactivate: Bool {
        didSet {
            UserDefaults.standard.set(pruneOnDeactivate, forKey: SubAgentPreferences.pruneOnDeactivateKey)
        }
    }

    private init() {
        maxImplement = SubAgentPreferences.maxConcurrentImplement
        maxResearch = SubAgentPreferences.maxConcurrentResearch
        maxAgenticIterations = CodeSessionManager.maxAgenticIterations
        pruneOnDeactivate = SubAgentPreferences.pruneOnDeactivate
    }
}

// MARK: - Tool policies

enum SubAgentToolPolicy {
    static let researchTools: Set<String> = [
        "read_file", "list_files", "search_files", "glob",
        "web_search", "web_fetch", "batch",
        "git_status", "git_diff", "git_log", "git_show"
    ]

    static let implementTools: Set<String> = researchTools.union([
        "write_file", "edit_file", "multiedit", "patch", "undo_edit",
        "git_add", "git_commit"
        // intentionally no git_push / git_pull / git_checkout / git_stash / run_command / nested task
    ])

    static func allowed(for mode: SubAgentMode) -> Set<String> {
        mode == .implement ? implementTools : researchTools
    }
}

// MARK: - Runner

@MainActor
enum SubAgentRunner {

    /// Max concurrent implement worktrees (UserDefaults; default 2).
    static var maxConcurrentImplement: Int { SubAgentPreferences.maxConcurrentImplement }

    static func run(spec: SubAgentSpec, manager: CodeSessionManager) async throws -> String {
        guard !manager.workspaceURLs.isEmpty else {
            throw ToolError.noWorkspace
        }

        if spec.mode == .implement {
            if SubAgentRegistry.shared.runningImplementCount >= maxConcurrentImplement {
                return """
                [Task: \(spec.description)] mode=implement
                Rejected: too many implement subagents already running (max \(maxConcurrentImplement)).
                Wait for one to finish, or use mode=research.
                [End Task]
                """
            }
            return try await runImplement(spec: spec, manager: manager)
        } else {
            return try await runResearch(spec: spec, manager: manager)
        }
    }

    /// nil when the conversation may not send text to a cloud provider (round 17) or no conversation's route is in scope (round 18): see
    /// `CodeSessionManager.SubagentRoute`. The bot is created with the route of the call tree this runs in, never a manager-wide value or the global selection.
    private static func makeSubBot(manager: CodeSessionManager) -> Bot? {
        guard let route = CodeSessionManager.subagentRoute, let provider = route.provider else { return nil }
        let subBot = Bot(nil, false, nil, false, history: [], forceCloudModel: true)
        subBot.applyOverrideSettings(provider: provider, model: route.model)
        return subBot
    }

    // MARK: Research

    private static func runResearch(spec: SubAgentSpec, manager: CodeSessionManager) async throws -> String {
        let runningResearch = SubAgentRegistry.shared.active.filter {
            $0.status == .running && $0.mode == .research
        }.count
        if runningResearch >= SubAgentPreferences.maxConcurrentResearch {
            return """
            [Task: \(spec.description)] mode=research
            Rejected: too many research subagents already running (max \(SubAgentPreferences.maxConcurrentResearch)).
            Wait for one to finish, or raise Max concurrent research agents in Code Session settings.
            [End Task]
            """
        }

        let runID = SubAgentRegistry.shared.begin(description: spec.description, mode: .research)
        defer {
            if SubAgentRegistry.shared.active.contains(where: { $0.id == runID && $0.status == .running }) {
                SubAgentRegistry.shared.finish(runID, status: .completed)
            }
        }

        let workspaceList = manager.workspaceURLs.enumerated().map { (i, url) in
            "  \(i + 1). \(url.lastPathComponent)/ (\(url.path))"
        }.joined(separator: "\n")

        let systemPrompt = """
        You are a research sub-agent. Your ONLY task is: \(spec.description)

        You have READ-ONLY access to the workspace(s):
        \(workspaceList)

        ## Available Tools (read-only)
        {"tool": "read_file", "path": "relative/path"}
        {"tool": "list_files", "path": ".", "recursive": "false"}
        {"tool": "search_files", "pattern": "regex", "path": ".", "file_pattern": "*.swift"}
        {"tool": "glob", "pattern": "**/*.swift"}
        {"tool": "web_search", "query": "…"}
        {"tool": "web_fetch", "url": "https://…"}
        {"tool": "git_status"}
        {"tool": "git_diff"}
        {"tool": "git_log", "limit": "20"}
        {"tool": "git_show", "ref": "HEAD"}
        {"tool": "batch", "calls": [{"tool": "read_file", "path": "…"}]}

        ## Rules
        - READ-ONLY. No writes, no commits, no shell, no nested task.
        - Prefer native function/tool calling when tools are registered; plain JSON {"tool":…} also works.
        - When done, answer in plain text with no tool calls.
        - Be concise. Max \(spec.maxIterations) iterations.
        """

        let allow = SubAgentToolPolicy.researchTools
        let nativeTools = CodeSessionNativeTools.openAICompatibleToolDefinitions(
            includeMCP: false,
            allowed: allow
        )

        do {
            let answer = try await manager.withSubagentContext(
                allowlist: allow,
                systemPrompt: systemPrompt,
                nativeTools: nativeTools
            ) {
                try await runLoop(
                    spec: spec,
                    manager: manager,
                    runID: runID,
                    systemPrompt: systemPrompt,
                    allowedTools: allow,
                    multiToolsPerTurn: true
                )
            }
            SubAgentRegistry.shared.finish(runID, status: .completed)
            return "[Task: \(spec.description)] mode=research\n\(answer)\n[End Task]"
        } catch is CancellationError {
            SubAgentRegistry.shared.finish(runID, status: .cancelled)
            return "[Task '\(spec.description)' was cancelled]"
        } catch {
            SubAgentRegistry.shared.finish(runID, status: .failed, error: error.localizedDescription)
            throw error
        }
    }

    // MARK: Implement (worktree)

    private static func runImplement(spec: SubAgentSpec, manager: CodeSessionManager) async throws -> String {
        let mainURL: URL
        do {
            mainURL = try manager.primaryGitWorkspaceURL()
        } catch {
            return """
            [Task: \(spec.description)] mode=implement
            Failed: \(error.localizedDescription)
            Open a git repository as the first Code Session workspace, or use mode=research.
            [End Task]
            """
        }

        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let created: GitService.CreatedWorktree
        do {
            created = try GitService.shared.addWorktree(
                at: mainURL,
                name: shortID,
                branch: spec.branch,
                baseRef: spec.baseRef
            )
        } catch {
            return """
            [Task: \(spec.description)] mode=implement
            Failed to create worktree: \(error.localizedDescription)
            [End Task]
            """
        }

        let runID = SubAgentRegistry.shared.begin(
            description: spec.description,
            mode: .implement,
            worktreePath: created.path.path,
            branch: created.branch
        )

        let relativePath = "\(GitService.ariWorktreesRelativePath)/\(created.name)"
        let systemPrompt = """
        You are an implementation sub-agent in an ISOLATED git worktree.

        Task: \(spec.description)

        ## Isolation
        - Worktree path (workspace root for all file tools): \(created.path.path)
        - Relative from main repo: \(relativePath)
        - Branch: \(created.branch) (created from \(created.baseRef))
        - The user's main working tree is NOT modified by your file edits.
        - You MUST NOT push, pull, force-checkout other branches, or spawn nested tasks.

        ## Available tools
        Files: read_file, list_files, search_files, glob, write_file, edit_file, multiedit, patch, undo_edit, batch
        Git (local only): git_status, git_diff, git_log, git_show, git_add, git_commit
        Web: web_search, web_fetch

        ## Rules
        - Paths are relative to THIS worktree root (not the parent repo root).
        - Prefer edit_file / multiedit / patch over full write_file rewrites.
        - Read a file before editing it.
        - Prefer native function/tool calling when tools are registered; plain JSON also works.
        - Commit logical chunks with clear messages when you finish a unit of work.
        - When done, respond in plain text summarizing what you changed (no tool calls).
        - Max \(spec.maxIterations) iterations.
        """

        let allow = SubAgentToolPolicy.implementTools
        let nativeTools = CodeSessionNativeTools.openAICompatibleToolDefinitions(
            includeMCP: false,
            allowed: allow
        )

        do {
            let answer = try await manager.withIsolatedWorkspace(created.path) {
                try await manager.withSubagentContext(
                    allowlist: allow,
                    systemPrompt: systemPrompt,
                    nativeTools: nativeTools
                ) {
                    try await runLoop(
                        spec: spec,
                        manager: manager,
                        runID: runID,
                        systemPrompt: systemPrompt,
                        allowedTools: allow,
                        multiToolsPerTurn: true
                    )
                }
            }

            var statusBlob = ""
            var logBlob = ""
            if let st = try? GitService.shared.status(at: created.path) {
                statusBlob = st
            }
            if let lg = try? GitService.shared.log(at: created.path, limit: 8, path: nil, ref: nil) {
                logBlob = lg
            }

            SubAgentRegistry.shared.finish(runID, status: .completed)
            return """
            [Task: \(spec.description)] mode=implement
            branch: \(created.branch)
            worktree: \(relativePath)
            name: \(created.name)
            base: \(created.baseRef)

            ## Agent summary
            \(answer)

            ## git status (worktree)
            \(statusBlob.isEmpty ? "(unavailable)" : statusBlob)

            ## recent commits (worktree)
            \(logBlob.isEmpty ? "(unavailable)" : logBlob)

            ## How to integrate
            Main working tree is unchanged. Review with git tools on branch `\(created.branch)`, then merge manually.
            Prune when done: {"tool":"worktree_prune","name":"\(created.name)"}
            [End Task]
            """
        } catch is CancellationError {
            SubAgentRegistry.shared.finish(runID, status: .cancelled)
            return "[Task '\(spec.description)' was cancelled — worktree \(created.name) kept at \(relativePath)]"
        } catch {
            SubAgentRegistry.shared.finish(runID, status: .failed, error: error.localizedDescription)
            return """
            [Task: \(spec.description)] mode=implement FAILED
            worktree: \(relativePath) branch: \(created.branch)
            error: \(error.localizedDescription)
            [End Task]
            """
        }
    }

    // MARK: Shared loop

    private static func runLoop(
        spec: SubAgentSpec,
        manager: CodeSessionManager,
        runID: UUID,
        systemPrompt: String,
        allowedTools: Set<String>,
        multiToolsPerTurn: Bool
    ) async throws -> String {
        let fullFirstPrompt = systemPrompt + "\n\n## Task\n" + spec.prompt
        guard let subBot = makeSubBot(manager: manager) else {
            await manager.postLocalOnlyNotice(.subagents)   // round 20: the person is told in the conversation, not only the model
            return "Subagents are unavailable in this conversation: it runs on an on-device model or is private, and a subagent would send its content to a cloud provider. Do the work directly with the file tools instead."
        }

        var currentInput = fullFirstPrompt
        var iterations = 0
        var recentSignatures: [String] = []
        let doomThreshold = 4

        while iterations < spec.maxIterations {
            try Task.checkCancellation()
            guard !Task.isCancelled else {
                throw CancellationError()
            }

            SubAgentRegistry.shared.update(runID, tool: "thinking…", iteration: iterations + 1)

            #if os(macOS)
            await subBot.respond(to: currentInput, with: [NSImage](), conversationID: nil)
            #else
            await subBot.respond(to: currentInput, with: [UIImage](), conversationID: nil)
            #endif

            // Roll token estimates into parent session metrics when available
            let client = subBot.selectedModelClient
            let inTok = client.lastInputTokens > 0 ? client.lastInputTokens : max(1, currentInput.count / 4)
            let outTok = client.lastOutputTokens > 0 ? client.lastOutputTokens : max(1, (subBot.response.count) / 4)
            manager.sessionMetrics.addUsage(
                prompt: inTok,
                completion: outTok,
                provider: subBot.lastUsedProvider.rawValue,
                model: subBot.lastUsedModel
            )

            try Task.checkCancellation()

            let response: String = {
                let out = subBot.selectedModelClient.output
                return !out.isEmpty ? out : subBot.response
            }()

            let toolCalls = ToolCallParser.parse(from: response)
            if toolCalls.isEmpty {
                return response
            }

            // Doom loop: identical first tool signature N times in a row
            if let first = toolCalls.first {
                let sig = "\(first.tool)|\(first.parameters.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value.prefix(60))" }.joined(separator: ","))"
                recentSignatures.append(sig)
                if recentSignatures.count > doomThreshold { recentSignatures.removeFirst() }
                if recentSignatures.count == doomThreshold, Set(recentSignatures).count == 1 {
                    return """
                    Sub-agent stopped: doom loop detected (repeated \(first.tool)).
                    Partial response:
                    \(response.prefix(2000))
                    """
                }
            }

            let toRun = multiToolsPerTurn
                ? Array(toolCalls.prefix(CodeSessionNativeTools.maxParallelToolCalls))
                : Array(toolCalls.prefix(1))

            // Prefer running independent reads; stop after first mutation for implement safety
            var results: [String] = []
            var sawMutation = false
            for toolCall in toRun {
                if sawMutation { break }
                if !allowedTools.contains(toolCall.tool) {
                    results.append("[\(toolCall.tool) blocked] Not allowed in \(spec.mode.rawValue) subagent.")
                    SubAgentRegistry.shared.appendStep(runID, tool: toolCall.tool, summary: "blocked", success: false)
                    continue
                }
                // batch may only wrap allowed tools — still enforce at executeTool level for leaves
                SubAgentRegistry.shared.update(runID, tool: toolCall.tool, iteration: iterations + 1)
                do {
                    let output = try await manager.executeToolForAgent(toolCall)
                    results.append("[\(toolCall.tool) result]\n\(output)")
                    let summary = CodeSessionManager.toolParamSummary(toolCall) ?? toolCall.tool
                    SubAgentRegistry.shared.appendStep(runID, tool: toolCall.tool, summary: summary, success: true)
                } catch {
                    results.append("[\(toolCall.tool) error]\n\(error.localizedDescription)")
                    SubAgentRegistry.shared.appendStep(runID, tool: toolCall.tool, summary: error.localizedDescription, success: false)
                }
                if !toolCall.isReadOnly && toolCall.tool != "batch" {
                    sawMutation = true
                }
            }

            currentInput = results.joined(separator: "\n---\n")
            iterations += 1
        }

        let partial: String = {
            let out = subBot.selectedModelClient.output
            return !out.isEmpty ? out : subBot.response
        }()
        return "Sub-agent reached \(spec.maxIterations) iterations. Partial findings:\n\(partial)"
    }
}
