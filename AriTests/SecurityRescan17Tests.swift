//
//  SecurityRescan17Tests.swift
//  AriTests
//
//  Regression tests for the seventeenth security round: an index written with `index.skipHash=true` no longer locks a repository out of trust,
//  extra model calls (context compaction, subagents) go only to the provider the conversation already uses, dispatched runs that apply overrides never
//  overlap another run, a dispatched run leaves no remote-device state behind, the MCP edit sheet keeps custom headers, template flattening and
//  LSP positions are bounded, and a snapshot cannot claim privacy for a conversation this device has never seen. The same corpus runs in
//  scripts/harness/run_verifier.sh, run_trust.sh (real /usr/bin/git) and run_mcp.sh, where it fails on 347371d.
//

import XCTest
@testable import Ari

final class SecurityRescan17Tests: XCTestCase {

    private func tempDir(_ name: String) -> String {
        let p = NSTemporaryDirectory() + "/\(name)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    private func source(_ relative: String) throws -> String {
        // AriTests/<this file> -> repository root -> Ari/<relative>
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Ari/" + relative), encoding: .utf8)
    }

    // MARK: skipHash index

    func testSkippedChecksumIndexIsNotTreatedAsHoldingAGitlink() throws {
        let dir = tempDir("ari-r17-index")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // "DIRC", version 2, zero entries, then the 20 zero bytes `index.skipHash=true` writes.
        var data = Data([0x44, 0x49, 0x52, 0x43, 0, 0, 0, 2, 0, 0, 0, 0])
        data.append(Data(count: 20))
        try data.write(to: URL(fileURLWithPath: dir + "/index"))
        XCTAssertFalse(WorkspaceTrust.indexHasGitlink(dir + "/index"))
        // control: a trailer that is neither a checksum nor all zeros still fails closed
        data[data.count - 1] = 1
        try data.write(to: URL(fileURLWithPath: dir + "/bad"))
        XCTAssertTrue(WorkspaceTrust.indexHasGitlink(dir + "/bad"))
        // control: a skipped-checksum index that claims an entry it does not hold is malformed
        var cut = Data([0x44, 0x49, 0x52, 0x43, 0, 0, 0, 2, 0, 0, 0, 3])
        cut.append(Data(count: 20))
        try cut.write(to: URL(fileURLWithPath: dir + "/cut"))
        XCTAssertTrue(WorkspaceTrust.indexHasGitlink(dir + "/cut"))
    }

    // MARK: Derived model calls

    func testDerivedCallsGoOnlyToTheConversationsOwnProvider() {
        let dcp = CodeSessionManager.derivedCallProvider
        XCTAssertNil(dcp(.local, false, .openai, false))
        XCTAssertNil(dcp(.appleIntelligence, false, .grok, false))
        XCTAssertNil(dcp(.openai, true, .openai, true), "a private conversation never derives a cloud call")
        XCTAssertEqual(dcp(.anthropic, true, .openai, false), .anthropic)
        XCTAssertEqual(dcp(.local, true, .gemini, false), .gemini)
    }

    func testDeterministicCompactionKeepsPathsAndNoContent() {
        let dropped = [Ari.Chat(role: .user, content: "Fix Sources/App/Login.swift"),
                       Ari.Chat(role: .user, content: "result: /Users/x/p/Login.swift token=sk-SECRET-123 body")]
        let note = CodeSessionManager.deterministicCompactionSummary(dropped: dropped)
        XCTAssertTrue(note.contains("Fix Sources/App/Login.swift"))
        XCTAssertTrue(note.contains("/Users/x/p/Login.swift"))
        XCTAssertFalse(note.contains("sk-SECRET-123"))
    }

    func testCompactionAndSubagentsUseTheConversationProviderNotTheGlobalOne() throws {
        let chat = try source("ChatUI/ChatView.swift")
        XCTAssertTrue(chat.contains("applyOverrideSettings(provider: derived.provider"))
        XCTAssertFalse(chat.contains("conversationBot.lastUsedProvider != .local\n                    ? conversationBot.lastUsedProvider\n                    : conversationBot.selectedCloudProvider"))
        let sub = try source("CodeSession/SubAgentRunner.swift")
        XCTAssertTrue(sub.contains("guard let route = CodeSessionManager.subagentRoute, let provider = route.provider"))
    }

    // MARK: Dispatched runs

