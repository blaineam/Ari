//
//  LocalInferenceServerTests.swift
//  AriTests
//
//  The OpenAI-compatible local API: who may connect, bearer-token auth on
//  every route, the request guards, and the strict tool-call protocol.
//  Server tests start a private instance on an ephemeral loopback port and
//  talk raw HTTP over NWConnection (no ATS, no network). The token lives in
//  the XCTest stand-in, never in the real keychain.
//

import XCTest
import Network
@testable import Ari

// MARK: - Peer gate (pure)

final class LocalInferencePeerGateTests: XCTestCase {

    private func v4(_ s: String) -> NWEndpoint { .hostPort(host: .ipv4(IPv4Address(s)!), port: 1234) }
    private func v6(_ s: String) -> NWEndpoint { .hostPort(host: .ipv6(IPv6Address(s)!), port: 1234) }

    func testLoopbackAlwaysAllowed() {
        for allow in [false, true] {
            XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v4("127.0.0.1"), allowTailnet: allow))
            XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v4("127.8.9.10"), allowTailnet: allow))
            XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v6("::1"), allowTailnet: allow))
            XCTAssertTrue(LocalInferenceServer.isPermittedPeer(.hostPort(host: .name("localhost", nil), port: 1), allowTailnet: allow))
        }
    }

    func testLANAndPublicAddressesAlwaysRefused() {
        for addr in ["192.168.1.20", "10.0.0.5", "172.16.3.4", "8.8.8.8", "0.0.0.0", "169.254.1.1"] {
            XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4(addr), allowTailnet: false), addr)
            XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4(addr), allowTailnet: true), addr)
        }
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v6("fe80::1"), allowTailnet: true))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v6("2001:db8::1"), allowTailnet: true))
    }

    func testTailnetCGNATRangeOnlyWhenOptedIn() {
        // 100.64.0.0/10 = 100.64.0.0 … 100.127.255.255
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4("100.64.0.1"), allowTailnet: false))
        XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v4("100.64.0.1"), allowTailnet: true))
        XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v4("100.127.255.254"), allowTailnet: true))
        // The /10 edges: ordinary public space on either side.
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4("100.63.255.255"), allowTailnet: true))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4("100.128.0.0"), allowTailnet: true))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v4("101.64.0.1"), allowTailnet: true))
    }

    func testTailnetIPv6AndMagicDNS() {
        XCTAssertTrue(LocalInferenceServer.isPermittedPeer(v6("fd7a:115c:a1e0::1"), allowTailnet: true))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v6("fd7a:115c:a1e0::1"), allowTailnet: false))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(v6("fd7a:115c:a1e1::1"), allowTailnet: true))
        let magic = NWEndpoint.hostPort(host: .name("studio.tail1234.ts.net", nil), port: 1)
        XCTAssertTrue(LocalInferenceServer.isPermittedPeer(magic, allowTailnet: true))
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(magic, allowTailnet: false))
        let lookalike = NWEndpoint.hostPort(host: .name("evil-ts.net.example.com", nil), port: 1)
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(lookalike, allowTailnet: true))
    }

    func testNonHostPortEndpointsRefused() {
        XCTAssertFalse(LocalInferenceServer.isPermittedPeer(.unix(path: "/tmp/x"), allowTailnet: true))
    }

    func testRedactSecretsScrubsCredentialShapes() {
        let token = "ari-" + String(repeating: "ab", count: 32)
        let text = "upstream said: key sk-ABCDEFGHIJKLMNOPQRSTUV, xai-ABCDEFGHIJKLMNOPQRSTUV, AKIAABCDEFGHIJKLMNOP, Authorization: Bearer abcdefghijklmnopqrstuvwxyz, own \(token)"  // nosemgrep: detected-aws-access-key-id-value (made up)
        let out = LocalInferenceServer.redactSecrets(text)
        for secret in ["sk-ABCDEFGHIJKLMNOPQRSTUV", "xai-ABCDEFGHIJKLMNOPQRSTUV", "AKIAABCDEFGHIJKLMNOP",  // nosemgrep: detected-aws-access-key-id-value (made up)
                       "abcdefghijklmnopqrstuvwxyz", token] {
            XCTAssertFalse(out.contains(secret), "leaked \(secret)")
        }
        XCTAssertTrue(out.contains("upstream said"), "ordinary text survives")
        XCTAssertEqual(LocalInferenceServer.redactSecrets("model overloaded, retry"), "model overloaded, retry")
    }
}

