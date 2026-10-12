//
//  WorkspaceEditStrategyTests.swift
//  AriTests
//
//  WorkspaceManager.editFile resolves an agent's imprecise `search` string through
//  six strategies in order: exact, whitespace-normalised, trimmed boundary,
//  escape-normalised, block anchors at 0.5 similarity, block anchors at 0.3.
//  Each is pinned here with a file whose result proves which rule applied, plus the
//  Levenshtein scorer, listing filters (.gitignore, defaults) and the "escape and
//  return" symlink chain that only the per-component check catches.
//

import XCTest
@testable import Ari

final class WorkspaceEditStrategyTests: XCTestCase {

    private var root: URL!
    private var workspace: URL!
    private var wm: WorkspaceManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceEditStrategyTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        wm = WorkspaceManager(url: workspace)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func edit(_ content: String, search: String, replace: String) throws -> String {
        try content.write(to: workspace.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let result = try wm.editFile(relativePath: "f.txt", search: search, replace: replace)
        XCTAssertEqual(result.oldContent, content)
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("f.txt"), encoding: .utf8), result.newContent,
                       "the returned content is what landed on disk")
        return result.newContent
    }

    func testExactUniqueMatchReplacesOnlyThatText() throws {
        XCTAssertEqual(try edit("a\nb\nc\n", search: "b", replace: "B"), "a\nB\nc\n")
    }

    func testExactAmbiguousMatchIsRefusedAndLeavesTheFileAlone() throws {
        try "x = 1\nx = 1\n".write(to: workspace.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try wm.editFile(relativePath: "f.txt", search: "x = 1", replace: "x = 2")) { error in
            guard case WorkspaceError.ambiguousEditMatch(let n, let path)? = error as? WorkspaceError else { return XCTFail("\(error)") }
            XCTAssertEqual(n, 2); XCTAssertEqual(path, "f.txt")
        }
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("f.txt"), encoding: .utf8), "x = 1\nx = 1\n")
    }

    func testWhitespaceNormalisedMatchAcrossIndentationStyles() throws {
        let content = "func a() {\n\t\tlet x   =  1\n\t\treturn x\n}\n"
        let search = "func a() {\n    let x = 1\n    return x\n}"
        XCTAssertEqual(try edit(content, search: search, replace: "func a() {}"), "func a() {}\n")
    }

    func testWhitespaceNormalisedSingleLineKeepsTheRestOfTheFile() throws {
        let out = try edit("keep\n    let   x  =  1\nkeep2\n", search: "let x = 1", replace: "let x = 2")
        XCTAssertTrue(out.hasPrefix("keep\n") && out.hasSuffix("keep2\n"), out)
        XCTAssertTrue(out.contains("let x = 2"))
        XCTAssertFalse(out.contains("let   x"))
    }

    func testWhitespaceNormalisedAmbiguityIsRefused() throws {
        let content = "if a {\n    run()\n}\nif a {\n\trun()\n}\n"
        try content.write(to: workspace.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try wm.editFile(relativePath: "f.txt", search: "if a {\n  run()\n}", replace: "x")) { error in
            guard case WorkspaceError.ambiguousEditMatch(let n, _)? = error as? WorkspaceError else { return XCTFail("\(error)") }
            XCTAssertEqual(n, 2)
        }
    }

    func testTrimmedBoundaryMatchesWhenSurroundingBlankLinesDiffer() throws {
        // The file starts with the target line, so the normalised "\nfoo\n" needle is not found
        // by strategy 2; trimming the needle finds the line.
        XCTAssertEqual(try edit("foo\nbar\n", search: "\n  foo\n", replace: "FOO"), "FOO\nbar\n")
    }

    func testEscapeNormalisedSearchMatchesRealNewlinesAndTabs() throws {
        // The model sent the two characters backslash-n instead of a newline.
        XCTAssertEqual(try edit("alpha\nbeta\ngamma\n", search: "alpha\\nbeta", replace: "AB"), "AB\ngamma\n")
        XCTAssertEqual(try edit("a\tb\n", search: "a\\tb", replace: "ab"), "ab\n")
        XCTAssertEqual(try edit("say \"hi\"\n", search: "say \\\"hi\\\"", replace: "say hi"), "say hi\n")
    }

    func testEscapeNormalisedAmbiguityIsRefused() throws {
        try "a\nb\n--\na\nb\n".write(to: workspace.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try wm.editFile(relativePath: "f.txt", search: "a\\nb", replace: "x")) { error in
            guard case WorkspaceError.ambiguousEditMatch(let n, _)? = error as? WorkspaceError else { return XCTFail("\(error)") }
            XCTAssertEqual(n, 2)
        }
    }

    func testBlockAnchorToleratesAChangedMiddle() throws {
        let content = "func f() {\n    let total = compute(a, b)\n    return total\n}\n// tail\n"
        let search = "func f() {\n    let sum = compute(a, b)\n    return sum\n}"
        let out = try edit(content, search: search, replace: "func f() { 0 }")
        XCTAssertEqual(out, "func f() { 0 }\n// tail\n")
    }

    func testContextAwareFallbackAcceptsALowerSimilarity() throws {
        // Anchors match but the body is ~38% similar: below the 0.5 pass, inside the 0.3 pass.
        let search = "start\n" + String(repeating: "A", count: 16) + "\nend"
        let content = "before\nstart\n" + String(repeating: "B", count: 16) + "\nend\nafter\n"
        XCTAssertEqual(wm.levenshteinSimilarity(search, "start\n" + String(repeating: "B", count: 16) + "\nend") , 1 - 16.0 / 26.0, accuracy: 1e-9)
        XCTAssertEqual(try edit(content, search: search, replace: "REPLACED"), "before\nREPLACED\nafter\n")
    }

    func testNoStrategyMatchingThrowsNotFoundAndKeepsTheFile() throws {
        try "hello\nworld\n".write(to: workspace.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try wm.editFile(relativePath: "f.txt", search: "completely unrelated", replace: "x")) { error in
            guard case WorkspaceError.searchStringNotFound(_, let path)? = error as? WorkspaceError else { return XCTFail("\(error)") }
            XCTAssertEqual(path, "f.txt")
            XCTAssertTrue(error.localizedDescription.contains("Search string not found"))
        }
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("f.txt"), encoding: .utf8), "hello\nworld\n")
    }

    func testLevenshteinSimilarityBounds() {
        XCTAssertEqual(wm.levenshteinSimilarity("", ""), 1.0)
        XCTAssertEqual(wm.levenshteinSimilarity("abc", ""), 0.0)
        XCTAssertEqual(wm.levenshteinSimilarity("", "abc"), 0.0)
        XCTAssertEqual(wm.levenshteinSimilarity("abc", "abc"), 1.0)
        XCTAssertEqual(wm.levenshteinSimilarity("kitten", "sitting"), 1.0 - 3.0 / 7.0, accuracy: 1e-9)
        XCTAssertEqual(wm.levenshteinSimilarity("abc", "xyz"), 0.0)
    }

    // MARK: Symlink chains

    func testASymlinkThatEscapesAndComesBackIsNotStrictlyConfined() throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let inner = workspace.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try "data".write(to: inner.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        // ws/link -> outside, outside/back -> ws/inner : link/back/file.txt ends up inside the workspace
        // but passes through a directory that lives outside it.
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: outside.appendingPathComponent("back"), withDestinationURL: inner)

        XCTAssertFalse(wm.isPathStrictlyConfined("link/back/file.txt"),
                       "auto-approval must not trust a path that detours through a folder outside the workspace")
        XCTAssertTrue(wm.isPathStrictlyConfined("inner/file.txt"))
        XCTAssertFalse(wm.isPathStrictlyConfined("link"), "a symlink component pointing outside is rejected by name")
    }

    func testRelativeSymlinkInsideTheWorkspaceIsStillConfined() throws {
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("real"), withIntermediateDirectories: true)
        try "x".write(to: workspace.appendingPathComponent("real/a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: workspace.appendingPathComponent("alias").path, withDestinationPath: "real")
        XCTAssertTrue(wm.isPathStrictlyConfined("alias/a.txt"))
        XCTAssertEqual(try wm.readRawFile(relativePath: "alias/a.txt"), "x")
    }

    // MARK: Listing

    func testListFilesHonoursGitignoreDefaultsAndRecursion() throws {
        let fm = FileManager.default
        for dir in ["src", "node_modules/pkg", "build", ".hidden", "logs"] {
            try fm.createDirectory(at: workspace.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        for (rel, body) in [("src/a.swift", "a"), ("src/skip.tmp", "t"), ("node_modules/pkg/i.js", "i"), ("build/o", "o"),
                            (".hidden/h", "h"), ("logs/app.log", "l"), ("top.md", "t"), (".gitignore", "# comment\n*.tmp\nlogs/\n\n!keep\n")] {
            try body.write(to: workspace.appendingPathComponent(rel), atomically: true, encoding: .utf8)
        }
        let flat = try wm.listFiles().map(\.name)
        XCTAssertEqual(flat, ["src", "top.md"], "defaults, dotfiles and gitignored entries are hidden: \(flat)")

        let deep = try wm.listFiles(relativePath: ".", recursive: true)
        let paths = Set(deep.map(\.relativePath))
        XCTAssertTrue(paths.contains("src/a.swift") && paths.contains("top.md") && paths.contains("src"))
        XCTAssertFalse(paths.contains("src/skip.tmp"), "*.tmp ignored")
        XCTAssertFalse(paths.contains(where: { $0.hasPrefix("node_modules") || $0.hasPrefix("build") || $0.hasPrefix("logs") || $0.hasPrefix(".hidden") }))
        XCTAssertEqual(deep.first { $0.relativePath == "src" }?.isDirectory, true)
        XCTAssertEqual(deep.first { $0.relativePath == "src/a.swift" }?.size, 1)

        XCTAssertThrowsError(try wm.listFiles(relativePath: "top.md")) { error in
            guard case WorkspaceError.notADirectory? = error as? WorkspaceError else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try wm.listFiles(relativePath: "missing")) { error in
            guard case WorkspaceError.directoryNotFound? = error as? WorkspaceError else { return XCTFail("\(error)") }
        }
    }

    func testListingSkipsSymlinksThatLeaveTheWorkspace() throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "s".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("escape"), withDestinationURL: outside)
        try "ok".write(to: workspace.appendingPathComponent("ok.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try wm.listFiles().map(\.name), ["ok.txt"])
        XCTAssertEqual(try wm.listFiles(recursive: true).map(\.name), ["ok.txt"])
    }

    func testReadFileRangeErrorsAndErrorDescriptions() throws {
        try "1\n2\n3".write(to: workspace.appendingPathComponent("r.txt"), atomically: true, encoding: .utf8)
        XCTAssertTrue(try wm.readFile(relativePath: "r.txt", startLine: 3, endLine: 2).contains("is greater than end_line"))
        XCTAssertTrue(try wm.readFile(relativePath: "r.txt", startLine: 2, endLine: 99).hasPrefix("[Lines 2-3 of 3 in r.txt]"))
        XCTAssertThrowsError(try wm.readFile(relativePath: "absent.txt")) { XCTAssertEqual(($0 as? WorkspaceError)?.errorDescription, "File not found: 'absent.txt'") }
        XCTAssertTrue(WorkspaceError.directoryNotFound("d").errorDescription!.contains("list_files"))
        XCTAssertTrue(WorkspaceError.notADirectory("f").errorDescription!.contains("read_file"))
        XCTAssertTrue(WorkspaceError.binaryFile("b").errorDescription!.contains("Binary file"))
        XCTAssertTrue(WorkspaceError.symlinkOutsideWorkspace("s").errorDescription!.contains("outside the workspace"))
        XCTAssertTrue(WorkspaceError.pathOutsideWorkspace("p").errorDescription!.contains("outside the workspace"))
    }

    func testLargeFilesAutoPaginate() throws {
        let body = (1...620).map { "line \($0)" }.joined(separator: "\n")
        try body.write(to: workspace.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)
        let out = try wm.readFile(relativePath: "big.txt")
        XCTAssertTrue(out.hasPrefix("[big.txt: 620 lines total, showing lines 1-500]"))
        XCTAssertTrue(out.contains("500\tline 500"))
        XCTAssertFalse(out.contains("501\tline 501"))
        XCTAssertTrue(out.contains("[... 120 more lines. Use start_line/end_line to read the rest.]"))
    }
}
