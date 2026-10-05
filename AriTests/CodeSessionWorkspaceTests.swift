//
//  CodeSessionWorkspaceTests.swift
//  AriTests
//
//  Code Session file confinement: an agent-proposed path must never read or
//  write outside the folder the user picked — not via `..`, not via an
//  absolute path, not via a symlink planted inside the workspace. Plus the
//  edit/undo record (FileVersionStore) and cross-session memory persistence.
//  All in throwaway temp directories.
//

import XCTest
@testable import Ari

final class WorkspaceConfinementTests: XCTestCase {

    private var root: URL!        // parent of both the workspace and an "outside" folder
    private var workspace: URL!
    private var outside: URL!
    private var manager: WorkspaceManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceConfinementTests-\(UUID().uuidString)", isDirectory: true)
        workspace = root.appendingPathComponent("project", isDirectory: true)
        outside = root.appendingPathComponent("project-evil", isDirectory: true)   // shares the prefix on purpose
        for dir in [workspace!, outside!, workspace.appendingPathComponent("src")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try "print(1)\n".write(to: workspace.appendingPathComponent("src/main.swift"), atomically: true, encoding: .utf8)
        try "TOP SECRET".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        manager = WorkspaceManager(url: workspace)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func assertRejected(_ path: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try manager.validatePath(path), "accepted \(path)", file: file, line: line) { error in
            switch error as? WorkspaceError {
            case .pathOutsideWorkspace, .symlinkOutsideWorkspace: break
            default: XCTFail("unexpected error \(error) for \(path)", file: file, line: line)
            }
        }
        XCTAssertFalse(manager.isPathStrictlyConfined(path), file: file, line: line)
    }

    func testOrdinaryRelativePathsAreAllowed() throws {
        XCTAssertEqual(try manager.validatePath("src/main.swift").resolvingSymlinksInPath().path,
                       workspace.appendingPathComponent("src/main.swift").resolvingSymlinksInPath().path)
        XCTAssertNoThrow(try manager.validatePath("src/new/deeper/file.swift"), "new files in new folders are fine")
        XCTAssertNoThrow(try manager.validatePath("src/../src/main.swift"), "`..` that stays inside is fine")
        XCTAssertTrue(manager.isPathStrictlyConfined("src/main.swift"))
    }

    func testDotDotTraversalIsRejected() {
        assertRejected("../project-evil/secret.txt")
        assertRejected("src/../../project-evil/secret.txt")
        assertRejected("..")
        assertRejected("..\\project-evil\\secret.txt")   // backslashes are normalised, not a bypass
    }

    func testSiblingWithSharedPrefixIsNotInside() {
        // "/tmp/x/project-evil" starts with "/tmp/x/project" — the check must be
        // on a path boundary, not a string prefix.
        assertRejected("../project-evil")
    }

    func testEmptyAndNullBytePathsAreRejected() {
        assertRejected("")
        assertRejected("/")
        assertRejected("src/main.swift\0../../etc/passwd")
    }

    func testAbsolutePathsAreTreatedAsWorkspaceRelative() throws {
        let url = try manager.validatePath("/etc/passwd")
        XCTAssertTrue(url.path.hasPrefix(workspace.standardized.path + "/"),
                      "an absolute path must resolve under the workspace, never to the real /etc")
        XCTAssertThrowsError(try manager.readFile(relativePath: "/etc/passwd")) { error in
            guard case .fileNotFound = error as? WorkspaceError else { return XCTFail("\(error)") }
        }
    }

