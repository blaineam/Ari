//
//  CodeSessionViewsTests.swift
//  AriTests
//
//  The diff parser behind the visual git diff, the tool-log formatting helpers,
//  and render smoke tests for the Code Session sheets (hosted in a window on
//  the iOS simulator so their bodies actually evaluate).
//

import XCTest
import SwiftUI
@testable import Ari

// MARK: - GitDiffParser (pure)

final class GitDiffParserTests: XCTestCase {

    private let sample = """
    diff --git a/Sources/App.swift b/Sources/App.swift
    index 1111111..2222222 100644
    --- a/Sources/App.swift
    +++ b/Sources/App.swift
    @@ -3,4 +3,5 @@ func demo() {
     let a = 1
    -let b = 2
    +let b = 3
    +let c = 4
     print(a)
    \\ No newline at end of file
    @@ -20,2 +21,2 @@ tail
     keep
    -old
    +new
    diff --git a/README.md b/README.md
    new file mode 100644
    --- /dev/null
    +++ b/README.md
    @@ -0,0 +1,2 @@
    +hello
    +world
    """

    func testParsesFilesHunksAndCounts() {
        let files = GitDiffParser.parse(sample)
        XCTAssertEqual(files.map(\.filename), ["Sources/App.swift", "README.md"])
        XCTAssertEqual(files[0].hunks.count, 2)
        XCTAssertEqual(files[0].additions, 3)
        XCTAssertEqual(files[0].deletions, 2)
        XCTAssertEqual(files[1].additions, 2)
        XCTAssertEqual(files[1].deletions, 0)
        XCTAssertEqual(files[0].hunks[0].header, "@@ -3,4 +3,5 @@ func demo() {")
    }

    func testLineNumbersTrackOldAndNewSides() {
        let hunk = GitDiffParser.parse(sample)[0].hunks[0]
        let l = hunk.lines
        XCTAssertEqual(l.map(\.type), [.context, .deletion, .addition, .addition, .context])
        XCTAssertEqual(l[0].oldLineNumber, 3); XCTAssertEqual(l[0].newLineNumber, 3)
        XCTAssertEqual(l[1].oldLineNumber, 4); XCTAssertNil(l[1].newLineNumber)
        XCTAssertNil(l[2].oldLineNumber); XCTAssertEqual(l[2].newLineNumber, 4)
        XCTAssertEqual(l[3].newLineNumber, 5)
        XCTAssertEqual(l[4].oldLineNumber, 5); XCTAssertEqual(l[4].newLineNumber, 6)
        XCTAssertEqual(l[1].content, "let b = 2")
        // The "\ No newline" meta line is dropped, not turned into content.
        XCTAssertFalse(l.contains { $0.content.contains("No newline") })
    }

    func testSecondHunkStartsAtItsOwnHeaderNumbers() {
        let hunk = GitDiffParser.parse(sample)[0].hunks[1]
        XCTAssertEqual(hunk.lines.first?.oldLineNumber, 20)
        XCTAssertEqual(hunk.lines.first?.newLineNumber, 21)
    }

    func testEmptyAndGarbageInputYieldNoFiles() {
        XCTAssertTrue(GitDiffParser.parse("").isEmpty)
        XCTAssertTrue(GitDiffParser.parse("just some prose\nwith lines").isEmpty)
    }

    func testBinaryAndRenameHeadersAreSkippedWithoutHunks() {
        let text = """
        diff --git a/old.png b/new.png
        similarity index 100%
        rename from old.png
        rename to new.png
        Binary files differ
        """
        let files = GitDiffParser.parse(text)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].filename, "new.png")
        XCTAssertTrue(files[0].hunks.isEmpty)
    }

    func testExtractDiffContentSplitsSummaryAndFence() {
        let result = "<!-- GIT_DIFF_RESULT -->\n2 files changed\n```diff\ndiff --git a/x b/x\n@@ -1 +1 @@\n-a\n+b\n```"
        let (summary, diff) = GitDiffParser.extractDiffContent(from: result)
        XCTAssertEqual(summary, "2 files changed")
        XCTAssertTrue(diff.hasPrefix("diff --git a/x b/x"))
        XCTAssertFalse(diff.contains("```"))
        XCTAssertTrue(result.isGitDiffResult)
        XCTAssertFalse("plain".isGitDiffResult)
    }

    func testExtractDiffContentWithoutFenceKeepsEverythingAsSummary() {
        let (summary, diff) = GitDiffParser.extractDiffContent(from: "<!-- GIT_DIFF_RESULT -->\nNo changes")
        XCTAssertEqual(summary, "No changes")
        XCTAssertEqual(diff, "")
    }
}