    func testDispatchedRunGateExcludesOverlap() async {
        let gate = RemoteRunGate()
        final class Counter: @unchecked Sendable { let l = NSLock(); var active = 0; var overlap = false
            func enter(_ exclusive: Bool) { l.lock(); active += 1; if exclusive && active > 1 { overlap = true }; l.unlock() }
            func leave() { l.lock(); active -= 1; l.unlock() } }
        let c = Counter()
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<6 {
                let exclusive = i % 2 == 0
                g.addTask {
                    await gate.acquire(exclusive: exclusive)
                    c.enter(exclusive)
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    c.leave()
                    gate.release(exclusive: exclusive)
                }
            }
        }
        XCTAssertFalse(c.overlap)
    }

    func testFirstSeenTableAlwaysRecordsANewPrompt() {
        var table: [UUID: Date] = [:]
        let now = Date()
        for i in 0..<512 { table[UUID()] = now.addingTimeInterval(Double(-i)) }
        let id = UUID()
        let first = DispatchQueueProcessor.recordFirstSeen(&table, id: id, now: now, timeout: 3600, capacity: 512)
        XCTAssertEqual(table[id], first)
        XCTAssertEqual(table.count, 512)
    }

    @MainActor
    func testRestoreStateClearsTheDispatchersDeviceID() throws {
        let src = try source("CodeSession/CodeSessionManager.swift")
        let a = try XCTUnwrap(src.range(of: "func restoreState(_ state: CodeSessionState) {"))
        let body = String(src[a.lowerBound...].prefix(1800))
        XCTAssertTrue(body.contains("remoteDispatchSourceDeviceID = nil"))
        XCTAssertTrue(body.contains("activeBrowsableRoots.removeAll()"))
    }

    // MARK: MCP

    func testEditedConfigKeepsCustomHeaders() {
        let cfg = MCPServerConfig(name: "n", endpoint: URL(string: "https://example.com/mcp")!, authToken: "t", customHeaders: ["X-API-Key": "k"])
        let edited = cfg.edited(name: "n2", endpoint: cfg.endpoint, authToken: "t", isEnabled: false)
        XCTAssertEqual(edited.customHeaders, ["X-API-Key": "k"])
        XCTAssertEqual(edited.id, cfg.id)
        XCTAssertFalse(edited.isEnabled)
    }

    func testToolsWithUnprintableArgumentNamesAreNotOffered() {
        func tool(_ keys: [String]) -> MCPTool {
            var props: [String: MCPPropertySchema] = [:]
            for k in keys { props[k] = MCPPropertySchema(type: "string", description: nil, enumValues: nil) }
            return MCPTool(name: "t", description: nil, inputSchema: MCPToolInputSchema(type: "object", properties: props, required: nil))
        }
        XCTAssertFalse(MCPManager.hasPlainPropertyKeys(tool(["a`b"])))
        XCTAssertFalse(MCPManager.hasPlainPropertyKeys(tool([String(repeating: "k", count: 65)])))
        XCTAssertTrue(MCPManager.hasPlainPropertyKeys(tool(["path", "max results"])))
    }

    // MARK: Bounded inputs

    func testNestedTemplateGroupsAreBounded() {
        let template = "{" + String(repeating: "{a,b}", count: 63) + "}"
        let first = Array(TemplatePermutationSequence(template: template).prefix(5))
        XCTAssertEqual(first.count, 5)
    }

    #if os(macOS)  // the LSP client is macOS-only
    func testLSPPositionsAreRangeChecked() {
        XCTAssertNil(CodeSessionManager.lspPosition("9223372036854775807"))
        XCTAssertNil(CodeSessionManager.lspPosition("-1"))
        XCTAssertEqual(CodeSessionManager.lspPosition("12"), 12)
    }
    #endif

    func testApprovalFileReadIsBounded() throws {
        let dir = tempDir("ari-r17-approval")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let big = URL(fileURLWithPath: dir + "/ApprovalRequest_big.json")
        try Data(count: RemoteApprovalManager.maxApprovalFileBytes + 1).write(to: big)
        XCTAssertNil(RemoteApprovalManager.boundedApprovalFileData(at: big))
        let chat = try source("ChatUI/ChatView.swift")
        XCTAssertFalse(chat.contains("hasPrefix(\"ApprovalRequest_\")"), "the poll reads only the file it posted")
    }

    // MARK: Snapshot privacy, observers, intents

    func testSnapshotCannotClaimPrivacyForAnUnknownConversation() {
        XCTAssertFalse(ConversationMerge.privacyMatches(syncedIsPrivate: true, localIsPrivate: nil, assumePrivate: false))
        XCTAssertTrue(ConversationMerge.privacyMatches(syncedIsPrivate: false, localIsPrivate: nil, assumePrivate: false))
    }

    func testChatViewObserversAreRegisteredOnce() throws {
        let chat = try source("ChatUI/ChatView.swift")
        XCTAssertTrue(chat.contains("ChatViewObservers.shared.removeAll(owner: observerOwner)"))
        XCTAssertFalse(chat.contains("            NotificationCenter.default.addObserver(\n                forName: .cloudKitConversationSyncSignal"))
    }

    func testLockedDeviceIntentsRequireAuthentication() throws {
        let intents = try source("AppIntents.swift")
        for name in ["OpenConversation", "AskAri", "StartConversation", "GenerateImage", "EditImage", "AnalyzeDocuments"] {
            let r = try XCTUnwrap(intents.range(of: "struct \(name): AppIntent {\n"), name)
            XCTAssertTrue(intents[r.upperBound...].prefix(400).contains(".requiresAuthentication"), name)
        }
    }

    func testRemoteWorkspacePickerSendsNothing() throws {
        let chat = try source("ChatUI/ChatView.swift")
        XCTAssertFalse(chat.contains(".init(action: .addWorkspacePath"))
    }
}
