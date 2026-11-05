//
//  ToolCallParserFormatsTests.swift
//  AriTests
//
//  Table-driven coverage of every tool-call wire format the parser accepts
//  (Anthropic <invoke>, Hermes <tool_call>, simple element XML, fenced and
//  inline blocks, bare JSON, OpenAI name/arguments, nested function objects),
//  plus alias / fuzzy name resolution, malformed-JSON recovery, display
//  stripping and result formatting. Fixtures are shaped like real model output.
//

import XCTest
@testable import Ari

final class ToolCallParserFormatsTests: XCTestCase {

    private func only(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> ToolCall? {
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1, "expected one call, got \(calls.map(\.tool))", file: file, line: line)
        return calls.first
    }

    /// Same, but inside a ```tool fence. The bare-JSON scanner only reports objects
    /// that contain a "tool" key (or name + arguments) and tracks string state, so
    /// the looser OpenAI-ish shapes and JSON with stray quotes are only reachable
    /// through a fence, which hands the raw block straight to the block parsers.
    private func onlyFenced(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> ToolCall? {
        only("```tool\n\(text)\n```", file: file, line: line)
    }

    // MARK: - XML formats

    func testAnthropicInvokeBlocksResolveAliasesAndParameterNames() throws {
        let text = """
        Let me look at that.
        <function_calls>
        <invoke name="str_replace">
        <parameter name="path">Sources/App.swift</parameter>
        <parameter name="old_str">let a = 1</parameter>
        <parameter name="new_str">let a = 2</parameter>
        </invoke>
        <invoke name="read_file">
        <parameter name="path">README.md</parameter>
        </invoke>
        </function_calls>
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.map(\.tool), ["edit_file", "read_file"])
        XCTAssertEqual(calls[0].parameters, ["path": "Sources/App.swift", "search": "let a = 1", "replace": "let a = 2"])
        XCTAssertTrue(calls[0].rawJSON?.hasPrefix("<invoke name=\"str_replace\">") == true)
        XCTAssertEqual(calls[1].parameters["path"], "README.md")
    }

    func testInvokeWithUnresolvableToolNameIsDropped() {
        XCTAssertTrue(ToolCallParser.parse(from: #"<invoke name="zzqqxxyyww_vvuu"><parameter name="a">b</parameter></invoke>"#).isEmpty)
    }

    func testHermesToolCallWithNameAndArguments() throws {
        let call = try XCTUnwrap(only(#"<tool_call>{"name": "bash", "arguments": {"cmd": "ls -la"}}</tool_call>"#))
        XCTAssertEqual(call.tool, "run_command")
        XCTAssertEqual(call.parameters, ["command": "ls -la"])
    }

    func testHermesToolCallWithFlatNameAndNoArguments() throws {
        let call = try XCTUnwrap(only(#"<tool_call>{"name": "glob", "pattern": "**/*.md"}</tool_call>"#))
        XCTAssertEqual(call.tool, "glob")
        XCTAssertEqual(call.parameters["pattern"], "**/*.md")
    }

    func testHermesToolCallWithAriToolKeyAndEditorCommandRouting() throws {
        let view = try XCTUnwrap(only(#"<tool_call>{"tool": "str_replace_editor", "command": "view", "file_path": "a.txt"}</tool_call>"#))
        XCTAssertEqual(view.tool, "read_file")
        XCTAssertEqual(view.parameters, ["path": "a.txt"], "command is consumed and file_path renamed")

        let create = try XCTUnwrap(only(#"<tool_call>{"name": "text_editor", "arguments": {"command": "create", "path": "b.txt", "file_text": "hi"}}</tool_call>"#))
        XCTAssertEqual(create.tool, "write_file")
        XCTAssertEqual(create.parameters, ["path": "b.txt", "content": "hi"])

        let replace = try XCTUnwrap(only(#"<tool_call>{"name": "str_replace_editor", "arguments": {"command": "str_replace", "path": "c.txt", "old_str": "x", "new_str": "y"}}</tool_call>"#))
        XCTAssertEqual(replace.tool, "edit_file")
        XCTAssertEqual(replace.parameters, ["path": "c.txt", "search": "x", "replace": "y"])
    }

    func testHermesToolCallWithGarbageBodyYieldsNothingFromXML() {
        // Not JSON — and nothing else in the text looks like a tool either.
        XCTAssertTrue(ToolCallParser.parse(from: "<tool_call>not json at all</tool_call>").isEmpty)
    }

    func testSimpleElementXMLUsesTagAsToolName() throws {
        let call = try XCTUnwrap(only("<read_file><path>src/a.swift</path><start_line>3</start_line></read_file>"))
        XCTAssertEqual(call.tool, "read_file")
        XCTAssertEqual(call.parameters, ["path": "src/a.swift", "start_line": "3"])

        let bash = try XCTUnwrap(only("<bash><cmd>swift test</cmd></bash>"))
        XCTAssertEqual(bash.tool, "run_command")
        XCTAssertEqual(bash.parameters, ["command": "swift test"])
    }

    func testSimpleElementXMLWithoutChildParametersIsIgnored() {
        XCTAssertTrue(ToolCallParser.parse(from: "<read_file>just prose</read_file>").isEmpty)
        XCTAssertTrue(ToolCallParser.parse(from: "<div><p>hello</p></div>").isEmpty, "arbitrary HTML is not a tool")
    }

    // MARK: - Fenced / inline / bare JSON

    func testFencedToolBlocksIncludingUnterminatedOne() {
        let text = """
        ```tool
        {"tool": "list_files", "path": "src", "recursive": "true"}
        ```
        Then:
        ```tool
        {"tool": "glob", "pattern": "*.swift"}
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.map(\.tool), ["list_files", "glob"])
        XCTAssertEqual(calls[0].parameters["recursive"], "true")
    }

    func testGenericJSONFenceWithSeveralObjects() {
        let text = """
        ```json
        {"tool": "read_file", "path": "a"}
        {"tool": "read_file", "path": "b"}
        ```
        """
        XCTAssertEqual(ToolCallParser.parse(from: text).compactMap { $0.parameters["path"] }, ["a", "b"])
    }

    func testInlineSingleBacktickToolBlock() throws {
        let call = try XCTUnwrap(only("Running `tool {\"tool\": \"git_status\"}` now"))
        XCTAssertEqual(call.tool, "git_status")
        XCTAssertTrue(call.parameters.isEmpty)
    }

