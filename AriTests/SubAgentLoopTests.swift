//
//  SubAgentLoopTests.swift
//  AriTests
//
//  The sub-agent model loop (research and implement modes) driven end to end
//  against a scripted Ollama endpoint (ProviderStub): the model answers with tool
//  calls, the runner executes them under the sub-agent allowlist, feeds the
//  results back, and stops on a plain-text answer, the iteration cap, a doom
//  loop, or cancellation. No real model, no network.
//

import XCTest
@testable import Ari

@MainActor
final class SubAgentLoopTests: CodeSessionManagerTestCase {

    private var savedDefaults: SavedDefaults!
    private var tracked: [UUID] = []
    private static let defaultsKeys = [
        "UseSelectedModel", "SelectedCloudProvider", "SelectedOllamaModel", "Ollama_Base_URL",
        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "Ari.SessionMemory.enabled", "AppStoreRating_LastReviewRequestDate",
        SubAgentPreferences.maxImplementKey, SubAgentPreferences.maxResearchKey, SubAgentPreferences.pruneOnDeactivateKey,
    ]
    private let marker = "zqsub"

    override func setUp() async throws {
        try await super.setUp()
        savedDefaults = SavedDefaults(Self.defaultsKeys)
        UserDefaults.standard.set(Date(), forKey: "AppStoreRating_LastReviewRequestDate")
        UserDefaults.standard.set(false, forKey: "Ari.SessionMemory.enabled")
        UserDefaults.standard.set("http://localhost:11434", forKey: "Ollama_Base_URL")
        UserDefaults.standard.set(false, forKey: "FortressMode_Enabled")
        UserDefaults.standard.set(false, forKey: SubAgentPreferences.pruneOnDeactivateKey)
        SubAgentPreferences.maxConcurrentResearch = 12
        SubAgentPreferences.maxConcurrentImplement = 8
        ProviderStub.install()
        ProviderStub.requiredBodyMarker = marker
    }

    override func tearDown() async throws {
        for id in SubAgentRegistry.shared.active.map(\.id) where SubAgentRegistry.shared.active.first(where: { $0.id == id })?.status == .running {
            SubAgentRegistry.shared.finish(id, status: .cancelled)
        }
        ProviderStub.uninstall()
        savedDefaults.restore()
        try await super.tearDown()
    }

    /// The route a conversation on a local Ollama server hands its tool calls (round 18: a task-local, not manager state).
    private static let route = CodeSessionManager.SubagentRoute(provider: .ollama, model: "llama3.2")

    private func say(_ text: String) -> ProviderStub.Reply {
        let json = try! JSONSerialization.data(withJSONObject: ["message": ["content": text], "done": true])
        return .text(String(decoding: json, as: UTF8.self) + "\n")
    }

    private func call(_ tool: String, _ params: [String: String] = [:]) -> ProviderStub.Reply {
        var obj: [String: Any] = ["tool": tool]
        for (k, v) in params { obj[k] = v }
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
        return say("```tool\n\(json)\n```")
    }

    private func spec(_ mode: String = "research", max: Int? = nil, prompt: String? = nil) -> SubAgentSpec {
        var params = ["mode": mode]
        if let max { params["max_iterations"] = String(max) }
        return SubAgentSpec.from(parameters: params, description: "Investigate", prompt: prompt ?? "look around \(marker)")
    }

    private func sentTexts() -> [String] { ProviderStub.recorded.map(\.text) }

    // MARK: research