    func testSymlinkedFileEscapingTheWorkspaceIsRejected() throws {
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("link.txt"),
                                                   withDestinationURL: outside.appendingPathComponent("secret.txt"))
        assertRejected("link.txt")
        XCTAssertThrowsError(try manager.readFile(relativePath: "link.txt"))
        XCTAssertThrowsError(try manager.writeFile(relativePath: "link.txt", content: "pwned"))
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("secret.txt"), encoding: .utf8), "TOP SECRET")
    }

    func testSymlinkedDirectoryEscapingTheWorkspaceIsRejectedForNewFiles() throws {
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("vendor"),
                                                   withDestinationURL: outside)
        assertRejected("vendor/secret.txt")
        assertRejected("vendor/planted.txt")   // does not exist yet: the ancestor check must catch it
        XCTAssertThrowsError(try manager.writeFile(relativePath: "vendor/planted.txt", content: "x"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("planted.txt").path))
    }

    func testDanglingSymlinkCannotBeUsedToCreateAFileOutside() throws {
        let target = outside.appendingPathComponent("created-by-agent.txt")
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("dangling.txt"),
                                                   withDestinationURL: target)
        try? manager.writeFile(relativePath: "dangling.txt", content: "payload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path),
                       "a write through a dangling symlink created a file outside the workspace")
    }

    func testSymlinkThatStaysInsideIsAllowed() throws {
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("alias"),
                                                   withDestinationURL: workspace.appendingPathComponent("src"))
        XCTAssertNoThrow(try manager.validatePath("alias/main.swift"))
        XCTAssertTrue(try manager.readFile(relativePath: "alias/main.swift").hasPrefix("1\tprint(1)\n"))
    }

    func testWriteReadAndEditInsideTheWorkspace() throws {
        try manager.writeFile(relativePath: "notes/todo.md", content: "- one\n- two\n")
        XCTAssertEqual(try raw("notes/todo.md"), "- one\n- two\n")
        XCTAssertTrue(manager.fileExists(relativePath: "notes/todo.md"))

        let (old, new) = try manager.editFile(relativePath: "notes/todo.md", search: "- two", replace: "- 2")
        XCTAssertEqual(old, "- one\n- two\n")
        XCTAssertEqual(new, "- one\n- 2\n")
        XCTAssertEqual(try raw("notes/todo.md"), "- one\n- 2\n")

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: workspace.appendingPathComponent("notes").path)
        XCTAssertEqual(leftovers, ["todo.md"], "the atomic-write temp file must not be left behind")
    }

    func testEditRefusesAmbiguousOrMissingMatches() throws {
        try manager.writeFile(relativePath: "a.txt", content: "x = 1\nx = 1\n")
        XCTAssertThrowsError(try manager.editFile(relativePath: "a.txt", search: "x = 1", replace: "y")) { error in
            guard case .ambiguousEditMatch(let n, _) = error as? WorkspaceError else { return XCTFail("\(error)") }
            XCTAssertEqual(n, 2)
        }
        XCTAssertThrowsError(try manager.editFile(relativePath: "a.txt", search: "nowhere", replace: "y"))
        XCTAssertEqual(try raw("a.txt"), "x = 1\nx = 1\n", "a refused edit changes nothing")
    }

    private func raw(_ relative: String) throws -> String {
        try String(contentsOf: workspace.appendingPathComponent(relative), encoding: .utf8)
    }

    func testReadFileNumbersLinesAndHonoursRanges() throws {
        try manager.writeFile(relativePath: "r.txt", content: "a\nb\nc\nd")
        XCTAssertEqual(try manager.readFile(relativePath: "r.txt"), "1\ta\n2\tb\n3\tc\n4\td\n")
        XCTAssertEqual(try manager.readFile(relativePath: "r.txt", startLine: 2, endLine: 3),
                       "[Lines 2-3 of 4 in r.txt]\n2\tb\n3\tc\n")
        XCTAssertTrue(try manager.readFile(relativePath: "r.txt", startLine: 9).hasPrefix("[Error: start_line"))
    }

    func testBinaryFilesAreNotReadAsText() throws {
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: workspace.appendingPathComponent("logo.png"))
        try Data((0..<200).map { UInt8($0 % 32) }).write(to: workspace.appendingPathComponent("blob.txt"))
        for name in ["logo.png", "blob.txt"] {
            XCTAssertThrowsError(try manager.readFile(relativePath: name)) { error in
                guard case .binaryFile = error as? WorkspaceError else { return XCTFail("\(name): \(error)") }
            }
        }
    }

    func testListFilesSkipsIgnoredFoldersAndStaysInside() throws {
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("node_modules/pkg"),
                                                withIntermediateDirectories: true)
        try "x".write(to: workspace.appendingPathComponent("node_modules/pkg/index.js"), atomically: true, encoding: .utf8)
        let names = try manager.listFiles(relativePath: ".", recursive: true).map(\.relativePath)
        XCTAssertTrue(names.contains { $0.hasSuffix("main.swift") })
        XCTAssertFalse(names.contains { $0.contains("node_modules") })
        XCTAssertThrowsError(try manager.listFiles(relativePath: "../project-evil"))
        XCTAssertThrowsError(try manager.listFiles(relativePath: "src/main.swift")) { error in
            guard case .notADirectory = error as? WorkspaceError else { return XCTFail("\(error)") }
        }
    }
}

