//
//  ProviderClientWireTests.swift
//  AriTests
//
//  The cloud provider clients driven end to end against StubURLProtocol
//  (PinnedSession.testOverride): what goes on the wire — endpoint, auth
//  header, body shape per provider — and how responses, SSE streams and error
//  bodies come back. No network, no real keys.
//

import XCTest
@testable import Ari

final class ProviderClientWireTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        PinnedSession.testOverride = URLSession(configuration: StubURLProtocol.configuration())
    }

    override func tearDown() {
        PinnedSession.testOverride = nil
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private var sent: StubURLProtocol.Recorded { StubURLProtocol.recorded.last! }

    private let history = [Ari.Chat(role: .user, content: "earlier question"), Ari.Chat(role: .bot, content: "earlier answer")]

    // MARK: OpenAI

    func testOpenAIRequestShapeAndResponse() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, [:], self.json(["choices": [["message": ["role": "assistant", "content": "  Paris.  "]]]]))
        }
        let image = Data([0xFF, 0xD8, 0xFF])
        let reply = try await CloudModelClient().makeOpenAIRequest(
            prompt: "Capital of France?", model: "gpt-5.5", apiKey: "sk-test",
            history: history, imageDataArray: [image], systemPrompt: "Be brief.")
        XCTAssertEqual(reply, "Paris.", "content is trimmed")

        XCTAssertEqual(sent.request.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let body = try XCTUnwrap(sent.json)
        XCTAssertEqual(body["model"] as? String, "gpt-5.5")
        XCTAssertEqual(body["temperature"] as? Double, 1.0, "GPT-5 models only accept temperature 1")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user", "assistant", "user"])
        XCTAssertTrue((messages[0]["content"] as? String)?.hasSuffix("Be brief.") == true)
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]], "images make the content a parts array")
        XCTAssertEqual(parts.first?["text"] as? String, "Capital of France?")
        XCTAssertEqual((parts.last?["image_url"] as? [String: Any])?["url"] as? String,
                       "data:image/jpeg;base64,\(image.base64EncodedString())")
    }

    func testOpenAINonGPT5UsesTemperature07AndPlainContent() async throws {
        StubURLProtocol.handler = { _, _ in (200, [:], self.json(["choices": [["message": ["content": "ok"]]]])) }
        _ = try await CloudModelClient().makeOpenAIRequest(prompt: "hi", model: "gpt-4.1", apiKey: "k",
                                                           imageDataArray: [Data([1])])
        let body = try XCTUnwrap(sent.json)
        XCTAssertEqual(body["temperature"] as? Double, 0.7)
        XCTAssertEqual((body["messages"] as? [[String: Any]])?.last?["content"] as? String, "hi",
                       "a model that cannot see images gets the text only")
    }

    func testOpenAIErrorBodyBecomesAReadableAPIError() async {
        StubURLProtocol.handler = { _, _ in
            (429, [:], self.json(["error": ["message": "Rate limit reached", "type": "requests", "code": "rate_limit"]]))
        }
        do {
            _ = try await CloudModelClient().makeOpenAIRequest(prompt: "x", model: "gpt-5.5", apiKey: "k")
            XCTFail("expected an error")
        } catch ModelError.apiError(let message) {
            XCTAssertTrue(message.contains("Rate limit reached"))
            XCTAssertTrue(message.contains("gpt-5.5"))
        } catch { XCTFail("wrong error \(error)") }
    }

    func testOpenAIUnexpectedShapeIsInvalidResponse() async {
        StubURLProtocol.handler = { _, _ in (200, [:], self.json(["choices": []])) }
        do {
            _ = try await CloudModelClient().makeOpenAIRequest(prompt: "x", model: "gpt-5.5", apiKey: "k")
            XCTFail("expected invalidResponse")
        } catch ModelError.invalidResponse {
        } catch { XCTFail("wrong error \(error)") }
    }

    func testOpenAIStreamingAccumulatesDeltasAndUsage() async throws {
        let sse = """
        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"content":"Hel"}}]}

        : keep-alive comment

        data: {"choices":[{"delta":{"content":"lo, wörld"}}]}

        data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3}}

        data: [DONE]

        """
        StubURLProtocol.handler = { _, _ in (200, ["Content-Type": "text/event-stream"], Data(sse.utf8)) }
        let client = CloudModelClient()
        let reply = try await client.makeOpenAIRequestStreaming(prompt: "hi", model: "gpt-5.5", apiKey: "k")
        XCTAssertEqual(reply, "Hello, wörld", "multi-byte UTF-8 across deltas survives")
        XCTAssertEqual(client.lastInputTokens, 12)
        XCTAssertEqual(client.lastOutputTokens, 3)
        let body = try XCTUnwrap(sent.json)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["stream_options"] as? [String: Any])?["include_usage"] as? Bool, true)
        let output = await MainActor.run { client.output }
        XCTAssertEqual(output, "Hello, wörld")
    }

    func testOpenAIStreamingErrorStatusReadsTheErrorBody() async {
        StubURLProtocol.handler = { _, _ in (401, [:], self.json(["error": ["message": "Incorrect API key provided"]])) }
        do {
            _ = try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "x", model: "gpt-5.5", apiKey: "bad")
            XCTFail("expected an error")
        } catch ModelError.apiError(let message) {
            XCTAssertTrue(message.contains("Incorrect API key"))
        } catch { XCTFail("wrong error \(error)") }
    }

    // MARK: Anthropic

    func testAnthropicRequestShapeAndResponse() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, [:], self.json(["content": [["type": "text", "text": "Bonjour"]]]))
        }
        let reply = try await CloudModelClient().makeAnthropicRequest(
            prompt: "Say hi in French", model: "claude-haiku-4-5", apiKey: "sk-ant-test",
            history: history, imageDataArray: [Data([7, 7])], systemPrompt: "Be warm.")
        XCTAssertEqual(reply, "Bonjour")

        XCTAssertEqual(sent.request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(sent.json)
        XCTAssertTrue((body["system"] as? String)?.hasSuffix("Be warm.") == true, "system is top-level, not a message")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let source = try XCTUnwrap(parts.last?["source"] as? [String: Any])
        XCTAssertEqual(source["type"] as? String, "base64")
        XCTAssertEqual(source["data"] as? String, Data([7, 7]).base64EncodedString())
        XCTAssertNotNil(body["max_tokens"])
    }

    func testAnthropicTemperatureOnlyForModelsThatAcceptIt() async throws {
        StubURLProtocol.handler = { _, _ in (200, [:], self.json(["content": [["type": "text", "text": "x"]]])) }
        for model in ["claude-3-5-haiku-latest", "claude-opus-4-7"] {
            _ = try await CloudModelClient().makeAnthropicRequest(prompt: "p", model: model, apiKey: "k")
            let hasTemperature = sent.json?["temperature"] != nil
            XCTAssertEqual(hasTemperature, !CloudModelClient.anthropicModelRejectsTemperature(model),
                           "\(model): sending temperature to a model that rejects it is a 400")
        }
        XCTAssertTrue(CloudModelClient.anthropicModelRejectsTemperature("claude-opus-4-7"))
    }

    func testAnthropicHTTPErrorIsTyped() async {
        StubURLProtocol.handler = { _, _ in (529, [:], Data()) }
        do {
            _ = try await CloudModelClient().makeAnthropicRequest(prompt: "p", model: "claude-haiku-4-5", apiKey: "k")
            XCTFail("expected an error")
        } catch ModelError.httpError(let code) {
            XCTAssertEqual(code, 529)
        } catch { XCTFail("wrong error \(error)") }
    }

    // MARK: Gemini

    func testGeminiRequestShapeResponseAndUsage() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, [:], self.json([
                "candidates": [["content": ["parts": [["text": "Hello "], ["text": "there"]]]]],
                "usageMetadata": ["promptTokenCount": 5, "candidatesTokenCount": 2],
            ]))
        }
        let client = CloudModelClient()
        let reply = try await client.makeGeminiRequest(prompt: "hi", model: "gemini-2.5-flash", apiKey: "AIza-test",
                                                        history: history)
        XCTAssertEqual(reply, "Hello there", "every text part is joined")
        XCTAssertEqual(client.lastInputTokens, 5)
        XCTAssertEqual(client.lastOutputTokens, 2)

        XCTAssertEqual(sent.request.url?.absoluteString,
                       "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-test")
        XCTAssertFalse(sent.request.url!.absoluteString.contains("AIza"), "the key must never ride in the URL")
        let body = try XCTUnwrap(sent.json)
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.map { $0["role"] as? String }, ["user", "model", "user"], "assistant is 'model' on Gemini")
        XCTAssertNotNil((body["systemInstruction"] as? [String: Any])?["parts"])
    }

    func testGeminiErrorMessageIsSurfaced() async {
        StubURLProtocol.handler = { _, _ in (400, [:], self.json(["error": ["message": "API key not valid"]])) }
        do {
            _ = try await CloudModelClient().makeGeminiRequest(prompt: "p", model: "gemini-2.5-pro", apiKey: "bad")
            XCTFail("expected an error")
        } catch ModelError.apiError(let message) {
            XCTAssertTrue(message.contains("API key not valid"))
        } catch { XCTFail("wrong error \(error)") }
    }

    // MARK: Grok

    func testGrokRequestTargetsXAIAndReportsUsage() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, [:], self.json(["choices": [["message": ["content": "Grokked"]]],
                                  "usage": ["prompt_tokens": 9, "completion_tokens": 1]]))
        }
        let client = CloudModelClient()
        let reply = try await client.makeGrokRequest(prompt: "hi", model: "grok-4", apiKey: "xai-test")
        XCTAssertEqual(reply, "Grokked")
        XCTAssertEqual(client.lastInputTokens, 9)
        XCTAssertEqual(sent.request.url?.host, "api.x.ai")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer xai-test")
        XCTAssertEqual(sent.json?["model"] as? String, "grok-4")
    }

    func testGrokErrorMessageIsSurfaced() async {
        StubURLProtocol.handler = { _, _ in (403, [:], self.json(["error": ["message": "team has no credits"]])) }
        do {
            _ = try await CloudModelClient().makeGrokRequest(prompt: "p", model: "grok-4", apiKey: "k")
            XCTFail("expected an error")
        } catch ModelError.apiError(let message) {
            XCTAssertTrue(message.contains("no credits"))
        } catch { XCTFail("wrong error \(error)") }
    }

    func testNativeToolCallsAreMergedIntoTheReply() {
        let merged = CloudModelClient.mergeContentWithNativeToolCalls(
            content: "Let me check.",
            toolCalls: [["function": ["name": "read_file", "arguments": "{\"path\":\"a.swift\"}"]]])
        XCTAssertTrue(merged.hasPrefix("Let me check."))
        XCTAssertTrue(merged.contains("read_file"))
        XCTAssertTrue(merged.contains("a.swift"))
        XCTAssertEqual(CloudModelClient.mergeContentWithNativeToolCalls(content: "plain", toolCalls: []), "plain")
    }
}
