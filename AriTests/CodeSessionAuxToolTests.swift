//
//  CodeSessionAuxToolTests.swift
//  AriTests
//
//  Code Session tools that reach outside the workspace files, driven through
//  injected seams: web_search / web_fetch over a stubbed URLSession, the DuckDuckGo
//  result parser, the post-edit formatter and diagnostics hooks through a fake
//  command runner (the iOS ShellExecutor is an unavailable stub), and `mcp:`
//  tools through a stubbed MCP server.
//

import XCTest
@testable import Ari

@MainActor
final class CodeSessionAuxToolTests: CodeSessionManagerTestCase {

    private var savedSession: URLSession!

    override func setUp() async throws {
        try await super.setUp()
        StubURLProtocol.reset()
        savedSession = m.webSession
        m.webSession = URLSession(configuration: StubURLProtocol.configuration())
        CodeSessionManager.testServesFetchFromWebSession = true
        m.auxCommandRunnerOverride = nil
    }

    override func tearDown() async throws {
        m.webSession = savedSession
        CodeSessionManager.testServesFetchFromWebSession = false
        m.auxCommandRunnerOverride = nil
        StubURLProtocol.reset()
        try await super.tearDown()
    }

    private func html(_ s: String, status: Int = 200) {
        StubURLProtocol.handler = { _, _ in (status, [:], Data(s.utf8)) }
    }

    // MARK: web_search

    private let ddg = """
    <div class="result"><a rel="nofollow" class="result__a" href="https://example.com/a">Swift &amp; <b>Concurrency</b></a>
    <a class="result__snippet" href="x">Learn <b>async</b> &lt;await&gt; &quot;basics&quot; it&#x27;s fun</a></div>
    <div class="result"><a class="result__a" href="https://example.com/b">Second result</a></div>
    """

    func testParseSearchResultsStripsMarkupAndDecodesEntities() {
        let out = m.parseSearchResults(html: ddg)
        XCTAssertTrue(out.hasPrefix("Search Results:\n\n1. Swift & Concurrency\n   URL: https://example.com/a\n"), out)
        XCTAssertTrue(out.contains("Learn async <await> \"basics\" it's fun"), out)
        XCTAssertTrue(out.contains("2. Second result\n   URL: https://example.com/b"), out)
    }

    func testParseSearchResultsCapsAtEightAndReportsNone() {
        let many = (1...12).map { "<a class=\"result__a\" href=\"https://e.test/\($0)\">T\($0)</a>" }.joined()
        let out = m.parseSearchResults(html: many)
        XCTAssertTrue(out.contains("8. T8"))
        XCTAssertFalse(out.contains("9. T9"))
        XCTAssertEqual(m.parseSearchResults(html: "<html>nothing here</html>"), "No search results found.")
    }

    func testWebSearchEncodesQueryAndParsesTheResponse() async throws {
        html(ddg)
        let out = try await run("web_search", ["query": "swift actors & more"])
        XCTAssertTrue(out.contains("Swift & Concurrency"))
        let req = try XCTUnwrap(StubURLProtocol.recorded.last?.request)
        XCTAssertEqual(req.url?.host, "html.duckduckgo.com")
        XCTAssertEqual(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedQuery,
                       "q=swift%20actors%20&%20more", "only urlQueryAllowed escaping is applied")
        XCTAssertNotNil(req.value(forHTTPHeaderField: "User-Agent"))
    }