// MARK: - Message folding & strict tool protocol (pure)

@MainActor
final class LocalAPIToolProtocolTests: XCTestCase {

    private let readTool = LocalAPIToolDefinition(
        name: "read_file", description: "Read a file",
        parametersSchema: ["type": "object",
                           "properties": ["path": ["type": "string", "description": "file path"],
                                          "limit": ["type": "integer"]],
                           "required": ["path"]])

    func testFoldMessagesPrependsSystemAndMergesConsecutiveTurns() {
        let folded = LocalInferenceServer.foldMessages([
            ["role": "system", "content": "Be terse."],
            ["role": "user", "content": "first"],
            ["role": "user", "content": [["type": "text", "text": "second"]]],
            ["role": "assistant", "content": "ok"],
            ["role": "tool", "name": "read_file", "content": "file body"],
            ["role": "user", "content": "now answer"],
        ], tools: [])

        XCTAssertEqual(folded.history.count, 2, "user(merged) + assistant; final user turn becomes the prompt")
        XCTAssertEqual(folded.history[0].role, .user)
        XCTAssertTrue(folded.history[0].content.hasPrefix("Be terse."), "system text rides on the first user turn")
        XCTAssertTrue(folded.history[0].content.contains("first\n\nsecond"), "consecutive user turns merge")
        XCTAssertEqual(folded.history[1].role, .bot)
        XCTAssertTrue(folded.prompt.contains("<result tool=\"read_file\">"), "tool output becomes a user turn")
        XCTAssertTrue(folded.prompt.hasSuffix("now answer"))
    }

    func testFoldMessagesEndingOnAssistantAsksToContinue() {
        let folded = LocalInferenceServer.foldMessages([
            ["role": "user", "content": "hi"], ["role": "assistant", "content": "hello"],
        ], tools: [])
        XCTAssertEqual(folded.prompt, "Continue.")
        XCTAssertEqual(folded.history.map(\.role), [.user, .bot])
    }

    func testFoldMessagesWithToolsButNoUserTurnStillCarriesInstructions() {
        let folded = LocalInferenceServer.foldMessages([["role": "system", "content": "sys"]], tools: [readTool])
        XCTAssertTrue(folded.prompt.contains("### read_file"))
        XCTAssertTrue(folded.prompt.hasPrefix("sys"))
    }

    func testRenderToolInstructionsListsParamsAndExample() {
        let text = LocalAPIToolProtocol.renderToolInstructions([readTool])
        XCTAssertTrue(text.contains("- `path` (string, required) — file path"))
        XCTAssertTrue(text.contains("- `limit` (integer, optional)"))
        XCTAssertTrue(text.contains("{\"tool\": \"read_file\", \"path\": \"...\"}"))
        XCTAssertEqual(LocalAPIToolProtocol.renderToolInstructions([]), "")
    }

    func testParsesFencedXMLAndBareCallsStrictly() {
        let text = """
        Let me look.
        ```tool
        {"tool": "read_file", "path": "a.swift"}
        ```
        <invoke name="read_file"><parameter name="path">b.swift</parameter></invoke>
        Also {"name": "read_file", "arguments": {"path": "c.swift"}} and done.
        """
        let (calls, stripped) = LocalAPIToolProtocol.parseToolCalls(from: text, allowedNames: ["read_file"])
        XCTAssertEqual(calls.map(\.name), ["read_file", "read_file", "read_file"])
        XCTAssertEqual(calls.map(\.argumentsJSON), ["{\"path\":\"a.swift\"}", "{\"path\":\"b.swift\"}", "{\"path\":\"c.swift\"}"])
        XCTAssertEqual(calls.map(\.id), ["call_1", "call_2", "call_3"])
        XCTAssertFalse(stripped.contains("read_file"), "tool blocks are stripped from the prose")
        XCTAssertTrue(stripped.hasPrefix("Let me look."))
    }

    func testUnknownToolNamesAreNeverFuzzyCorrected() {
        let (calls, stripped) = LocalAPIToolProtocol.parseToolCalls(
            from: "{\"tool\": \"read_files\", \"path\": \"x\"}", allowedNames: ["read_file"])
        XCTAssertTrue(calls.isEmpty, "a near-miss name must be reported unparsed, not rewritten")
        XCTAssertTrue(stripped.contains("read_files"))
    }