// MARK: - Tool log helpers (pure)

final class ToolCallLogFormattingTests: XCTestCase {

    func testFormatDurationBuckets() {
        XCTAssertEqual(ToolCallLogSheet.formatDuration(0.25), "250ms")
        XCTAssertEqual(ToolCallLogSheet.formatDuration(1.5), "1.5s")
        XCTAssertEqual(ToolCallLogSheet.formatDuration(59.94), "59.9s")
        XCTAssertEqual(ToolCallLogSheet.formatDuration(125), "2m 5s")
    }

    func testIconsAreStablePerTool() {
        XCTAssertEqual(ToolCallResult.icon(for: "read_file"), "doc.text")
        XCTAssertEqual(ToolCallResult.icon(for: "run_command"), "terminal")
        XCTAssertEqual(ToolCallResult.icon(for: "web_fetch"), "globe")
        XCTAssertFalse(ToolCallResult.icon(for: "totally_unknown_tool").isEmpty)
    }
}

// MARK: - Render smoke tests

@MainActor
final class CodeSessionViewsRenderTests: CodeSessionManagerTestCase {

    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        for w in windows { w.isHidden = true; w.rootViewController = nil }
        windows.removeAll()
        try await super.tearDown()
    }

    /// Host `view` in a real window, force a layout pass and return the host.
    @discardableResult
    private func render<V: View>(_ view: V, size: CGSize = CGSize(width: 402, height: 874),
                                 file: StaticString = #filePath, line: UInt = #line) throws -> UIHostingController<V> {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("the test host has no window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        windows.append(window)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(host.view.bounds.width, 0, file: file, line: line)
        return host
    }

    private func result(_ tool: String, ok: Bool, output: String = "out", error: String? = nil) -> ToolCallResult {
        ToolCallResult(toolCallID: UUID(), tool: tool, success: ok, output: output, error: error,
                       duration: 0.4, paramSummary: "path=a.txt")
    }

    func testGitDiffViewRendersParsedResult() throws {
        let diff = "<!-- GIT_DIFF_RESULT -->\n1 file\n```diff\ndiff --git a/a b/a\n@@ -1 +1 @@\n-x\n+y\n```"
        try render(GitDiffView(result: diff))
        try render(GitDiffView(result: "<!-- GIT_DIFF_RESULT -->\nNo changes"))
    }

    func testToolCallLogSheetEmptyAndPopulated() throws {
        m.executedResults = []
        try render(ToolCallLogSheet())
        m.executedResults = [
            result("read_file", ok: true),
            result("run_command", ok: false, output: "", error: "exit 1"),
        ]
        try render(ToolCallLogSheet())
    }

    func testToolCallLogSheetShowsTheLiveRow() throws {
        m.currentToolName = "run_command"
        defer { m.currentToolName = nil }
        m.executedResults = []
        try render(ToolCallLogSheet())
        m.executedResults = [result("read_file", ok: true), result("write_file", ok: true)]
        try render(ToolCallLogSheet())
    }

    func testGitSettingsViewRenders() throws {
        try render(GitSettingsView())
    }

    func testBrowserSheetRenders() throws {
        try render(BrowserSheet())
    }

    func testCodeSessionViewRendersInactiveAndActive() throws {
        m.restoreState(CodeSessionManager.CodeSessionState(
            isActive: false, workspaceURLs: [], activeConversationID: nil,
            workspaceManagers: [:], shellExecutors: [:], workspaceBookmarks: [:],
            pendingToolCalls: [], executedResults: []))
        try render(CodeSessionView())
        install([workspace])
        m.executedResults = [result("read_file", ok: true)]
        try render(CodeSessionView())
    }

    func testSessionChangesDiffSheetRenders() throws {
        install([workspace])
        try render(SessionChangesDiffSheet(session: m))
    }

    func testNumberTickerClampsAndRenders() throws {
        var value = 5
        let binding = Binding(get: { value }, set: { value = $0 })
        try render(CodeSessionNumberTicker(value: binding, range: 1...10))
    }

    func testMCPSettingsViewAndSheetsRender() throws {
        try render(MCPSettingsView())
        try render(MCPAddServerSheet(onAdd: { _ in }))
        let server = MCPServerConfig(name: "Local", endpoint: URL(string: "http://127.0.0.1:9/mcp")!)
        try render(MCPEditServerSheet(server: server, onSave: { _ in }))
        try render(MCPServerRow(server: server, manager: MCPManager.shared))
    }
}
