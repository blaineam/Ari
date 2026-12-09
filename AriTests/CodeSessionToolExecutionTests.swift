//
//  CodeSessionToolExecutionTests.swift
//  AriTests
//
//  Drives CodeSessionManager.executeTool (via executeToolForAgent) against a
//  throwaway workspace: read / write / edit / multiedit / patch / undo / glob /
//  search / list / diff / todo / batch / plan mode / document + image tools.
//  Every test asserts both the on-disk result and the text handed back to the
//  model, and the singleton's previous state is restored in tearDown.
//
//  The workspace is installed with restoreState() and no ShellExecutor, so the
//  post-edit formatter / diagnostics hooks are inert and nothing spawns a shell.
//

import XCTest
import UIKit
import Combine
@testable import Ari

@MainActor
class CodeSessionManagerTestCase: XCTestCase {

    let m = CodeSessionManager.shared
    var root: URL!
    var workspace: URL!
    private var saved: CodeSessionManager.CodeSessionState!
    private var savedDefaults: [String: Any?] = [:]
    private static let defaultsKeys = [
        "CodeSession_AutoApproveReads", "CodeSession_AutoApproveWorkspaceEdits", "CodeSession_AutoApproveReadCommands",
        "CodeSession_AutoMode", "CodeSession_AutoDiagnostics", "CodeSession_AutoFormat", "CodeSession_EnvProtection",
        "CodeSession_MaxAgenticIterations",
    ]

    override func setUp() async throws {
        try await super.setUp()
        saved = m.saveCurrentState()
        for k in Self.defaultsKeys { savedDefaults[k] = UserDefaults.standard.object(forKey: k) }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeSessionTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspace = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        install([workspace])
        m.sessionMode = .code
        m.autoMode = .off
        m.envProtection = true
    }