// MARK: - File versions (undo record)

final class FileVersionStoreTests: XCTestCase {

    func testRecordsBeforeAndAfterAndPopsInLIFOOrder() {
        let store = FileVersionStore()
        let call1 = UUID(), call2 = UUID()
        let v1 = store.recordBeforeState(path: "a.swift", content: "one", operation: "write_file", toolCallID: call1)
        store.recordAfterState(path: "a.swift", content: "two", versionID: v1)
        store.recordBeforeState(path: "a.swift", content: "two", operation: "edit_file", toolCallID: call2)
        store.recordAfterState(path: "a.swift", content: "three")

        XCTAssertEqual(store.versionCount(for: "a.swift"), 2)
        XCTAssertEqual(store.totalVersionCount, 2)
        XCTAssertEqual(store.trackedPaths, ["a.swift"])

        let undo1 = store.popLastVersion(for: "a.swift")
        XCTAssertEqual(undo1?.beforeContent, "two", "undo restores the state before the LAST edit")
        XCTAssertEqual(undo1?.afterContent, "three")
        XCTAssertEqual(undo1?.toolCallID, call2)
        let undo2 = store.popLastVersion(for: "a.swift")
        XCTAssertEqual(undo2?.beforeContent, "one")
        XCTAssertNil(store.popLastVersion(for: "a.swift"))
        XCTAssertTrue(store.trackedPaths.isEmpty)
    }

    func testTimelineKeepsEveryEditAcrossFilesInOrder() {
        let store = FileVersionStore()
        store.recordBeforeState(path: "b", content: "", operation: "write_file", toolCallID: UUID())
        store.recordBeforeState(path: "a", content: "", operation: "patch", toolCallID: UUID())
        XCTAssertEqual(store.chronologicalEdits.map(\.path), ["b", "a"])
        XCTAssertEqual(store.recentEditsNewestFirst.map(\.path), ["a", "b"])
        XCTAssertFalse(store.chronologicalEdits[0].hasDiff)
        store.recordAfterState(path: "b", content: "x")
        XCTAssertTrue(store.chronologicalEdits[0].hasDiff)
        store.clear()
        XCTAssertEqual(store.totalVersionCount, 0)
        XCTAssertTrue(store.chronologicalEdits.isEmpty)
    }

    func testUnifiedDiffMarksChangedLinesOnly() {
        let diff = FileVersionStore.unifiedDiff(path: "f.txt", before: "a\nb\nc", after: "a\nB\nc\nd")
        let lines = diff.components(separatedBy: "\n")
        XCTAssertEqual(lines.prefix(3), ["diff --git a/f.txt b/f.txt", "--- a/f.txt", "+++ b/f.txt"])
        XCTAssertTrue(lines.contains(" a"))
        XCTAssertTrue(lines.contains("-b"))
        XCTAssertTrue(lines.contains("+B"))
        XCTAssertTrue(lines.contains("+d"))
        XCTAssertTrue(lines.contains(" c"))
        XCTAssertEqual(FileVersionStore.unifiedDiff(path: "f", before: "same", after: "same"), "")

        var v = FileVersion(id: UUID(), path: "f.txt", beforeContent: "a\nb\nc", afterContent: "a\nB\nc\nd",
                            timestamp: Date(), operation: "edit_file", toolCallID: UUID())
        XCTAssertEqual(v.additionCount, 2)
        XCTAssertEqual(v.deletionCount, 1)
        v.afterContent = nil
        XCTAssertEqual(v.unifiedDiff, "")
    }
}

