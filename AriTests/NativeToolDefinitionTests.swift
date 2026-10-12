//
//  NativeToolDefinitionTests.swift
//  AriTests
//
//  The OpenAI/xAI `tools` array the Code Session sends to native-tool providers:
//  every definition is well formed (unique names, required ⊆ properties), the
//  allowlist filter used by sub-agents is exact, and connected MCP tools are
//  appended with an `mcp:` prefix and their schema.
//

import XCTest
@testable import Ari

@MainActor
final class NativeToolDefinitionTests: XCTestCase {

    private func name(_ def: [String: Any]) -> String? {
        (def["function"] as? [String: Any])?["name"] as? String
    }

    func testEveryDefinitionIsWellFormed() throws {
        let defs = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false)
        XCTAssertGreaterThan(defs.count, 20)
        var seen = Set<String>()
        for def in defs {
            XCTAssertEqual(def["type"] as? String, "function")
            let fn = try XCTUnwrap(def["function"] as? [String: Any])
            let n = try XCTUnwrap(fn["name"] as? String)
            XCTAssertTrue(seen.insert(n).inserted, "duplicate tool \(n)")
            XCTAssertFalse((fn["description"] as? String ?? "").isEmpty, "\(n) needs a description")
            let params = try XCTUnwrap(fn["parameters"] as? [String: Any])
            XCTAssertEqual(params["type"] as? String, "object")
            let props = try XCTUnwrap(params["properties"] as? [String: Any])
            for req in params["required"] as? [String] ?? [] {
                XCTAssertNotNil(props[req], "\(n): required '\(req)' has no property")
            }
            XCTAssertTrue(JSONSerialization.isValidJSONObject(def), "\(n) must serialise into a request body")
        }
        for core in ["read_file", "write_file", "edit_file", "list_files", "search_files", "web_search", "web_fetch",
                     "git_status", "git_diff", "git_commit", "git_push"] {
            XCTAssertTrue(seen.contains(core), "missing \(core)")
        }
    }

    func testAllowlistFilterKeepsExactlyTheNamedTools() {
        let allowed = SubAgentToolPolicy.researchTools
        let filtered = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false, allowed: allowed)
        let names = Set(filtered.compactMap(name))
        XCTAssertFalse(names.isEmpty)
        XCTAssertTrue(names.isSubset(of: allowed))
        XCTAssertTrue(names.contains("read_file") && names.contains("git_log"))
        XCTAssertFalse(names.contains("write_file") || names.contains("git_push"))
        XCTAssertTrue(CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false, allowed: []).isEmpty)
    }

    func testMCPToolsAreAppendedWithTheirSchema() throws {
        let mgr = MCPManager.shared
        let saved = mgr.allTools
        defer { mgr.allTools = saved }
        let schema = MCPToolInputSchema(type: "object",
                                        properties: ["q": MCPPropertySchema(type: "string", description: "query", enumValues: nil),
                                                     "n": MCPPropertySchema(type: nil, description: nil, enumValues: nil)],
                                        required: ["q"])
        let tool = MCPTool(name: "search", description: nil, inputSchema: schema)
        mgr.allTools = [MCPDiscoveredTool(serverID: UUID(), serverName: "Docs", tool: tool)]

        let without = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: false)
        let with = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: true)
        XCTAssertEqual(with.count, without.count + 1)
        let mcp = try XCTUnwrap(with.last)
        XCTAssertEqual(name(mcp), "mcp:search")
        let fn = try XCTUnwrap(mcp["function"] as? [String: Any])
        XCTAssertEqual(fn["description"] as? String, "MCP tool from Docs (MCP: Docs)")
        let params = try XCTUnwrap(fn["parameters"] as? [String: Any])
        XCTAssertEqual(params["required"] as? [String], ["q"])
        let props = try XCTUnwrap(params["properties"] as? [String: [String: String]])
        XCTAssertEqual(props["q"]?["type"], "string")
        XCTAssertEqual(props["q"]?["description"], "query")
        XCTAssertEqual(props["n"]?["type"], "string", "untyped properties default to string")

        let kept = CodeSessionNativeTools.openAICompatibleToolDefinitions(includeMCP: true, allowed: ["mcp:search"])
        XCTAssertEqual(kept.compactMap(name), ["mcp:search"])
    }
}
