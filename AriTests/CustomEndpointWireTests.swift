//
//  CustomEndpointWireTests.swift
//  AriTests
//
//  The OpenAI-compatible provider (LM Studio, vLLM, llama-server, LiteLLM…)
//  on the wire: model discovery and its failure reasons, the non-streaming
//  and streaming turns, the one-shot retry without optional fields when a
//  server rejects them, in-band stream errors, and the multi-endpoint
//  registry with its per-endpoint keys and the 5.12.0 migration.
//

import XCTest
@testable import Ari

final class CustomEndpointWireTests: XCTestCase {

    private var defaults: SavedDefaults!
    private let endpointIDs = ["ep-a", "ep-b", "ep-c"]

    override func setUp() {
        super.setUp()
        defaults = SavedDefaults([
            CustomEndpointRegistry.endpointsKey, CustomEndpointSettings.baseURLKey, CustomEndpointSettings.selectedModelKey,
            CustomEndpointSettings.cachedModelsKey, CustomEndpointSettings.labelKey, CustomEndpointSettings.nativeToolsKey,
        ])
        for id in endpointIDs { KeychainManager.shared.delete(forKey: CustomEndpoint(id: id).keychainKey) }
        KeychainManager.shared.delete(forKey: KeychainManager.openAICompatibleAPIKey)
        CustomEndpointSettings.invalidateAPIKeyCache()
        for id in endpointIDs { CustomEndpointRegistry.invalidateAPIKeyCache(for: id) }
        ProviderStub.install()
    }

    override func tearDown() {
        ProviderStub.uninstall()
        for id in endpointIDs {
            KeychainManager.shared.delete(forKey: CustomEndpoint(id: id).keychainKey)
            CustomEndpointRegistry.invalidateAPIKeyCache(for: id)
        }
        KeychainManager.shared.delete(forKey: KeychainManager.openAICompatibleAPIKey)
        defaults.restore()
        super.tearDown()
    }

    private var sent: ProviderStub.Recorded { ProviderStub.last! }