// MARK: - Cross-session memory

@MainActor
final class SessionMemoryStoreTests: XCTestCase {

    private var file: URL!

    override func setUp() async throws {
        try await super.setUp()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("session-memory-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: file)
        try await super.tearDown()
    }

    func testEntriesPersistAndReloadAcrossInstances() {
        let store = SessionMemoryStore(storeURL: file)
        XCTAssertTrue(store.entries.isEmpty)
        let global = store.add(content: "  Prefers tabs  ", scope: .global, tags: ["Style"])
        let local = store.add(content: "Uses SwiftLint", scope: .workspace, workspacePath: "/tmp/proj/../proj")
        XCTAssertEqual(global.content, "Prefers tabs", "content is trimmed")
        XCTAssertEqual(global.tags, ["style"], "tags are lowercased")
        XCTAssertEqual(local.workspacePath, "/tmp/proj", "workspace paths are normalised")

        let reopened = SessionMemoryStore(storeURL: file)
        XCTAssertEqual(Set(reopened.entries.map(\.id)), [global.id, local.id])
    }

    func testNearDuplicateInSameScopeIsNotAddedTwice() {
        let store = SessionMemoryStore(storeURL: file)
        let a = store.add(content: "Run tests with make test", scope: .global)
        let b = store.add(content: "run TESTS with make test", scope: .global)
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(store.entries.count, 1)
        _ = store.add(content: "Run tests with make test", scope: .workspace, workspacePath: "/w")
        XCTAssertEqual(store.entries.count, 2, "same text in another scope is a different memory")
    }

    func testWorkspaceMemoriesOnlySurfaceForTheirWorkspace() {
        let store = SessionMemoryStore(storeURL: file)
        store.add(content: "global fact", scope: .global)
        store.add(content: "alpha fact", scope: .workspace, workspacePath: "/alpha")
        store.add(content: "beta fact", scope: .workspace, workspacePath: "/beta")

        let relevant = store.relevant(for: ["/alpha"]).map(\.content)
        XCTAssertEqual(relevant, ["alpha fact", "global fact"], "workspace first, then global")
        XCTAssertEqual(store.entries(matching: "fact", workspacePaths: ["/beta"]).map(\.content).sorted(),
                       ["beta fact", "global fact"])

        let prompt = store.promptAddition(workspacePaths: ["/alpha"], forceInclude: true)
        XCTAssertTrue(prompt.contains("- [workspace] alpha fact"))
        XCTAssertTrue(prompt.contains("- [global] global fact"))
        XCTAssertFalse(prompt.contains("beta fact"))
    }

    func testUpdateDeleteAndShortIDLookup() throws {
        let store = SessionMemoryStore(storeURL: file)
        let e = store.add(content: "old", scope: .global)
        let updated = try XCTUnwrap(store.update(id: e.id, content: "new", tags: ["A"]))
        XCTAssertEqual(updated.content, "new")
        XCTAssertEqual(store.entry(shortID: SessionMemoryStore.shortID(e.id))?.id, e.id)
        XCTAssertEqual(SessionMemoryStore.shortID(e.id).count, 8)

        XCTAssertTrue(store.delete(id: e.id))
        XCTAssertFalse(store.delete(id: e.id))
        XCTAssertTrue(SessionMemoryStore(storeURL: file).entries.isEmpty, "deletion is persisted")
    }

    func testDeleteAllByScope() {
        let store = SessionMemoryStore(storeURL: file)
        store.add(content: "g", scope: .global)
        store.add(content: "w1", scope: .workspace, workspacePath: "/one")
        store.add(content: "w2", scope: .workspace, workspacePath: "/two")
        store.deleteAll(scope: .workspace, workspacePath: "/one")
        XCTAssertEqual(store.entries.map(\.content).sorted(), ["g", "w2"])
        store.deleteAll()
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testCorruptFileLoadsEmptyInsteadOfCrashing() throws {
        try Data("{not json".utf8).write(to: file)
        XCTAssertTrue(SessionMemoryStore(storeURL: file).entries.isEmpty)
    }
}
