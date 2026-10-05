//
//  MCPClientTests.swift
//  AriTests
//
//  MCP over Streamable HTTP against a scripted in-process server
//  (StubURLProtocol): the initialize handshake, session-id echo, tool and
//  resource discovery, tool results, JSON-RPC and HTTP error mapping, and the
//  header-injection guards. No network.
//

import XCTest
@testable import Ari

final class MCPClientTests: XCTestCase {

    private let endpoint = URL(string: "https://mcp.example.test/mcp")!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func client(_ config: MCPServerConfig? = nil) -> MCPClient {
        MCPClient(config: config ?? MCPServerConfig(name: "Test", endpoint: endpoint, authToken: "tok"),
                  urlSessionConfiguration: StubURLProtocol.configuration())
    }

    private func rpc(_ id: Any, result: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    /// A tiny MCP server: answers by method name.
    private func serve(session: String = "sess-1", tools: [[String: Any]] = [], resources: [[String: Any]]? = nil) {
        StubURLProtocol.handler = { [unowned self] _, body in
            let msg = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let id = msg["id"] ?? NSNull()
            switch msg["method"] as? String {
            case "initialize":
                var caps: [String: Any] = ["tools": [:]]
                if resources != nil { caps["resources"] = [:] }
                return (200, ["Mcp-Session-Id": session],
                        self.rpc(id, result: ["serverInfo": ["name": "stub", "version": "9.9"], "capabilities": caps]))
            case "notifications/initialized":
                return (202, [:], Data())
            case "tools/list":
                return (200, [:], self.rpc(id, result: ["tools": tools]))
            case "resources/list":
                return (200, [:], self.rpc(id, result: ["resources": resources ?? []]))
            case "tools/call":
                return (200, [:], self.rpc(id, result: [
                    "isError": false,
                    "content": [["type": "text", "text": "42"],
                                ["type": "image", "data": "AAAA", "mimeType": "image/png"],
                                ["type": "resource", "resource": ["uri": "file:///a", "text": "body"]]],
                ]))
            default:
                return (200, [:], try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]))
            }
        }
    }

    func testInitializeHandshakeDiscoversToolsAndEchoesTheSession() async throws {
        serve(tools: [["name": "search", "description": "Find things",
                       "inputSchema": ["type": "object", "required": ["q"],
                                       "properties": ["q": ["type": "string", "description": "query"],
                                                      "mode": ["type": "string", "enum": ["fast", "deep"]]]]],
                      ["description": "nameless tools are skipped"]],
              resources: [["uri": "res://1", "name": "One", "mimeType": "text/plain"]])
        let c = client()
        try await c.connect()

        let calls = StubURLProtocol.recorded
        XCTAssertEqual(calls.map { $0.json?["method"] as? String }, ["initialize", "notifications/initialized", "tools/list", "resources/list"])
        let initialize = try XCTUnwrap(calls.first?.json)
        XCTAssertEqual(initialize["jsonrpc"] as? String, "2.0")
        XCTAssertNotNil(initialize["id"])
        XCTAssertEqual((initialize["params"] as? [String: Any])?["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNil(calls[1].json?["id"], "a notification carries no id")
        XCTAssertNil(calls[0].request.value(forHTTPHeaderField: "Mcp-Session-Id"))
        for later in calls.dropFirst() {
            XCTAssertEqual(later.request.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1", "session id must be echoed")
        }
        for call in calls {
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-03-26")
        }
        let ids = calls.compactMap { $0.json?["id"] as? Int }
        XCTAssertEqual(ids, ids.sorted())
        XCTAssertEqual(Set(ids).count, ids.count, "request ids must be unique")

        await MainActor.run {
            XCTAssertEqual(c.state, .connected)
            XCTAssertEqual(c.serverInfo?.name, "stub")
            XCTAssertEqual(c.tools.map(\.name), ["search"])
            XCTAssertEqual(c.tools.first?.inputSchema?.required, ["q"])
            XCTAssertEqual(c.tools.first?.inputSchema?.properties?["mode"]?.enumValues, ["fast", "deep"])
            XCTAssertEqual(c.resources.map(\.uri), ["res://1"])
        }
    }

    func testToolCallParsesEveryContentKind() async throws {
        serve()
        let c = client()
        let result = try await c.callTool(name: "calc", arguments: ["x": 6, "y": 7])
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.content.count, 3)
        XCTAssertEqual(result.content[0].textValue, "42")
        if case .image(let data, let mime) = result.content[1] {
            XCTAssertEqual(data, "AAAA"); XCTAssertEqual(mime, "image/png")
        } else { XCTFail("second item should be an image") }
        XCTAssertEqual(result.content[2].textValue, "body")

        let sent = try XCTUnwrap(StubURLProtocol.recorded.last?.json?["params"] as? [String: Any])
        XCTAssertEqual(sent["name"] as? String, "calc")
        XCTAssertEqual((sent["arguments"] as? [String: Any])?["y"] as? Int, 7)
    }

    func testJSONRPCErrorObjectBecomesRPCError() async {
        serve()
        do {
            _ = try await client().readResource(uri: "nope")   // unknown method in the stub
            XCTFail("expected an error")
        } catch MCPError.rpcError(let code, let message) {
            XCTAssertEqual(code, -32601)
            XCTAssertEqual(message, "Method not found")
        } catch { XCTFail("wrong error \(error)") }
    }

    func testHTTPStatusesMapToTypedErrors() async {
        let cases: [(Int, (MCPError) -> Bool)] = [
            (401, { if case .authenticationRequired = $0 { return true }; return false }),
            (403, { if case .accessForbidden = $0 { return true }; return false }),
            (404, { if case .notFound = $0 { return true }; return false }),
            (429, { if case .rateLimited = $0 { return true }; return false }),
            (503, { if case .serverError(503) = $0 { return true }; return false }),
            (418, { if case .httpError(418) = $0 { return true }; return false }),
        ]
        for (status, matches) in cases {
            StubURLProtocol.handler = { _, _ in (status, [:], Data()) }
            do {
                try await client().fetchTools()
                XCTFail("\(status) should throw")
            } catch let error as MCPError {
                XCTAssertTrue(matches(error), "\(status) mapped to \(error)")
            } catch { XCTFail("\(status): \(error)") }
        }
    }

    func testA404AfterASessionMeansTheSessionExpired() async throws {
        serve()
        let c = client()
        try await c.connect()
        StubURLProtocol.handler = { _, _ in (404, [:], Data()) }
        do {
            try await c.fetchTools()
            XCTFail("expected sessionExpired")
        } catch MCPError.sessionExpired {
        } catch { XCTFail("wrong error \(error)") }
    }

    func testFailedConnectSetsErrorState() async {
        StubURLProtocol.handler = { _, _ in (500, [:], Data()) }
        let c = client()
        do { try await c.connect(); XCTFail("expected failure") } catch {}
        await MainActor.run {
            if case .error = c.state {} else { XCTFail("state should be .error, is \(c.state)") }
        }
    }

    func testNonHTTPSchemesAreRefusedWithoutARequest() async {
        StubURLProtocol.handler = { _, _ in (200, [:], Data()) }
        let c = client(MCPServerConfig(name: "evil", endpoint: URL(string: "file:///etc/passwd")!))
        do { try await c.fetchTools(); XCTFail("file:// must be refused") } catch {}
        XCTAssertTrue(StubURLProtocol.recorded.isEmpty)
    }

    func testCustomHeadersCannotSmuggleAuthOrInjectCRLF() async throws {
        serve()
        let c = client(MCPServerConfig(name: "h", endpoint: endpoint, authToken: "real",
                                       customHeaders: ["X-Team": "ari", "Authorization": "Bearer stolen",
                                                       "Host": "evil.example", "X-Bad": "a\r\nInjected: 1"]))
        try await c.fetchTools()
        let req = try XCTUnwrap(StubURLProtocol.recorded.first?.request)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Team"), "ari")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer real")
        XCTAssertNil(req.value(forHTTPHeaderField: "X-Bad"))
        XCTAssertNil(req.value(forHTTPHeaderField: "Injected"))
        XCTAssertNotEqual(req.value(forHTTPHeaderField: "Host"), "evil.example")
    }

    func testSessionIDWithCRLFIsNotAdopted() async throws {
        serve(session: "abc\r\nX-Evil: 1")
        let c = client()
        try await c.connect()
        let second = StubURLProtocol.recorded.dropFirst().first?.request
        XCTAssertNotEqual(second?.value(forHTTPHeaderField: "Mcp-Session-Id"), "abc\r\nX-Evil: 1")
    }

    func testStdioIsRefusedOffTheMac() async throws {
        #if os(macOS)
        throw XCTSkip("stdio is supported on macOS")
        #else
        let c = client(MCPServerConfig.xcodePreset())
        do { try await c.fetchTools(); XCTFail("stdio must be unavailable on iOS") }
        catch MCPError.stdioUnavailable {}
        #endif
    }

    func testServerConfigDecodesLegacyRecordsAsHTTP() throws {
        let legacy = #"{"name":"Old","endpoint":"https://old.example/mcp"}"#
        let config = try JSONDecoder().decode(MCPServerConfig.self, from: Data(legacy.utf8))
        XCTAssertEqual(config.transport, .streamableHTTP)
        XCTAssertTrue(config.isEnabled)
        XCTAssertEqual(config.connectionSummary, "old.example")

        let xcode = MCPServerConfig.xcodePreset()
        XCTAssertEqual(xcode.transport, .stdio)
        XCTAssertEqual(xcode.connectionSummary, "/usr/bin/xcrun mcpbridge")
        let back = try JSONDecoder().decode(MCPServerConfig.self, from: JSONEncoder().encode(xcode))
        XCTAssertEqual(back.arguments, ["mcpbridge"])
        XCTAssertEqual(back.id, xcode.id)
    }
}