    private func expectError<T>(_ work: () async throws -> T, _ check: (Error) -> Void,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            check(error)
        }
    }

    private func apiMessage(_ error: Error) -> String? {
        if case ModelError.apiError(let message) = error { return message }
        return nil
    }

    // MARK: - Model discovery

    func testModelDiscoveryUsesTheTokenAndParsesTheEnvelope() async throws {
        ProviderStub.enqueue(.json(["object": "list", "data": [["id": "qwen3-8b"], ["id": "gemma-3-12b"]]]))
        let models = try await CloudModelClient().fetchOpenAICompatibleModelsThrowing(baseURL: "192.168.1.42:1234", apiKey: "lm-token")
        XCTAssertEqual(models, ["qwen3-8b", "gemma-3-12b"])
        XCTAssertEqual(sent.url, "http://192.168.1.42:1234/v1/models")
        XCTAssertEqual(sent.header("Authorization"), "Bearer lm-token")
        XCTAssertEqual(sent.request.httpMethod, "GET")

        ProviderStub.enqueue(.json(["data": [["id": "hosted"]]]))
        _ = try await CloudModelClient().fetchOpenAICompatibleModelsThrowing(baseURL: "https://gateway.example.com/openai/v1")
        XCTAssertEqual(sent.url, "https://gateway.example.com/openai/v1/models", "a remote gateway keeps its prefix")
        XCTAssertNil(sent.header("Authorization"), "no key configured, no header")
    }

    func testModelDiscoveryFailureReasons() async {
        let client = CloudModelClient()
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "http://api.vendor.com") }) {
            guard case OpenAICompatibleCheckError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("", status: 401))
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "localhost:1234") }) {
            guard case OpenAICompatibleCheckError.unauthorized = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("", status: 403))
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "localhost:1234") }) {
            guard case OpenAICompatibleCheckError.unauthorized = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("", status: 404))
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "localhost:1234") }) {
            guard case OpenAICompatibleCheckError.httpStatus(404) = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("<html>LM Studio</html>"))
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "localhost:1234") }) {
            guard case OpenAICompatibleCheckError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.failure(URLError(.cannotConnectToHost)))
        await expectError({ try await client.fetchOpenAICompatibleModelsThrowing(baseURL: "localhost:1234") }) {
            guard case OpenAICompatibleCheckError.network = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("", status: 500))
        let swallowed = await client.fetchOpenAICompatibleModels(baseURL: "localhost:1234")
        XCTAssertEqual(swallowed, [])

        let descriptions = [OpenAICompatibleCheckError.invalidURL, .network("x"), .unauthorized, .httpStatus(500), .invalidResponse]
            .compactMap(\.errorDescription)
        XCTAssertEqual(Set(descriptions).count, 5)
        XCTAssertTrue(descriptions[1].hasSuffix("x"))
    }

    // MARK: - Non-streaming turn

    func testNonStreamingTurnRecordsUsageAndTheServedModel() async throws {
        ProviderStub.enqueue(.json([
            "model": "qwen3-30b-a3b", "usage": ["prompt_tokens": 21, "completion_tokens": 9],
            "choices": [["message": ["content": " Sure. ", "tool_calls": [["function": ["name": "ls", "arguments": "{}"]]]]]],
        ]))
        let client = CloudModelClient()
        let reply = try await client.makeCustomOpenAIRequest(prompt: "list", model: "qwen3", baseURL: "http://localhost:1234",
                                                             apiKey: "k", imageDataArray: [Data([1])], systemPrompt: "S")
        XCTAssertTrue(reply.hasPrefix("Sure."))
        XCTAssertTrue(reply.contains("ls"))
        XCTAssertEqual(client.lastInputTokens, 21)
        XCTAssertEqual(client.lastOutputTokens, 9)
        XCTAssertEqual(client.lastServedModel, "qwen3-30b-a3b")
        XCTAssertEqual(sent.url, "http://localhost:1234/v1/chat/completions")
        XCTAssertEqual(sent.json?["stream"] as? Bool, false)
        XCTAssertEqual(sent.json?["temperature"] as? Double, 0.7)
    }

    func testNonStreamingFailureMessages() async {
        let client = CloudModelClient()
        ProviderStub.enqueue(.json(["choices": [["message": ["content": "   "]]]]))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["object": "list"]))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.text("", status: 401))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertTrue(self.apiMessage($0)?.hasPrefix("Endpoint rejected the credentials (HTTP 401)") == true)
        }
        ProviderStub.enqueue(.text("", status: 404))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "llama-9", baseURL: "localhost:1234") }) {
            XCTAssertTrue(self.apiMessage($0)?.hasPrefix("Endpoint has no model \"llama-9\"") == true)
        }
        ProviderStub.enqueue(.json(["error": "context length exceeded"], status: 500))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error (HTTP 500): context length exceeded")
        }
        ProviderStub.enqueue(.text("", status: 503))
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            guard case ModelError.httpError(503) = $0 else { return XCTFail("\($0)") }
        }
        await expectError({ try await client.makeCustomOpenAIRequest(prompt: "p", model: "m", baseURL: "http://api.vendor.com") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(CloudModelClient.customEndpointErrorMessage(from: Data(#"{"message":"m"}"#.utf8)), "m")
        XCTAssertNil(CloudModelClient.customEndpointErrorMessage(from: Data("  ".utf8)))
    }

    // MARK: - Streaming turn

    func testStreamingTurnParsesLenientSSEAndToolCalls() async throws {
        let body = [
            "data:{\"model\":\"served-model\",\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\r\n\r\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Looking…\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"1\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}\n\n",
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n",
            "data: [DONE]\n\n",
        ].joined()
        ProviderStub.enqueue(.text(body))
        let client = CloudModelClient()
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "read_file"]]]
        let reply = try await client.makeCustomOpenAIRequestStreaming(prompt: "p", model: "requested", baseURL: "localhost:1234",
                                                                      apiKey: "tok", tools: tools)
        XCTAssertTrue(reply.hasPrefix("Looking…"))
        XCTAssertTrue(reply.contains("read_file"))
        XCTAssertEqual(client.lastServedModel, "served-model")
        XCTAssertEqual(client.lastInputTokens, 5)
        XCTAssertEqual(sent.header("Accept"), "text/event-stream")
        XCTAssertEqual(sent.header("Authorization"), "Bearer tok")
        XCTAssertEqual(sent.json?["tool_choice"] as? String, "auto")
        XCTAssertNotNil(sent.json?["stream_options"])
    }

    func testToolCallsAloneShowWhatIsBeingCalled() async throws {
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"grep\",\"arguments\":\"{}\"}}]}}]}\n\n"))
        let reply = try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234")
        XCTAssertTrue(reply.contains("grep"))
    }

    func testARejectedOptionalFieldEarnsOneRetryWithoutIt() async throws {
        ProviderStub.enqueue(
            .json(["error": ["message": "Unrecognized request argument supplied: stream_options"]], status: 400),
            .text("data: {\"choices\":[{\"delta\":{\"content\":\"second try\"}}]}\n\n")
        )
        let reply = try await CloudModelClient().makeCustomOpenAIRequestStreaming(
            prompt: "p", model: "m", baseURL: "localhost:1234", tools: [["type": "function"]])
        XCTAssertEqual(reply, "second try")
        let requests = ProviderStub.recorded
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotNil(requests[0].json?["stream_options"])
        XCTAssertNotNil(requests[0].json?["tools"])
        XCTAssertNil(requests[1].json?["stream_options"], "the retry drops the optional extras")
        XCTAssertNil(requests[1].json?["tools"])
        XCTAssertNil(requests[1].json?["tool_choice"])
    }

    func testRetryFailureReportsTheBestDetailAvailable() async {
        ProviderStub.enqueue(.json(["error": ["message": "first detail"]], status: 422), .text("", status: 422))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error (HTTP 422): first detail", "the retry's empty body falls back to the first")
        }
        ProviderStub.enqueue(.text("", status: 400), .json(["detail": "second detail"], status: 400))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error (HTTP 400): second detail")
        }
        ProviderStub.enqueue(.text("model not loaded", status: 500))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error (HTTP 500): model not loaded")
        }
        XCTAssertEqual(ProviderStub.recorded.count, 5, "a 500 is not retried")
    }

    func testStreamErrorsAreNeverPassedOffAsAnAnswer() async {
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\ndata: {\"error\":{\"message\":\"context overflow\"}}\n\n"))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error: context overflow")
        }
        ProviderStub.enqueue(.text("data: {\"error\":\"model unloaded\"}\n\n"))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertEqual(self.apiMessage($0), "Endpoint error: model unloaded")
        }
        ProviderStub.enqueue(.text(": keep-alive\n\ndata: [DONE]\n\n"))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234") }) {
            XCTAssertTrue(self.apiMessage($0)?.hasPrefix("The endpoint accepted the request but streamed no data.") == true)
        }
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
    }

    func testEmptyContentStreamReturnsEllipsis() async throws {
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n"))
        let reply = try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234")
        XCTAssertEqual(reply, "...")
    }

    func testRemoteEndpointsGoThroughThePinnedSession() async throws {
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"remote\"}}]}\n\n"))
        // The unpinned session fails every request, so only the pinned one can answer.
        StubURLProtocol.reset()
        UnpinnedSession.testOverride = URLSession(configuration: StubURLProtocol.configuration())
        let reply = try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "https://gateway.example.com/v1")
        XCTAssertEqual(reply, "remote")
        XCTAssertTrue(StubURLProtocol.recorded.isEmpty)

        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"lan\"}}]}\n\n"))
        await expectError({ try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "192.168.1.9:1234") }) { _ in }
        XCTAssertEqual(StubURLProtocol.recorded.count, 1, "a LAN server never goes through the pinning session")
        StubURLProtocol.reset()
    }

    // MARK: - Registry and settings

    func testRegistryComposesResolvesAndRemoves() {
        XCTAssertNil(CustomEndpointRegistry.resolve("anything"), "nothing configured")
        let a = CustomEndpoint(id: "ep-a", label: "Mac Studio", baseURL: "http://192.168.1.42:1234/v1", cachedModels: ["qwen3", "gemma"])
        let b = CustomEndpoint(id: "ep-b", baseURL: "https://gw.example.com/v1", nativeTools: false, cachedModels: ["gpt-oss"])
        CustomEndpointRegistry.upsert(a)
        CustomEndpointRegistry.upsert(b)
        XCTAssertEqual(CustomEndpointRegistry.allComposedModelIDs(), ["ep-a::qwen3", "ep-a::gemma", "ep-b::gpt-oss"])
        XCTAssertEqual(CustomEndpointRegistry.endpoint(withID: "ep-b")?.displayName, "gw.example.com")
        XCTAssertEqual(CustomEndpointRegistry.composedID(endpointID: "ep-b", model: "x"), "ep-b::x")

        XCTAssertEqual(CustomEndpointRegistry.resolve("ep-b::gpt-oss")?.endpoint.id, "ep-b")
        XCTAssertEqual(CustomEndpointRegistry.resolve("bare-model")?.endpoint.id, "ep-a", "5.12.0 selections belong to the first endpoint")
        XCTAssertEqual(CustomEndpointRegistry.resolve("gone::m")?.model, "gone::m")
        XCTAssertNil(CustomEndpointRegistry.resolve(""))

        var renamed = a
        renamed.label = "Studio"
        CustomEndpointRegistry.upsert(renamed)
        XCTAssertEqual(CustomEndpointRegistry.endpoints.count, 2)
        XCTAssertEqual(CustomEndpointRegistry.endpoint(withID: "ep-a")?.label, "Studio")

        CustomEndpointSettings.selectedModel = "ep-b::gpt-oss"
        XCTAssertEqual(CustomEndpointSettings.activeEndpoint?.id, "ep-b")
        XCTAssertEqual(CustomEndpointSettings.activeModelName, "gpt-oss")
        XCTAssertFalse(CustomEndpointSettings.nativeToolsEnabled)
        XCTAssertFalse(CustomEndpointSettings.isPrivateEndpoint)
        XCTAssertEqual(CustomEndpointSettings.displayLabel, "gw.example.com")
        CustomEndpointRegistry.setAPIKey("  gw-token \n", for: b)
        XCTAssertEqual(CustomEndpointSettings.apiKey, "gw-token", "keys are trimmed when stored")

        CustomEndpointRegistry.remove(id: "ep-b")
        XCTAssertEqual(CustomEndpointSettings.selectedModel, "", "removing the endpoint drops a selection that pointed at it")
        XCTAssertNil(KeychainManager.shared.getString(forKey: b.keychainKey))
        XCTAssertEqual(CustomEndpointSettings.activeEndpoint?.id, "ep-a")
        XCTAssertTrue(CustomEndpointSettings.isPrivateEndpoint)
        XCTAssertEqual(CustomEndpointSettings.displayLabel, "Studio")
    }

    func testPerEndpointKeysAreCachedUntilInvalidated() {
        let endpoint = CustomEndpoint(id: "ep-c", baseURL: "http://localhost:1234")
        CustomEndpointRegistry.endpoints = [endpoint]
        XCTAssertNil(CustomEndpointRegistry.apiKey(for: endpoint))
        KeychainManager.shared.setString("written-behind-our-back", forKey: endpoint.keychainKey)
        XCTAssertNil(CustomEndpointRegistry.apiKey(for: endpoint), "a missing key is cached too — no keychain read per tick")
        CustomEndpointSettings.invalidateAPIKeyCache()
        XCTAssertEqual(CustomEndpointRegistry.apiKey(for: endpoint), "written-behind-our-back")
        CustomEndpointRegistry.setAPIKey("   ", for: endpoint)
        XCTAssertNil(CustomEndpointRegistry.apiKey(for: endpoint), "a blank key deletes it")
        XCTAssertNil(KeychainManager.shared.getString(forKey: endpoint.keychainKey))
    }

    func testSingleEndpointSettersWriteThroughTheRegistry() {
        XCTAssertNil(CustomEndpointSettings.apiKey)
        XCTAssertEqual(CustomEndpointSettings.displayLabel, "Custom Endpoint")
        XCTAssertTrue(CustomEndpointSettings.nativeToolsEnabled, "on by default")
        CustomEndpointSettings.cachedModels = ["ignored"]
        XCTAssertTrue(CustomEndpointRegistry.endpoints.isEmpty, "no endpoint, nothing to cache on")
        CustomEndpointSettings.nativeToolsEnabled = false
        XCTAssertFalse(CustomEndpointSettings.nativeToolsEnabled)

        CustomEndpointSettings.baseURL = "http://localhost:1234/v1"
        XCTAssertEqual(CustomEndpointRegistry.endpoints.count, 1, "the first write creates an endpoint")
        CustomEndpointSettings.baseURL = "http://localhost:8080/v1"
        XCTAssertEqual(CustomEndpointRegistry.endpoints.count, 1)
        XCTAssertEqual(CustomEndpointSettings.baseURL, "http://localhost:8080/v1")

        CustomEndpointSettings.cachedModels = ["a", "\(CustomEndpointRegistry.endpoints[0].id)::b"]
        XCTAssertEqual(CustomEndpointRegistry.endpoints[0].cachedModels, ["a", "b"], "composed ids are stored bare")
        CustomEndpointSettings.nativeToolsEnabled = false
        XCTAssertFalse(CustomEndpointRegistry.endpoints[0].nativeTools)
        CustomEndpointSettings.label = "Desk"
        XCTAssertEqual(CustomEndpointSettings.label, "Desk")
        XCTAssertEqual(CustomEndpoint(baseURL: "").displayName, "Custom Endpoint")
        XCTAssertFalse(CustomEndpoint(baseURL: "  ").isPrivate)
    }

    func testTheSingleEndpointConfigurationMigratesOnce() {
        UserDefaults.standard.set("http://192.168.1.42:1234/v1", forKey: CustomEndpointSettings.baseURLKey)
        UserDefaults.standard.set("Studio", forKey: CustomEndpointSettings.labelKey)
        UserDefaults.standard.set(false, forKey: CustomEndpointSettings.nativeToolsKey)
        UserDefaults.standard.set(["qwen3"], forKey: CustomEndpointSettings.cachedModelsKey)
        UserDefaults.standard.set("qwen3", forKey: CustomEndpointSettings.selectedModelKey)
        KeychainManager.shared.setString("legacy-token", forKey: KeychainManager.openAICompatibleAPIKey)

        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        let migrated = CustomEndpointRegistry.endpoints
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated.first?.label, "Studio")
        XCTAssertEqual(migrated.first?.nativeTools, false)
        XCTAssertEqual(migrated.first?.cachedModels, ["qwen3"])
        let id = migrated.first?.id ?? ""
        XCTAssertEqual(CustomEndpointSettings.selectedModel, "\(id)::qwen3")
        XCTAssertEqual(KeychainManager.shared.getString(forKey: "ari-openai-compatible-api-key-\(id)"), "legacy-token")
        KeychainManager.shared.delete(forKey: "ari-openai-compatible-api-key-\(id)")

        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        XCTAssertEqual(CustomEndpointRegistry.endpoints.map(\.id), [id], "running it again changes nothing")

        CustomEndpointRegistry.endpoints = []
        UserDefaults.standard.set("  ", forKey: CustomEndpointSettings.baseURLKey)
        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        XCTAssertTrue(CustomEndpointRegistry.endpoints.isEmpty, "nothing to migrate")
    }
}
