//
//  ToolCallParserBareJSONTests.swift
//  AriTests
//
//  Flexible + self-healing tool parse regressions.
//

import XCTest
@testable import Ari

final class ToolCallParserBareJSONTests: XCTestCase {

    func testParsesToolLastBareJSON() {
        let text = """
        I'll inspect the workspace.
        {"todos":[{"text":"Find SuperGrok OAuth","done":false}],"tool":"todowrite"}
        {"pattern":"**/*.{swift,md}","tool":"glob"}
        {"file_pattern":"*.swift","pattern":"oauth|OAuth","tool":"search_files"}
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 3, "Expected 3 tool-last bare JSON calls, got \(calls.map(\.tool))")
        XCTAssertEqual(calls[0].tool, "todowrite")
        XCTAssertEqual(calls[1].tool, "glob")
        XCTAssertEqual(calls[2].tool, "search_files")
        XCTAssertEqual(calls[2].parameters["pattern"], "oauth|OAuth")
    }

    func testParsesToolFirstBareJSON() {
        let text = #"{"tool":"read_file","path":"Ari/GrokAuthService.swift"}"#
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tool, "read_file")
        XCTAssertEqual(calls[0].parameters["path"], "Ari/GrokAuthService.swift")
    }

    func testNativeMergeJSONIsToolFirstAndParseable() {
        let native: [[String: Any]] = [
            [
                "id": "call-1",
                "type": "function",
                "function": [
                    "name": "list_files",
                    "arguments": #"{"path":".","recursive":"false"}"#
                ]
            ]
        ]
        let merged = CodeSessionNativeTools.ariJSON(fromNativeToolCalls: native)
        XCTAssertTrue(merged.hasPrefix("{\"tool\":"), "ariJSON should emit tool-first JSON, got: \(merged)")
        let calls = ToolCallParser.parse(from: "Calling tools…\n\(merged)")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tool, "list_files")
        XCTAssertEqual(calls[0].parameters["path"], ".")
    }

    func testScreenshotStyleMixedProseAndTools() {
        let text = #"I'll inspect the SuperGrok/OAuth and Mac import flow in the workspace so we can answer from the actual code. {"todos":[{"text": "Find SuperGrok OAuth/login and token refresh code", "done": false}, {"text": "Find Mac-only import / Grok build login feature", "done": false}, {"text": "Assess whether OAuth is official 3rd-party and why import exists", "done": false}],"tool":"todowrite"} {"pattern":"**/*.{swift,ts,tsx,js,md,json}","tool":"glob"} {"file_pattern":".{swift,ts,tsx,js,md,json}","pattern":"supergrok|SuperGrok|oauth|OAuth|token.?refresh|grok.?build","tool":"search_files"}"#
        let calls = ToolCallParser.parse(from: text)
        XCTAssertGreaterThanOrEqual(calls.count, 2, "Screenshot-style tool-last JSON must parse; got \(calls.map(\.tool))")
        XCTAssertTrue(calls.contains { $0.tool == "todowrite" })
        XCTAssertTrue(calls.contains { $0.tool == "search_files" || $0.tool == "glob" })
    }

    func testHealsTrailingCommasAndSmartQuotes() {
        let text = """
        {“tool”: “read_file”, “path”: “foo.swift”,}
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1, "Healed smart quotes + trailing comma; got \(calls.map(\.tool))")
        XCTAssertEqual(calls.first?.tool, "read_file")
        XCTAssertEqual(calls.first?.parameters["path"], "foo.swift")
    }

    func testOpenAINameArgumentsFormat() {
        let text = #"{"name":"search_files","arguments":{"pattern":"oauth","path":"."}}"#
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tool, "search_files")
        XCTAssertEqual(calls[0].parameters["pattern"], "oauth")
    }

    func testNestedFunctionObject() {
        let text = #"{"function":{"name":"list_files","arguments":{"path":"Ari"}}}"#
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tool, "list_files")
        XCTAssertEqual(calls[0].parameters["path"], "Ari")
    }

    func testUnionsStrategiesWithoutDroppingBareJSON() {
        // Fenced block + bare tool-last in same message
        let text = """
        Here's a plan:
        ```tool
        {"tool": "todoread"}
        ```
        And then: {"path":".","tool":"list_files"}
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertTrue(calls.contains { $0.tool == "todoread" })
        XCTAssertTrue(calls.contains { $0.tool == "list_files" },
                      "Union of strategies must keep bare tool-last; got \(calls.map(\.tool))")
    }

    func testDedupesIdenticalCalls() {
        let text = """
        {"tool":"git_status"}
        {"tool":"git_status"}
        """
        let calls = ToolCallParser.parse(from: text)
        XCTAssertEqual(calls.count, 1)
    }

    func testStripToolLastBareJSON() {
        let text = #"Looking at code. {"path":"x.swift","tool":"read_file"} Done."#
        let stripped = ToolCallParser.stripToolCalls(from: text)
        XCTAssertFalse(stripped.contains("read_file"))
        XCTAssertTrue(stripped.contains("Looking at code"))
    }

    func testHealJSONCandidateIsPublicHelper() {
        let healed = ToolCallParser.healJSONCandidate("{“tool”: “glob”, “pattern”: “**/*\",}")
        XCTAssertTrue(healed.contains("\"tool\""))
        XCTAssertFalse(healed.contains(",}"))
    }
}