    func testWebSearchSurfacesHTTPFailure() async {
        html("nope", status: 503)
        do { _ = try await run("web_search", ["query": "x"]); XCTFail("expected failure") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Search request failed"), "\(error)") }
    }

    // MARK: web_fetch

    func testWebFetchConvertsHTMLToMarkdownAndAddsSchemeWhenMissing() async throws {
        html("""
        <html><head><style>p{color:red}</style><script>alert(1)</script></head><body>
        <nav>MENU</nav><h1>Title</h1><p>Hello <strong>bold</strong> and <em>it</em> <code>x()</code> &amp; <a href="https://z.test/">link</a></p>
        <ul><li>one</li><li>two</li></ul><pre>let a = 1</pre></body></html>
        """)
        let out = try await run("web_fetch", ["url": "example.com/page"])
        XCTAssertEqual(StubURLProtocol.recorded.last?.request.url?.absoluteString, "https://example.com/page")
        XCTAssertTrue(out.contains("# Title"), out)
        XCTAssertTrue(out.contains("**bold**") && out.contains("*it*") && out.contains("`x()`"), out)
        XCTAssertTrue(out.contains("[link](https://z.test/)"), out)
        XCTAssertTrue(out.contains("- one") && out.contains("- two"), out)
        XCTAssertTrue(out.contains("```\nlet a = 1\n```"), out)
        XCTAssertTrue(out.contains("& "), "entities decoded")
        XCTAssertFalse(out.contains("MENU") || out.contains("alert(1)") || out.contains("color:red"), "nav/script/style dropped")
    }

    func testWebFetchTextFormatStripsTagsAndDecodesNumericEntities() async throws {
        html("<div>Caf&#233; <b>menu</b></div><script>x()</script><p>a&nbsp;b &#39;q&#39;</p>")
        let out = try await run("web_fetch", ["url": "https://example.com/", "format": "text"])
        XCTAssertTrue(out.contains("Café menu"), out)
        XCTAssertTrue(out.contains("a b 'q'"), out)
        XCTAssertFalse(out.contains("x()"))
    }

    func testWebFetchTruncatesLongPagesAndRejectsErrors() async throws {
        html("<p>" + String(repeating: "word ", count: 5000) + "</p>")
        let out = try await run("web_fetch", ["url": "https://example.com/"])
        XCTAssertTrue(out.contains("[Content truncated at 12000 characters"), String(out.suffix(120)))
        XCTAssertLessThan(out.count, 12_300)

        html("gone", status: 404)
        do { _ = try await run("web_fetch", ["url": "https://example.com/"]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("HTTP 404"), "\(error)") }
    }

    // MARK: Formatter + diagnostics hooks

    private func result(_ command: String, exit: Int32 = 0, out: String = "", err: String = "") -> ShellExecutor.CommandResult {
        .init(command: command, exitCode: exit, stdout: out, stderr: err, duration: 0)
    }

    private func recordingRunner(_ reply: @escaping (String) throws -> ShellExecutor.CommandResult) -> Box {
        let box = Box()
        m.auxCommandRunnerOverride = { cmd in box.commands.append(cmd); return try reply(cmd) }
        return box
    }
    final class Box { var commands: [String] = [] }

    func testFormatterPicksTheToolByExtensionAndReportsSuccess() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        let box = recordingRunner { self.result($0) }
        let table: [(file: String, tool: String, needle: String)] = [
            ("a.go", "gofmt", "gofmt -w "), ("a.rs", "rustfmt", "rustfmt "), ("a.py", "ruff/black", "ruff format "),
            ("a.swift", "swiftformat", "swiftformat "), ("a.sh", "shfmt", "shfmt -w "),
        ]
        for row in table {
            box.commands.removeAll()
            let out = try await run("write_file", ["path": row.file, "content": "x\n"])
            XCTAssertTrue(out.hasSuffix("\n[Formatted with \(row.tool)]"), "\(row.file): \(out)")
            XCTAssertEqual(box.commands.count, 1)
            XCTAssertTrue(box.commands[0].contains(row.needle), box.commands[0])
            XCTAssertTrue(box.commands[0].contains(workspace.resolvingSymlinksInPath().path + "/" + row.file) ||
                          box.commands[0].contains(workspace.path + "/" + row.file), "formatter gets the absolute path")
        }
        box.commands.removeAll()
        let plain = try await run("write_file", ["path": "notes.txt", "content": "x\n"])
        XCTAssertFalse(plain.contains("Formatted"))
        XCTAssertTrue(box.commands.isEmpty, "no formatter for .txt")
    }