    func testInlineMarkerWithoutJSONIsSkipped() {
        XCTAssertTrue(ToolCallParser.parse(from: "use the `tool` keyword wisely").isEmpty)
    }

    func testDuplicateCallsInDifferentFormatsAreDeduplicated() {
        let text = """
        ```tool
        {"tool": "read_file", "path": "same.txt"}
        ```
        {"tool": "read_file", "path": "same.txt"}
        """
        XCTAssertEqual(ToolCallParser.parse(from: text).count, 1)
    }

    func testNestedOpenAIFunctionObjectWithStringArguments() throws {
        let call = try XCTUnwrap(only(#"{"type": "function", "function": {"name": "web_fetch", "arguments": "{\"uri\": \"https://example.com\"}"}}"#))
        XCTAssertEqual(call.tool, "web_fetch")
        XCTAssertEqual(call.parameters, ["url": "https://example.com"])
    }

    func testNestedOpenAIFunctionObjectWithDictArgumentsAndFlatFallback() throws {
        let a = try XCTUnwrap(only(#"{"function": {"name": "web_search", "arguments": {"q": "swift actors"}}}"#))
        XCTAssertEqual(a.tool, "web_search")
        XCTAssertEqual(a.parameters, ["query": "swift actors"])

        let b = try XCTUnwrap(onlyFenced(#"{"function": {"name": "glob", "pattern": "*.md"}, "id": "x"}"#))
        XCTAssertEqual(b.tool, "glob")
        XCTAssertEqual(b.parameters["pattern"], "*.md")
    }

    func testToolNameAndFunctionStringKeys() throws {
        let a = try XCTUnwrap(onlyFenced(#"{"tool_name": "grep", "regex": "TODO", "directory": "src"}"#))
        XCTAssertEqual(a.tool, "search_files")
        XCTAssertEqual(a.parameters, ["pattern": "TODO", "path": "src"])

        let b = try XCTUnwrap(onlyFenced(#"{"function": "ls", "folder": "docs"}"#))
        XCTAssertEqual(b.tool, "list_files")
        XCTAssertEqual(b.parameters, ["path": "docs"])
    }

    func testNameWithParametersOrInputKeys() throws {
        let a = try XCTUnwrap(onlyFenced(#"{"name": "cat", "parameters": {"filename": "x.txt", "from_line": 2, "to_line": 4}}"#))
        XCTAssertEqual(a.tool, "read_file")
        XCTAssertEqual(a.parameters, ["path": "x.txt", "start_line": "2", "end_line": "4"])

        let b = try XCTUnwrap(onlyFenced(#"{"name": "write", "input": {"path": "o.txt", "body": "hello", "append": false}}"#))
        XCTAssertEqual(b.tool, "write_file")
        XCTAssertEqual(b.parameters, ["path": "o.txt", "content": "hello", "append": "false"])
    }

    func testNonStringArgumentValuesAreFlattenedToStrings() throws {
        let call = try XCTUnwrap(only(#"{"tool": "todowrite", "todos": [{"text": "a", "done": true}], "count": 1.5}"#))
        XCTAssertEqual(call.tool, "todowrite")
        let todos = try XCTUnwrap(call.parameters["todos"])
        let decoded = try JSONSerialization.jsonObject(with: Data(todos.utf8)) as? [[String: Any]]
        XCTAssertEqual(decoded?.first?["text"] as? String, "a")
        XCTAssertEqual(call.parameters["count"], "1.5")
    }

    // MARK: - Name resolution

    func testAliasTokenOverlapAndTypoCorrection() {
        let table: [(String, String)] = [
            ("execute_command", "run_command"),
            ("ripgrep", "search_files"),
            ("todo_write", "todowrite"),
            ("find_files", "glob"),
            ("lsp_diagnostics", "lsp"),        // token overlap
            ("web_fetch_page", "web_fetch"),   // token overlap
            ("raed_file", "read_file"),        // typo → Levenshtein
            ("git_stauts", "git_status"),
        ]
        for (raw, expected) in table {
            let calls = ToolCallParser.parse(from: #"{"tool": "\#(raw)", "path": "p"}"#)
            XCTAssertEqual(calls.first?.tool, expected, "\(raw)")
        }
    }

    func testMCPToolNamesPassThroughUntouched() throws {
        let call = try XCTUnwrap(only(#"{"tool": "mcp:linear_search", "query": "bug"}"#))
        XCTAssertEqual(call.tool, "mcp:linear_search")
        XCTAssertTrue(call.isMCPTool)
        XCTAssertEqual(call.description, "MCP: linear_search")
    }

    func testCompletelyUnknownToolIsNotParsed() {
        XCTAssertTrue(ToolCallParser.parse(from: #"{"tool": "photosynthesize_quantum_banana", "x": "y"}"#).isEmpty)
    }

    // MARK: - Malformed JSON recovery (regex extraction)

    func testWriteFileWithUnescapedQuotesInContentIsRecovered() throws {
        // Real-world failure: the model embeds code with raw double quotes.
        let text = #"{"tool": "write_file", "path": "main.py", "content": "print("hello")\nx = 'a'"}"#
        let call = try XCTUnwrap(only(text))
        XCTAssertEqual(call.tool, "write_file")
        XCTAssertEqual(call.parameters["path"], "main.py")
        XCTAssertEqual(call.parameters["content"], "print(\"hello\")\nx = 'a'")
    }

    func testEditFileWithUnescapedQuotesIsRecoveredForEachAliasPair() throws {
        let canonical = try XCTUnwrap(only(#"{"tool": "edit_file", "path": "a.js", "search": "say("hi")", "replace": "say("bye")"}"#))
        XCTAssertEqual(canonical.parameters["search"], "say(\"hi\")")
        XCTAssertEqual(canonical.parameters["replace"], "say(\"bye\")")

        let oldNew = try XCTUnwrap(only(#"{"tool": "edit_file", "path": "a.js", "old_str": "f("x")", "new_str": "g("y")"}"#))
        XCTAssertEqual(oldNew.parameters["search"], "f(\"x\")")
        XCTAssertEqual(oldNew.parameters["replace"], "g(\"y\")")

        let opencode = try XCTUnwrap(only(#"{"tool": "edit_file", "path": "a.js", "search_string": "q("1")", "replace_string": "q("2")"}"#))
        XCTAssertEqual(opencode.parameters["search"], "q(\"1\")")
        XCTAssertEqual(opencode.parameters["replace"], "q(\"2\")")
    }

    func testRegexExtractionForEachSpecialisedTool() {
        // Each block is made unparseable as JSON by a stray unescaped quote in a
        // value we don't care about, forcing the per-tool regex path.
        let cases: [(String, String, [String: String])] = [
            (#"{"tool": "read_file", "path": "r.txt", "start_line": 5, "end_line": "9", "note": "a"b"}"#,
             "read_file", ["path": "r.txt", "start_line": "5", "end_line": "9"]),
            (#"{"tool": "list_files", "path": "src", "recursive": "true", "x": "a"b"}"#,
             "list_files", ["path": "src", "recursive": "true"]),
            (#"{"tool": "run_command", "command": "make", "timeout": "60", "x": "a"b"}"#,
             "run_command", ["command": "make", "timeout": "60"]),
            (#"{"tool": "web_search", "query": "swift", "x": "a"b"}"#,
             "web_search", ["query": "swift"]),
            (#"{"tool": "web_fetch", "url": "https://a.dev", "selector": "main", "x": "a"b"}"#,
             "web_fetch", ["url": "https://a.dev", "selector": "main"]),
            (#"{"tool": "undo_edit", "path": "u.txt", "x": "a"b"}"#,
             "undo_edit", ["path": "u.txt"]),
            (#"{"tool": "glob", "pattern": "**/*.ts", "path": "web", "x": "a"b"}"#,
             "glob", ["pattern": "**/*.ts", "path": "web"]),
        ]
        for (text, tool, params) in cases {
            let calls = ToolCallParser.parse(from: "```tool\n\(text)\n```")
            XCTAssertEqual(calls.first?.tool, tool, text)
            XCTAssertEqual(calls.first?.parameters, params, text)
        }
    }

    func testRegexExtractionPullsJSONArraysForMultiEditPatchAndTodos() throws {
        let multi = try XCTUnwrap(onlyFenced(#"{"tool": "multiedit", "path": "m.swift", "edits": [{"search": "a"b", "replace": "c"}]}"#))
        XCTAssertEqual(multi.parameters["path"], "m.swift")
        XCTAssertEqual(multi.parameters["edits"], #"[{"search": "a"b", "replace": "c"}]"#)

        let patch = try XCTUnwrap(onlyFenced(#"{"tool": "patch", "changes": [{"path": "p", "search": "x"y", "replace": "z"}]}"#))
        XCTAssertEqual(patch.parameters["changes"], #"[{"path": "p", "search": "x"y", "replace": "z"}]"#)

        let todos = try XCTUnwrap(onlyFenced(#"{"tool": "todowrite", "todos": [{"text": "say "hi"", "done": false}]}"#))
        XCTAssertEqual(todos.parameters["todos"], #"[{"text": "say "hi"", "done": false}]"#)
    }

    func testRegexExtractionDefaultBranchCollectsSimpleFields() throws {
        let call = try XCTUnwrap(onlyFenced(#"{"tool": "git_commit", "message": "fix", "amend": "false", "x": "a"b"}"#))
        XCTAssertEqual(call.tool, "git_commit")
        XCTAssertEqual(call.parameters["message"], "fix")
        XCTAssertEqual(call.parameters["amend"], "false")
    }

    func testTodoreadNeedsNoParametersEvenWhenMalformed() throws {
        let call = try XCTUnwrap(onlyFenced(#"{"tool": "todoread", "x": "a"b"}"#))
        XCTAssertEqual(call.tool, "todoread")
    }

    func testHealerRepairsPythonLiteralsSingleQuotesAndFences() {
        XCTAssertEqual(ToolCallParser.healJSONCandidate("```json\n{\"tool\": \"x\", \"a\": True, \"b\": None}\n```"),
                       "{\"tool\": \"x\", \"a\": true, \"b\": null}")
        XCTAssertEqual(ToolCallParser.healJSONCandidate("{'tool': 'glob', 'pattern': '*.md',}"),
                       "{\"tool\": \"glob\", \"pattern\": \"*.md\"}")
        XCTAssertEqual(ToolCallParser.healJSONCandidate("noise {\"a\":False} trailing"), "{\"a\":false}")

        let calls = ToolCallParser.parse(from: "```tool\n{'tool': 'glob', 'pattern': '*.md'}\n```")
        XCTAssertEqual(calls.first?.tool, "glob")
    }

    func testDeepScanSelfHealFindsToolInsideProseWithSmartQuotes() {
        // “tool” in smart quotes defeats the bare-JSON scanners; the self-heal
        // deep scan must still find it.
        let text = "Plan: {“tool”: “git_log”, “limit”: “5”} done"
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.first?.tool, "git_log")
        XCTAssertEqual(calls.first?.parameters["limit"], "5")
    }

    // MARK: - Stripping for display

    func testStripToolCallsRemovesEveryFormatButKeepsProse() {
        let text = """
        Intro line.
        <function_calls><invoke name="read_file"><parameter name="path">a</parameter></invoke></function_calls>
        <invoke name="glob"><parameter name="pattern">*</parameter></invoke>
        <tool_call>{"name":"git_status","arguments":{}}</tool_call>
        <read_file><path>b</path></read_file>
        ```tool
        {"tool": "list_files"}
        ```
        ```json
        {"tool": "git_log"}
        ```
        `tool {"tool":"todoread"}`
        {"path": "c", "tool": "read_file"}



        Outro line.
        """
        let stripped = ToolCallParser.stripToolCalls(from: text)
        XCTAssertEqual(stripped, "Intro line.\n\nOutro line.")
    }

    // MARK: - Result formatting

    func testFormatResultAndResults() {
        let ok = ToolCallResult(toolCallID: UUID(), tool: "read_file", success: true, output: "1\tx")
        let bad = ToolCallResult(toolCallID: UUID(), tool: "edit_file", success: false, output: "", error: "nope")
        let noErr = ToolCallResult(toolCallID: UUID(), tool: "glob", success: false, output: "")
        XCTAssertEqual(ToolCallParser.formatResult(ok), "[Tool Result - read_file]\n1\tx\n[End Tool Result]")
        XCTAssertEqual(ToolCallParser.formatResult(bad), "[Tool Error - edit_file]\nnope\n[End Tool Error]")
        XCTAssertTrue(ToolCallParser.formatResult(noErr).contains("Unknown error"))
        XCTAssertEqual(ToolCallParser.formatResults([ok, bad]),
                       ToolCallParser.formatResult(ok) + "\n\n" + ToolCallParser.formatResult(bad))
        XCTAssertTrue(ToolCallParser.isToolResultMessage(ToolCallParser.formatResult(ok)))
        XCTAssertTrue(ToolCallParser.isToolResultMessage(ToolCallParser.formatResult(bad)))
        XCTAssertFalse(ToolCallParser.isToolResultMessage("hello"))
    }

    func testHumanReadableResultIconsAndTruncation() {
        let tools: [(String, String, String)] = [
            ("read_file", "📄", "Read file"), ("write_file", "✏️", "Wrote file"), ("edit_file", "🔧", "Edited file"),
            ("list_files", "📁", "Listed files"), ("run_command", "⚡", "Ran command"), ("web_search", "🔍", "Web search"),
            ("web_fetch", "🌐", "Fetched URL"), ("search_files", "🔎", "Searched files"), ("diff_files", "📊", "Diffed files"),
            ("undo_edit", "↩️", "Undid edit"), ("patch", "🔀", "Applied patch"), ("mcp:jira", "🧩", "MCP: jira"),
            ("glob", "🔧", "glob"),
        ]
        for (tool, icon, action) in tools {
            let r = ToolCallResult(toolCallID: UUID(), tool: tool, success: true, output: "ok")
            XCTAssertEqual(ToolCallParser.humanReadableResult(r), "\(icon) **\(action)** — success\n```\nok\n```", tool)
        }
        let long = (1...10).map { "line \($0)" }.joined(separator: "\n")
        let r = ToolCallResult(toolCallID: UUID(), tool: "read_file", success: true, output: long)
        XCTAssertTrue(ToolCallParser.humanReadableResult(r).contains("line 6\n… (4 more lines)"))
        XCTAssertFalse(ToolCallParser.humanReadableResult(r).contains("line 7"))

        let wide = String(repeating: "x", count: 500)
        let w = ToolCallParser.humanReadableResult(ToolCallResult(toolCallID: UUID(), tool: "x", success: true, output: wide))
        XCTAssertTrue(w.contains(String(repeating: "x", count: 400) + "…"))

        let failed = ToolCallResult(toolCallID: UUID(), tool: "write_file", success: false, output: "", error: "disk full")
        XCTAssertEqual(ToolCallParser.humanReadableResult(failed), "✏️ **Wrote file** — failed\n> disk full")
        XCTAssertEqual(ToolCallParser.humanReadableResults([failed, failed]).components(separatedBy: "\n\n---\n\n").count, 2)
    }

    func testHumanReadableFromRawResultParsesEveryBlock() {
        let raw = ToolCallParser.formatResults([
            ToolCallResult(toolCallID: UUID(), tool: "multiedit", success: true, output: "done"),
            ToolCallResult(toolCallID: UUID(), tool: "todowrite", success: false, output: "", error: "bad json"),
            ToolCallResult(toolCallID: UUID(), tool: "something", success: true, output: "x"),
        ])
        let display = ToolCallParser.humanReadableFromRawResult(raw)
        let parts = display.components(separatedBy: "\n\n---\n\n")
        XCTAssertEqual(parts.count, 3)
        XCTAssertTrue(parts[0].hasPrefix("📝 **multiedit** — success"))
        XCTAssertTrue(parts[1].hasPrefix("✅ **todowrite** — failed"))
        XCTAssertTrue(parts[2].hasPrefix("🔧 **something** — success"))
        XCTAssertEqual(ToolCallParser.humanReadableFromRawResult("plain text"), "plain text")
    }

    func testPruneToolOutputsKeepsNewestAndTruncatesOlder() {
        func tool(_ n: Int) -> Ari.Chat {
            Ari.Chat(role: .user, content: "[Tool Result - read_file]\n" + String(repeating: "\(n)", count: 1000) + "\n[End Tool Result]")
        }
        let history = [tool(1), Ari.Chat(role: .bot, content: String(repeating: "a", count: 5000)), tool(2), tool(3)]
        let msgLen = history[0].content.count // 1044 chars each

        // Budget for two whole results plus a >600-char remainder: the oldest is cut, not dropped.
        let partial = ToolCallParser.pruneToolOutputs(from: history, maxToolOutputChars: 2 * msgLen + 812)
        XCTAssertEqual(partial[3].content, history[3].content, "newest stays whole")
        XCTAssertEqual(partial[2].content, history[2].content)
        XCTAssertEqual(partial[1].content, history[1].content, "non-tool messages are never touched")
        XCTAssertTrue(partial[0].content.hasPrefix("[Tool Result - read_file]\n1111"))
        XCTAssertTrue(partial[0].content.hasSuffix("[...output truncated to fit context window — use read_file to re-read if needed...]\n[End Tool Result]"))

        // Remainder under 600: the old result collapses to a header-only placeholder.
        let placeholder = ToolCallParser.pruneToolOutputs(from: history, maxToolOutputChars: 2 * msgLen + 400)
        XCTAssertEqual(placeholder[2].content, history[2].content)
        XCTAssertEqual(placeholder[0].content, "[Tool Result - read_file]\n[...truncated — re-read file if needed...]\n[End Tool Result]")
        XCTAssertEqual(ToolCallParser.pruneToolOutputs(from: history).map(\.content), history.map(\.content),
                       "under the default budget nothing changes")
    }

    // MARK: - ToolCall metadata

    func testDescriptionsForEveryToolFamily() {
        func d(_ tool: String, _ p: [String: String] = [:]) -> String { ToolCall(tool: tool, parameters: p).description }
        XCTAssertEqual(d("read_file", ["path": "a", "start_line": "1", "end_line": "5"]), "Read a (lines 1-5)")
        XCTAssertEqual(d("read_file", ["path": "a", "start_line": "3"]), "Read a (from line 3)")
        XCTAssertEqual(d("read_file", ["path": "a", "end_line": "3"]), "Read a (to line 3)")
        XCTAssertEqual(d("read_file"), "Read file")
        XCTAssertEqual(d("write_file", ["path": "w", "content": "abc"]), "Write to w (3 B)")
        XCTAssertEqual(d("write_file", ["path": "w", "content": String(repeating: "x", count: 4096)]), "Write to w (4 KB)")
        XCTAssertEqual(d("write_file", ["path": "w"]), "Write to w")
        XCTAssertEqual(d("edit_file", ["path": "e"]), "Edit e")
        XCTAssertEqual(d("list_files", ["recursive": "true"]), "List . (recursive)")
        XCTAssertEqual(d("run_command", ["command": "ls"]), "Run: ls")
        XCTAssertEqual(d("web_search", ["query": "q"]), "Search: q")
        XCTAssertEqual(d("web_fetch", ["url": "https://" + String(repeating: "a", count: 80)]).count, "Fetch: ".count + 60)
        XCTAssertEqual(d("search_files", ["pattern": "p"]), "Search files: p")
        XCTAssertEqual(d("diff_files", ["path1": "a"]), "Diff: a vs content")
        XCTAssertEqual(d("git_diff", ["ref": "HEAD~1", "staged": "true", "path": "x"]), "Git diff HEAD~1 (staged) — x")
        XCTAssertEqual(d("git_status"), "Git status")
        XCTAssertEqual(d("git_log", ["limit": "5", "path": "p"]), "Git log (last 5, p)")
        XCTAssertEqual(d("git_log"), "Git log (last 20)")
        XCTAssertEqual(d("git_show", ["ref": "abc", "path": "f"]), "Git show abc — f")
        XCTAssertEqual(d("git_show", ["ref": "abc"]), "Git show abc")
        XCTAssertEqual(d("git_add", ["path": "."]), "Git add: .")
        XCTAssertEqual(d("git_commit", ["message": "m", "amend": "true"]), "Git amend: m")
        XCTAssertEqual(d("git_commit"), "Git commit")
        XCTAssertEqual(d("git_checkout", ["ref": "dev", "create_branch": "true"]), "Git checkout -b dev")
        XCTAssertEqual(d("git_checkout", ["ref": "dev"]), "Git checkout dev")
        XCTAssertEqual(d("git_stash"), "Git stash push")
        XCTAssertEqual(d("git_push", ["remote": "origin", "branch": "main"]), "Git push origin main")
        XCTAssertEqual(d("git_push"), "Git push")
        XCTAssertEqual(d("git_pull", ["rebase": "true"]), "Git pull --rebase")
        XCTAssertEqual(d("browser_open", ["url": "http://127.0.0.1"]), "Browser → http://127.0.0.1")
        XCTAssertEqual(d("browser_screenshot"), "Browser screenshot")
        XCTAssertEqual(d("browser_get_page_text"), "Browser get-page-text")
        XCTAssertEqual(d("browser_info"), "Browser page info")
        XCTAssertEqual(d("browser_scroll", ["direction": "down"]), "Browser scroll: down")
        XCTAssertEqual(d("browser_wait", ["selector": "#a"]), "Browser wait: #a")
        XCTAssertEqual(d("browser_wait", ["text": "Done"]), "Browser wait text: Done")
        XCTAssertEqual(d("browser_wait"), "Browser wait")
        XCTAssertEqual(d("browser_back"), "Browser back")
        XCTAssertEqual(d("browser_forward"), "Browser forward")
        XCTAssertEqual(d("browser_select", ["selector": "s"]), "Browser select: s")
        XCTAssertEqual(d("browser_eval", ["js": String(repeating: "j", count: 50)]), "Browser eval: " + String(repeating: "j", count: 40) + "...")
        XCTAssertEqual(d("browser_console_logs"), "Browser console logs")
        XCTAssertEqual(d("browser_resize", ["reset": "true"]), "Browser resize: reset")
        XCTAssertEqual(d("browser_resize", ["width": "390", "height": "844"]), "Browser resize 390×844")
        XCTAssertEqual(d("browser_zoom", ["scale": "2"]), "Browser zoom: 2")
        XCTAssertEqual(d("browser_click", ["selector": "b"]), "Browser click: b")
        XCTAssertEqual(d("browser_type", ["selector": "i", "text": "hello"]), "Browser type into i — \"hello\"")
        XCTAssertEqual(d("undo_edit"), "Undo: last modified file")
        XCTAssertEqual(d("patch"), "Patch: multi-file edit")
        XCTAssertEqual(d("multiedit", ["path": "m", "edits": #"[{"search":"a","replace":"b"},{"search":"c","replace":"d"}]"#]), "Multi-edit: m (2 edits)")
        XCTAssertEqual(d("glob", ["pattern": "*"]), "Glob: *")
        XCTAssertEqual(d("todoread"), "Read todo list")
        XCTAssertEqual(d("todowrite"), "Update todo list")
        XCTAssertEqual(d("memory_list"), "List cross-session memory")
        XCTAssertEqual(d("memory_search", ["query": "q"]), "Search memory: q")
        XCTAssertEqual(d("memory_add", ["content": "c"]), "Remember: c")
        XCTAssertEqual(d("memory_delete", ["id": "1"]), "Forget memory 1")
        XCTAssertEqual(d("memory_update", ["id": "1"]), "Update memory 1")
        XCTAssertEqual(d("document_read", ["path": "a.pdf"]), "Read document a.pdf")
        XCTAssertEqual(d("document_create", ["path": "a.docx"]), "Create document a.docx")
        XCTAssertEqual(d("image_info", ["path": "i"]), "Image info i")
        XCTAssertEqual(d("view_image", ["path": "i"]), "View image i")
        XCTAssertEqual(d("image_resize", ["path": "i"]), "Resize image i")
        XCTAssertEqual(d("image_convert", ["path": "i"]), "Convert image i")
        XCTAssertEqual(d("image_adjust", ["path": "i"]), "Adjust image i")
        XCTAssertEqual(d("app_open", ["url": "https://x"]), "Open https://x")
        XCTAssertEqual(d("reveal_in_finder", ["path": "r"]), "Reveal r")
        XCTAssertEqual(d("task", ["mode": "implement", "description": "fix"]), "Task (implement): fix")
        XCTAssertEqual(d("worktree_list"), "List agent worktrees")
        XCTAssertEqual(d("worktree_diff", ["branch": "b"]), "Diff worktree b")
        XCTAssertEqual(d("worktree_merge", ["name": "n"]), "Merge n")
        XCTAssertEqual(d("worktree_prune", ["id": "i"]), "Prune worktree i")
        XCTAssertEqual(d("custom_thing"), "custom_thing")
    }

    func testReadOnlyFileAndWebClassification() {
        XCTAssertTrue(ToolCall(tool: "read_file", parameters: [:]).isReadOnly)
        XCTAssertTrue(ToolCall(tool: "task", parameters: ["mode": "research"]).isReadOnly)
        XCTAssertFalse(ToolCall(tool: "task", parameters: ["mode": "implement"]).isReadOnly)
        XCTAssertTrue(ToolCall(tool: "worktree_diff", parameters: [:]).isReadOnly)
        XCTAssertFalse(ToolCall(tool: "worktree_merge", parameters: [:]).isReadOnly)
        XCTAssertFalse(ToolCall(tool: "write_file", parameters: [:]).isReadOnly)
        XCTAssertTrue(ToolCall(tool: "glob", parameters: [:]).isFileOperation)
        XCTAssertFalse(ToolCall(tool: "web_fetch", parameters: [:]).isFileOperation)
        XCTAssertTrue(ToolCall(tool: "web_fetch", parameters: [:]).isWebOperation)
        XCTAssertFalse(ToolCall(tool: "read_file", parameters: [:]).isWebOperation)
    }

    func testResultIconsCoverEveryKnownTool() {
        XCTAssertEqual(ToolCallResult.icon(for: "read_file"), "doc.text")
        XCTAssertEqual(ToolCallResult.icon(for: "lsp"), "brain.head.profile")
        XCTAssertEqual(ToolCallResult.icon(for: "anything-else"), "wrench")
        let names = ["write_file", "edit_file", "list_files", "run_command", "web_search", "web_fetch", "search_files",
                     "diff_files", "git_status", "git_log", "git_show", "git_add", "git_commit", "git_checkout", "git_stash",
                     "git_push", "git_pull", "browser_open", "browser_screenshot", "browser_get_page_text", "browser_info",
                     "browser_scroll", "browser_wait", "browser_back", "browser_forward", "browser_select", "browser_eval",
                     "browser_console_logs", "browser_resize", "browser_zoom", "browser_click", "browser_type", "undo_edit",
                     "patch", "multiedit", "glob", "todoread", "todowrite", "question", "batch", "plan_submit", "skill", "task"]
        for n in names {
            XCTAssertNotEqual(ToolCallResult.icon(for: n), "wrench", n)
        }
    }
}

// MARK: - Native (OpenAI-compatible) tool plumbing

@MainActor
final class CodeSessionNativeToolsTests: XCTestCase {

    func testHistoryWindowExpandsForCodeSessions() {
        XCTAssertEqual(CodeSessionNativeTools.historyTurnLimit(), CodeSessionNativeTools.defaultHistoryTurns)
        XCTAssertEqual(CodeSessionNativeTools.historyTurnLimit(tools: [["type": "function"]]), CodeSessionNativeTools.codeSessionHistoryTurns)
        XCTAssertEqual(CodeSessionNativeTools.historyTurnLimit(systemPrompt: "x" + LLM.codeSessionToolsBeginMarker),
                       CodeSessionNativeTools.codeSessionHistoryTurns)
    }

    func testOnlyOpenAIStyleProvidersGetNativeTools() {
        XCTAssertTrue(CodeSessionNativeTools.supportsNativeTools(provider: .grok))
        XCTAssertTrue(CodeSessionNativeTools.supportsNativeTools(provider: .openai))
        XCTAssertFalse(CodeSessionNativeTools.supportsNativeTools(provider: .anthropic))
        XCTAssertFalse(CodeSessionNativeTools.supportsNativeTools(provider: .local))
        XCTAssertEqual(CodeSessionNativeTools.supportsNativeTools(provider: .openAICompatible),
                       CustomEndpointSettings.nativeToolsEnabled)
    }

    private func names(_ defs: [[String: Any]]) -> [String] {
        defs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    }

    func testToolDefinitionsAreWellFormedAndUnique() throws {
        let defs = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false)
        let all = names(defs)
        XCTAssertEqual(all.count, Set(all).count, "duplicate tool names")
        for required in ["read_file", "write_file", "edit_file", "patch", "glob", "git_commit", "task", "memory_add"] {
            XCTAssertTrue(all.contains(required), required)
        }
        for def in defs {
            XCTAssertEqual(def["type"] as? String, "function")
            let fn = try XCTUnwrap(def["function"] as? [String: Any])
            let params = try XCTUnwrap(fn["parameters"] as? [String: Any])
            let props = try XCTUnwrap(params["properties"] as? [String: Any])
            let required = params["required"] as? [String] ?? []
            for r in required {
                XCTAssertNotNil(props[r], "\(fn["name"] ?? "?") requires undeclared property \(r)")
            }
            XCTAssertTrue(JSONSerialization.isValidJSONObject(def))
        }
    }

    func testToolDefinitionsFilteredByAllowlist() {
        let defs = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false, allowed: ["read_file", "glob", "nope"])
        XCTAssertEqual(Set(names(defs)), ["read_file", "glob"])
    }

    func testAriJSONConvertsNativeCallsWithToolFirst() {
        let native: [[String: Any]] = [
            ["function": ["name": "edit_file", "arguments": #"{"path":"a\"b.txt","search":"x\ny","replace":"\t"}"#]],
            ["name": "glob", "arguments": ["pattern": "*.md", "deep": true, "n": 3, "f": 1.5, "list": ["a"]]],
            ["function": ["name": ""]],                         // skipped: empty name
            ["function": ["arguments": "{}"]],                 // skipped: no name
        ]
        let lines = CodeSessionNativeTools.ariJSON(fromNativeToolCalls: native).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], #"{"tool":"edit_file","path":"a\"b.txt","replace":"\t","search":"x\ny"}"#)
        XCTAssertTrue(lines[1].hasPrefix(#"{"tool":"glob","#))
        let parsed = ToolCallParser.parse(from: lines.joined(separator: "\n"))
        XCTAssertEqual(parsed.map(\.tool), ["edit_file", "glob"])
        XCTAssertEqual(parsed[0].parameters["path"], "a\"b.txt")
        XCTAssertEqual(parsed[0].parameters["search"], "x\ny")
        XCTAssertEqual(parsed[1].parameters["deep"], "true")
        XCTAssertEqual(parsed[1].parameters["n"], "3")
        XCTAssertEqual(parsed[1].parameters["list"], #"["a"]"#)
    }

    func testStreamingDeltasAccumulateByIndex() {
        var acc: [Int: [String: Any]] = [:]
        CodeSessionNativeTools.mergeStreamingToolCallDeltas(into: &acc, deltas: [
            ["index": 0, "id": "call_a", "type": "function", "function": ["name": "read_", "arguments": "{\"pa"]],
            ["index": 1, "id": "call_b", "function": ["name": "glob", "arguments": ""]],
        ])
        CodeSessionNativeTools.mergeStreamingToolCallDeltas(into: &acc, deltas: [
            ["index": 0, "function": ["name": "file", "arguments": "th\":\"x\"}"]],
            ["index": 1, "id": "", "function": ["arguments": "{\"pattern\":\"*\"}"]],
            ["function": ["name": "git_status", "arguments": "{}"]],  // no index → appended after the max
        ])
        let final = CodeSessionNativeTools.finalizedToolCalls(from: acc)
        XCTAssertEqual(final.count, 3)
        let f0 = final[0]["function"] as? [String: Any]
        XCTAssertEqual(final[0]["id"] as? String, "call_a")
        XCTAssertEqual(final[0]["type"] as? String, "function")
        XCTAssertEqual(f0?["name"] as? String, "read_file")
        XCTAssertEqual(f0?["arguments"] as? String, #"{"path":"x"}"#)
        XCTAssertEqual(final[1]["id"] as? String, "call_b", "an empty id delta must not wipe the id")
        XCTAssertEqual((final[2]["function"] as? [String: Any])?["name"] as? String, "git_status")

        let text = CodeSessionNativeTools.ariJSON(fromNativeToolCalls: final)
        XCTAssertEqual(ToolCallParser.parse(from: text).map(\.tool), ["read_file", "glob", "git_status"])
    }
}