    func testStringifiedArgumentsAndNestedBracesParse() {
        let text = #"{"name": "read_file", "arguments": "{\"path\": \"x}y.swift\", \"opts\": {\"a\": 1}}"}"#
        let (calls, _) = LocalAPIToolProtocol.parseToolCalls(from: text, allowedNames: ["read_file"])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.argumentsJSON, #"{"opts":{"a":1},"path":"x}y.swift"}"#)
    }

    func testMalformedJSONIsIgnored() {
        let (calls, _) = LocalAPIToolProtocol.parseToolCalls(from: "```tool\n{\"tool\": \"read_file\", path: }\n```",
                                                             allowedNames: ["read_file"])
        XCTAssertTrue(calls.isEmpty)
    }

    func testRenderToolResults() {
        let out = LocalAPIToolProtocol.renderToolResults([(name: "ls", content: "a\nb")])
        XCTAssertTrue(out.contains("<result tool=\"ls\">\na\nb\n</result>"))
        XCTAssertEqual(LocalAPIToolProtocol.renderToolResults([]), "")
    }
}

// MARK: - Live server over loopback

@MainActor
final class LocalInferenceServerHTTPTests: XCTestCase {

    private var server: LocalInferenceServer!
    private var port: UInt16 = 0
    private var token: String!
    private var savedToken: String?

    override func setUp() async throws {
        try await super.setUp()
        savedToken = LocalAPITokenStore.read()
        server = LocalInferenceServer()
        token = server.regenerateToken()
        try server.start(port: 0)
        let deadline = Date().addingTimeInterval(10)
        while server.boundPort == 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        port = server.boundPort
        XCTAssertNotEqual(port, 0, "server never became ready: \(server.lastError ?? "no error")")
    }

    override func tearDown() async throws {
        server.stop()
        if let savedToken { LocalAPITokenStore.write(savedToken) } else { LocalAPITokenStore.delete() }
        try await super.tearDown()
    }

    private struct Response {
        var status: Int
        var headers: [String: String]
        var body: Data
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
    }

