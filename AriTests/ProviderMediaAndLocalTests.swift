//
//  ProviderMediaAndLocalTests.swift
//  AriTests
//
//  The parts of CloudModelClient that aren't a plain chat turn: Ollama (chat,
//  the /api/generate fallback, NDJSON streaming, model listing), AWS Bedrock
//  (SigV4 / bearer, per-family bodies, the binary event stream), image
//  generation per provider, the Grok / Gemini video jobs driven through
//  their whole create → poll → download sequence, and API-key checks.
//
//  Everything is answered by ProviderStub; the video poll interval is zeroed
//  by ProviderStub.install(), so the polling loops run with no sleeps.
//

import XCTest
@testable import Ari

final class ProviderMediaAndLocalTests: XCTestCase {

    private var defaults: SavedDefaults!

    override func setUp() {
        super.setUp()
        ProviderStub.install()
        defaults = SavedDefaults([
            "SelectedOpenAIModel", "SelectedGeminiModel", "ImageGeneration_Size", "ImageGeneration_Quality",
            "GeminiImage_AspectRatio", "GeminiImage_Size", "GeminiImage_PersonGeneration",
            "GrokImage_AspectRatio", "GrokImage_Resolution",
            "SelectedBedrockRegion", BedrockModelCatalog.modelsKey, BedrockModelCatalog.regionKey,
        ])
    }

    override func tearDown() {
        defaults.restore()
        ProviderStub.uninstall()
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

    private func httpCode(_ error: Error) -> Int? {
        if case ModelError.httpError(let code) = error { return code }
        return nil
    }

    // MARK: - Ollama

    func testOllamaChatRequestAndReply() async throws {
        ProviderStub.enqueue(.json(["message": ["role": "assistant", "content": " llama says hi "]]))
        let image = Data([1, 2])
        let reply = try await CloudModelClient().makeOllamaRequest(
            prompt: "hi", model: "llama3.2", baseURL: "http://192.168.1.20:11434",
            history: [Ari.Chat(role: .user, content: "a"), Ari.Chat(role: .bot, content: "b")], imageData: image)
        XCTAssertEqual(reply, "llama says hi")
        XCTAssertEqual(sent.url, "http://192.168.1.20:11434/api/chat")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["stream"] as? Bool, false)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        XCTAssertEqual(messages.last?["images"] as? [String], [image.base64EncodedString()])
    }

    func testOllamaFallsBackToGenerateWhenChatIsMissing() async throws {
        ProviderStub.route("/api/chat") { _, _ in .text("404 page not found", status: 404) }
        ProviderStub.route("/api/generate") { _, _ in .json(["response": " from generate "]) }
        let reply = try await CloudModelClient().makeOllamaRequest(
            prompt: "q", model: "old", baseURL: "http://localhost:11434",
            history: [Ari.Chat(role: .user, content: "u1"), Ari.Chat(role: .bot, content: "b1")], imageDataArray: [Data([3])])
        XCTAssertEqual(reply, "from generate")
        let generate = try XCTUnwrap(ProviderStub.recorded.last?.json)
        XCTAssertEqual(generate["prompt"] as? String, "User: u1\nAssistant: b1\nUser: q\nAssistant: ")
        XCTAssertEqual((generate["images"] as? [String])?.count, 1)
    }