    /// prettier (`npx` runs the project's node_modules and `.prettierrc.js` plugins) and rubocop
    /// (`require:` in `.rubocop.yml`) execute project code, so they never run unattended.
    func testFormatterNeverRunsToolsThatExecuteProjectCode() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        let box = recordingRunner { self.result($0) }
        for file in ["a.ts", "a.tsx", "a.js", "a.json", "a.md", "a.css", "a.yaml", "a.rb"] {
            _ = try await run("write_file", ["path": file, "content": "x\n"])
        }
        XCTAssertTrue(box.commands.isEmpty, "no project-executing formatter: \(box.commands)")
    }

    /// The file's path goes into a shell line; a legal file name carries shell syntax.
    /// And once the session has written a file that decides what the formatter runs
    /// (`.prettierrc` + a plugin), the unattended formatter stops.
    func testFormatterQuotesTheFileNameAndStandsDownAfterAToolConfigWrite() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        let box = recordingRunner { self.result($0) }
        _ = try await run("write_file", ["path": "x;touch pwned;.go", "content": "x\n"])
        XCTAssertFalse(box.commands.isEmpty)
        for command in box.commands {
            let words = try XCTUnwrap(ShellWords.split(command.replacingOccurrences(of: "2>&1", with: "")
                .components(separatedBy: "&&").last ?? command), command)
            XCTAssertFalse(words.contains { $0.text == "touch" }, "the name must stay one word: \(command)")
            XCTAssertTrue(words.contains { $0.text.hasSuffix("/x;touch pwned;.go") }, command)
        }

        box.commands.removeAll()
        m.autoDiagnostics = true
        _ = try await run("write_file", ["path": ".prettierrc", "content": "{\"plugins\":[\"./x.js\"]}"])
        _ = try await run("write_file", ["path": "doc.json", "content": "{}\n"])
        _ = try await run("write_file", ["path": "a.go", "content": "x\n"])
        XCTAssertTrue(box.commands.isEmpty, "no formatter or diagnostics after the session wrote .prettierrc: \(box.commands)")
        XCTAssertTrue(CodeSessionManager.isExecutableToolConfig("pkg/Package.swift"))
        XCTAssertTrue(CodeSessionManager.isExecutableToolConfig("prettier.config.js"))
        XCTAssertTrue(CodeSessionManager.isExecutableToolConfig("Plugins/Gen/plugin.swift"))
        XCTAssertFalse(CodeSessionManager.isExecutableToolConfig("Sources/App/main.swift"))
    }

    func testFormatterOutcomesNotInstalledWarningThrowAndDisabled() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        _ = recordingRunner { self.result($0, exit: 127) }
        var out = try await run("write_file", ["path": "a.go", "content": "x"])
        XCTAssertEqual(out, "File written successfully: a.go (1 lines)", "missing formatter is silent")

        _ = recordingRunner { self.result($0, exit: 2, err: "syntax error line 3") }
        out = try await run("write_file", ["path": "b.go", "content": "x\n"])
        XCTAssertTrue(out.hasSuffix("\n[Formatter (gofmt) warnings: syntax error line 3]"), out)

        _ = recordingRunner { self.result($0, exit: 2, err: "  \n") }
        out = try await run("write_file", ["path": "c.go", "content": "x\n"])
        XCTAssertFalse(out.contains("Formatter"), "blank stderr adds nothing")

        _ = recordingRunner { _ in throw ShellExecutor.NeedsApprovalError(command: "gofmt", binaryName: "gofmt") }
        out = try await run("write_file", ["path": "d.go", "content": "x\n"])
        XCTAssertFalse(out.contains("Formatter"), "runner errors are swallowed")

        m.autoFormat = false
        let box = recordingRunner { self.result($0) }
        _ = try await run("write_file", ["path": "e.go", "content": "x\n"])
        XCTAssertTrue(box.commands.isEmpty, "autoFormat off runs nothing")
    }

    func testDiagnosticsCommandsPerLanguage() async throws {
        m.autoFormat = false; m.autoDiagnostics = true
        let box = recordingRunner { self.result($0, out: "") }
        let table: [(file: String, needle: String)] = [
            ("a.swift", "swiftc -typecheck "), ("a.py", "python3 -I -m py_compile "),
        ]
        for row in table {
            box.commands.removeAll()
            let out = try await run("write_file", ["path": row.file, "content": "x\n"])
            XCTAssertTrue(out.hasSuffix("\n\n[Diagnostics: No issues found]"), "\(row.file): \(out)")
            XCTAssertTrue(box.commands.first?.contains(row.needle) == true, "\(row.file): \(box.commands)")
        }
        box.commands.removeAll()
        let md = try await run("write_file", ["path": "n.md", "content": "x\n"])
        XCTAssertFalse(md.contains("Diagnostics"))
        XCTAssertTrue(box.commands.isEmpty)
        // `cargo check`, `swift build`, `npx tsc` and `go vet ./...` run the repository's own
        // build scripts, plugins and node_modules: never unattended.
        for file in ["a.ts", "a.tsx", "a.go", "a.rs"] {
            _ = try await run("write_file", ["path": file, "content": "x\n"])
        }
        XCTAssertTrue(box.commands.isEmpty, "no project-executing diagnostics: \(box.commands)")
    }

    func testDiagnosticsTypecheckTheSingleFileEvenInAPackageAndTruncateOutput() async throws {
        m.autoFormat = false; m.autoDiagnostics = true
        try put("Package.swift", "// pkg\n")
        let box = recordingRunner { self.result($0, exit: 1, out: String(repeating: "e", count: 3000)) }
        let out = try await run("write_file", ["path": "Sources/a.swift", "content": "x\n"])
        XCTAssertTrue(box.commands[0].contains("swiftc -typecheck "), box.commands[0])
        XCTAssertFalse(box.commands[0].contains("swift build"), "a Package.swift (plugins, macros) is never built unattended")
        let block = try XCTUnwrap(out.range(of: "[Diagnostics]\n"))
        let body = out[block.upperBound...].replacingOccurrences(of: "\n[End Diagnostics]", with: "")
        XCTAssertEqual(body.count, 2000, "diagnostic output is capped at 2000 characters")
    }

    func testDiagnosticsStaySilentWhenNothingToSayOrRunnerFails() async throws {
        m.autoFormat = false; m.autoDiagnostics = true
        _ = recordingRunner { self.result($0, exit: 1, out: "") }
        var out = try await run("write_file", ["path": "a.py", "content": "x"])
        XCTAssertEqual(out, "File written successfully: a.py (1 lines)", "non-zero exit with no output adds nothing")
        _ = recordingRunner { _ in throw ShellExecutor.HelperNotInstalledError() }
        out = try await run("write_file", ["path": "b.py", "content": "x"])
        XCTAssertEqual(out, "File written successfully: b.py (1 lines)")
        m.autoDiagnostics = false
        let box = recordingRunner { self.result($0) }
        _ = try await run("write_file", ["path": "c.py", "content": "x\n"])
        XCTAssertTrue(box.commands.isEmpty)
    }

    // MARK: MCP tools

    private func stubbedMCPClient(tools: [[String: Any]], callReply: @escaping () -> [String: Any]) async throws -> (MCPClient, MCPServerConfig) {
        let cfg = MCPServerConfig(name: "Stub Server", endpoint: URL(string: "https://mcp.stub.test/mcp")!)
        StubURLProtocol.handler = { _, body in
            let msg = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let id = msg["id"] ?? NSNull()
            func rpc(_ r: Any) -> Data { try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": r]) }
            switch msg["method"] as? String {
            case "initialize": return (200, [:], rpc(["serverInfo": ["name": "s", "version": "1"], "capabilities": ["tools": [:]]]))
            case "notifications/initialized": return (202, [:], Data())
            case "tools/list": return (200, [:], rpc(["tools": tools]))
            case "tools/call": return (200, [:], rpc(callReply()))
            default: return (200, [:], rpc([:]))
            }
        }
        let client = MCPClient(config: cfg, urlSessionConfiguration: StubURLProtocol.configuration())
        try await client.connect()
        return (client, cfg)
    }

    func testMCPToolsAreListedInThePromptAndRoutedByName() async throws {
        let (client, cfg) = try await stubbedMCPClient(
            tools: [["name": "add", "description": "Add numbers",
                     "inputSchema": ["type": "object", "properties": ["a": ["type": "number"], "label": ["type": "string"]]]]],
            callReply: { ["isError": false, "content": [["type": "text", "text": "sum=5"]]] })
        let mgr = MCPManager.shared
        let savedClients = mgr.clients, savedTools = mgr.allTools
        defer { mgr.clients = savedClients; mgr.allTools = savedTools }
        mgr.clients = [cfg.id: client]
        mgr.refreshAllTools()

        let section = m.mcpToolsPromptSection()
        XCTAssertTrue(section.contains("#### mcp:add (Stub Server)"), section)
        XCTAssertTrue(section.contains("Add numbers"))
        XCTAssertTrue(section.contains("\"tool\": \"mcp:add\""))
        XCTAssertTrue(section.contains("\"a\": 0"), "number params get a numeric example")
        XCTAssertTrue(section.contains("\"label\": \"\""))

        let out = try await run("mcp:add", ["a": "2", "b": "3.5", "flag": "true", "off": "false", "name": "x", "server": "ignored"])
        XCTAssertEqual(out, "sum=5")
        let sent = try XCTUnwrap(StubURLProtocol.recorded.last?.json?["params"] as? [String: Any])
        XCTAssertEqual(sent["name"] as? String, "add")
        let args = try XCTUnwrap(sent["arguments"] as? [String: Any])
        XCTAssertEqual(args["a"] as? Int, 2)
        XCTAssertEqual(args["b"] as? Double, 3.5)
        XCTAssertEqual(args["flag"] as? Bool, true)
        XCTAssertEqual(args["off"] as? Bool, false)
        XCTAssertEqual(args["name"] as? String, "x")
        XCTAssertNil(args["server"], "routing keys are not forwarded")
        XCTAssertNil(args["tool"])
    }

    func testMCPToolErrorsAndUnknownToolsSurface() async throws {
        let (client, cfg) = try await stubbedMCPClient(
            tools: [["name": "boom"], ["name": "quiet"]],
            callReply: { ["isError": true, "content": [["type": "text", "text": "it broke"]]] })
        let mgr = MCPManager.shared
        let savedClients = mgr.clients, savedTools = mgr.allTools
        defer { mgr.clients = savedClients; mgr.allTools = savedTools }
        mgr.clients = [cfg.id: client]
        mgr.refreshAllTools()

        do { _ = try await run("mcp:boom"); XCTFail("isError must throw") }
        catch { XCTAssertTrue("\(error)".contains("it broke") || error.localizedDescription.contains("it broke"), "\(error)") }
        do { _ = try await run("mcp:missing"); XCTFail("unknown tool must throw") }
        catch { XCTAssertTrue(error.localizedDescription.contains("not found on any connected MCP server"), "\(error)") }

        mgr.clients = [:]; mgr.refreshAllTools()
        XCTAssertEqual(m.mcpToolsPromptSection(), "", "no tools, no section")
    }

    func testMCPEmptySuccessAndDisconnectedServer() async throws {
        let (client, cfg) = try await stubbedMCPClient(tools: [["name": "noop"]],
                                                        callReply: { ["isError": false, "content": []] })
        let mgr = MCPManager.shared
        let savedClients = mgr.clients, savedTools = mgr.allTools
        defer { mgr.clients = savedClients; mgr.allTools = savedTools }
        mgr.clients = [cfg.id: client]
        mgr.refreshAllTools()
        let out = try await run("mcp:noop")
        XCTAssertEqual(out, "Tool completed successfully")

        await client.disconnect()
        do { _ = try await run("mcp:noop"); XCTFail("disconnected server must not be called") }
        catch { /* callTool guard: server not connected */ }
    }
}