    override func tearDown() async throws {
        m.stopAgenticLoop()
        m.sessionMode = .code
        m.restoreState(saved)
        for (k, v) in savedDefaults {
            if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    /// Point the singleton at exactly these workspaces (clears tracking + undo history).
    func install(_ urls: [URL]) {
        var managers: [URL: WorkspaceManager] = [:]
        for u in urls { managers[u] = WorkspaceManager(url: u) }
        m.restoreState(CodeSessionManager.CodeSessionState(
            isActive: !urls.isEmpty, workspaceURLs: urls, activeConversationID: nil,
            workspaceManagers: managers, shellExecutors: [:], workspaceBookmarks: [:],
            pendingToolCalls: [], executedResults: []
        ))
    }

    @discardableResult
    func put(_ rel: String, _ content: String, in base: URL? = nil) throws -> URL {
        let url = (base ?? workspace).appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func disk(_ rel: String) throws -> String {
        try String(contentsOf: workspace.appendingPathComponent(rel), encoding: .utf8)
    }

    func exists(_ rel: String) -> Bool {
        FileManager.default.fileExists(atPath: workspace.appendingPathComponent(rel).path)
    }

    func run(_ tool: String, _ params: [String: String] = [:]) async throws -> String {
        try await m.executeToolForAgent(ToolCall(tool: tool, parameters: params))
    }

    func runError(_ tool: String, _ params: [String: String] = [:],
                  file: StaticString = #filePath, line: UInt = #line) async -> Error? {
        do {
            let out = try await run(tool, params)
            XCTFail("\(tool) unexpectedly succeeded: \(out.prefix(200))", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    /// Push a file's mtime into the future so the staleness check sees an external edit.
    func touchInFuture(_ rel: String) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)],
                                              ofItemAtPath: workspace.appendingPathComponent(rel).path)
    }
}

final class CodeSessionToolExecutionTests: CodeSessionManagerTestCase {

    // MARK: - read_file

    func testReadFileNumbersLinesAndInjectsDirectoryRulesOnce() async throws {
        try put("AGENTS.md", "Root rule: use tabs")
        try put("src/CLAUDE.md", "Src rule: no force unwraps")
        try put("src/a.swift", "let a = 1\nlet b = 2")

        let first = try await run("read_file", ["path": "src/a.swift"])
        XCTAssertTrue(first.hasPrefix("1\tlet a = 1\n2\tlet b = 2\n"))
        XCTAssertTrue(first.contains("[Project Rules from project/AGENTS.md]\nRoot rule: use tabs"))
        XCTAssertTrue(first.contains("[Project Rules from src/CLAUDE.md]\nSrc rule: no force unwraps"))

        let second = try await run("read_file", ["path": "src/a.swift", "start_line": "2", "end_line": "2"])
        XCTAssertEqual(second, "[Lines 2-2 of 2 in src/a.swift]\n2\tlet b = 2\n", "rules are injected once per session")
    }

    func testReadFileCredentialProtection() async throws {
        try put(".env", "API_KEY=sekrit")
        try put("cert.pem", "-----BEGIN-----")
        let env = try await run("read_file", ["path": ".env"])
        XCTAssertTrue(env.hasPrefix("⚠️ Security: '.env' may contain credentials"))
        XCTAssertFalse(env.contains("sekrit"))
        let pem = try await run("read_file", ["path": "cert.pem"])
        XCTAssertTrue(pem.hasPrefix("⚠️ Security:"))

        m.envProtection = false
        let raw = try await run("read_file", ["path": ".env"])
        XCTAssertEqual(raw, "1\tAPI_KEY=sekrit\n")
    }

    func testReadFileErrors() async throws {
        let missing = await runError("read_file")
        XCTAssertEqual(missing?.localizedDescription, "Missing required parameter(s): path")
        let notFound = await runError("read_file", ["path": "nope.txt"])
        guard case .fileNotFound = notFound as? WorkspaceError else { return XCTFail("\(String(describing: notFound))") }
        let escape = await runError("read_file", ["path": "../outside.txt"])
        XCTAssertNotNil(escape as? WorkspaceError)
    }

    func testToolsWithoutAnyWorkspaceReportNoWorkspace() async throws {
        install([])
        let err = await runError("read_file", ["path": "a"])
        XCTAssertEqual(err?.localizedDescription, ToolError.noWorkspace.localizedDescription)
        let glob = await runError("glob", ["pattern": "*"])
        XCTAssertEqual(glob?.localizedDescription, ToolError.noWorkspace.localizedDescription)
        let git = await runError("git_status")
        XCTAssertEqual(git?.localizedDescription, ToolError.noWorkspace.localizedDescription)
        XCTAssertEqual(m.getSystemPromptAddition(), "", "no prompt without a workspace")
    }

    // MARK: - write_file

    func testWriteNewFileThenUndoRestoresEmptyBeforeState() async throws {
        let out = try await run("write_file", ["path": "notes/todo.md", "content": "a\nb\nc"])
        XCTAssertEqual(out, "File written successfully: notes/todo.md (3 lines)")
        XCTAssertEqual(try disk("notes/todo.md"), "a\nb\nc")
        XCTAssertEqual(m.fileVersionStore.versionCount(for: "notes/todo.md"), 1)
        XCTAssertEqual(m.filesModifiedCount, 1)

        let undo = try await run("undo_edit", [:])
        XCTAssertTrue(undo.hasPrefix("Undo successful: reverted 'notes/todo.md' to state before write_file"))
        XCTAssertTrue(undo.hasSuffix("0 more undo(s) available for this file."))
        XCTAssertEqual(try disk("notes/todo.md"), "")

        let none = await runError("undo_edit", [:])
        XCTAssertTrue(none?.localizedDescription.contains("No version history available for 'any file'") == true)
        let nonePath = await runError("undo_edit", ["path": "./notes/todo.md"])
        XCTAssertTrue(nonePath?.localizedDescription.contains("'notes/todo.md'") == true, "./ is normalised in tracking keys")
    }

    func testWriteExistingFileRequiresReadAndRejectsNoOps() async throws {
        try put("a.txt", "one\ntwo")
        let blind = await runError("write_file", ["path": "a.txt", "content": "x"])
        XCTAssertEqual(blind?.localizedDescription, ToolError.mustReadBeforeEdit(path: "a.txt").localizedDescription)

        _ = try await run("read_file", ["path": "a.txt"])
        let same = await runError("write_file", ["path": "a.txt", "content": "one\ntwo"])
        XCTAssertEqual(same?.localizedDescription, ToolError.noOpWrite(path: "a.txt").localizedDescription)

        let ok = try await run("write_file", ["path": "a.txt", "content": "one\n2"])
        XCTAssertEqual(ok, "File written successfully: a.txt (2 lines)")
        // The write counts as a read: a follow-up edit needs no re-read.
        _ = try await run("edit_file", ["path": "a.txt", "search": "2", "replace": "two"])
        XCTAssertEqual(try disk("a.txt"), "one\ntwo")

        let missing = await runError("write_file", ["path": "a.txt"])
        XCTAssertEqual(missing?.localizedDescription, "Missing required parameter(s): path and content")
    }

    func testClobberProtectionRefusesToShrinkALargeFileByHalf() async throws {
        let original = (1...150).map { "line \($0)" }.joined(separator: "\n")
        try put("big.swift", original)
        _ = try await run("read_file", ["path": "big.swift"])
        let err = await runError("write_file", ["path": "big.swift", "content": "tiny\nfile"])
        XCTAssertEqual(err?.localizedDescription,
                       ToolError.clobberProtection(path: "big.swift", existingLines: 150, newLines: 2).localizedDescription)
        XCTAssertEqual(try disk("big.swift"), original, "refused write changes nothing")

        let fine = try await run("write_file", ["path": "big.swift", "content": (1...100).map { "l\($0)" }.joined(separator: "\n")])
        XCTAssertTrue(fine.hasPrefix("File written successfully"), "shrinking by less than half is allowed")
    }

    func testClobberProtectionAlsoCoversFilesLongerThanOneReadPage() async throws {
        // read_file paginates at 500 lines; the clobber check must still see the
        // real file length, or the biggest files lose the protection entirely.
        let original = (1...1200).map { "line \($0)" }.joined(separator: "\n")
        try put("huge.swift", original)
        _ = try await run("read_file", ["path": "huge.swift"])
        let err = await runError("write_file", ["path": "huge.swift", "content": (1...300).map { "x\($0)" }.joined(separator: "\n")])
        XCTAssertEqual(err?.localizedDescription,
                       ToolError.clobberProtection(path: "huge.swift", existingLines: 1200, newLines: 300).localizedDescription)
        XCTAssertEqual(try disk("huge.swift"), original)

        let same = await runError("write_file", ["path": "huge.swift", "content": original])
        XCTAssertEqual(same?.localizedDescription, ToolError.noOpWrite(path: "huge.swift").localizedDescription,
                       "an identical rewrite of a long file is a no-op too")
    }

    func testStaleFileIsRejectedUntilReRead() async throws {
        try put("s.txt", "v1")
        _ = try await run("read_file", ["path": "s.txt"])
        try put("s.txt", "v2 (edited in another app)")
        try touchInFuture("s.txt")

        let write = await runError("write_file", ["path": "s.txt", "content": "v3"])
        XCTAssertTrue(write?.localizedDescription.hasPrefix("File 's.txt' has been modified externally") == true)
        let edit = await runError("edit_file", ["path": "s.txt", "search": "v2", "replace": "v3"])
        XCTAssertTrue(edit?.localizedDescription.hasPrefix("File 's.txt' has been modified externally") == true)
        let multi = await runError("multiedit", ["path": "s.txt", "edits": #"[{"search":"v2","replace":"v3"}]"#])
        XCTAssertTrue(multi?.localizedDescription.hasPrefix("File 's.txt' has been modified externally") == true)

        _ = try await run("read_file", ["path": "s.txt"])
        _ = try await run("edit_file", ["path": "s.txt", "search": "v2", "replace": "v3"])
        XCTAssertEqual(try disk("s.txt"), "v3 (edited in another app)")
    }

    // MARK: - edit_file

    func testEditFileSuccessAndHelpfulFailures() async throws {
        try put("e.swift", "func viewDidLoad() {\n    super.viewDidLoad()\n}\nlet x = 1\nlet x = 1\n")
        let blind = await runError("edit_file", ["path": "e.swift", "search": "a", "replace": "b"])
        XCTAssertNotNil(blind)
        _ = try await run("read_file", ["path": "e.swift"])

        let ok = try await run("edit_file", ["path": "e.swift", "search": "super.viewDidLoad()", "replace": "super.viewDidLoad()\n    setup()"])
        XCTAssertEqual(ok, "File edited successfully: e.swift (7 lines)")
        XCTAssertTrue(try disk("e.swift").contains("    setup()"))

        let missing = await runError("edit_file", ["path": "e.swift", "search": "func viewDidLoad() {\n    super.viewDidLoad(animated)", "replace": "x"])
        let text = missing?.localizedDescription ?? ""
        XCTAssertTrue(text.hasPrefix("Search string not found in 'e.swift'"))
        XCTAssertTrue(text.contains("Line 1: func viewDidLoad() {"), "points the model at the near-miss: \(text)")

        let ambiguous = await runError("edit_file", ["path": "e.swift", "search": "let x = 1", "replace": "let y = 2"])
        XCTAssertEqual(ambiguous?.localizedDescription,
                       ToolError.ambiguousEdit(path: "e.swift", occurrences: 2, searchPreview: "let x = 1").localizedDescription)

        let short = await runError("edit_file", ["path": "e.swift", "search": "zz", "replace": "y"])
        XCTAssertTrue(short?.localizedDescription.contains("Search string is too short") == true)

        let params = await runError("edit_file", ["path": "e.swift"])
        XCTAssertEqual(params?.localizedDescription, "Missing required parameter(s): path, search, and replace")
    }

    // MARK: - multiedit

    func testMultiEditAppliesSequentiallyAndIsAllOrNothing() async throws {
        try put("m.txt", "alpha\nbeta\ngamma")
        _ = try await run("read_file", ["path": "m.txt"])
        let ok = try await run("multiedit", ["path": "m.txt", "edits": #"[{"search":"alpha","replace":"ALPHA"},{"search":"ALPHA\nbeta","replace":"AB"}]"#])
        XCTAssertEqual(ok, "Multi-edit applied successfully: m.txt (2 edits, 2 lines)")
        XCTAssertEqual(try disk("m.txt"), "AB\ngamma")

        let missing = await runError("multiedit", ["path": "m.txt", "edits": #"[{"search":"gamma","replace":"G"},{"search":"delta-not-here","replace":"D"}]"#])
        XCTAssertTrue(missing?.localizedDescription.contains("Edit 2: delta-not-here") == true)
        XCTAssertEqual(try disk("m.txt"), "AB\ngamma", "a failing later edit leaves the file untouched")

        try put("dup.txt", "x\nx")
        _ = try await run("read_file", ["path": "dup.txt"])
        let dup = await runError("multiedit", ["path": "dup.txt", "edits": #"[{"search":"x","replace":"y"}]"#])
        XCTAssertTrue(dup?.localizedDescription.contains("matches 2 locations") == true)

        let badJSON = await runError("multiedit", ["path": "m.txt", "edits": "nope"])
        XCTAssertTrue(badJSON?.localizedDescription.contains("edits must be a valid JSON array") == true)
        let badEntry = await runError("multiedit", ["path": "m.txt", "edits": #"[{"search":"gamma"}]"#])
        XCTAssertTrue(badEntry?.localizedDescription.contains("Edit 1 missing 'search' or 'replace'") == true)
        let noParams = await runError("multiedit", ["path": "m.txt"])
        XCTAssertNotNil(noParams)

        XCTAssertEqual(m.fileVersionStore.versionCount(for: "m.txt"), 1)
        _ = try await run("undo_edit", ["path": "m.txt"])
        XCTAssertEqual(try disk("m.txt"), "alpha\nbeta\ngamma")
    }

    // MARK: - patch

    func testPatchEditsDeletesAndRenamesAtomically() async throws {
        try put("a.swift", "let a = 1")
        try put("b.swift", "let b = 1")
        try put("old.txt", "rename me")
        try put("gone.txt", "delete me")
        _ = try await run("read_file", ["path": "a.swift"])
        _ = try await run("read_file", ["path": "b.swift"])

        let changes = """
        [{"path":"a.swift","search":"1","replace":"2"},
         {"path":"b.swift","old_str":"1","new_str":"3"},
         {"path":"gone.txt","type":"delete"},
         {"path":"old.txt","type":"rename","new_path":"moved/new.txt"}]
        """
        let out = try await run("patch", ["changes": changes])
        XCTAssertEqual(out, """
        Patch applied successfully (4 operation(s)):
          ✓ edited a.swift (1 lines)
          ✓ edited b.swift (1 lines)
          ✓ deleted gone.txt
          ✓ renamed old.txt → moved/new.txt
        """)
        XCTAssertEqual(try disk("a.swift"), "let a = 2")
        XCTAssertEqual(try disk("b.swift"), "let b = 3")
        XCTAssertFalse(exists("gone.txt"))
        XCTAssertFalse(exists("old.txt"))
        XCTAssertEqual(try disk("moved/new.txt"), "rename me")
    }

    func testPatchValidatesEverythingBeforeWritingAnything() async throws {
        try put("a.swift", "let a = 1")
        try put("b.swift", "let b = 1")
        _ = try await run("read_file", ["path": "a.swift"])
        _ = try await run("read_file", ["path": "b.swift"])
        let err = await runError("patch", ["changes": #"[{"path":"a.swift","search":"1","replace":"2"},{"path":"b.swift","search":"nothing-like-this","replace":"x"}]"#])
        XCTAssertTrue(err?.localizedDescription.contains("In patch change for 'b.swift'") == true)
        XCTAssertEqual(try disk("a.swift"), "let a = 1", "first change must not land when the second fails")

        try put("c.swift", "let c = 1")
        let blind = await runError("patch", ["changes": #"[{"path":"c.swift","search":"1","replace":"2"}]"#])
        XCTAssertEqual(blind?.localizedDescription, ToolError.mustReadBeforeEdit(path: "c.swift").localizedDescription)

        let noNewPath = await runError("patch", ["changes": #"[{"path":"a.swift","type":"move"}]"#])
        XCTAssertTrue(noNewPath?.localizedDescription.contains("rename requires new_path") == true)
        let noSearch = await runError("patch", ["changes": #"[{"path":"a.swift"}]"#])
        XCTAssertTrue(noSearch?.localizedDescription.contains("must have search and replace") == true)
        let noPath = await runError("patch", ["changes": #"[{"search":"a","replace":"b"}]"#])
        XCTAssertTrue(noPath?.localizedDescription.contains("must have a path field") == true)
        let escape = await runError("patch", ["changes": #"[{"path":"a.swift","type":"rename","new_path":"../x.swift"}]"#])
        XCTAssertNotNil(escape as? WorkspaceError)
        XCTAssertTrue(exists("a.swift"))
        let empty = await runError("patch", ["changes": "[]"])
        XCTAssertTrue(empty?.localizedDescription.contains("non-empty JSON array") == true)
        let none = await runError("patch")
        XCTAssertNotNil(none)
    }

    func testPatchRecoversFromUnescapedQuotesInSearchAndReplace() async throws {
        try put("q.js", "say(\"hi\")\n")
        _ = try await run("read_file", ["path": "q.js"])
        // Raw quotes inside the values make the array invalid JSON: the
        // brace-counting + regex fallback must still recover every field.
        let broken = #"[{"path": "q.js", "search": "say("hi")", "replace": "say("bye")"}]"#
        let out = try await run("patch", ["changes": broken])
        XCTAssertTrue(out.contains("✓ edited q.js"))
        XCTAssertEqual(try disk("q.js"), "say(\"bye\")\n")

        // Aliases inside the fallback path too.
        _ = try await run("read_file", ["path": "q.js"])
        let aliased = #"[{"path": "q.js", "old_str": "say("bye")", "new_str": "yell("bye")"}, {"path": "q.js", "type": "rename", "new_path": "r.js"}]"#
        _ = try await run("patch", ["changes": aliased])
        XCTAssertEqual(try disk("r.js"), "yell(\"bye\")\n")
    }

    // MARK: - list / glob / search

    func testListFilesRendersATree() async throws {
        try put("src/a.swift", "a")
        try put("src/deep/b.swift", "bb")
        try put("README.md", "r")
        let flat = try await run("list_files", [:])
        XCTAssertTrue(flat.contains("README.md  ("))
        XCTAssertTrue(flat.contains("src/"))
        XCTAssertFalse(flat.contains("b.swift"))

        let tree = try await run("list_files", ["path": "src", "recursive": "true"])
        let lines = tree.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains { $0.hasPrefix("a.swift  (") })
        XCTAssertTrue(lines.contains("deep/"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("  b.swift  (") }, tree)

        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let empty = try await run("list_files", ["path": "empty"])
        XCTAssertEqual(empty, "(empty directory)")
    }

    func testGlobMatchesPatternsNewestFirst() async throws {
        let older = try put("src/old.swift", "o")
        try put("src/new.swift", "n")
        try put("src/ui/view.swift", "v")
        try put("web/app.ts", "t")
        try put("web/app.js", "j")
        try put("docs/a1.md", "1")
        try put("docs/ab.md", "2")
        try put(".hidden/secret.swift", "h")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: older.path)

        let swift = try await run("glob", ["pattern": "**/*.swift"])
        let paths = swift.components(separatedBy: "\n").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(Set(paths), ["src/old.swift", "src/new.swift", "src/ui/view.swift"], "hidden folders are skipped")
        XCTAssertEqual(paths.last, "src/old.swift", "sorted newest first")
        XCTAssertTrue(swift.hasPrefix("Files matching '**/*.swift' (3 found, sorted by modification date):"))

        let alt = try await run("glob", ["pattern": "web/app.{ts,js}"])
        XCTAssertTrue(alt.contains("web/app.ts") && alt.contains("web/app.js"))
        let single = try await run("glob", ["pattern": "src/*.swift"])
        XCTAssertFalse(single.contains("view.swift"), "* does not cross directories")
        let q = try await run("glob", ["pattern": "docs/a?.md"])
        XCTAssertTrue(q.contains("docs/a1.md") && q.contains("docs/ab.md"))
        // `path` scopes the search: the pattern is matched relative to it,
        // results are still reported relative to the workspace root.
        let scoped = try await run("glob", ["pattern": "*.ts", "path": "web"])
        XCTAssertTrue(scoped.contains("  web/app.ts"), scoped)
        let scopedDeep = try await run("glob", ["pattern": "**/*.swift", "path": "src/ui"])
        XCTAssertEqual(scopedDeep.components(separatedBy: "\n").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }, ["src/ui/view.swift"])

        let none = try await run("glob", ["pattern": "**/*.rb"])
        XCTAssertEqual(none, "No files matching '**/*.rb' found.")
        let missing = await runError("glob")
        XCTAssertNotNil(missing)
    }

    func testGlobCapsOutputAtOneHundredFiles() async throws {
        for i in 0..<105 { try put("many/f\(i).txt", "x") }
        let out = try await run("glob", ["pattern": "many/*.txt"])
        XCTAssertTrue(out.hasPrefix("Files matching 'many/*.txt' (105 found"))
        XCTAssertTrue(out.hasSuffix("  ... and 5 more"))
    }

    func testSearchFilesFindsMatchesAndHonoursFilters() async throws {
        try put("src/a.swift", "import UIKit\n// TODO: fix\nlet todo = 1")
        try put("src/b.js", "// todo later")
        try put("node_modules/x/c.swift", "// TODO hidden")
        try put(".git/d.swift", "// TODO hidden")
        try Data([0xFF, 0xFE, 0x00, 0x01]).write(to: workspace.appendingPathComponent("src/bin.swift"))

        let all = try await run("search_files", ["pattern": "todo"])
        XCTAssertTrue(all.hasPrefix("Found 3 matches:"), all)
        XCTAssertTrue(all.contains("src/a.swift:2: // TODO: fix"))
        XCTAssertTrue(all.contains("src/a.swift:3: let todo = 1"))
        XCTAssertTrue(all.contains("src/b.js:1: // todo later"))
        XCTAssertFalse(all.contains("node_modules") || all.contains(".git"))

        let swiftOnly = try await run("search_files", ["pattern": "todo", "file_pattern": "*.swift"])
        XCTAssertTrue(swiftOnly.hasPrefix("Found 2 matches:"))
        let capped = try await run("search_files", ["pattern": "todo", "max_results": "1"])
        XCTAssertTrue(capped.hasPrefix("Found 1 match (limit reached, showing first 1):"))
        let none = try await run("search_files", ["pattern": "zebra", "file_pattern": "*.md"])
        XCTAssertEqual(none, "No matches found for 'zebra' in *.md files")
        let bad = await runError("search_files", ["pattern": "(unclosed"])
        XCTAssertTrue(bad?.localizedDescription.contains("Invalid regex pattern") == true)
        let dir = await runError("search_files", ["pattern": "x", "path": "nowhere"])
        XCTAssertTrue(dir?.localizedDescription.contains("Directory not found: nowhere") == true)
        let noPattern = await runError("search_files")
        XCTAssertNotNil(noPattern)
    }

    // MARK: - diff_files

    func testDiffFilesComparesRawContentNotLineNumberedOutput() async throws {
        try put("v1.txt", "a\nb\nc\nd\ne")
        try put("v2.txt", "a\nB\nc\nd\ne\nf")

        let diff = try await run("diff_files", ["path1": "v1.txt", "path2": "v2.txt"])
        let lines = diff.components(separatedBy: "\n")
        XCTAssertEqual(lines.prefix(2), ["--- v1.txt", "+++ v2.txt"])
        XCTAssertTrue(lines.contains("-b"), diff)
        XCTAssertTrue(lines.contains("+B"), diff)
        XCTAssertTrue(lines.contains("+f"), diff)
        XCTAssertTrue(lines.contains(" a"), diff)
        XCTAssertFalse(lines.contains { $0.hasPrefix("-1\t") || $0.hasPrefix("+1\t") }, "line-number prefixes leaked into the diff:\n\(diff)")
        XCTAssertTrue(diff.hasSuffix("1 deletion, 2 insertions"), diff)

        let vsContent = try await run("diff_files", ["path1": "v1.txt", "content": "a\nb\nc\nd\ne"])
        XCTAssertEqual(vsContent, "Files are identical", "a file and its own content are identical")

        let same = try await run("diff_files", ["path1": "v1.txt", "path2": "v1.txt"])
        XCTAssertEqual(same, "Files are identical")

        let missing = await runError("diff_files", ["path1": "v1.txt"])
        XCTAssertEqual(missing?.localizedDescription, "Missing required parameter(s): path2 or content")
        let noPath = await runError("diff_files")
        XCTAssertNotNil(noPath)
    }

    func testDiffHunksCarryRealLineNumbersAndNoDuplicatedContext() async throws {
        let old = (1...20).map { "line \($0)" }
        var new = old
        new[1] = "LINE 2"        // change near the top
        new[17] = "LINE 18"      // change near the bottom, far away → separate hunk
        try put("old.txt", old.joined(separator: "\n"))

        let diff = try await run("diff_files", ["path1": "old.txt", "content": new.joined(separator: "\n")])
        let lines = diff.components(separatedBy: "\n")
        let headers = lines.filter { $0.hasPrefix("@@") }
        XCTAssertEqual(headers, ["@@ -1,5 +1,5 @@", "@@ -15,6 +15,6 @@"], diff)
        // Each context line appears exactly once in its hunk.
        for ctx in [" line 1", " line 3", " line 4", " line 5", " line 15", " line 20"] {
            XCTAssertEqual(lines.filter { $0 == ctx }.count, 1, "\(ctx) in\n\(diff)")
        }
        XCTAssertFalse(lines.contains(" line 9"), "lines far from any change are not context")
        XCTAssertTrue(diff.hasSuffix("2 deletions, 2 insertions"))
    }

    // MARK: - todo / batch / unknown

    func testTodoWriteAndRead() async throws {
        let empty = try await run("todoread")
        XCTAssertEqual(empty, "No todos yet. Use todowrite to create a task list.")
        let out = try await run("todowrite", ["todos": #"[{"text":"Read code","done":true},{"text":"Fix bug"},{"nope":1}]"#])
        XCTAssertEqual(out, "Todo list updated (2 items):\n  [x] Read code\n  [ ] Fix bug")
        let read = try await run("todoread")
        XCTAssertEqual(read, "Current todos:\n  1. [x] Read code\n  2. [ ] Fix bug")
        let bad = await runError("todowrite", ["todos": "{"])
        XCTAssertNotNil(bad)
        let none = await runError("todowrite")
        XCTAssertNotNil(none)
    }

    func testBatchRunsReadOnlyCallsInOrderAndRefusesWrites() async throws {
        try put("a.txt", "A")
        try put("b.txt", "B")
        let out = try await run("batch", ["calls": #"[{"tool":"read_file","path":"a.txt"},{"tool":"glob","pattern":"*.txt"},{"tool":"read_file","path":"b.txt"}]"#])
        let parts = out.components(separatedBy: "\n---\n")
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], "[read_file a.txt]\n1\tA\n")
        XCTAssertTrue(parts[1].hasPrefix("[glob *.txt]\nFiles matching"))
        XCTAssertEqual(parts[2], "[read_file b.txt]\n1\tB\n")

        let write = await runError("batch", ["calls": #"[{"tool":"write_file","path":"x","content":"y"}]"#])
        XCTAssertTrue(write?.localizedDescription.hasPrefix("Batch only supports read-only tools. 'write_file' is not allowed.") == true)
        XCTAssertFalse(exists("x"))
        let noTool = await runError("batch", ["calls": #"[{"path":"a"}]"#])
        XCTAssertTrue(noTool?.localizedDescription.contains("Batch call 1 missing 'tool' field") == true)
        let empty = try await run("batch", ["calls": "[]"])
        XCTAssertEqual(empty, "batch: no calls provided.")
        let bad = await runError("batch", ["calls": "nope"])
        XCTAssertNotNil(bad)
        let none = await runError("batch")
        XCTAssertNotNil(none)
    }

    func testUnknownToolsSuggestTheClosestName() async throws {
        let err = await runError("raed_file")
        guard case .unknownTool(let name, let suggestion)? = err as? ToolError else { return XCTFail("\(String(describing: err))") }
        XCTAssertEqual(name, "raed_file")
        XCTAssertEqual(suggestion, "read_file")
        XCTAssertTrue(err?.localizedDescription.hasPrefix("Unknown tool 'raed_file'. Did you mean 'read_file'?") == true)
        XCTAssertNil(CodeSessionManager.findClosestKnownTool(to: "completely_unrelated_long_name_xyz"))

        let mcp = await runError("mcp:not_connected_tool")
        guard case .unknownTool? = mcp as? ToolError else { return XCTFail("\(String(describing: mcp))") }
    }

    func testIOSRedirectsShellAndLSPToNativeTools() async throws {
        let shell = try await run("run_command", ["command": "ls -la"])
        XCTAssertTrue(shell.hasPrefix("[iOS mobile Code Session] `run_command` is not available"))
        XCTAssertTrue(shell.contains("Attempted: ls -la"))
        let lsp = try await run("lsp", ["operation": "hover", "path": "a.swift"])
        XCTAssertTrue(lsp.contains("`lsp` is not available"))
        XCTAssertTrue(lsp.contains("Attempted: hover a.swift"))
        let bare = try await run("lsp")
        XCTAssertTrue(bare.contains("Attempted: (no params)"))
        let noCmd = await runError("run_command")
        XCTAssertNotNil(noCmd)
        let app = await runError("app_open", ["url": "https://example.com"])
        XCTAssertTrue(app?.localizedDescription.contains("macOS-only") == true)
        let reveal = await runError("reveal_in_finder", ["path": "a"])
        XCTAssertTrue(reveal?.localizedDescription.contains("macOS-only") == true)
    }

    func testMissingParameterErrorsForSimpleTools() async throws {
        for tool in ["web_search", "web_fetch", "git_show", "git_add", "git_commit", "git_checkout", "browser_open",
                     "browser_eval", "browser_click", "browser_type", "browser_select", "browser_scroll", "browser_zoom",
                     "memory_search", "memory_add", "memory_delete", "memory_update", "document_read", "document_create",
                     "image_info", "view_image", "image_resize", "image_convert", "image_adjust", "reveal_in_finder", "question",
                     "task", "worktree_prune", "worktree_diff", "worktree_merge"] {
            do {
                _ = try await run(tool)
                XCTFail("\(tool) ran without its required parameters")
            } catch let error as ToolError {
                guard case .missingParameter = error else { return XCTFail("\(tool): \(error)") }
            }
        }
    }

    // MARK: - Plan mode

    func testPlanModeBlocksWritesExceptThePlanFile() async throws {
        m.sessionMode = .plan
        let blocked = try await run("write_file", ["path": "src/a.swift", "content": "x"])
        XCTAssertTrue(blocked.hasPrefix("⚠️ Plan Mode: 'write_file' is blocked."))
        XCTAssertFalse(exists("src/a.swift"))
        let shell = try await run("run_command", ["command": "make"])
        XCTAssertTrue(shell.hasPrefix("⚠️ Plan Mode: 'run_command' is blocked."))

        let noPlan = try await run("plan_submit")
        XCTAssertEqual(noPlan, "No plan found at '.ari/plan.md'. Write your plan there first, then call plan_submit.")
        _ = try await run("write_file", ["path": ".ari/plan.md", "content": "1. Do it"])
        XCTAssertEqual(m.readPlanFileContent(), "1\t1. Do it\n")
        XCTAssertTrue(m.getSystemPromptAddition().contains("## ⚠️ Plan Mode Active"))
    }

    func testPlanSubmitWaitsForTheUserAndSwitchesToCodeModeOnYes() async throws {
        m.sessionMode = .plan
        try put(".ari/plan.md", "Step 1")
        let asked = expectation(description: "question shown")
        let sub = m.$pendingQuestion.compactMap { $0 }.first().sink { q in
            XCTAssertEqual(q.questions.first?.options, ["Yes, implement it!", "No, keep refining"])
            asked.fulfill()
        }
        let task = Task { try await self.run("plan_submit") }
        await fulfillment(of: [asked], timeout: 5)
        sub.cancel()
        m.answerQuestion(["Yes, implement it!"])
        let out = try await task.value
        XCTAssertEqual(out, "Plan accepted! Switched to Code Mode. Now implement the plan.")
        XCTAssertEqual(m.sessionMode, .code)
        XCTAssertEqual(m.pendingPlanForHistory, "Step 1", "the plan is shown raw, without read_file line numbers")
        m.pendingPlanForHistory = nil

        let notPlan = try await run("plan_submit")
        XCTAssertTrue(notPlan.hasPrefix("plan_submit is only available in Plan Mode"))
    }

    func testPlanSubmitDeclinedKeepsPlanMode() async throws {
        m.sessionMode = .plan
        try put(".ari/plan.md", "Step 1")
        let asked = expectation(description: "question shown")
        let sub = m.$pendingQuestion.compactMap { $0 }.first().sink { _ in asked.fulfill() }
        let task = Task { try await self.run("plan_submit") }
        await fulfillment(of: [asked], timeout: 5)
        sub.cancel()
        m.answerQuestion(["No, keep refining"])
        let out = try await task.value
        XCTAssertTrue(out.hasPrefix("Keeping Plan Mode."))
        XCTAssertEqual(m.sessionMode, .plan)
    }

    func testQuestionToolSuspendsUntilAnsweredOrStopped() async throws {
        let asked = expectation(description: "question shown")
        let sub = m.$pendingQuestion.compactMap { $0 }.first().sink { q in
            XCTAssertEqual(q.questions.map(\.text), ["Which DB?", "Name?"])
            XCTAssertEqual(q.textAnswers, ["", ""])
            asked.fulfill()
        }
        let task = Task { try await self.run("question", ["questions": #"[{"text":"Which DB?","options":["SQLite","Postgres"]},{"text":"Name?"},{"bad":1}]"#]) }
        await fulfillment(of: [asked], timeout: 5)
        sub.cancel()
        m.answerQuestion(["SQLite"])
        let answer = try await task.value
        XCTAssertEqual(answer, #"{"Which DB?": "SQLite", "Name?": ""}"#)
        XCTAssertNil(m.pendingQuestion)

        let asked2 = expectation(description: "second question")
        let sub2 = m.$pendingQuestion.compactMap { $0 }.first().sink { _ in asked2.fulfill() }
        let task2 = Task { try await self.run("question", ["questions": #"[{"text":"Continue?"}]"#]) }
        await fulfillment(of: [asked2], timeout: 5)
        sub2.cancel()
        m.stopAgenticLoop()
        let cancelled = try await task2.value
        XCTAssertEqual(cancelled, #"{"cancelled": true, "reason": "Session stopped by user"}"#)

        let empty = await runError("question", ["questions": #"[{"nope":1}]"#])
        XCTAssertTrue(empty?.localizedDescription.contains("at least one question") == true)
        let bad = await runError("question", ["questions": "x"])
        XCTAssertNotNil(bad)
    }

    // MARK: - Subagent policy and worktree isolation

    func testSubagentAllowlistBlocksToolsOutsideThePolicy() async throws {
        try put("a.txt", "A")
        let err: Error? = try await m.withSubagentContext(allowlist: ["read_file", "batch"], systemPrompt: "sub", nativeTools: nil) {
            XCTAssertEqual(m.subagentDepth, 1)
            XCTAssertEqual(m.subagentSystemPromptOverride, "sub")
            let read = try? await run("read_file", ["path": "a.txt"])
            XCTAssertEqual(read, "1\tA\n")
            let batch = await runError("batch", ["calls": #"[{"tool":"glob","pattern":"*"}]"#])
            XCTAssertTrue(batch?.localizedDescription.contains("'glob' is not allowed") == true, "batch is narrowed to the subagent allowlist")
            return await runError("write_file", ["path": "b.txt", "content": "x"])
        }
        XCTAssertTrue(err?.localizedDescription.hasPrefix("[write_file blocked] Not allowed in the current subagent.") == true)
        XCTAssertEqual(m.subagentDepth, 0)
        XCTAssertNil(m.subagentToolAllowlist)
        XCTAssertFalse(exists("b.txt"))
    }

    func testIsolatedWorkspaceRedirectsFileToolsAndKeepsSeparateTracking() async throws {
        let worktree = workspace.appendingPathComponent(".ari/worktrees/wt1", isDirectory: true)
        try put("shared.txt", "main", in: workspace)
        try put("shared.txt", "worktree", in: worktree)
        _ = try await run("read_file", ["path": "shared.txt"])   // main tree read

        try await m.withIsolatedWorkspace(worktree) {
            XCTAssertEqual(m.isolatedWorkspaceOverride, worktree)
            XCTAssertEqual(try m.primaryGitWorkspaceURL(), workspace)
            // Reading the main tree's file does not count for the worktree copy.
            let blind = await runError("edit_file", ["path": "shared.txt", "search": "worktree", "replace": "wt"])
            XCTAssertEqual(blind?.localizedDescription, ToolError.mustReadBeforeEdit(path: "shared.txt").localizedDescription)
            let read = try await run("read_file", ["path": "shared.txt"])
            XCTAssertEqual(read, "1\tworktree\n")
            _ = try await run("edit_file", ["path": "shared.txt", "search": "worktree", "replace": "wt"])
        }
        XCTAssertNil(m.isolatedWorkspaceOverride)
        XCTAssertEqual(try String(contentsOf: worktree.appendingPathComponent("shared.txt"), encoding: .utf8), "wt")
        XCTAssertEqual(try disk("shared.txt"), "main")
        XCTAssertEqual(m.fileVersionStore.trackedPaths, ["wt:wt1:shared.txt"])
    }

    // MARK: - Multiple workspaces

    func testFilesResolveAcrossSeveralWorkspaces() async throws {
        let second = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        install([workspace, second])
        try put("only-in-second.txt", "2", in: second)
        XCTAssertTrue(m.isPathStrictlyConfinedToAnyWorkspace("only-in-second.txt"))
        XCTAssertFalse(m.isPathStrictlyConfinedToAnyWorkspace("../escape"))
        XCTAssertNotNil(m.workspaceManager(for: second))
        XCTAssertNil(m.workspaceManager(for: root))
        XCTAssertEqual(m.workspaceURL, workspace)

        let glob = try await run("glob", ["pattern": "*.txt"])
        XCTAssertTrue(glob.contains("only-in-second.txt"), "glob without a base path scans every workspace")
        let prompt = m.getSystemPromptAddition()
        XCTAssertTrue(prompt.contains("1. project/ (\(workspace.path))"))
        XCTAssertTrue(prompt.contains("2. second/ (\(second.path))"))
    }

    // MARK: - Rescan 3: credential files and git internals through the other tools

    func testOtherFileToolsHonourCredentialProtectionAndGitInternals() async throws {
        let fm = FileManager.default
        try "API_KEY=hunter2\n".write(to: workspace.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "{\"token\":\"hunter2\"}".write(to: workspace.appendingPathComponent("secrets.json"), atomically: true, encoding: .utf8)
        try "hunter2 public\n".write(to: workspace.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        m.envProtection = true

        let diff = await runError("diff_files", ["path1": ".env", "content": ""])
        XCTAssertTrue(diff?.localizedDescription.contains("credentials") == true)
        _ = await runError("document_read", ["path": "secrets.json"])
        let batch = try await run("batch", ["calls": #"[{"tool":"read_file","path":"secrets.json"}]"#])
        XCTAssertFalse(batch.contains("hunter2"), "batch must not reach a credentials file read_file refuses")

        let found = try await run("search_files", ["pattern": "hunter2", "path": "."])
        XCTAssertTrue(found.contains("notes.txt"))
        XCTAssertFalse(found.contains("secrets.json"), found)

        // A symlink inside the workspace to a file outside it is not searched.
        let outside = root.appendingPathComponent("outside-secret.txt")
        try "hunter2 outside\n".write(to: outside, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: workspace.appendingPathComponent("link.txt"), withDestinationURL: outside)
        let viaLink = try await run("search_files", ["pattern": "outside", "path": "."])
        XCTAssertFalse(viaLink.contains("link.txt"), viaLink)

        for path in [".git/config", "evil.git/config"] {
            let err = await runError("document_create", ["path": path, "format": "txt", "content": "[core]\n"])
            XCTAssertTrue(err?.localizedDescription.contains("git internals") == true, path)
            XCTAssertFalse(fm.fileExists(atPath: workspace.appendingPathComponent(path).path), path)
        }
        _ = await runError("document_create", ["path": ".prettierrc", "format": "txt", "content": "{}"])
    }

    // MARK: - Documents and images through the tool surface

    func testDocumentAndImageToolsStayInsideTheWorkspace() async throws {
        let created = try await run("document_create", ["path": "out/report.docx", "format": "docx", "content": "Hello & <world>\n\nSecond"])
        XCTAssertTrue(created.hasPrefix("Created out/report.docx (docx, "))
        let text = try await run("document_read", ["path": "out/report.docx"])
        XCTAssertEqual(text, "Hello & <world>\nSecond")
        let outside = await runError("document_create", ["path": "../x.txt", "format": "txt", "content": "x"])
        XCTAssertTrue(outside?.localizedDescription.contains("Path not confined to workspace") == true)

        try MediaFixtures.png(width: 40, height: 20).write(to: workspace.appendingPathComponent("img.png"))
        let info = try await run("image_info", ["path": "img.png"])
        XCTAssertTrue(info.contains("size: 40×20"), info)

        let resized = try await run("image_resize", ["path": "img.png", "width": "10"])
        XCTAssertEqual(resized, "Resized img.png → img_resized.png")
        XCTAssertTrue(try ImageToolkit.info(at: workspace.appendingPathComponent("img_resized.png")).contains("size: 10×5"))

        let converted = try await run("image_convert", ["path": "img.png", "output": "img.jpg"])
        XCTAssertEqual(converted, "Converted img.png → img.jpg")
        XCTAssertTrue(try ImageToolkit.info(at: workspace.appendingPathComponent("img.jpg")).contains("public.jpeg"))

        let adjusted = try await run("image_adjust", ["path": "img.png", "brightness": "0.2", "contrast": "0.1"])
        XCTAssertEqual(adjusted, "Adjusted img.png → img_adjusted.png (brightness=0.2, contrast=0.1)")
        XCTAssertTrue(exists("img_adjusted.png"))

        let escape = await runError("image_convert", ["path": "img.png", "output": "../evil.png"])
        XCTAssertTrue(escape?.localizedDescription.contains("Path not confined") == true)
        let escape2 = await runError("image_resize", ["path": "img.png", "output": "../evil.png", "width": "2"])
        XCTAssertNotNil(escape2)
        let escape3 = await runError("image_adjust", ["path": "img.png", "output": "../evil.png"])
        XCTAssertNotNil(escape3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("evil.png").path))
    }

    // MARK: - Version restore

    func testRestoreFileVersionWritesTheBeforeStateAndRecordsIt() async throws {
        let ok = try await run("write_file", ["path": "r.txt", "content": "first"])
        XCTAssertTrue(ok.hasPrefix("File written"))
        _ = try await run("edit_file", ["path": "r.txt", "search": "first", "replace": "second"])
        let edit = try XCTUnwrap(m.fileVersionStore.lastVersion(for: "r.txt"))
        let restored = await m.restoreFileVersion(edit)
        XCTAssertTrue(restored)
        XCTAssertEqual(try disk("r.txt"), "first")
        XCTAssertEqual(m.fileVersionStore.lastVersion(for: "r.txt")?.operation, "restore")

        install([])
        let failed = await m.restoreFileVersion(edit)
        XCTAssertFalse(failed)
    }
}