    /// Send raw request bytes and read until the server closes the connection.
    private func send(_ raw: String) async throws -> Response {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "LocalInferenceServerHTTPTests")
        let data: Data = try await withCheckedThrowingContinuation { cont in
            var acc = Data()
            var finished = false
            func finish(_ result: Result<Data, Error>) {
                guard !finished else { return }
                finished = true
                conn.cancel()
                cont.resume(with: result)
            }
            func read() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, done, error in
                    if let chunk { acc.append(chunk) }
                    if let error { return acc.isEmpty ? finish(.failure(error)) : finish(.success(acc)) }
                    if done { return finish(.success(acc)) }
                    read()
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(raw.utf8), completion: .contentProcessed { _ in read() })
                case .failed(let e): finish(.failure(e))
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 15) { finish(acc.isEmpty ? .failure(URLError(.timedOut)) : .success(acc)) }
        }
        let sep = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8)), "no HTTP header terminator")
        let head = String(decoding: data[..<sep.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let status = Int(head.first?.split(separator: " ").dropFirst().first ?? "") ?? -1
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        return Response(status: status, headers: headers, body: data[sep.upperBound...])
    }

    private func get(_ path: String, auth: String? = nil, extra: String = "") async throws -> Response {
        var req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        if let auth { req += "Authorization: \(auth)\r\n" }
        return try await send(req + extra + "\r\n")
    }

    private func post(_ path: String, body: String, contentType: String = "application/json") async throws -> Response {
        let req = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token!)\r\n"
            + "Content-Type: \(contentType)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        return try await send(req)
    }

    func testTokenIsPersistedAndWellFormed() {
        XCTAssertEqual(server.currentToken, token)
        XCTAssertTrue(token.hasPrefix("ari-"))
        XCTAssertEqual(token.count, 4 + 64)
        XCTAssertEqual(server.ensureToken(), token, "ensureToken keeps an existing token")
    }

    func testMissingTokenIsRejectedWith401AndChallenge() async throws {
        let r = try await get("/v1/health")
        XCTAssertEqual(r.status, 401)
        XCTAssertEqual(r.headers["www-authenticate"], "Bearer")
        XCTAssertEqual((r.json?["error"] as? [String: Any])?["type"] as? String, "authentication_error")
        XCTAssertGreaterThanOrEqual(server.rejectedRequestCount, 1)
    }

    func testWrongTokenAndWrongSchemeAreRejected() async throws {
        let wrong = try await get("/v1/models", auth: "Bearer ari-" + String(repeating: "0", count: 64))
        XCTAssertEqual(wrong.status, 401)
        let basic = try await get("/v1/models", auth: "Basic \(token!)")
        XCTAssertEqual(basic.status, 401, "only the Bearer scheme is accepted")
        let prefix = try await get("/v1/models", auth: "Bearer \(token.dropLast())")
        XCTAssertEqual(prefix.status, 401, "a token prefix is not the token")
    }

    func testRegeneratedTokenLocksOutTheOldOne() async throws {
        let old = token!
        token = server.regenerateToken()
        let r = try await get("/v1/health", auth: "Bearer \(old)")
        XCTAssertEqual(r.status, 401)
        let ok = try await get("/v1/health", auth: "bearer \(token!)")
        XCTAssertEqual(ok.status, 200, "scheme is case-insensitive")
    }

    func testHealthAndModelsWithValidToken() async throws {
        let health = try await get("/v1/health", auth: "Bearer \(token!)")
        XCTAssertEqual(health.status, 200)
        XCTAssertEqual(health.json?["status"] as? String, "ok")
        XCTAssertEqual(health.headers["cache-control"], "no-store")
        XCTAssertNil(health.headers["access-control-allow-origin"], "never emits CORS headers")
        XCTAssertNotNil(server.lastRequestAt)

        let models = try await get("/v1/models", auth: "Bearer \(token!)")
        XCTAssertEqual(models.status, 200)
        XCTAssertEqual(models.json?["object"] as? String, "list")
        let data = try XCTUnwrap(models.json?["data"] as? [[String: Any]])
        for m in data {
            XCTAssertEqual(m["object"] as? String, "model")
            XCTAssertTrue((m["id"] as? String)?.contains("::") == true, "ids are <Provider>::<model>")
        }

        let tags = try await get("/api/tags", auth: "Bearer \(token!)")
        XCTAssertEqual(tags.status, 200)
        XCTAssertEqual((tags.json?["models"] as? [Any])?.count, data.count, "Ollama list mirrors the OpenAI list")
    }

    func testCrossOriginRequestsAreRefusedEvenWithAToken() async throws {
        let r = try await get("/v1/health", auth: "Bearer \(token!)", extra: "Origin: https://evil.example\r\n")
        XCTAssertEqual(r.status, 403)
    }

    func testUnknownRouteIs404() async throws {
        let r = try await get("/v1/nope", auth: "Bearer \(token!)")
        XCTAssertEqual(r.status, 404)
        XCTAssertEqual((r.json?["error"] as? [String: Any])?["code"] as? String, "unknown_endpoint")
    }

    func testChatCompletionsRequiresJSONContentType() async throws {
        let r = try await post("/v1/chat/completions", body: "messages=hi", contentType: "application/x-www-form-urlencoded")
        XCTAssertEqual(r.status, 415, "a browser form POST must not reach the model")
    }

    func testChatCompletionsValidatesBody() async throws {
        let notObject = try await post("/v1/chat/completions", body: "[1,2,3]")
        XCTAssertEqual(notObject.status, 400)
        let noMessages = try await post("/v1/chat/completions", body: #"{"model":"x","messages":[]}"#)
        XCTAssertEqual(noMessages.status, 400)
        XCTAssertEqual((noMessages.json?["error"] as? [String: Any])?["code"] as? String, "missing_messages")
    }

    /// `Content-Length: -1` made the body range invalid and trapped, before any
    /// authentication: one unauthenticated request from a local or tailnet peer
    /// crashed the app.
    func testNegativeContentLengthIsRefusedNotCrashed() async throws {
        let req = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\n"
            + "Content-Type: application/json\r\nContent-Length: -5\r\n\r\n{}"
        let r = try await send(req)
        XCTAssertEqual(r.status, 400)
    }

    func testOversizedBodyIsRefusedBeforeReading() async throws {
        let req = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token!)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(LocalInferenceServer.maxBodyBytes + 1)\r\n\r\n{"
        let r = try await send(req)
        XCTAssertEqual(r.status, 413)
    }
}
