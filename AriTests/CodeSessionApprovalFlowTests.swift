//
//  CodeSessionApprovalFlowTests.swift
//  AriTests
//
//  The agent-loop plumbing around tool execution: parsing model output into
//  queued calls, Off/Smart auto-approval, truncation to reads + one mutation,
//  doom-loop detection, approve / reject / execute, the system prompt the
//  model sees, cross-session memory tools, and session bookkeeping.
//

import XCTest
import Combine
@testable import Ari

final class CodeSessionApprovalFlowTests: CodeSessionManagerTestCase {

    private func line(_ tool: String, _ params: [String: String] = [:]) -> String {
        var obj: [String: String] = params
        obj["tool"] = tool
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    // MARK: - Queueing and auto-approval

    func testOffModeUsesGranularToggles() throws {
        m.autoMode = .off
        m.autoApproveReads = true
        m.autoApproveWorkspaceEdits = true
        let output = [
            line("read_file", ["path": "a.txt"]),
            line("todowrite", ["todos": "[]"]),
            line("memory_list"),
            line("write_file", ["path": "b.txt", "content": "x"]),
        ].joined(separator: "\n")
        let calls = m.parseAndQueueToolCalls(from: output)
        XCTAssertEqual(calls.map(\.tool), ["read_file", "todowrite", "memory_list", "write_file"])
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.approved, .approved, .approved, .approved])
        XCTAssertTrue(m.pendingToolCalls.allSatisfy { $0.safetyNote?.isEmpty == false })
        XCTAssertFalse(m.hasPendingApprovals)
        XCTAssertTrue(m.hasApprovedCalls)
    }

    func testOffModeHoldsEscapingEditsAndUnreadablePatches() throws {
        m.autoMode = .off
        m.autoApproveReads = false
        m.autoApproveWorkspaceEdits = true
        _ = m.parseAndQueueToolCalls(from: line("write_file", ["path": "../escape.txt", "content": "x"]))
        _ = m.parseAndQueueToolCalls(from: line("undo_edit"))
        _ = m.parseAndQueueToolCalls(from: #"{"tool":"patch","changes":"[{\"path\":\"a\"},{\"path\":\"b\"}]"}"#)
        _ = m.parseAndQueueToolCalls(from: #"{"tool":"patch","changes":"[{\"path\":\"../etc/hosts\"}]"}"#)
        _ = m.parseAndQueueToolCalls(from: line("read_file", ["path": "a"]))
        _ = m.parseAndQueueToolCalls(from: line("git_commit", ["message": "m"]))
        XCTAssertEqual(m.pendingToolCalls.map(\.tool), ["write_file", "undo_edit", "patch", "patch", "read_file", "git_commit"])
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.pending, .approved, .approved, .pending, .pending, .pending])
        XCTAssertTrue(m.hasPendingApprovals)
    }

    func testRunCommandAndLSPAreAutoApprovedOnIOSForTheRedirect() {
        m.autoMode = .smart
        _ = m.parseAndQueueToolCalls(from: line("run_command", ["command": "rm -rf build"]))
        XCTAssertEqual(m.pendingToolCalls.first?.status, .approved)
        XCTAssertTrue(m.pendingToolCalls.first?.safetyNote?.hasPrefix("iOS: unavailable tool") == true)
    }

    func testSmartModeApprovesSafeCallsAndHoldsTheRest() {
        m.autoMode = .smart
        _ = m.parseAndQueueToolCalls(from: line("write_file", ["path": "src/new.swift", "content": "x"]))
        _ = m.parseAndQueueToolCalls(from: line("git_push"))
        _ = m.parseAndQueueToolCalls(from: line("write_file", ["path": ".env", "content": "x"]))
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.approved, .pending, .pending])
        XCTAssertEqual(m.pendingToolCalls[2].safetyNote, "Credential/secrets path is protected (.env)")
    }

    func testEnablingSmartAutoMidSessionReevaluatesPendingCalls() {
        m.autoMode = .off
        m.autoApproveReads = false
        m.autoApproveWorkspaceEdits = false
        _ = m.parseAndQueueToolCalls(from: line("read_file", ["path": "a"]))
        _ = m.parseAndQueueToolCalls(from: line("git_push"))
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.pending, .pending])

        let posted = expectation(forNotification: CodeSessionManager.toolCallsApprovedNotification, object: nil)
        m.enableSmartAutoAndReevaluatePending()
        wait(for: [posted], timeout: 1)
        XCTAssertEqual(m.autoMode, .smart)
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.approved, .pending])
        XCTAssertEqual(m.pendingToolCalls[1].safetyNote, "Pushing to a remote affects shared history")
    }

    func testManyParallelReadsAreCappedAndMixedBatchesStopAtTheFirstMutation() {
        m.autoMode = .smart
        let reads = (0..<10).map { line("read_file", ["path": "f\($0)"]) }.joined(separator: "\n")
        let capped = m.parseAndQueueToolCalls(from: reads)
        XCTAssertEqual(capped.count, CodeSessionNativeTools.maxParallelToolCalls)

        m.clearHistory()
        let mixed = [line("read_file", ["path": "a"]), line("glob", ["pattern": "*"]),
                     line("write_file", ["path": "w", "content": "1"]), line("edit_file", ["path": "w", "search": "1", "replace": "2"]),
                     line("read_file", ["path": "z"])].joined(separator: "\n")
        let kept = m.parseAndQueueToolCalls(from: mixed)
        XCTAssertEqual(kept.map(\.tool), ["read_file", "glob", "write_file"])
        XCTAssertEqual(m.pendingToolCalls.count, 3)

        m.clearHistory()
        XCTAssertTrue(m.pendingToolCalls.isEmpty)
        XCTAssertTrue(m.executedResults.isEmpty)
    }

    func testDoomLoopStopsTheFifthIdenticalCall() {
        m.autoMode = .smart
        let same = line("read_file", ["path": "loop.txt"])
        for i in 1...4 {
            XCTAssertEqual(m.parseAndQueueToolCalls(from: same).count, 1, "call \(i)")
            XCTAssertFalse(m.didDetectDoomLoop)
        }
        XCTAssertTrue(m.parseAndQueueToolCalls(from: same).isEmpty)
        XCTAssertTrue(m.didDetectDoomLoop)

        m.resetIterationCount()
        XCTAssertFalse(m.didDetectDoomLoop)
        XCTAssertEqual(m.parseAndQueueToolCalls(from: same).count, 1, "reset clears the detector")

        // write_file content differences are ignored: rewriting the same file with
        // different bodies five times is still a loop.
        m.resetIterationCount()
        for i in 1...4 { _ = m.parseAndQueueToolCalls(from: line("write_file", ["path": "x", "content": "\(i)"])) }
        XCTAssertTrue(m.parseAndQueueToolCalls(from: line("write_file", ["path": "x", "content": "5"])).isEmpty)
    }

    // MARK: - Approve / reject / execute

    func testApproveRejectAndRejectAll() {
        m.autoMode = .off
        m.autoApproveReads = false
        m.autoApproveWorkspaceEdits = false
        _ = m.parseAndQueueToolCalls(from: [line("git_commit", ["message": "a"]), line("git_add", ["path": "."])].joined(separator: "\n"))
        _ = m.parseAndQueueToolCalls(from: line("git_push"))
        let calls = m.pendingToolCalls
        XCTAssertEqual(calls.count, 2, "reads + first mutation only")

        let posted = expectation(forNotification: CodeSessionManager.toolCallsApprovedNotification, object: nil)
        m.approveToolCall(calls[0], alwaysAllow: true)
        wait(for: [posted], timeout: 1)
        m.rejectToolCall(calls[1])
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.approved, .rejected])

        _ = m.parseAndQueueToolCalls(from: line("git_pull"))
        m.rejectAllPendingCalls()
        XCTAssertEqual(m.pendingToolCalls.last?.status, .rejected)
        XCTAssertNil(m.agenticLoopTask)
    }

    func testApproveAllWithAlwaysAllowEscalatesToSmartAuto() {
        m.autoMode = .off
        m.autoApproveReads = false
        m.autoApproveWorkspaceEdits = false
        m.autoApproveReadCommands = false
        _ = m.parseAndQueueToolCalls(from: line("git_commit", ["message": "a"]))
        _ = m.parseAndQueueToolCalls(from: line("git_push"))
        let posted = expectation(forNotification: CodeSessionManager.toolCallsApprovedNotification, object: nil)
        m.approveAllPendingCalls(alwaysAllow: true)
        wait(for: [posted], timeout: 1)
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.approved, .approved])
        XCTAssertTrue(m.autoApproveReads && m.autoApproveWorkspaceEdits && m.autoApproveReadCommands)
        XCTAssertEqual(m.autoMode, .smart)
    }

    func testExecuteApprovedCallsRunsReadsInParallelThenTheMutation() async throws {
        try put("a.txt", "A")
        try put("b.txt", "B")
        m.autoMode = .smart
        let output = [line("read_file", ["path": "a.txt"]), line("read_file", ["path": "b.txt"]),
                      line("write_file", ["path": "c.txt", "content": "C"]), line("read_file", ["path": "ignored.txt"])]
            .joined(separator: "\n")
        _ = m.parseAndQueueToolCalls(from: output)
        XCTAssertEqual(m.pendingToolCalls.count, 3)

        let results = await m.executeApprovedToolCalls()
        XCTAssertEqual(results.map(\.tool), ["read_file", "read_file", "write_file"])
        XCTAssertEqual(results[0].output, "1\tA\n")
        // The deferred-calls note rides on the last result of the parallel read batch.
        XCTAssertTrue(results[1].output.hasPrefix("1\tB\n"))
        XCTAssertTrue(results[1].output.contains("[Note: Some additional tool calls from your response were deferred."))
        XCTAssertFalse(results[2].output.contains("[Note: Some additional"))
        XCTAssertTrue(results[2].output.hasPrefix("File written successfully: c.txt (1 lines)"))
        XCTAssertEqual(results.filter { $0.output.contains("[Note: Some additional tool calls from your response were deferred.") }.count, 1,
                       "the deferred-call note is attached exactly once")
        XCTAssertTrue(results.allSatisfy(\.success))
        XCTAssertEqual(results[2].paramSummary, "Write to c.txt (1 B)")
        XCTAssertNotNil(results[2].duration)
        XCTAssertEqual(try disk("c.txt"), "C")
        XCTAssertTrue(m.pendingToolCalls.isEmpty, "finished calls leave the queue")
        XCTAssertFalse(m.isExecutingTool)
        XCTAssertEqual(m.executedResults.count, 3)
        XCTAssertNil(m.currentToolName)
    }

    func testExecutionFailuresBecomeFailedResults() async throws {
        m.autoMode = .smart
        _ = m.parseAndQueueToolCalls(from: line("read_file", ["path": "missing.txt"]))
        let results = await m.executeApprovedToolCalls()
        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(results[0].success)
        XCTAssertEqual(results[0].output, "")
        XCTAssertEqual(results[0].error, WorkspaceError.fileNotFound("missing.txt").localizedDescription)
    }

    func testParallelReadBatchCarriesTheTruncationNote() async throws {
        try put("a.txt", "A")
        m.autoMode = .smart
        // Distinct params so the parser keeps all ten.
        let distinct = (0..<10).map { i in line("read_file", ["path": "a.txt", "end_line": "\(i + 1)"]) }
        _ = m.parseAndQueueToolCalls(from: distinct.joined(separator: "\n"))
        let results = await m.executeApprovedToolCalls()
        XCTAssertEqual(results.count, CodeSessionNativeTools.maxParallelToolCalls)
        XCTAssertTrue(results.last?.output.contains("[Note: Some additional tool calls") == true)
        XCTAssertFalse(results.first?.output.contains("[Note:") == true)
    }

    // MARK: - System prompt

    func testSystemPromptListsWorkspacesRulesAndMarkers() throws {
        try put("AGENTS.md", "Always run the linter.")
        let prompt = m.getSystemPromptAddition()
        XCTAssertTrue(prompt.contains(LLM.codeSessionToolsBeginMarker))
        XCTAssertTrue(prompt.contains(LLM.codeSessionToolsEndMarker))
        XCTAssertTrue(prompt.contains("1. project/ (\(workspace.path))"))
        XCTAssertTrue(prompt.contains("### Project (project/AGENTS.md)\nAlways run the linter."))
        XCTAssertTrue(prompt.contains("{\"tool\": \"search_files\""), "full JSON catalog in the prompted variant")
        XCTAssertTrue(prompt.contains("### Platform reminder: iOS (final)"))
        XCTAssertFalse(prompt.contains("## ⚠️ Plan Mode Active"))

        let native = m.getSystemPromptAddition(preferNativeTools: true)
        XCTAssertTrue(native.contains("Tool definitions are provided by the API `tools` parameter."))
        XCTAssertTrue(native.contains("Always run the linter."))
        XCTAssertLessThan(native.count, prompt.count, "native prompt skips the JSON catalog")
    }

    func testProjectRulesFallBackToDotClaudeFolderAndTruncate() throws {
        try put(".claude/CLAUDE.md", String(repeating: "r", count: 9000))
        let prompt = m.getSystemPromptAddition()
        XCTAssertTrue(prompt.contains("### Project (.claude/CLAUDE.md)"))
        XCTAssertTrue(prompt.contains(String(repeating: "r", count: 8000) + "\n[...truncated...]"))
        XCTAssertFalse(prompt.contains(String(repeating: "r", count: 8001)))
    }

    func testContextSummaryReflectsSessionActivity() async throws {
        XCTAssertEqual(m.generateContextSummary(), "")
        try put("a.txt", "A")
        _ = try await run("read_file", ["path": "a.txt"])
        _ = try await run("write_file", ["path": "b.txt", "content": "B"])
        _ = try await run("search_files", ["pattern": "A"])
        let summary = m.generateContextSummary()
        XCTAssertTrue(summary.hasPrefix("\n\n## Session Context\n"))
        XCTAssertTrue(summary.contains("Files read: a.txt"))
        XCTAssertTrue(summary.contains("Files modified: b.txt (1x)"))
        XCTAssertTrue(summary.contains("Recent searches: A"))
        XCTAssertTrue(summary.contains("Undo available: 1 version(s) across 1 file(s)"))
        XCTAssertEqual(m.webRequestCount, 1)
        XCTAssertEqual(m.commandsRunCount, 0)
        XCTAssertTrue(m.getSystemPromptAddition().contains("## Session Context"))
    }

    // MARK: - Memory tools (shared store; every entry made here is deleted again)

    func testMemoryToolsRoundTripAndRefuseSecrets() async throws {
        let marker = "cov-memory-\(UUID().uuidString.prefix(8))"
        let added = try await run("memory_add", ["content": "Build with make (\(marker))", "tags": "build, tooling"])
        XCTAssertTrue(added.hasPrefix("Saved memory "), added)
        let entry = try XCTUnwrap(SessionMemoryStore.shared.entries.first { $0.content.contains(marker) })
        let short = SessionMemoryStore.shortID(entry.id)
        defer { _ = SessionMemoryStore.shared.delete(id: entry.id) }
        XCTAssertEqual(entry.tags, ["build", "tooling"])

        let ws = try await run("memory_add", ["content": "Workspace fact \(marker)", "scope": "workspace"])
        XCTAssertTrue(ws.contains("[workspace]"))
        let wsEntry = try XCTUnwrap(SessionMemoryStore.shared.entries.first { $0.content == "Workspace fact \(marker)" })
        defer { _ = SessionMemoryStore.shared.delete(id: wsEntry.id) }
        XCTAssertEqual(wsEntry.workspacePath.map { URL(fileURLWithPath: $0).standardized.path }, workspace.standardized.path)

        let found = try await run("memory_search", ["query": marker])
        XCTAssertTrue(found.contains("• \(short) [global] tags=build,tooling: Build with make (\(marker))"), found)
        let listed = try await run("memory_list", ["scope": "workspace"])
        XCTAssertTrue(listed.contains("Workspace fact \(marker)"))
        XCTAssertFalse(listed.contains("Build with make (\(marker))"))
        let global = try await run("memory_list", ["scope": "global"])
        XCTAssertFalse(global.contains("Workspace fact \(marker)"))

        let updated = try await run("memory_update", ["id": short, "content": "Build with ninja (\(marker))", "tags": "build"])
        XCTAssertEqual(updated, "Updated memory \(short): Build with ninja (\(marker))")
        let refusedUpdate = try await run("memory_update", ["id": short, "content": "password is hunter2"])
        XCTAssertEqual(refusedUpdate, "Refused: content looks like a secret.")

        let secret = try await run("memory_add", ["content": "my api_key = abc"])
        XCTAssertTrue(secret.hasPrefix("Refused: content looks like a secret."))

        let deleted = try await run("memory_delete", ["id": short])
        XCTAssertEqual(deleted, "Deleted memory \(short): Build with ninja (\(marker))")
        let again = try await run("memory_delete", ["id": short])
        XCTAssertTrue(again.hasPrefix("No memory found with id"))
        let missingUpdate = try await run("memory_update", ["id": "zzzzzzzz"])
        XCTAssertEqual(missingUpdate, "No memory found with id \"zzzzzzzz\".")
        let nothing = try await run("memory_search", ["query": "no-such-memory-\(UUID().uuidString)"])
        XCTAssertTrue(nothing.hasPrefix("No memories matched"))

        install([])
        let noWS = try await run("memory_add", ["content": "x", "scope": "workspace"])
        XCTAssertTrue(noWS.hasPrefix("Cannot save workspace memory"))
    }

    // MARK: - Skills

    func testSkillListLoadAndUnknownAction() async throws {
        let dir = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Ari/Skills", isDirectory: true)
        let id = "cov-skill-\(UUID().uuidString.prefix(8))"
        let skill = dir.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: skill) }
        try "# Release checklist\nSteps…".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "echo hi".write(to: skill.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)

        let list = try await run("skill", ["action": "list"])
        XCTAssertTrue(list.contains("- **\(id)**: Release checklist"), list)
        let load = try await run("skill", ["action": "load", "id": id])
        XCTAssertTrue(load.hasPrefix("## Skill: \(id)\n\n# Release checklist"))
        XCTAssertTrue(load.hasSuffix("## Associated Files\n- run.sh"))
        let missing = try await run("skill", ["action": "load", "id": "nope-\(UUID().uuidString)"])
        XCTAssertTrue(missing.contains("not found or missing SKILL.md"))
        let noID = await runError("skill", ["action": "load"])
        XCTAssertNotNil(noID)
        let other = try await run("skill", ["action": "dance"])
        XCTAssertEqual(other, "skill: unknown action 'dance'. Use 'list' or 'load'.")
    }

    // MARK: - Bookkeeping

    func testIterationLimitAndMetrics() {
        CodeSessionManager.maxAgenticIterations = 3          // clamped to the 10 minimum
        XCTAssertEqual(CodeSessionManager.maxAgenticIterations, 10)
        CodeSessionManager.maxAgenticIterations = 10_000     // clamped to 500
        XCTAssertEqual(CodeSessionManager.maxAgenticIterations, 500)
        CodeSessionManager.maxAgenticIterations = 10

        m.resetIterationCount()
        for _ in 1...9 { XCTAssertTrue(m.incrementIteration()) }
        XCTAssertFalse(m.isAtIterationLimit)
        XCTAssertTrue(m.incrementIteration(), "the 10th iteration is still allowed")
        XCTAssertTrue(m.isAtIterationLimit)
        XCTAssertFalse(m.incrementIteration())
        XCTAssertEqual(m.sessionMetrics.toolCallCount, 11)
        m.resetIterationCount()
        XCTAssertEqual(m.currentIterationCount, 0)
    }

    func testCostEstimatesPerProvider() {
        typealias M = CodeSessionManager.SessionMetrics
        func cost(_ p: String, _ model: String) -> Double { M.estimateCost(prompt: 1_000_000, completion: 1_000_000, provider: p, model: model) }
        XCTAssertEqual(cost("Anthropic", "claude-opus-4-1"), 90, accuracy: 1e-9)
        XCTAssertEqual(cost("Anthropic", "claude-opus-4-6"), 30, accuracy: 1e-9)
        XCTAssertEqual(cost("Anthropic", "claude-sonnet-5"), 12, accuracy: 1e-9)
        XCTAssertEqual(cost("Anthropic", "claude-haiku-4-5"), 6, accuracy: 1e-9)
        XCTAssertEqual(cost("Anthropic", "mystery"), 18, accuracy: 1e-9)
        // Prices checked against each provider's pricing page 2026-10-22
        XCTAssertEqual(cost("Anthropic", "claude-opus-5-5"), 24, accuracy: 1e-9)
        XCTAssertEqual(cost("Anthropic", "claude-haiku-5-5"), 0.60, accuracy: 1e-9)
        XCTAssertEqual(cost("OpenAI", "gpt-5-mini"), 2.25, accuracy: 1e-9)
        XCTAssertEqual(cost("OpenAI", "gpt-5.5-pro"), 210, accuracy: 1e-9)
        XCTAssertEqual(cost("OpenAI", "gpt-5.5"), 35, accuracy: 1e-9)
        XCTAssertEqual(cost("OpenAI", "gpt-6.1-sol"), 12, accuracy: 1e-9)
        XCTAssertEqual(cost("OpenAI", "gpt-6-luna"), 0.60, accuracy: 1e-9)
        XCTAssertEqual(cost("Grok", "grok-4.5"), 8, accuracy: 1e-9)
        XCTAssertEqual(cost("Grok", "grok-4.7"), 8, accuracy: 1e-9)
        XCTAssertEqual(cost("Gemini", "gemini-2.5-pro"), 11.25, accuracy: 1e-9)
        XCTAssertEqual(cost("Gemini", "gemini-4-argon"), 12, accuracy: 1e-9)
        XCTAssertEqual(cost("Gemini", "gemini-3.8-flash"), 4.5, accuracy: 1e-9)
        XCTAssertEqual(cost("Gemini", "gemini-flash-lite"), 1.75, accuracy: 1e-9)
        XCTAssertEqual(cost("Ollama", "llama"), 0)

        var metrics = M()
        metrics.addUsage(prompt: 500_000, completion: 100_000, provider: "Grok", model: "grok-4.20")
        XCTAssertEqual(metrics.totalTokens, 600_000)
        XCTAssertEqual(metrics.totalCost, 0.875, accuracy: 1e-9)
        metrics.reset()
        XCTAssertEqual(metrics.totalTokens, 0)
        XCTAssertEqual(metrics.totalCost, 0)
    }

    func testToolParamSummaries() {
        func s(_ tool: String, _ p: [String: String]) -> String? { CodeSessionManager.toolParamSummary(ToolCall(tool: tool, parameters: p)) }
        XCTAssertEqual(s("read_file", ["path": "deep/dir/file.swift"]), "file.swift")
        XCTAssertEqual(s("git_commit", ["message": String(repeating: "m", count: 60)]), String(repeating: "m", count: 50))
        XCTAssertEqual(s("git_checkout", ["ref": "main"]), "main")
        XCTAssertEqual(s("git_stash", ["action": "pop"]), "pop")
        XCTAssertEqual(s("git_log", ["limit": "5"]), "last 5")
        XCTAssertEqual(s("browser_open", ["url": "http://127.0.0.1"]), "http://127.0.0.1")
        XCTAssertEqual(s("browser_scroll", ["selector": "#x"]), "#x")
        XCTAssertEqual(s("browser_wait", ["text": "Done"]), "Done")
        XCTAssertEqual(s("browser_click", ["selector": "b"]), "b")
        XCTAssertEqual(s("browser_eval", ["js": "1+1"]), "1+1")
        XCTAssertEqual(s("browser_console_logs", ["level": "error"]), "error")
        XCTAssertEqual(s("memory_add", ["content": "c"]), "c")
        XCTAssertEqual(s("memory_search", ["query": "q"]), "q")
        XCTAssertEqual(s("memory_delete", ["id": "i"]), "i")
        XCTAssertEqual(s("run_command", ["command": "ls"]), "ls")
        XCTAssertEqual(s("web_search", ["query": "q"]), "q")
        XCTAssertEqual(s("web_fetch", ["url": "https://example.com/a"]), "example.com")
        XCTAssertEqual(s("search_files", ["pattern": "p"]), "pattern: p")
        XCTAssertEqual(s("glob", ["pattern": "*"]), "*")
        XCTAssertEqual(s("patch", ["changes": #"[{"path":"a"},{"path":"b"}]"#]), "2 files")
        XCTAssertEqual(s("patch", ["changes": #"[{"path":"a"}]"#]), "1 file")
        XCTAssertNil(s("multiedit", ["path": "a"]))
        XCTAssertEqual(s("task", ["description": "d"]), "d")
        XCTAssertEqual(s("lsp", ["operation": "hover", "path": "x/y.swift"]), "hover: y.swift")
        XCTAssertEqual(s("todowrite", ["todos": "[]"]), "[]")
        XCTAssertNil(s("todoread", [:]))
    }

    func testToolErrorDescriptions() {
        XCTAssertEqual(ToolError.noShellExecutor.localizedDescription, "Shell executor not available")
        XCTAssertEqual(ToolError.webError("x").localizedDescription, "Web error: x")
        XCTAssertEqual(ToolError.mcpToolError("y").localizedDescription, "MCP tool error: y")
        XCTAssertEqual(ToolError.bannedCommand(command: "rm", reason: "no").localizedDescription, "Command blocked: 'rm' — no")
        XCTAssertEqual(ToolError.general("g").localizedDescription, "g")
        XCTAssertTrue(ToolError.unknownTool("t").localizedDescription.hasPrefix("Unknown tool 't'. Available tools:"))
        XCTAssertTrue(ToolError.unknownTool("t").localizedDescription.contains("no shell (run_command) or lsp on iOS"))
    }

    func testStateSnapshotRoundTrip() async throws {
        _ = m.parseAndQueueToolCalls(from: line("read_file", ["path": "x"]))
        let snapshot = m.saveCurrentState()
        XCTAssertEqual(snapshot.workspaceURLs, [workspace])
        XCTAssertEqual(snapshot.pendingToolCalls.count, 1)

        install([])
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.pendingToolCalls.isEmpty)
        XCTAssertThrowsError(try m.primaryGitWorkspaceURL())

        m.restoreState(snapshot)
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(m.workspaceURLs, [workspace])
        XCTAssertEqual(m.pendingToolCalls.count, 1)
        XCTAssertEqual(try m.primaryGitWorkspaceURL(), workspace)
    }

    func testCommandListsAreGlobalDefaultsWithoutAShell() {
        XCTAssertEqual(m.whitelistedCommands, Array(ShellExecutor.defaultWhitelist).sorted())
        XCTAssertEqual(m.dangerousCommands, Array(ShellExecutor.defaultDangerousCommands).sorted())
        // With no executors these are no-ops and must not crash.
        m.addToWhitelist("  ")
        m.addToWhitelist("make")
        m.removeFromWhitelist("make")
        m.addToDangerous("dd")
        m.removeDangerous("dd")
        m.resetCommandLists()
        m.rememberParentModel(provider: .grok, model: "")
        XCTAssertEqual(m.preferredSubagentProvider, .grok)
        XCTAssertNil(m.preferredSubagentModel)
        m.rememberParentModel(provider: .openai, model: "gpt-5")
        XCTAssertEqual(m.preferredSubagentModel, "gpt-5")
    }
}
