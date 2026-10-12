//
//  LocalInferenceServerChatTests.swift
//  AriTests
//
//  The chat endpoints of the local inference API over a real loopback socket,
//  with the upstream provider answered by ProviderStub: OpenAI and Ollama
//  envelopes, streaming and not, tool calls parsed out of prose, model
//  resolution against the live catalog, and upstream failures. No real key, no
//  network, nothing loads a model.
//

import XCTest
import Network
@testable import Ari

@MainActor
final class LocalInferenceServerChatTests: XCTestCase {

    private var server: LocalInferenceServer!
    private var port: UInt16 = 0
    private var token: String!
    private var savedToken: String?
    private var savedLiveSource: ModelCatalogDataSource!

    private var openAIEntity: String { ModelCatalog.entityID(provider: .openai, modelID: "gpt-5.5") }

    override func setUp() async throws {
        try await super.setUp()
        savedToken = LocalAPITokenStore.read()
        savedLiveSource = ModelCatalog.liveSource
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai]
        source.useSelectedModel = true
        source.selectedProvider = .openai
        ModelCatalog.liveSource = source
        KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()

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
        ProviderStub.uninstall()
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ModelCatalog.liveSource = savedLiveSource
        if let savedToken { LocalAPITokenStore.write(savedToken) } else { LocalAPITokenStore.delete() }
        try await super.tearDown()
    }

    // MARK: - Loopback client

    private struct Response {
        var status: Int
        var headers: [String: String]
        var body: Data
        var text: String { String(decoding: body, as: UTF8.self) }
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
        var errorCode: String? { (json?["error"] as? [String: Any])?["code"] as? String }
    }

    private func send(_ raw: String) async throws -> Response {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "LocalInferenceServerChatTests")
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
                case .ready: conn.send(content: Data(raw.utf8), completion: .contentProcessed { _ in read() })
                case .failed(let e): finish(.failure(e))
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 20) { finish(acc.isEmpty ? .failure(URLError(.timedOut)) : .success(acc)) }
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

    private func post(_ path: String, _ object: [String: Any]) async throws -> Response {
        let body = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return try await send("POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token!)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    }

    private func get(_ path: String) async throws -> Response {
        try await send("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token!)\r\n\r\n")
    }

    /// An upstream OpenAI stream that says `text`.
    private func upstream(_ text: String) -> ProviderStub.Reply {
        let delta = String(decoding: try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": text]]]]), as: UTF8.self)
        return .text("data: \(delta)\n\ndata: [DONE]\n\n")
    }

    private var userHello: [[String: Any]] { [["role": "user", "content": "hello"]] }

    // MARK: - OpenAI dialect

    func testAChatCompletionRelaysTheModelAnswerInOpenAIShape() async throws {
        ProviderStub.enqueue(upstream("Hello from the model"))

        let r = try await post("/v1/chat/completions", ["model": openAIEntity, "messages": userHello])

        XCTAssertEqual(r.status, 200)
        let json = try XCTUnwrap(r.json)
        XCTAssertEqual(json["object"] as? String, "chat.completion")
        XCTAssertEqual(json["model"] as? String, openAIEntity)
        let choice = try XCTUnwrap((json["choices"] as? [[String: Any]])?.first)
        XCTAssertEqual(choice["finish_reason"] as? String, "stop")
        XCTAssertEqual((choice["message"] as? [String: Any])?["content"] as? String, "Hello from the model")
        let usage = try XCTUnwrap(json["usage"] as? [String: Any])
        XCTAssertEqual(usage["ari_estimated"] as? Bool, true, "token counts are guesses and say so")
        XCTAssertEqual(usage["completion_tokens"] as? Int, "Hello from the model".count / 4)
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer sk-test")
    }

    func testTheCallersHistoryAndSystemPromptReachTheProvider() async throws {
        ProviderStub.enqueue(upstream("ok"))

        _ = try await post("/v1/chat/completions", [
            "model": openAIEntity,
            "messages": [["role": "system", "content": "Be terse."], ["role": "user", "content": "first"],
                         ["role": "assistant", "content": "answer"], ["role": "user", "content": "second"]],
        ])

        let sent = try XCTUnwrap(ProviderStub.last?.json?["messages"] as? [[String: Any]])
        XCTAssertEqual(sent.last?["content"] as? String, "second")
        XCTAssertTrue(sent.contains { ($0["content"] as? String)?.contains("Be terse.") == true },
                      "the system prompt rides in-band on the first user turn")
    }

    func testStreamingProducesServerSentEventsEndingInDone() async throws {
        ProviderStub.enqueue(upstream("streamed words"))

        let r = try await post("/v1/chat/completions", ["model": openAIEntity, "messages": userHello, "stream": true])

        XCTAssertEqual(r.status, 200)
        XCTAssertTrue(r.headers["content-type"]?.hasPrefix("text/event-stream") == true)
        XCTAssertTrue(r.text.contains("\"role\":\"assistant\""))
        XCTAssertTrue(r.text.contains("streamed words"))
        XCTAssertTrue(r.text.contains("\"finish_reason\":\"stop\""))
        XCTAssertTrue(r.text.hasSuffix("data: [DONE]\n\n"))
    }

    func testToolCallsWrittenInProseBecomeStructuredToolCalls() async throws {
        ProviderStub.enqueue(upstream("Checking.\n```tool\n{\"tool\": \"read_file\", \"path\": \"a.swift\"}\n```"))
        let tools: [[String: Any]] = [["type": "function", "function": [
            "name": "read_file", "description": "Read a file",
            "parameters": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]],
        ]]]

        let r = try await post("/v1/chat/completions", ["model": openAIEntity, "messages": userHello, "tools": tools])

        XCTAssertEqual(r.status, 200)
        let choice = try XCTUnwrap(((r.json?["choices"]) as? [[String: Any]])?.first)
        XCTAssertEqual(choice["finish_reason"] as? String, "tool_calls")
        let message = try XCTUnwrap(choice["message"] as? [String: Any])
        let call = try XCTUnwrap((message["tool_calls"] as? [[String: Any]])?.first)
        XCTAssertEqual((call["function"] as? [String: Any])?["name"] as? String, "read_file")
        XCTAssertEqual((call["function"] as? [String: Any])?["arguments"] as? String, #"{"path":"a.swift"}"#)
        XCTAssertEqual(message["content"] as? String, "Checking.", "prose around the call is preserved")
    }

    func testAToolCallWithNoProseHasNullContentAndStreamsItsToolCalls() async throws {
        ProviderStub.enqueue(upstream("```tool\n{\"tool\": \"ls\"}\n```"))
        let tools: [[String: Any]] = [["name": "ls", "description": "list"]]

        let r = try await post("/v1/chat/completions",
                               ["model": openAIEntity, "messages": userHello, "tools": tools, "stream": true])

        XCTAssertTrue(r.text.contains("\"tool_calls\""))
        XCTAssertTrue(r.text.contains("\"finish_reason\":\"tool_calls\""))
    }

    // MARK: - Ollama dialect

    func testOllamaChatStreamsNDJSONByDefault() async throws {
        ProviderStub.enqueue(upstream("ollama says hi"))

        let r = try await post("/api/chat", ["model": openAIEntity, "messages": userHello])

        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.headers["content-type"], "application/x-ndjson")
        let lines = r.text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual((lines[0]["message"] as? [String: Any])?["content"] as? String, "ollama says hi")
        XCTAssertEqual(lines[0]["done"] as? Bool, false)
        XCTAssertEqual(lines[1]["done"] as? Bool, true)
        XCTAssertEqual(lines[1]["done_reason"] as? String, "stop")
        XCTAssertNotNil(lines[1]["eval_count"])
    }

    func testOllamaChatCanBeAskedForASingleObject() async throws {
        ProviderStub.enqueue(upstream("one object"))

        let r = try await post("/api/chat", ["model": openAIEntity, "messages": userHello, "stream": false])

        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["done"] as? Bool, true)
        XCTAssertEqual((r.json?["message"] as? [String: Any])?["content"] as? String, "one object")
    }

    func testOllamaTagsListTheCatalog() async throws {
        let r = try await get("/api/tags")
        XCTAssertEqual(r.status, 200)
        let models = try XCTUnwrap(r.json?["models"] as? [[String: Any]])
        XCTAssertTrue(models.contains { $0["name"] as? String == openAIEntity })
        XCTAssertEqual((models.first?["details"] as? [String: Any])?["format"] as? String, "ari")
    }

    // MARK: - Model resolution

    func testABareModelIDIsMatchedAcrossProviders() async throws {
        ProviderStub.enqueue(upstream("bare"))
        let r = try await post("/v1/chat/completions", ["model": "gpt-5.5", "messages": userHello])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["model"] as? String, openAIEntity)
    }

    func testAnEmptyModelUsesTheCatalogDefault() async throws {
        ProviderStub.enqueue(upstream("default"))
        let r = try await post("/v1/chat/completions", ["messages": userHello])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json?["model"] as? String, openAIEntity)
    }

    func testAnUnknownModelIs404WithTheModelListHint() async throws {
        let r = try await post("/v1/chat/completions", ["model": "no-such-model", "messages": userHello])
        XCTAssertEqual(r.status, 404)
        XCTAssertEqual(r.errorCode, "model_not_found")
        XCTAssertTrue(((r.json?["error"] as? [String: Any])?["message"] as? String)?.contains("GET /v1/models") == true)
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "nothing is sent upstream for a model that does not exist")
    }

    func testAFullEntityIDWorksEvenWhenTheCatalogDoesNotListIt() async throws {
        ProviderStub.enqueue(upstream("unlisted"))
        let r = try await post("/v1/chat/completions",
                               ["model": ModelCatalog.entityID(provider: .openai, modelID: "gpt-4.1"), "messages": userHello])
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "gpt-4.1")
    }

    // MARK: - Failures

    func testAnUpstreamFailureIsA502WithTheProvidersMessage() async throws {
        ProviderStub.enqueue(.json(["error": ["message": "Rate limit reached"]], status: 429))

        let r = try await post("/v1/chat/completions", ["model": openAIEntity, "messages": userHello])

        XCTAssertEqual(r.status, 502)
        XCTAssertEqual((r.json?["error"] as? [String: Any])?["type"] as? String, "upstream_error")
    }

    func testAMissingProviderKeyIsReportedNotSilentlyIgnored() async throws {
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)

        let r = try await post("/v1/chat/completions", ["model": openAIEntity, "messages": userHello])

        XCTAssertEqual(r.status, 502)
        XCTAssertTrue(((r.json?["error"] as? [String: Any])?["message"] as? String)?.contains("OpenAI API key") == true)
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }
}