    func testOllamaGenerateFallbackErrors() async {
        ProviderStub.route("/api/chat") { _, _ in .text("", status: 404) }
        ProviderStub.route("/api/generate") { _, _ in .text("", status: 500) }
        await expectError({ try await CloudModelClient().makeOllamaRequest(prompt: "q", model: "m", baseURL: "http://localhost:11434") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.reset()
        ProviderStub.route("/api/chat") { _, _ in .text("", status: 404) }
        ProviderStub.route("/api/generate") { _, _ in .json(["done": true]) }
        await expectError({ try await CloudModelClient().makeOllamaRequest(prompt: "q", model: "m", baseURL: "http://localhost:11434") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.reset()
        ProviderStub.enqueue(.json(["model": "m"]))
        await expectError({ try await CloudModelClient().makeOllamaRequest(prompt: "q", model: "m", baseURL: "http://localhost:11434") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testOllamaRefusesPlaintextToAPublicHost() async {
        await expectError({ try await CloudModelClient().makeOllamaRequest(prompt: "q", model: "m", baseURL: "http://8.8.8.8:11434") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        await expectError({ try await CloudModelClient().makeOllamaRequestStreaming(prompt: "q", model: "m", baseURL: "ftp://nas.local") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "nothing may be sent to a rejected URL")
    }

    func testOllamaStreamingReadsNDJSONAndFinalCounts() async throws {
        let ndjson = """
        {"message":{"role":"assistant","content":"Grüße"},"done":false}
        {"message":{"role":"assistant","content":" aus"},"done":false}
        not-json
        {"message":{"role":"assistant","content":" Berlin"},"done":true,"prompt_eval_count":17,"eval_count":6}

        """
        ProviderStub.enqueue(.text(ndjson))
        let client = CloudModelClient()
        let reply = try await client.makeOllamaRequestStreaming(prompt: "hi", model: "llama3.2", baseURL: "http://nas.local:11434",
                                                                imageDataArray: [Data([1])], systemPrompt: "Be German.")
        XCTAssertEqual(reply, "Grüße aus Berlin")
        XCTAssertEqual(client.lastInputTokens, 17)
        XCTAssertEqual(client.lastOutputTokens, 6)
        let messages = try XCTUnwrap(sent.json?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.first?["content"] as? String, "Be German.")
        XCTAssertEqual(sent.json?["stream"] as? Bool, true)
    }

    func testOllamaStreamingFallsBackToStreamingGenerate() async throws {
        ProviderStub.route("/api/chat") { _, _ in .text("", status: 404) }
        ProviderStub.route("/api/generate") { _, _ in
            .text("{\"response\":\"part one\",\"done\":false}\n{\"response\":\", two\",\"done\":true,\"prompt_eval_count\":2,\"eval_count\":3}\n")
        }
        let client = CloudModelClient()
        let reply = try await client.makeOllamaRequestStreaming(prompt: "q", model: "m", baseURL: "http://localhost:11434",
                                                                imageData: Data([5]), systemPrompt: "SYS")
        XCTAssertEqual(reply, "part one, two")
        XCTAssertEqual(client.lastOutputTokens, 3)
        let generate = try XCTUnwrap(ProviderStub.recorded.last?.json)
        XCTAssertEqual(generate["system"] as? String, "SYS")
        XCTAssertEqual(generate["stream"] as? Bool, true)
        XCTAssertEqual((generate["images"] as? [String])?.count, 1)
    }

    func testOllamaStreamingGenerateErrorAndEmptyStream() async throws {
        ProviderStub.route("/api/chat") { _, _ in .text("", status: 404) }
        ProviderStub.route("/api/generate") { _, _ in .text("", status: 400) }
        await expectError({ try await CloudModelClient().makeOllamaRequestStreaming(prompt: "q", model: "m", baseURL: "http://localhost:11434") }) {
            XCTAssertEqual(self.httpCode($0), 400)
        }
        ProviderStub.reset()
        ProviderStub.enqueue(.text("{\"done\":true}\n"))
        let reply = try await CloudModelClient().makeOllamaRequestStreaming(prompt: "q", model: "m", baseURL: "http://localhost:11434")
        XCTAssertEqual(reply, "...")
    }

    func testOllamaModelListingSurfacesEachFailureReason() async throws {
        ProviderStub.enqueue(.json(["models": [["name": "llama3.2:latest"], ["name": "qwen3:8b"], ["size": 1]]]))
        let models = try await CloudModelClient().fetchOllamaModelsThrowing(baseURL: "http://localhost:11434")
        XCTAssertEqual(models, ["llama3.2:latest", "qwen3:8b"])
        XCTAssertEqual(sent.url, "http://localhost:11434/api/tags")

        ProviderStub.enqueue(.text("", status: 401))
        await expectError({ try await CloudModelClient().fetchOllamaModelsThrowing(baseURL: "http://localhost:11434") }) {
            guard case OllamaCheckError.httpStatus(401) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual($0.localizedDescription, "Server responded with HTTP 401")
        }
        ProviderStub.enqueue(.text("<html>"))
        await expectError({ try await CloudModelClient().fetchOllamaModelsThrowing(baseURL: "http://localhost:11434") }) {
            guard case OllamaCheckError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.failure(URLError(.cannotConnectToHost)))
        await expectError({ try await CloudModelClient().fetchOllamaModelsThrowing(baseURL: "http://localhost:11434") }) {
            guard case OllamaCheckError.network = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue($0.localizedDescription.hasPrefix("Couldn't reach server"))
        }
        await expectError({ try await CloudModelClient().fetchOllamaModelsThrowing(baseURL: "http://example.com") }) {
            guard case OllamaCheckError.invalidURL = $0 else { return XCTFail("\($0)") }
            XCTAssertNotNil($0.localizedDescription)
        }
        XCTAssertNotNil(OllamaCheckError.invalidResponse.errorDescription)

        ProviderStub.enqueue(.text("", status: 500))
        let swallowed = await CloudModelClient().fetchOllamaModels(baseURL: "http://localhost:11434")
        XCTAssertEqual(swallowed, [], "the non-throwing form hides failures")
    }

    // MARK: - Bedrock

    private func bedrockReply(_ object: Any) -> ProviderStub.Reply { .json(object) }

    func testBedrockBearerTokenAnthropicBodyAndInferenceProfile() async throws {
        ProviderStub.enqueue(.json(["content": [["type": "text", "text": " Claude on AWS "]],
                                    "usage": ["input_tokens": 12, "output_tokens": 4]]))
        let client = CloudModelClient()
        let reply = try await client.makeBedrockRequest(
            prompt: "hi", model: "anthropic.claude-opus-4-7-v1:0", region: .euWest1,
            history: [Ari.Chat(role: .user, content: "a"), Ari.Chat(role: .bot, content: "b")],
            systemPrompt: "Brief.", bearerToken: "ABSK-token")
        XCTAssertEqual(reply, "Claude on AWS")
        XCTAssertEqual(client.lastInputTokens, 12)
        XCTAssertEqual(client.lastOutputTokens, 4)
        XCTAssertEqual(sent.request.url?.host, "bedrock-runtime.eu-west-1.amazonaws.com")
        XCTAssertEqual(sent.request.url?.path, "/model/eu.anthropic.claude-opus-4-7-v1:0/invoke",
                      "on-demand models get the region's cross-region profile prefix: \(sent.url)")
        XCTAssertEqual(sent.header("Authorization"), "Bearer ABSK-token")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["anthropic_version"] as? String, "bedrock-2023-05-31")
        XCTAssertNil(json["temperature"], "the vendor prefix is stripped before the temperature gate")
        XCTAssertEqual((json["messages"] as? [[String: Any]])?.count, 3)
        XCTAssertTrue((json["system"] as? String)?.hasSuffix("Brief.") == true)
    }

    func testBedrockSigV4SigningFIPSAndProfileIdsLeftAlone() async throws {
        let creds = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret", sessionToken: "tok")
        ProviderStub.enqueue(.json(["content": [["text": "ok"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "us.anthropic.claude-sonnet-4-6-v1:0",
                                                            credentials: creds, region: .usGovWest1, useFIPS: true)
        XCTAssertEqual(sent.request.url?.host, "bedrock-runtime-fips.us-gov-west-1.amazonaws.com")
        XCTAssertEqual(sent.request.url?.path, "/model/us.anthropic.claude-sonnet-4-6-v1:0/invoke")
        XCTAssertTrue(sent.header("Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/") == true)
        XCTAssertEqual(sent.header("x-amz-security-token"), "tok")

        ProviderStub.enqueue(.json(["content": [["text": "ok"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "arn:aws:bedrock:us-east-1:1:custom-model/x",
                                                            region: .usEast1, bearerToken: "t")
        XCTAssertFalse(sent.url.contains("us.arn"), "an ARN is never prefixed")
    }

    func testBedrockFamilyBodiesAndResponseShapes() async throws {
        let history = [Ari.Chat(role: .user, content: "u1"), Ari.Chat(role: .bot, content: "b1")]

        ProviderStub.enqueue(.json(["generation": " llama out "]))
        var reply = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "meta.llama3-70b-instruct-v1:0",
                                                                    region: .usEast1, history: history, bearerToken: "t")
        XCTAssertEqual(reply, "llama out")
        let llamaPrompt = try XCTUnwrap(sent.json?["prompt"] as? String)
        XCTAssertTrue(llamaPrompt.hasPrefix("<|begin_of_text|><|start_header_id|>system<|end_header_id|>"))
        XCTAssertTrue(llamaPrompt.hasSuffix("<|start_header_id|>assistant<|end_header_id|>"))
        XCTAssertTrue(llamaPrompt.contains("<|start_header_id|>assistant<|end_header_id|>\nb1<|eot_id|>"))
        XCTAssertEqual(sent.json?["max_gen_len"] as? Int, 4096)

        ProviderStub.enqueue(.json(["results": [["outputText": " titan out "]]]))
        reply = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "amazon.titan-text-premier-v1:0",
                                                                region: .usEast1, history: history, bearerToken: "t")
        XCTAssertEqual(reply, "titan out")
        XCTAssertEqual(sent.json?["inputText"] as? String, "User: u1\nBot: b1\nUser: p\nBot: ")

        ProviderStub.enqueue(.json(["outputs": [["text": " mistral out "]]]))
        reply = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "mistral.mistral-large-2402-v1:0",
                                                                region: .usEast1, history: history, bearerToken: "t")
        XCTAssertEqual(reply, "mistral out")
        let mistral = try XCTUnwrap(sent.json?["prompt"] as? String)
        XCTAssertTrue(mistral.hasPrefix("<s>[INST] u1 [/INST] b1</s>[INST] You are a helpful assistant named Ari."))

        ProviderStub.enqueue(.json(["content": [["text": "default family"]]]))
        reply = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "cohere.command-r", region: .usEast1, bearerToken: "t")
        XCTAssertEqual(reply, "default family")
        XCTAssertEqual(sent.json?["temperature"] as? Double, 0.7, "unknown vendors get the Anthropic body, temperature included")

        ProviderStub.enqueue(.json(["unexpected": true]))
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "meta.x", region: .usEast1, bearerToken: "t") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testBedrockMissingCredentialsAndErrorBodies() async {
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.x", region: .usEast1) }) {
            guard case ModelError.missingAPIKey = $0 else { return XCTFail("\($0)") }
        }
        await expectError({ try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.x", region: .usEast1) }) {
            guard case ModelError.missingAPIKey = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty)

        ProviderStub.enqueue(.json(["message": "The security token included in the request is invalid."], status: 403))
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.apiMessage($0), "Bedrock API Error: The security token included in the request is invalid.")
        }
        ProviderStub.enqueue(.text("", status: 500))
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.json(["message": "Model access denied"], status: 403))
        await expectError({ try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.apiMessage($0), "Bedrock API Error: Model access denied")
        }
        ProviderStub.enqueue(.text("", status: 429))
        await expectError({ try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.httpCode($0), 429)
        }
    }

    // MARK: Bedrock Messages endpoint (Opus 4.7 and later, Haiku 4.5)

    func testWhichBedrockIdsGoToTheMessagesEndpoint() {
        for model in ["anthropic.claude-opus-5-5", "anthropic.claude-sonnet-5-5", "anthropic.claude-haiku-5-5",
                      "anthropic.claude-opus-4-7", "anthropic.claude-fable-5-1", "anthropic.claude-haiku-4-5",
                      "us.anthropic.claude-opus-5", "global.anthropic.claude-sonnet-5"] {
            XCTAssertTrue(CloudModelClient.bedrockUsesMessagesEndpoint(model), model)
        }
        for model in ["anthropic.claude-opus-4-6-v1", "anthropic.claude-sonnet-4-6", "global.anthropic.claude-opus-4-6-v1",
                      "anthropic.claude-haiku-4-5-20251001-v1:0", "anthropic.claude-opus-4-5-20251101-v1:0",
                      "anthropic.claude-opus-5-5-v1:0", "meta.llama3-1-8b-instruct-v1:0", "arn:aws:bedrock:us-east-1:1:x", ""] {
            XCTAssertFalse(CloudModelClient.bedrockUsesMessagesEndpoint(model), model)
        }
    }

    func testBedrockMessagesEndpointRequestShape() async throws {
        ProviderStub.enqueue(.json(["content": [["type": "text", "text": " via Mantle "]],
                                    "usage": ["input_tokens": 9, "output_tokens": 3]]))
        let client = CloudModelClient()
        let reply = try await client.makeBedrockRequest(
            prompt: "hi", model: "anthropic.claude-opus-5-5", region: .euWest1,
            history: [Ari.Chat(role: .user, content: "a"), Ari.Chat(role: .bot, content: "b")],
            systemPrompt: "Brief.", useFIPS: true, bearerToken: "ABSK-token")
        XCTAssertEqual(reply, "via Mantle")
        XCTAssertEqual(client.lastInputTokens, 9)
        XCTAssertEqual(client.lastOutputTokens, 3)
        XCTAssertEqual(sent.url, "https://bedrock-mantle.eu-west-1.api.aws/anthropic/v1/messages",
                       "the Messages endpoint, never the FIPS InvokeModel host")
        XCTAssertEqual(sent.header("x-api-key"), "ABSK-token", "a bearer token goes in x-api-key here")
        XCTAssertNil(sent.header("Authorization"))
        XCTAssertEqual(sent.header("anthropic-version"), "2023-06-01")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["model"] as? String, "anthropic.claude-opus-5-5", "the id goes in the body, unprefixed")
        XCTAssertNil(json["anthropic_version"], "that field belongs to InvokeModel")
        XCTAssertNil(json["temperature"], "Opus 5.5 rejects temperature however it is reached")
        XCTAssertNil(json["stream"])
        XCTAssertEqual((json["messages"] as? [[String: Any]])?.count, 3)
        XCTAssertTrue((json["system"] as? String)?.hasSuffix("Brief.") == true)

        // Haiku 4.5 is on this endpoint too and still takes a temperature.
        ProviderStub.enqueue(.json(["content": [["text": "ok"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-haiku-4-5", region: .usEast1, bearerToken: "t")
        XCTAssertEqual(sent.json?["temperature"] as? Double, 0.7)

        // SigV4 signs for the "bedrock-mantle" service.
        let creds = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret", sessionToken: nil)
        ProviderStub.enqueue(.json(["content": [["text": "ok"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "us.anthropic.claude-sonnet-5-5", credentials: creds, region: .usWest2)
        XCTAssertTrue(sent.header("Authorization")?.contains("/us-west-2/bedrock-mantle/aws4_request") == true, sent.header("Authorization") ?? "nil")
        XCTAssertNil(sent.header("x-api-key"))
        XCTAssertEqual(sent.json?["model"] as? String, "us.anthropic.claude-sonnet-5-5", "a profile id the user typed is sent as is")

        // The legacy ids keep their InvokeModel path and body.
        ProviderStub.enqueue(.json(["content": [["text": "ok"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-sonnet-4-6", region: .apNortheast1, bearerToken: "t")
        XCTAssertEqual(sent.request.url?.path, "/model/apac.anthropic.claude-sonnet-4-6/invoke")
        XCTAssertEqual(sent.json?["anthropic_version"] as? String, "bedrock-2023-05-31")
        XCTAssertEqual(sent.json?["temperature"] as? Double, 0.7)
    }

    func testBedrockMessagesEndpointStreamsSSEAndReportsErrors() async throws {
        let body = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":21}}}\n\n"
            + "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello \"}}\n\n"
            + "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"from Bedrock\"}}\n\n"
            + "event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":4}}\n\n"
            + "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        ProviderStub.enqueue(.text(body, headers: ["Content-Type": "text/event-stream"]))
        let client = CloudModelClient()
        let reply = try await client.makeBedrockRequestStreaming(prompt: "p", model: "anthropic.claude-sonnet-5-5",
                                                                 region: .usEast1, bearerToken: "t")
        XCTAssertEqual(reply, "Hello from Bedrock")
        XCTAssertEqual(client.lastInputTokens, 21)
        XCTAssertEqual(client.lastOutputTokens, 4)
        XCTAssertEqual(sent.url, "https://bedrock-mantle.us-east-1.api.aws/anthropic/v1/messages")
        XCTAssertEqual(sent.header("Accept"), "text/event-stream")
        XCTAssertEqual(sent.json?["stream"] as? Bool, true)

        ProviderStub.enqueue(.json(["type": "error", "error": ["type": "invalid_request_error", "message": "temperature: not supported"]], status: 400))
        await expectError({ try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.claude-opus-5-5", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.apiMessage($0), "Bedrock API Error: temperature: not supported")
        }
        ProviderStub.enqueue(.json(["message": "The security token included in the request is invalid."], status: 403))
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-opus-5-5", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.apiMessage($0), "Bedrock API Error: The security token included in the request is invalid.")
        }
        ProviderStub.enqueue(.text("", status: 503))
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-opus-5-5", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.httpCode($0), 503)
        }
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-opus-5-5", region: .usEast1) }) {
            guard case ModelError.missingAPIKey = $0 else { return XCTFail("\($0)") }
        }
        // AWS offers no GovCloud host for this endpoint: say so instead of dialling a name that does not resolve.
        let before = ProviderStub.recorded.count
        await expectError({ try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "anthropic.claude-opus-5-5", region: .usGovWest1, bearerToken: "t") }) {
            XCTAssertTrue(self.apiMessage($0)?.contains("GovCloud") == true, self.apiMessage($0) ?? "nil")
        }
        XCTAssertEqual(ProviderStub.recorded.count, before, "nothing was sent")
    }

    // MARK: Bedrock catalog from the API

    func testBedrockCatalogComesFromTheListingsWithProfileIdsWhereRequired() {
        let summaries: [[String: Any]] = [
            ["modelId": "anthropic.claude-opus-5-5", "modelName": "Claude Opus 5.5", "providerName": "Anthropic",
             "inferenceTypesSupported": ["INFERENCE_PROFILE"], "inputModalities": ["TEXT", "IMAGE"], "outputModalities": ["TEXT"],
             "modelLifecycle": ["status": "ACTIVE"]],
            ["modelId": "anthropic.claude-sonnet-4-6", "modelName": "Claude Sonnet 4.6", "providerName": "Anthropic",
             "inferenceTypesSupported": ["INFERENCE_PROFILE"], "inputModalities": ["TEXT"], "modelLifecycle": ["status": "ACTIVE"]],
            ["modelId": "anthropic.claude-sonnet-4-20250514-v1:0", "modelName": "Claude Sonnet 4", "providerName": "Anthropic",
             "inferenceTypesSupported": ["INFERENCE_PROFILE"], "inputModalities": ["TEXT"], "modelLifecycle": ["status": "EOL"]],
            ["modelId": "meta.llama3-1-8b-instruct-v1:0", "modelName": "Llama 3.1 8B Instruct", "providerName": "Meta",
             "inferenceTypesSupported": ["ON_DEMAND", "INFERENCE_PROFILE"], "inputModalities": ["TEXT"], "modelLifecycle": ["status": "LEGACY"]],
            ["modelId": "amazon.titan-embed-text-v2:0", "modelName": "Titan Text Embeddings V2", "providerName": "Amazon",
             "inferenceTypesSupported": ["ON_DEMAND"], "inputModalities": ["TEXT"], "outputModalities": ["EMBEDDING"]],
            ["modelId": "amazon.nova-canvas-v1:0", "modelName": "Nova Canvas", "providerName": "Amazon",
             "inferenceTypesSupported": ["ON_DEMAND"], "inputModalities": ["IMAGE"]],
            ["modelId": "mistral.mixtral-8x7b-instruct-v0:1", "modelName": "Mixtral 8x7B", "providerName": "Mistral AI"],
            ["modelId": "mistral.mixtral-8x7b-instruct-v0:1", "modelName": "Mixtral 8x7B", "providerName": "Mistral AI"],
        ]
        let profiles: [[String: Any]] = [
            ["inferenceProfileId": "global.anthropic.claude-opus-5-5", "models": [["modelArn": "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-opus-5-5"]]],
            ["inferenceProfileId": "eu.anthropic.claude-opus-5-5", "models": [["modelArn": "arn:aws:bedrock:eu-west-1::foundation-model/anthropic.claude-opus-5-5"]]],
            ["inferenceProfileId": "us.anthropic.claude-opus-5-5", "models": [["modelArn": "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-opus-5-5"]]],
            ["inferenceProfileId": "us.anthropic.claude-opus-5-5-v1:0", "models": [["modelArn": "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-opus-5-5-v1:0"]]],
        ]
        let catalog = CloudModelClient.bedrockCatalog(from: summaries, profiles: profiles, region: .euCentral1)
        XCTAssertEqual(catalog.map(\.modelID), [
            "eu.anthropic.claude-opus-5-5",          // profile-only: the region's own profile wins over global
            "anthropic.claude-sonnet-4-6",           // profile-only but no profile listed: bare, prefixed at request time
            "meta.llama3-1-8b-instruct-v1:0",        // on-demand: bare; LEGACY is still callable
            "mistral.mixtral-8x7b-instruct-v0:1",    // no inference types reported: assumed on-demand; listed once
        ], "EOL, embedding-only and image-only models are dropped; Anthropic first, then by vendor")
        XCTAssertEqual(catalog.first?.displayName, "Claude Opus 5.5")
        let usCatalog = CloudModelClient.bedrockCatalog(from: summaries, profiles: profiles, region: .usEast1)
        XCTAssertEqual(usCatalog.first?.modelID, "us.anthropic.claude-opus-5-5", "the ARN match is exact, not a prefix match")
        let noRegional = CloudModelClient.bedrockCatalog(from: summaries, profiles: Array(profiles.prefix(1)), region: .apSoutheast2)
        XCTAssertEqual(noRegional.first?.modelID, "global.anthropic.claude-opus-5-5", "global when the geography has none")
        XCTAssertEqual(CloudModelClient.bedrockCatalog(from: [], profiles: profiles, region: .usEast1), [])
    }

    func testBedrockCatalogCacheAndFallbackAndDisplayNames() {
        BedrockModelCatalog.clear()
        UserDefaults.standard.set("eu-west-1", forKey: "SelectedBedrockRegion")
        XCTAssertEqual(BedrockModelInfo.availableModels, BedrockModelInfo.fallbackModels, "before any fetch, the short hand-written list")
        XCTAssertTrue(BedrockModelInfo.fallbackModels.contains { $0.modelID == "anthropic.claude-sonnet-5-5" }, "the default selection is in it")
        XCTAssertFalse(BedrockModelInfo.fallbackModels.contains { $0.modelID.contains("claude-3") }, "Claude 3 reaches EOL on Bedrock 2026-11-13")

        let fetched = [BedrockModelInfo(modelID: "eu.anthropic.claude-opus-5-5", displayName: "Claude Opus 5.5", provider: "Anthropic")]
        BedrockModelCatalog.store(fetched, region: .euWest1)
        XCTAssertEqual(BedrockModelInfo.availableModels, fetched)
        XCTAssertEqual(BedrockModelInfo.displayName(for: "eu.anthropic.claude-opus-5-5"), "Claude Opus 5.5")
        XCTAssertEqual(BedrockModelInfo.displayName(for: "global.anthropic.claude-opus-5-5"), "Claude Opus 5.5", "any profile of a listed model")
        XCTAssertEqual(BedrockModelInfo.displayName(for: "anthropic.claude-sonnet-4-6"), "Claude Sonnet 4.6", "the fallback still names what the account did not list")
        XCTAssertEqual(BedrockModelInfo.displayName(for: "cohere.command-x"), "cohere.command-x")

        UserDefaults.standard.set("us-east-1", forKey: "SelectedBedrockRegion")
        XCTAssertEqual(BedrockModelInfo.availableModels, BedrockModelInfo.fallbackModels, "another region's list is not this region's")
        BedrockModelCatalog.store([], region: .usEast1)
        XCTAssertNil(BedrockModelCatalog.cached(for: .usEast1), "an empty list is never stored")
        BedrockModelCatalog.clear()
    }

    /// One AWS event-stream message: prelude, string headers, payload, CRC
    /// placeholders (the client doesn't verify CRCs).
    private func eventMessage(type: String, payload: Data, extraHeader: Bool = false) -> Data {
        var headers = Data()
        func header(_ name: String, _ value: String) {
            headers.append(UInt8(name.utf8.count))
            headers.append(contentsOf: Array(name.utf8))
            headers.append(7)
            var length = UInt16(value.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { headers.append(contentsOf: $0) }
            headers.append(contentsOf: Array(value.utf8))
        }
        header(":message-type", "event")
        header(":event-type", type)
        header(":content-type", "application/json")
        var total = UInt32(12 + headers.count + payload.count + 4).bigEndian
        var headersLength = UInt32(headers.count).bigEndian
        var message = Data()
        withUnsafeBytes(of: &total) { message.append(contentsOf: $0) }
        withUnsafeBytes(of: &headersLength) { message.append(contentsOf: $0) }
        message.append(contentsOf: [0, 0, 0, 0])
        message.append(headers)
        message.append(payload)
        message.append(contentsOf: [0, 0, 0, 0])
        return message
    }

    private func chunkEvent(_ inner: [String: Any]) -> Data {
        let innerData = try! JSONSerialization.data(withJSONObject: inner)
        let payload = try! JSONSerialization.data(withJSONObject: ["bytes": innerData.base64EncodedString()])
        return eventMessage(type: "chunk", payload: payload)
    }

    func testBedrockStreamingDecodesTheBinaryEventStream() async throws {
        var stream = Data()
        stream.append(chunkEvent(["type": "message_start", "message": ["usage": ["input_tokens": 30]]]))
        stream.append(chunkEvent(["type": "content_block_delta", "delta": ["text": "Streamed "]]))
        stream.append(chunkEvent(["type": "content_block_delta", "delta": ["text": "from Bedrock"]]))
        stream.append(chunkEvent(["type": "message_delta", "usage": ["output_tokens": 5]]))
        stream.append(chunkEvent(["type": "message_stop"]))
        stream.append(eventMessage(type: "chunk", payload: Data("not json".utf8)))
        ProviderStub.enqueue(.data(stream, headers: ["Content-Type": "application/vnd.amazon.eventstream"]))

        let client = CloudModelClient()
        let reply = try await client.makeBedrockRequestStreaming(prompt: "p", model: "anthropic.claude-sonnet-4-6-v1:0",
                                                                 region: .usWest2, bearerToken: "t")
        XCTAssertEqual(reply, "Streamed from Bedrock")
        XCTAssertEqual(client.lastInputTokens, 30)
        XCTAssertEqual(client.lastOutputTokens, 5)
        XCTAssertTrue(sent.url.hasSuffix("/invoke-with-response-stream"))
        XCTAssertEqual(sent.header("Accept"), "application/vnd.amazon.eventstream")
    }

    func testBedrockStreamingOtherFamiliesAndExceptions() async throws {
        var stream = Data()
        stream.append(chunkEvent(["outputText": "titan "]))
        stream.append(chunkEvent(["generation": "llama"]))
        ProviderStub.enqueue(.data(stream))
        let reply = try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "amazon.titan-text-express-v1",
                                                                             region: .usEast1, bearerToken: "t")
        XCTAssertEqual(reply, "titan llama")

        let exception = eventMessage(type: "exception",
                                     payload: try JSONSerialization.data(withJSONObject: ["message": "Too many tokens"]))
        ProviderStub.enqueue(.data(exception))
        await expectError({ try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t") }) {
            XCTAssertEqual(self.apiMessage($0), "Bedrock API Error: Too many tokens")
        }

        ProviderStub.enqueue(.data(Data()))
        let empty = try await CloudModelClient().makeBedrockRequestStreaming(prompt: "p", model: "anthropic.x", region: .usEast1, bearerToken: "t")
        XCTAssertEqual(empty, "...")
    }

    func testBedrockValidationAndModelListing() async {
        let creds = AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK", sessionToken: nil)
        ProviderStub.enqueue(.json([:]))
        let validCreds = await CloudModelClient().validateBedrockCredentials(creds, region: .usEast1)
        XCTAssertTrue(validCreds)
        XCTAssertEqual(sent.url, "https://bedrock.us-east-1.amazonaws.com/foundation-models")
        XCTAssertTrue(sent.header("Authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)

        ProviderStub.enqueue(.text("", status: 403))
        let rejected = await CloudModelClient().validateBedrockBearerToken("bad", region: .usEast1)
        XCTAssertFalse(rejected)
        XCTAssertEqual(sent.header("Authorization"), "Bearer bad")

        ProviderStub.enqueue(.failure(URLError(.timedOut)))
        let offline = await CloudModelClient().validateBedrockCredentials(creds, region: .usEast1)
        XCTAssertFalse(offline)
        ProviderStub.enqueue(.failure(URLError(.timedOut)))
        let offlineBearer = await CloudModelClient().validateBedrockBearerToken("t", region: .usEast1)
        XCTAssertFalse(offlineBearer)

        BedrockModelCatalog.clear()
        ProviderStub.enqueue(.json(["modelSummaries": [
            ["modelId": "anthropic.claude-sonnet-4-6", "modelName": "Claude Sonnet 4.6", "providerName": "Anthropic"],
            ["modelId": "incomplete"],
        ]]), .json(["inferenceProfileSummaries": []]))
        let models = await CloudModelClient().fetchBedrockModels(bearerToken: "t", region: .usWest2)
        XCTAssertEqual(models.map(\.modelID), ["anthropic.claude-sonnet-4-6"])
        XCTAssertEqual(models.first?.provider, "Anthropic")
        let listed = ProviderStub.recorded.suffix(2).map(\.url)
        XCTAssertEqual(listed, ["https://bedrock.us-west-2.amazonaws.com/foundation-models?byOutputModality=TEXT",
                                "https://bedrock.us-west-2.amazonaws.com/inference-profiles?typeEquals=SYSTEM_DEFINED&maxResults=1000"])
        XCTAssertEqual(BedrockModelCatalog.cached(for: .usWest2), models, "the answer is cached for every picker")
        XCTAssertNil(BedrockModelCatalog.cached(for: .usEast1), "a cache is for the region it was fetched in")

        ProviderStub.enqueue(.json(["modelSummaries": []]))
        _ = await CloudModelClient().fetchBedrockModels(credentials: creds, region: .usEast1)
        XCTAssertTrue(ProviderStub.recorded.suffix(2).first?.header("Authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)
        XCTAssertEqual(BedrockModelCatalog.cached(for: .usWest2), models, "an empty answer never replaces a good list")

        ProviderStub.enqueue(.text("", status: 403))
        let rejected403 = await CloudModelClient().fetchBedrockModels(bearerToken: "t", region: .usWest2)
        XCTAssertEqual(rejected403, [])
        XCTAssertEqual(BedrockModelCatalog.cached(for: .usWest2), models, "nor does a failed one")

        let none = await CloudModelClient().fetchBedrockModels(region: .usEast1)
        XCTAssertEqual(none.count, 0, "no credentials means no request")
        ProviderStub.enqueue(.text("", status: 500))
        let failed = await CloudModelClient().fetchBedrockModels(bearerToken: "t", region: .usEast1)
        XCTAssertEqual(failed.count, 0)
        ProviderStub.enqueue(.text("{"))
        let garbage = await CloudModelClient().fetchBedrockModels(bearerToken: "t", region: .usEast1)
        XCTAssertEqual(garbage.count, 0)
    }

    // MARK: - Image generation

    func testOpenAIImageGenerationResolvesTheModelAndSavesBase64() async throws {
        UserDefaults.standard.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        UserDefaults.standard.set("1536x1024", forKey: "ImageGeneration_Size")
        UserDefaults.standard.set("high", forKey: "ImageGeneration_Quality")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        ProviderStub.enqueue(.json(["data": [["b64_json": png.base64EncodedString()]]]))
        let url = await CloudModelClient().generateImage(from: "a red fox", apiKey: "sk", provider: .openai)
        let file = try XCTUnwrap(url)
        defer { TempFileManager.shared.cleanup(file) }
        XCTAssertEqual(try Data(contentsOf: file), png)
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/images/generations")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["model"] as? String, "gpt-image-2", "a chat model selection falls back to the image line")
        XCTAssertEqual(json["size"] as? String, "1536x1024")
        XCTAssertEqual(json["quality"] as? String, "high")
        XCTAssertEqual(json["prompt"] as? String, "a red fox")

        UserDefaults.standard.set("gpt-image-2.5-flare", forKey: "SelectedOpenAIModel")
        UserDefaults.standard.set("auto", forKey: "ImageGeneration_Quality")
        ProviderStub.enqueue(.json(["data": [["url": "https://files.openai.com/img/1.png"]]]))
        let remote = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertEqual(remote?.absoluteString, "https://files.openai.com/img/1.png")
        XCTAssertEqual(sent.json?["model"] as? String, "gpt-image-2.5-flare", "a selected gpt-image model is used as-is")
        XCTAssertNil(sent.json?["quality"], "auto quality is not sent")
    }

    func testImageURLsFromUntrustedHostsAreRefused() async {
        for bad in ["https://evil.example.com/x.png", "http://files.openai.com/x.png"] {
            ProviderStub.enqueue(.json(["data": [["url": bad]]]))
            let url = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
            XCTAssertNil(url, bad)
        }
        ProviderStub.enqueue(.json(["data": [["b64_json": "@@not base64@@"]]]))
        let undecodable = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(undecodable)
        ProviderStub.enqueue(.json(["data": []]))
        let empty = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(empty)
        ProviderStub.enqueue(.json(["created": 1]))
        let noData = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(noData)
        ProviderStub.enqueue(.text("not json"))
        let garbage = await CloudModelClient().generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(garbage)
    }

    func testOpenAIImageEditIsMultipart() async throws {
        ProviderStub.enqueue(.json(["data": [["url": "https://oaidalleapiprodscus.blob.core.windows.net/a.png"]]]))
        let url = await CloudModelClient().generateImage(from: "make it night", apiKey: "sk", provider: .openai,
                                                         inputImageDataArray: [Data([0x89, 0x50]), Data([9])])
        XCTAssertEqual(url?.host, "oaidalleapiprodscus.blob.core.windows.net")
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/images/edits")
        XCTAssertTrue(sent.header("Content-Type")?.hasPrefix("multipart/form-data; boundary=Boundary-") == true)
        let text = String(decoding: sent.body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"prompt\"\r\n\r\nmake it night\r\n"))
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\ngpt-image-2\r\n"))
        XCTAssertTrue(text.contains("name=\"image\"; filename=\"image0.png\""))
        XCTAssertFalse(text.contains("image1.png"), "only the first image is uploaded")
    }

    func testImageGenerationErrorBodiesAreKeptForTheUser() async {
        let client = CloudModelClient()
        ProviderStub.enqueue(.json(["error": ["message": "Your request was rejected by the safety system.", "type": "image_generation_user_error", "code": "moderation_blocked"]], status: 400))
        let blocked = await client.generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(blocked)
        XCTAssertEqual(client.lastImageGenerationError, "Your request was rejected by the safety system.")

        ProviderStub.enqueue(.json(["message": "rate limited"], status: 429))
        _ = await client.generateImage(from: "x", apiKey: "sk", provider: .grok)
        XCTAssertEqual(client.lastImageGenerationError, "rate limited")

        ProviderStub.enqueue(.json(["detail": "?"], status: 500))
        _ = await client.generateImage(from: "x", apiKey: "sk", provider: .grok)
        XCTAssertEqual(client.lastImageGenerationError, "HTTP 500")

        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        let offline = await client.generateImage(from: "x", apiKey: "sk", provider: .openai)
        XCTAssertNil(offline)

        let unsupported = await client.generateImage(from: "x", apiKey: "sk", provider: .anthropic)
        XCTAssertNil(unsupported, "chat-only providers can't make images")
        XCTAssertNil(client.lastImageGenerationError, "each call starts with a clean error")
    }

    func testGrokImageGenerationAndEditing() async throws {
        UserDefaults.standard.removeObject(forKey: "SelectedGrokModel")
        UserDefaults.standard.set("16:9", forKey: "GrokImage_AspectRatio")
        UserDefaults.standard.set("2k", forKey: "GrokImage_Resolution")
        ProviderStub.enqueue(.json(["data": [["url": "https://imgen.x.ai/abc.jpg"]]]))
        let url = await CloudModelClient().generateImage(from: "a comet", apiKey: "xai", provider: .grok)
        XCTAssertEqual(url?.absoluteString, "https://imgen.x.ai/abc.jpg")
        XCTAssertEqual(sent.url, "https://api.x.ai/v1/images/generations")
        XCTAssertEqual(sent.header("Authorization"), "Bearer xai")
        var json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["model"] as? String, "grok-imagine-image")
        XCTAssertEqual(json["aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(json["resolution"] as? String, "2k")
        XCTAssertEqual(json["response_format"] as? String, "url")

        ProviderStub.enqueue(.json(["data": [["url": "https://assets.grok.com/e.jpg"]]]))
        _ = await CloudModelClient().generateImage(from: "edit", apiKey: "xai", provider: .grok, inputImageDataArray: [Data([1])])
        XCTAssertEqual(sent.url, "https://api.x.ai/v1/images/edits")
        json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["model"] as? String, "grok-imagine-image-2.0", "the retired quality model is served by 2.0")
        XCTAssertEqual((json["image"] as? [String: Any])?["type"] as? String, "image_url")

        ProviderStub.enqueue(.json(["data": [["url": "https://assets.grok.com/e.jpg"]]]))
        _ = await CloudModelClient().generateImage(from: "edit", apiKey: "xai", provider: .grok,
                                                   inputImageDataArray: [Data([1]), Data([2]), Data([3]), Data([4])])
        json = try XCTUnwrap(sent.json)
        XCTAssertNil(json["image"])
        XCTAssertEqual((json["images"] as? [[String: Any]])?.count, 3, "at most three reference images")
    }

    func testGeminiImageGenerationWritesTheInlineImage() async throws {
        UserDefaults.standard.set("gemini-3-pro-image", forKey: "SelectedGeminiModel")
        UserDefaults.standard.set("4:3", forKey: "GeminiImage_AspectRatio")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 7])
        ProviderStub.enqueue(.json(["candidates": [["content": ["parts": [
            ["text": "Here you go"],
            ["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]],
        ]]]]]))
        let url = await CloudModelClient().generateImage(from: "a lighthouse", apiKey: "AIza", provider: .gemini,
                                                         inputImageDataArray: [Data([5])])
        let file = try XCTUnwrap(url)
        defer { TempFileManager.shared.cleanup(file) }
        XCTAssertEqual(file.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: file), jpeg)
        XCTAssertEqual(sent.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image:generateContent")
        XCTAssertEqual(sent.header("x-goog-api-key"), "AIza")
        XCTAssertNil(sent.header("Authorization"))
        let json = try XCTUnwrap(sent.json)
        let config = try XCTUnwrap(json["generationConfig"] as? [String: Any])
        XCTAssertEqual(config["responseModalities"] as? [String], ["TEXT", "IMAGE"])
        XCTAssertEqual((config["imageConfig"] as? [String: Any])?["aspectRatio"] as? String, "4:3")
        let parts = (json["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2, "the reference image rides as inlineData")
    }

    func testGeminiImageGenerationFallbacksAndMisses() async {
        UserDefaults.standard.set("gemini-3.5-flash", forKey: "SelectedGeminiModel")
        ProviderStub.enqueue(.json(["candidates": [["content": ["parts": [["text": "I can't draw that"]]]]]]))
        let none = await CloudModelClient().generateImage(from: "x", apiKey: "k", provider: .gemini)
        XCTAssertNil(none)
        XCTAssertTrue(sent.url.contains("/models/gemini-3.1-flash-image:generateContent"),
                      "a chat model selection falls back to the default image model")

        ProviderStub.enqueue(.json(["candidates": []]))
        let noCandidates = await CloudModelClient().generateImage(from: "x", apiKey: "k", provider: .gemini)
        XCTAssertNil(noCandidates)

        ProviderStub.enqueue(.json(["candidates": [["content": ["parts": [["inlineData": ["mimeType": "image/png", "data": "%%%"]]]]]]]))
        let bad = await CloudModelClient().generateImage(from: "x", apiKey: "k", provider: .gemini)
        XCTAssertNil(bad)
    }

    // MARK: - Grok video

    func testGrokVideoPollsThroughEveryStatusShape() async throws {
        ProviderStub.enqueue(
            .json(["request_id": "req_9"]),
            .json(["status": "pending"]),
            .json([:], status: 202),
            .json(["video": ["duration": 5]]),
            .json(["state": "mystery"]),
            .json(["video": ["url": "https://vidgen.x.ai/out.mp4", "duration": 6, "aspect_ratio": "16:9", "resolution": "720p"]]),
            .data(Data("VIDEO".utf8))
        )
        var statuses: [String] = []
        let result = try await CloudModelClient().generateGrokVideoFromImage(
            prompt: "pan left", imageData: Data([0xFF]), apiKey: "xai", duration: 6,
            aspectRatio: "16:9", resolution: "720p") { statuses.append($0) }
        XCTAssertEqual(result.videoData, Data("VIDEO".utf8))
        XCTAssertEqual(result.videoUrl, "https://vidgen.x.ai/out.mp4")
        XCTAssertEqual(statuses, ["queued", "pending", "in_progress", "in_progress", "pending", "completed"])
        let create = try XCTUnwrap(ProviderStub.recorded.first?.json)
        XCTAssertEqual(create["model"] as? String, "grok-imagine-video")
        XCTAssertEqual(create["duration"] as? Int, 6)
        XCTAssertEqual(create["aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(create["resolution"] as? String, "720p")
        XCTAssertNotNil(create["image"])
        XCTAssertEqual(ProviderStub.recorded[1].url, "https://api.x.ai/v1/videos/req_9")
    }

    func testGrokVideoFailureShapes() async throws {
        ProviderStub.enqueue(.json(["request_id": "r"]), .json(["error": ["message": "moderated"]]))
        await expectError({ try await CloudModelClient().generateGrokVideoAndWait(prompt: "x", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "moderated")
        }
        ProviderStub.enqueue(.json(["request_id": "r"]), .json(["status": "completed"]))
        await expectError({ try await CloudModelClient().generateGrokVideoAndWait(prompt: "x", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["error": ["message": "bad duration"]], status: 400))
        await expectError({ try await CloudModelClient().createGrokVideo(prompt: "x", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Grok Video API Error: bad duration")
        }
        ProviderStub.enqueue(.text("", status: 500))
        await expectError({ try await CloudModelClient().createGrokVideo(prompt: "x", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.json(["id": "no request id"]))
        await expectError({ try await CloudModelClient().createGrokVideo(prompt: "x", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["error": ["message": "expired"]], status: 404))
        await expectError({ try await CloudModelClient().getGrokVideoStatus(requestId: "r", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Grok Video API Error: expired")
        }
        ProviderStub.enqueue(.text("", status: 500))
        await expectError({ try await CloudModelClient().getGrokVideoStatus(requestId: "r", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.text("[]"))
        await expectError({ try await CloudModelClient().getGrokVideoStatus(requestId: "r", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testGrokVideoDownloadOnlyFromXAIHosts() async throws {
        for bad in ["http://vidgen.x.ai/a.mp4", "https://x.ai.evil.com/a.mp4", "not a url"] {
            await expectError({ try await CloudModelClient().downloadGrokVideo(from: bad) }) { _ in }
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "no request goes to an untrusted host")
        ProviderStub.enqueue(.text("", status: 403))
        await expectError({ try await CloudModelClient().downloadGrokVideo(from: "https://api.x.ai/v/1.mp4") }) {
            XCTAssertEqual(self.httpCode($0), 403)
        }
    }

    // MARK: - Gemini Veo

    func testVeoOperationIsPolledThenDownloadedWithTheKey() async throws {
        ProviderStub.enqueue(
            .json(["name": "operations/abc"]),
            .json(["name": "operations/abc", "done": false, "metadata": ["state": "RUNNING"]]),
            .json(["name": "operations/abc", "done": false]),
            .json(["done": true, "response": ["generateVideoResponse": ["generatedSamples": [
                ["video": ["uri": "https://generativelanguage.googleapis.com/v1beta/files/xyz:download?alt=media"]],
            ]]]]),
            .data(Data("VEO".utf8))
        )
        var states: [String] = []
        let video = try await CloudModelClient().generateGeminiVideoAndWait(
            prompt: "sunrise", model: "veo-3.1-fast-generate-preview", apiKey: "AIza",
            aspectRatio: "9:16", resolution: "1080p", durationSeconds: 6, inputImageData: Data([1])) { states.append($0) }
        XCTAssertEqual(video, Data("VEO".utf8))
        XCTAssertEqual(states, ["queued", "RUNNING", "processing", "downloading"])
        let requests = ProviderStub.recorded
        XCTAssertEqual(requests[0].url, "https://generativelanguage.googleapis.com/v1beta/models/veo-3.1-fast-generate-preview:predictLongRunning")
        let body = try XCTUnwrap(requests[0].json)
        XCTAssertEqual((body["parameters"] as? [String: Any])?["durationSeconds"] as? Int, 6)
        XCTAssertNotNil(((body["instances"] as? [[String: Any]])?.first)?["referenceImage"])
        XCTAssertEqual(requests[1].url, "https://generativelanguage.googleapis.com/v1beta/operations/abc")
        XCTAssertEqual(requests[4].header("x-goog-api-key"), "AIza")
    }

    func testGeminiOmniVideoIsOneSynchronousInteraction() async throws {
        let clip = Data("OMNI".utf8)
        ProviderStub.enqueue(.json([
            "id": "v1_abc", "status": "completed", "model": "gemini-omni-1.1-flash",
            "steps": [
                ["type": "user_input", "content": [["type": "text", "text": "sunrise"]]],
                ["type": "thought", "content": [["type": "thought", "text": "…"]]],
                ["type": "model_output", "content": [["type": "video", "mime_type": "video/mp4", "data": clip.base64EncodedString()]]],
            ],
        ]))
        var states: [String] = []
        let video = try await CloudModelClient().generateGeminiVideoAndWait(
            prompt: "sunrise", model: "gemini-omni-1.1-flash", apiKey: "AIza",
            aspectRatio: "9:16", resolution: "1080p", durationSeconds: 6, inputImageData: Data([1])) { states.append($0) }
        XCTAssertEqual(video, clip)
        XCTAssertEqual(states, ["queued", "downloading"])
        let requests = ProviderStub.recorded
        XCTAssertEqual(requests.count, 1, "Omni returns the clip inline: nothing to poll, nothing to download")
        XCTAssertEqual(requests[0].url, "https://generativelanguage.googleapis.com/v1beta/interactions")
        XCTAssertEqual(requests[0].header("x-goog-api-key"), "AIza")
        let body = try XCTUnwrap(requests[0].json)
        XCTAssertEqual(body["model"] as? String, "gemini-omni-1.1-flash")
        let format = try XCTUnwrap(body["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "video")
        XCTAssertEqual(format["aspect_ratio"] as? String, "9:16")
        XCTAssertEqual(format["resolution"] as? String, "1080p")
        XCTAssertNil(format["duration"], "Omni has no duration parameter")
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["image", "text"])
        XCTAssertEqual(input[0]["data"] as? String, Data([1]).base64EncodedString())
        XCTAssertEqual(((body["generation_config"] as? [String: Any])?["video_config"] as? [String: Any])?["task"] as? String, "image_to_video")

        // URI delivery is downloaded like a Veo file
        ProviderStub.enqueue(
            .json(["status": "completed", "steps": [["type": "model_output", "content": [
                ["type": "video", "mime_type": "video/mp4", "uri": "https://generativelanguage.googleapis.com/v1beta/files/q:download?alt=media"]]]]]),
            .data(Data("FILE".utf8)))
        let fromFile = try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "gemini-omni-1.1-flash", apiKey: "k")
        XCTAssertEqual(fromFile, Data("FILE".utf8))

        ProviderStub.enqueue(.json(["error": ["message": "quota"]], status: 429))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "gemini-omni-1.1-flash", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Gemini Omni Error: quota")
        }
        ProviderStub.enqueue(.json(["status": "failed", "error": ["message": "unsafe"]]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "gemini-omni-1.1-flash", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Gemini Omni generation failed: unsafe")
        }
        ProviderStub.enqueue(.json(["status": "completed", "steps": [] as [[String: Any]]]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "gemini-omni-1.1-flash", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testVeoErrorPaths() async {
        ProviderStub.enqueue(.json(["error": ["message": "Veo not enabled"]], status: 403))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Gemini Veo Error: Veo not enabled")
        }
        ProviderStub.enqueue(.text("", status: 500))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.text("not json"))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["metadata": [:] as [String: Any]]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "No operation name returned from Veo 3.1 API")
        }
        ProviderStub.enqueue(.json(["name": "../../etc/passwd"]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), .text("", status: 500))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), .text("garbage"))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), .json(["done": true, "error": ["message": "safety"]]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Veo generation failed: safety")
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), .json(["done": true, "response": [:] as [String: Any]]))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testVeoRefusesToSendTheKeyToAnUntrustedDownloadHost() async {
        func done(_ uri: String) -> ProviderStub.Reply {
            .json(["done": true, "response": ["generateVideoResponse": ["generatedSamples": [["video": ["uri": uri]]]]]])
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), done("https://attacker.example/steal"))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Video download URL is not from a trusted Google domain")
        }
        XCTAssertEqual(ProviderStub.recorded.count, 2, "the key never went to the attacker's host")

        ProviderStub.reset()
        ProviderStub.enqueue(.json(["name": "operations/a"]), done("::bad uri::"))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            guard case ModelError.invalidURL = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["name": "operations/a"]), done("https://storage.googleapis.com/v.mp4"), .text("denied", status: 403))
        await expectError({ try await CloudModelClient().generateGeminiVideoAndWait(prompt: "x", model: "veo", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 403)
        }
    }

    // MARK: - API key checks

    func testKeyChecksDistinguishRejectedFromOutOfCreditFromUnreachable() async {
        let client = CloudModelClient()

        ProviderStub.enqueue(.json(["data": []]))
        var result = await client.checkOpenAIKey("  sk-good\n")
        XCTAssertEqual(result, .valid)
        XCTAssertEqual(sent.header("Authorization"), "Bearer sk-good", "the key is trimmed before it is sent")
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/models")

        ProviderStub.enqueue(.json(["error": ["message": "Incorrect API key provided"]], status: 401))
        result = await client.checkOpenAIKey("sk-bad")
        XCTAssertEqual(result, .rejected("Incorrect API key provided"))
        XCTAssertFalse(result.keyIsGood)

        ProviderStub.enqueue(.json(["error": "Your team has no credits"], status: 403))
        result = await client.checkGrokKey("xai")
        XCTAssertEqual(result, .outOfCredit("Your team has no credits"))
        XCTAssertTrue(result.keyIsGood)
        XCTAssertEqual(sent.request.url?.host, "api.x.ai")

        ProviderStub.enqueue(.json(["error": ["message": "You exceeded your current quota"]], status: 429))
        result = await client.checkOpenAIKey("sk")
        XCTAssertEqual(result, .outOfCredit("You exceeded your current quota"))

        ProviderStub.enqueue(.json(["error": ["message": "slow down"]], status: 429))
        result = await client.checkOpenAIKey("sk")
        XCTAssertEqual(result, .unreachable("rate limited — try again in a moment"))

        ProviderStub.enqueue(.json(["type": "error", "error": ["message": "Your credit balance is too low"]], status: 400))
        result = await client.checkAnthropicKey("sk-ant")
        XCTAssertEqual(result, .outOfCredit("Your credit balance is too low"))
        XCTAssertEqual(sent.header("x-api-key"), "sk-ant")
        XCTAssertEqual(sent.header("anthropic-version"), "2023-06-01")

        ProviderStub.enqueue(.json(["message": "internal"], status: 500))
        result = await client.checkGeminiKey("AIza")
        XCTAssertEqual(result, .unreachable("the provider answered 500 — internal"))
        XCTAssertEqual(sent.header("x-goog-api-key"), "AIza")

        ProviderStub.enqueue(.text("", status: 503))
        result = await client.checkGeminiKey("AIza")
        XCTAssertEqual(result, .unreachable("the provider answered 503"))

        ProviderStub.enqueue(.text("", status: 401))
        result = await client.checkAnthropicKey("x")
        XCTAssertEqual(result, .rejected("The provider rejected this key."))

        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        result = await client.checkOpenAIKey("sk")
        guard case .unreachable = result else { return XCTFail("\(result)") }
        XCTAssertTrue(result.explanation?.hasPrefix("Couldn't check: ") == true)

        let before = ProviderStub.recorded.count
        result = await client.checkGrokKey("   \n")
        XCTAssertEqual(result, .rejected("No key entered."))
        XCTAssertEqual(ProviderStub.recorded.count, before, "an empty key is never sent")
    }

    func testKeyCheckPresentationAndBooleanForms() async {
        XCTAssertNil(APIKeyCheck.valid.explanation)
        XCTAssertEqual(APIKeyCheck.rejected("r").explanation, "r")
        XCTAssertEqual(APIKeyCheck.outOfCredit("c").explanation, "c")
        XCTAssertEqual(Set([APIKeyCheck.valid, .rejected(""), .outOfCredit(""), .unreachable("")].map(\.symbol)).count, 4)

        let client = CloudModelClient()
        ProviderStub.enqueue(.json([:]), .text("", status: 401), .json([:]), .text("", status: 403))
        let openAI = await client.validateOpenAIKey("a")
        let grok = await client.validateGrokKey("b")
        let anthropic = await client.validateAnthropicKey("c")
        let gemini = await client.validateGeminiKey("d")
        XCTAssertEqual([openAI, grok, anthropic, gemini], [true, false, true, false])
    }
}
