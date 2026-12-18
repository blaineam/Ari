//
//  SubAgentRunnerTests.swift
//  AriTests
//
//  Multi-agent plumbing that does not need a live model: mode parsing,
//  iteration caps, tool policies, the UI registry, concurrency preferences,
//  and the runner's guard rails (no workspace, too many agents, implement
//  outside a git repository). The model loop itself needs a real provider
//  and is not exercised here.
//

import XCTest
@testable import Ari

@MainActor
final class SubAgentRunnerTests: CodeSessionManagerTestCase {

    private var begun: [UUID] = []
    private var savedPrefs: [String: Any?] = [:]
    private let prefKeys = [SubAgentPreferences.maxImplementKey, SubAgentPreferences.maxResearchKey,
                            SubAgentPreferences.pruneOnDeactivateKey]

    override func setUp() async throws {
        try await super.setUp()
        for k in prefKeys { savedPrefs[k] = UserDefaults.standard.object(forKey: k) }
    }

    override func tearDown() async throws {
        for id in begun { SubAgentRegistry.shared.finish(id, status: .cancelled) }
        for (k, v) in savedPrefs {
            if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        try await super.tearDown()
    }

    private func begin(_ mode: SubAgentMode) -> UUID {
        let id = SubAgentRegistry.shared.begin(description: "test \(mode)", mode: mode)
        begun.append(id)
        return id
    }

    func testModeParsing() {
        for raw in ["implement", "IMPL", " write ", "code", "worktree"] {
            XCTAssertEqual(SubAgentMode.parse(raw), .implement, raw)
        }
        for raw in [nil, "", "research", "explore", "anything"] {
            XCTAssertEqual(SubAgentMode.parse(raw), .research, raw ?? "nil")
        }
    }

    func testSpecDefaultsAndCaps() {
        let research = SubAgentSpec.from(parameters: [:], description: "d", prompt: "p")
        XCTAssertEqual(research.mode, .research)
        XCTAssertEqual(research.maxIterations, 10)
        XCTAssertNil(research.branch)

        let impl = SubAgentSpec.from(parameters: ["mode": "implement", "branch": "b", "baseRef": "dev"], description: "d", prompt: "p")
        XCTAssertEqual(impl.maxIterations, 25)
        XCTAssertEqual(impl.branch, "b")
        XCTAssertEqual(impl.baseRef, "dev")

        XCTAssertEqual(SubAgentSpec.from(parameters: ["max_iterations": "99"], description: "", prompt: "").maxIterations, 15)
        XCTAssertEqual(SubAgentSpec.from(parameters: ["mode": "implement", "max_iterations": "99"], description: "", prompt: "").maxIterations, 40)
        XCTAssertEqual(SubAgentSpec.from(parameters: ["max_iterations": "-3"], description: "", prompt: "").maxIterations, 1)
        XCTAssertEqual(SubAgentSpec.from(parameters: ["max_iterations": "x", "base_ref": "main"], description: "", prompt: "").baseRef, "main")
    }

    func testToolPoliciesAreReadOnlyForResearchAndLocalOnlyForImplement() {
        let research = SubAgentToolPolicy.allowed(for: .research)
        let implement = SubAgentToolPolicy.allowed(for: .implement)
        XCTAssertTrue(research.isSubset(of: implement))
        for tool in research where tool != "batch" {
            XCTAssertTrue(ToolCall(tool: tool, parameters: tool == "web_fetch" ? ["url": "https://example.com/"] : [:]).isReadOnly, "\(tool) in the research policy must be read-only")
        }
        for forbidden in ["run_command", "git_push", "git_pull", "git_checkout", "task", "worktree_merge"] {
            XCTAssertFalse(implement.contains(forbidden), forbidden)
        }
        XCTAssertTrue(implement.isSuperset(of: ["write_file", "edit_file", "patch", "git_commit"]))
    }

    func testPreferencesClampAndDefault() {
        UserDefaults.standard.removeObject(forKey: SubAgentPreferences.maxImplementKey)
        UserDefaults.standard.removeObject(forKey: SubAgentPreferences.maxResearchKey)
        UserDefaults.standard.removeObject(forKey: SubAgentPreferences.pruneOnDeactivateKey)
        XCTAssertEqual(SubAgentPreferences.maxConcurrentImplement, 2)
        XCTAssertEqual(SubAgentPreferences.maxConcurrentResearch, 4)
        XCTAssertTrue(SubAgentPreferences.pruneOnDeactivate)

        SubAgentPreferences.maxConcurrentImplement = 100
        XCTAssertEqual(SubAgentPreferences.maxConcurrentImplement, SubAgentPreferences.maxImplementCap)
        SubAgentPreferences.maxConcurrentResearch = 0
        XCTAssertEqual(SubAgentPreferences.maxConcurrentResearch, 1)
        SubAgentPreferences.pruneOnDeactivate = false
        XCTAssertFalse(SubAgentPreferences.pruneOnDeactivate)
        XCTAssertEqual(SubAgentRunner.maxConcurrentImplement, SubAgentPreferences.maxConcurrentImplement)
        XCTAssertTrue(SubAgentPreferences.setupWalkthrough.contains("up to \(SubAgentPreferences.maxImplementCap) concurrent"))
    }

    func testNumericSettingsClampAndPersist() {
        let settings = CodeSessionNumericSettings.shared
        let original = (settings.maxImplement, settings.maxResearch, settings.maxAgenticIterations, settings.pruneOnDeactivate)
        defer {
            settings.maxImplement = original.0
            settings.maxResearch = original.1
            settings.maxAgenticIterations = original.2
            settings.pruneOnDeactivate = original.3
        }
        settings.maxImplement = 50
        XCTAssertEqual(settings.maxImplement, SubAgentPreferences.maxImplementCap)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: SubAgentPreferences.maxImplementKey), SubAgentPreferences.maxImplementCap)
        settings.maxResearch = 3
        XCTAssertEqual(UserDefaults.standard.integer(forKey: SubAgentPreferences.maxResearchKey), 3)
        settings.maxAgenticIterations = 1
        XCTAssertEqual(settings.maxAgenticIterations, 10)
        XCTAssertEqual(CodeSessionManager.maxAgenticIterations, 10)
        settings.pruneOnDeactivate = false
        XCTAssertFalse(SubAgentPreferences.pruneOnDeactivate)
    }

    func testRegistryTracksStepsAndCaps() {
        let registry = SubAgentRegistry.shared
        let before = registry.runningCount
        let id = begin(.implement)
        XCTAssertEqual(registry.runningCount, before + 1)
        XCTAssertGreaterThanOrEqual(registry.runningImplementCount, 1)
        registry.update(id, tool: "read_file", iteration: 3)
        for i in 0..<15 { registry.appendStep(id, tool: "t\(i)", summary: "s", success: i % 2 == 0) }
        let row = try? XCTUnwrap(registry.active.first { $0.id == id })
        XCTAssertEqual(row?.currentTool, "read_file")
        XCTAssertEqual(row?.iteration, 3)
        XCTAssertEqual(row?.steps.count, 12, "step history is capped")
        XCTAssertEqual(row?.steps.first?.tool, "t3")

        registry.finish(id, status: .failed, error: "boom")
        let done = registry.active.first { $0.id == id }
        XCTAssertEqual(done?.status, .failed)
        XCTAssertEqual(done?.lastError, "boom")
        XCTAssertNil(done?.currentTool)
        XCTAssertEqual(registry.runningCount, before)

        // Unknown ids are ignored.
        registry.update(UUID(), tool: "x", iteration: 1)
        registry.appendStep(UUID(), tool: "x", summary: "", success: true)
        registry.finish(UUID(), status: .completed)

        for _ in 0..<14 { _ = begin(.research) }
        XCTAssertLessThanOrEqual(registry.active.count, 12, "published list is capped")
    }

    // MARK: - Runner guard rails

    func testRunRequiresAWorkspace() async {
        install([])
        do {
            _ = try await SubAgentRunner.run(spec: SubAgentSpec.from(parameters: [:], description: "d", prompt: "p"), manager: m)
            XCTFail("ran without a workspace")
        } catch {
            XCTAssertEqual(error.localizedDescription, ToolError.noWorkspace.localizedDescription)
        }
    }

    func testImplementIsRejectedWhenTooManyAreRunning() async throws {
        SubAgentPreferences.maxConcurrentImplement = 1
        _ = begin(.implement)
        let spec = SubAgentSpec.from(parameters: ["mode": "implement"], description: "Refactor", prompt: "p")
        let out = try await SubAgentRunner.run(spec: spec, manager: m)
        XCTAssertTrue(out.hasPrefix("[Task: Refactor] mode=implement\nRejected: too many implement subagents already running (max 1)."))
    }

    func testResearchIsRejectedWhenTooManyAreRunning() async throws {
        SubAgentPreferences.maxConcurrentResearch = 1
        _ = begin(.research)
        let out = try await m.executeToolForAgent(ToolCall(tool: "task", parameters: ["description": "Explore", "prompt": "p"]))
        XCTAssertTrue(out.hasPrefix("[Task: Explore] mode=research\nRejected: too many research subagents already running (max 1)."), out)
    }

    func testImplementOutsideAGitRepositoryFailsWithoutStartingAnAgent() async throws {
        SubAgentPreferences.maxConcurrentImplement = 8
        let before = SubAgentRegistry.shared.active.count
        let spec = SubAgentSpec.from(parameters: ["mode": "implement"], description: "Fix", prompt: "p")
        let out = try await SubAgentRunner.run(spec: spec, manager: m)
        XCTAssertTrue(out.hasPrefix("[Task: Fix] mode=implement\nFailed to create worktree: Not a git repository"), out)
        XCTAssertEqual(SubAgentRegistry.shared.active.count, before, "no agent row for a task that never started")
    }
}