    func testResearchAgentReadsAFileThenAnswers() async throws {
        try put("\(marker)-notes.txt", "the secret is 42\n")
        ProviderStub.enqueue(call("read_file", ["path": "\(marker)-notes.txt"]), say("The secret is 42."))

        let out = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(), manager: m) }

        XCTAssertEqual(out, "[Task: Investigate] mode=research\nThe secret is 42.\n[End Task]")
        let bodies = sentTexts()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertTrue(bodies[0].contains("research sub-agent"), "first turn carries the system prompt and task")
        XCTAssertTrue(bodies[0].contains("look around"))
        XCTAssertTrue(bodies[1].contains("[read_file result]"), "tool output is fed back")
        XCTAssertTrue(bodies[1].contains("the secret is 42"))
        let run = try XCTUnwrap(SubAgentRegistry.shared.active.first)
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.mode, .research)
        XCTAssertEqual(run.steps.map(\.tool), ["read_file"])
        XCTAssertTrue(run.steps.allSatisfy(\.success))
        XCTAssertGreaterThan(m.sessionMetrics.totalTokens, 0, "usage is rolled into the parent session")
    }

    func testResearchAgentCannotUseWriteToolsAndSeesAToolError() async throws {
        ProviderStub.enqueue(
            call("write_file", ["path": "\(marker).txt", "content": "x"]),
            call("read_file", ["path": "\(marker)-missing.txt"]),
            say("gave up"))

        let out = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(), manager: m) }

        XCTAssertTrue(out.contains("gave up"))
        XCTAssertFalse(exists("\(marker).txt"), "research agents are read-only")
        let bodies = sentTexts()
        XCTAssertTrue(bodies[1].contains("[write_file blocked] Not allowed in research subagent."), bodies[1])
        XCTAssertTrue(bodies[2].contains("[read_file error]"), "failures come back as text, not as a crash")
        let steps = try XCTUnwrap(SubAgentRegistry.shared.active.first).steps
        XCTAssertEqual(steps.map(\.success), [false, false])
        XCTAssertEqual(steps.first?.summary, "blocked")
    }

    func testResearchAgentRunsSeveralReadsInOneTurn() async throws {
        try put("\(marker)-a.txt", "AAA\n")
        try put("\(marker)-b.txt", "BBB\n")
        let two = say("""
        ```tool
        {"tool":"read_file","path":"\(marker)-a.txt"}
        ```
        ```tool
        {"tool":"read_file","path":"\(marker)-b.txt"}
        ```
        """)
        ProviderStub.enqueue(two, say("both read"))
        _ = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(), manager: m) }
        let followUp = sentTexts()[1]
        XCTAssertTrue(followUp.contains("AAA") && followUp.contains("BBB"), followUp)
        XCTAssertTrue(followUp.contains("---"), "results are separated")
    }

    func testIterationCapReturnsPartialFindings() async throws {
        try put("\(marker)-n.txt", "n\n")
        ProviderStub.enqueue(call("read_file", ["path": "\(marker)-n.txt"]),
                             call("read_file", ["path": "\(marker)-n.txt", "start_line": "1"]))
        let out = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(max: 2), manager: m) }
        XCTAssertTrue(out.contains("Sub-agent reached 2 iterations. Partial findings:"), out)
        XCTAssertEqual(ProviderStub.recorded.count, 2)
    }

    func testDoomLoopStopsTheAgent() async throws {
        try put("\(marker)-loop.txt", "x\n")
        let same = call("read_file", ["path": "\(marker)-loop.txt"])
        ProviderStub.enqueue(same, same, same, same)
        let out = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(max: 10), manager: m) }
        XCTAssertTrue(out.contains("Sub-agent stopped: doom loop detected (repeated read_file)."), out)
        XCTAssertTrue(out.contains("Partial response:"))
        XCTAssertEqual(ProviderStub.recorded.count, 4, "stops on the 4th identical call, before running it")
    }

    func testRunResearchRestoresTheParentToolContext() async throws {
        ProviderStub.enqueue(say("done \(marker)"))
        XCTAssertEqual(m.subagentDepth, 0)
        _ = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec(), manager: m) }
        XCTAssertEqual(m.subagentDepth, 0)
        XCTAssertNil(m.subagentToolAllowlist)
        XCTAssertNil(m.subagentSystemPromptOverride)
        XCTAssertNil(m.subagentNativeToolsOverride)
    }

    func testCancelledResearchReportsCancellation() async throws {
        ProviderStub.enqueue(say("late"))
        let task = Task { @MainActor in try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: self.spec(), manager: self.m) } }
        task.cancel()
        let out = try await task.value
        XCTAssertTrue(out.hasPrefix("[Task 'Investigate' was cancelled]") || out.contains("late"),
                      "a cancel racing the first turn either lands (cancelled) or loses the race (answer): \(out)")
        let run = try XCTUnwrap(SubAgentRegistry.shared.active.first)
        XCTAssertNotEqual(run.status, .running, "the registry never leaves a finished agent running")
    }

    // MARK: implement

    func testImplementAgentCommitsInAnIsolatedWorktree() async throws {
        try GitFixtures.initRepo(at: workspace)
        let identity = GitIdentityStore.shared
        let savedID = (identity.name, identity.email)
        identity.name = "Ari Tests"; identity.email = "tests@example.invalid"
        defer { identity.name = savedID.0; identity.email = savedID.1 }
        try put("base.txt", "base\n")
        _ = try GitService.shared.add(at: workspace, path: "base.txt")
        _ = try GitService.shared.commit(at: workspace, message: "base", addAll: false, amend: false)

        let file = "\(marker)-feature.txt"
        ProviderStub.enqueue(
            call("git_push", ["note": marker]),
            call("run_command", ["command": "ls \(marker)"]),
            call("write_file", ["path": file, "content": "agent was here\n"]),
            call("git_add", ["path": file]),
            call("git_commit", ["message": "Add \(marker) feature"]),
            say("Implemented the feature."))

        let out = try await CodeSessionManager.$subagentRoute.withValue(Self.route) { try await SubAgentRunner.run(spec: spec("implement", prompt: "build it \(marker)"), manager: m) }

        XCTAssertTrue(out.hasPrefix("[Task: Investigate] mode=implement\nbranch: ari/agent/"), out)
        XCTAssertTrue(out.contains("## Agent summary\nImplemented the feature."), out)
        XCTAssertTrue(out.contains("## recent commits (worktree)"))
        XCTAssertTrue(out.contains("Add \(marker) feature"), "the commit shows up in the worktree log")
        XCTAssertTrue(out.contains("Prune when done: {\"tool\":\"worktree_prune\""))
        XCTAssertFalse(exists(file), "the main working tree is untouched")
        let trees = try GitService.shared.listAriWorktrees(at: workspace)
        XCTAssertEqual(trees.count, 1)
        XCTAssertEqual(try GitFixtures.read(file, in: URL(fileURLWithPath: try XCTUnwrap(trees.first).path)), "agent was here\n")
        let run = try XCTUnwrap(SubAgentRegistry.shared.active.first)
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.mode, .implement)
        XCTAssertEqual(run.steps.map(\.tool), ["git_push", "run_command", "write_file", "git_add", "git_commit"])
        XCTAssertEqual(run.steps.map(\.success), [false, false, true, true, true], "push and shell are not in the implement allowlist")
        let bodies = sentTexts()
        XCTAssertTrue(bodies[1].contains("[git_push blocked] Not allowed in implement subagent."), bodies[1])
        XCTAssertTrue(bodies[2].contains("[run_command blocked]"), bodies[2])
        XCTAssertNil(m.isolatedWorkspaceOverride, "isolation is released afterwards")
    }
}
