//
//  ProviderStreamingWireTests.swift
//  AriTests
//
//  The streaming halves of the cloud clients, and the request shapes
//  ProviderClientWireTests doesn't reach: OpenAI's Responses API (the pro
//  reasoning models), native tool calls streamed in pieces, Anthropic's event
//  stream, Grok's tolerant SSE reader, Gemini's brace-matched JSON array, and
//  every error path that turns a provider's body into a readable message.
//
//  Bodies arrive through ProviderStub in 7-byte chunks, so every event, every
//  JSON object and every multi-byte character is split across reads.
//

import XCTest
@testable import Ari

final class ProviderStreamingWireTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ProviderStub.install()
    }

    override func tearDown() {
        ProviderStub.uninstall()
        super.tearDown()
    }

    private var sent: ProviderStub.Recorded { ProviderStub.last! }

    private func sse(_ events: [String]) -> String {
        events.map { "data: \($0)\n\n" }.joined()
    }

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

    // MARK: - OpenAI Responses API (pro models)

    func testProModelsUseTheResponsesAPIWithImagesAsInputImageParts() async throws {
        ProviderStub.enqueue(.json(["output": [
            ["type": "reasoning", "summary": []],
            ["type": "message", "content": [["type": "output_text", "text": "  Deep answer.  "]]],
        ]]))
        let image = Data([1, 2, 3])
        let reply = try await CloudModelClient().makeOpenAIRequest(
            prompt: "Prove it", model: "gpt-5.4-pro", apiKey: "sk-pro",
            history: [Ari.Chat(role: .user, content: "q"), Ari.Chat(role: .bot, content: "a")],
            imageData: image, systemPrompt: "Rigor.")
        XCTAssertEqual(reply, "Deep answer.")
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/responses")
        XCTAssertEqual(sent.header("Authorization"), "Bearer sk-pro")
        let body = try XCTUnwrap(sent.json)
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertNil(body["temperature"], "the Responses API call carries no temperature")
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["role"] as? String }, ["system", "user", "assistant", "user"])
        XCTAssertTrue((input[0]["content"] as? String)?.hasSuffix("Rigor.") == true)
        let parts = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.first?["type"] as? String, "input_text")
        XCTAssertEqual(parts.last?["type"] as? String, "input_image")
        XCTAssertEqual(parts.last?["image_url"] as? String, "data:image/jpeg;base64,\(image.base64EncodedString())",
                       "a lone imageData is used when imageDataArray is empty")
    }

    func testResponsesAPIErrorsAndUnreadableOutput() async {
        ProviderStub.enqueue(.json(["error": ["message": "model overloaded"]], status: 503))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "OpenAI Responses API Error: model overloaded (Model: gpt-5.2-pro)")
        }
        ProviderStub.enqueue(.text("gateway timeout", status: 504))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 504)
        }
        ProviderStub.enqueue(.json(["output": [["type": "message", "content": [["type": "refusal"]]]]]))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["id": "resp_1"]))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        ProviderStub.enqueue(.json(["not", "an", "object"]))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testResponsesAPIStreamingShowsProgressThenTheText() async throws {
        let body = sse([
            #"{"type":"response.created"}"#,
            #"{"type":"response.in_progress"}"#,
            #"{"type":"response.reasoning_summary_text.delta","delta":"thinking"}"#,
            #"{"type":"response.output_text.delta","delta":"Δ = "}"#,
            "not json at all",
            #"{"type":"response.output_text.delta","delta":"b² − 4ac"}"#,
            #"{"type":"response.completed"}"#,
            "[DONE]",
        ])
        ProviderStub.enqueue(.text(body, headers: ["Content-Type": "text/event-stream"]))
        let client = CloudModelClient()
        let reply = try await client.makeOpenAIRequestStreaming(prompt: "discriminant?", model: "gpt-5.4-pro", apiKey: "k",
                                                                imageDataArray: [Data([9])])
        XCTAssertEqual(reply, "Δ = b² − 4ac", "multi-byte characters split across 7-byte reads survive")
        let output = await MainActor.run { client.output }
        XCTAssertEqual(output, "Δ = b² − 4ac")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/responses")
        let parts = (json["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)
    }

    func testResponsesAPIStreamingWithNoTextReturnsEllipsis() async throws {
        ProviderStub.enqueue(.text(sse([#"{"type":"response.created"}"#, "[DONE]"])))
        let reply = try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "p", model: "gpt-5.2-pro", apiKey: "k")
        XCTAssertEqual(reply, "...")
    }

    func testResponsesAPIStreamingErrors() async {
        ProviderStub.enqueue(.json(["error": ["message": "quota"]], status: 429))
        await expectError({ try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "OpenAI Responses API Error: quota (Model: gpt-5.2-pro)")
        }
        ProviderStub.enqueue(.text("", status: 502))
        await expectError({ try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "p", model: "gpt-5.2-pro", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 502)
        }
    }

    // MARK: - OpenAI chat completions

    func testOpenAIStreamingAssemblesNativeToolCallsAndSendsTheToolSchema() async throws {
        let body = sse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"pa"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\":\"main.swift\"}"}}]}}]}"#,
            "[DONE]",
        ])
        ProviderStub.enqueue(.text(body))
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "read_file", "parameters": [:] as [String: Any]]]]
        let client = CloudModelClient()
        let reply = try await client.makeOpenAIRequestStreaming(prompt: "open main", model: "gpt-4.1", apiKey: "k", tools: tools)
        XCTAssertTrue(reply.contains("read_file"), reply)
        XCTAssertTrue(reply.contains("main.swift"), "argument fragments are stitched together: \(reply)")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["tool_choice"] as? String, "auto")
        XCTAssertEqual(json["parallel_tool_calls"] as? Bool, true)
        XCTAssertEqual((json["tools"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(json["temperature"] as? Double, 0.7)
    }

    func testOpenAIStreamingReplaysEarlierImagesForVisionModelsOnly() async throws {
        let old = Data([0xAB])
        let history = [Ari.Chat(role: .user, content: "what is this?", imageDataArray: [old]), Ari.Chat(role: .bot, content: "a cat")]

        ProviderStub.enqueue(.text(sse([#"{"choices":[{"delta":{"content":"tabby"}}]}"#, "[DONE]"])))
        _ = try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "which breed?", model: "gpt-5.5", apiKey: "k", history: history)
        var messages = try XCTUnwrap(sent.json?["messages"] as? [[String: Any]])
        let replayed = try XCTUnwrap(messages[1]["content"] as? [[String: Any]], "earlier image goes back as a content block")
        XCTAssertEqual((replayed.last?["image_url"] as? [String: Any])?["url"] as? String,
                       "data:image/jpeg;base64,\(old.base64EncodedString())")

        ProviderStub.enqueue(.text(sse([#"{"choices":[{"delta":{"content":"tabby"}}]}"#, "[DONE]"])))
        _ = try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "which breed?", model: "gpt-4.1", apiKey: "k", history: history)
        messages = try XCTUnwrap(sent.json?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[1]["content"] as? String, "what is this?", "a non-vision model gets text only")
    }

    func testOpenAIStreamingWithNothingReturnsEllipsisAndNonJSONErrorIsHTTP() async throws {
        ProviderStub.enqueue(.text(sse(["[DONE]"])))
        let reply = try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "p", model: "gpt-5.5", apiKey: "k")
        XCTAssertEqual(reply, "...")

        ProviderStub.enqueue(.text("<html>bad gateway</html>", status: 502))
        await expectError({ try await CloudModelClient().makeOpenAIRequestStreaming(prompt: "p", model: "gpt-5.5", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 502)
        }
    }

    func testOpenAINonStreamingNonJSONErrorIsHTTPAndGarbageBodyThrows() async {
        ProviderStub.enqueue(.text("oops", status: 500))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.5", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.json(["choices"]))
        await expectError({ try await CloudModelClient().makeOpenAIRequest(prompt: "p", model: "gpt-5.5", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Anthropic

    func testAnthropicStreamingReadsTheEventStreamAndUsage() async throws {
        let body = """
        event: message_start
        data: {"type":"message_start","message":{"usage":{"input_tokens":42}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0}

        event: ping
        data: {"type":"ping"}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Héllo"}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":", world"}}

        event: message_delta
        data: {"type":"message_delta","usage":{"output_tokens":7}}

        event: message_stop
        data: {"type":"message_stop"}

        """
        ProviderStub.enqueue(.text(body))
        let client = CloudModelClient()
        let past = Data([0x01, 0x02])
        let reply = try await client.makeAnthropicRequestStreaming(
            prompt: "greet", model: "claude-opus-5", apiKey: "sk-ant",
            history: [Ari.Chat(role: .user, content: "look", imageDataArray: [past]), Ari.Chat(role: .bot, content: "seen")],
            imageDataArray: [Data([0x03])], systemPrompt: "Warm.", maxTokens: 16_000)
        XCTAssertEqual(reply, "Héllo, world")
        XCTAssertEqual(client.lastInputTokens, 42)
        XCTAssertEqual(client.lastOutputTokens, 7)

        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["max_tokens"] as? Int, 16_000, "a caller's larger budget is honoured")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertNil(json["temperature"], "claude-opus-5 rejects temperature")
        XCTAssertTrue((json["system"] as? String)?.hasSuffix("Warm.") == true)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        let firstTurn = try XCTUnwrap(messages[0]["content"] as? [[String: Any]], "earlier images ride along")
        XCTAssertEqual((firstTurn.last?["source"] as? [String: Any])?["data"] as? String, past.base64EncodedString())
        XCTAssertEqual(messages[1]["content"] as? String, "seen")
    }

    func testAnthropicStreamingDefaultsAndErrors() async throws {
        ProviderStub.enqueue(.text(sse([#"{"type":"message_stop"}"#])))
        let reply = try await CloudModelClient().makeAnthropicRequestStreaming(prompt: "p", model: "claude-3-5-haiku-latest", apiKey: "k")
        XCTAssertEqual(reply, "...")
        XCTAssertEqual(sent.json?["max_tokens"] as? Int, 4096)
        XCTAssertEqual(sent.json?["temperature"] as? Double, 0.7)

        ProviderStub.enqueue(.json(["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]], status: 529))
        await expectError({ try await CloudModelClient().makeAnthropicRequestStreaming(prompt: "p", model: "claude-sonnet-5", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Anthropic API Error: Overloaded (Model: claude-sonnet-5)")
        }
        ProviderStub.enqueue(.text("", status: 401))
        await expectError({ try await CloudModelClient().makeAnthropicRequestStreaming(prompt: "p", model: "claude-sonnet-5", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 401)
        }
    }

    func testAnthropicNonStreamingUsesASingleImageAndRejectsOddShapes() async throws {
        ProviderStub.enqueue(.json(["content": [["type": "text", "text": " ok "]]]))
        let reply = try await CloudModelClient().makeAnthropicRequest(prompt: "p", model: "claude-sonnet-5", apiKey: "k",
                                                                      imageData: Data([5]))
        XCTAssertEqual(reply, "ok")
        let parts = sent.json.flatMap { ($0["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]] }
        XCTAssertEqual(parts?.count, 2)

        ProviderStub.enqueue(.json(["content": []]))
        await expectError({ try await CloudModelClient().makeAnthropicRequest(prompt: "p", model: "claude-sonnet-5", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testTemperatureGateCoversEveryFamilyThatRejectsIt() {
        for model in ["claude-opus-4-6-thinking", "claude-opus-4-8", "claude-sonnet-4-7", "claude-sonnet-4-8",
                      "claude-sonnet-5", "Claude-Fable-5-1", "claude-mythos-5", "claude-opus-5",
                      "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-6"] {
            XCTAssertTrue(CloudModelClient.anthropicModelRejectsTemperature(model), model)
        }
        for model in ["claude-sonnet-4-6", "claude-haiku-4-5-20251001", "claude-opus-4-5-20251101", "claude-3-5-haiku-latest", ""] {
            XCTAssertFalse(CloudModelClient.anthropicModelRejectsTemperature(model), model)
        }
    }

    // MARK: - Grok

    func testGrokNonStreamingSendsVisionPartsToolsAndMergesToolCalls() async throws {
        let visionModel = try XCTUnwrap(ModelSelectionHelper.grokVisionChatModels.sorted().first)
        ProviderStub.enqueue(.json(["choices": [["message": [
            "content": "Checking.",
            "tool_calls": [["id": "c1", "type": "function", "function": ["name": "list_files", "arguments": "{\"path\":\".\"}"]]],
        ]]]]))
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "list_files"]]]
        let reply = try await CloudModelClient().makeGrokRequest(
            prompt: "what's here?", model: visionModel, apiKey: "xai", imageDataArray: [Data([7])],
            systemPrompt: "Be terse.", tools: tools)
        XCTAssertTrue(reply.hasPrefix("Checking."))
        XCTAssertTrue(reply.contains("list_files"))
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual(json["tool_choice"] as? String, "auto")
        XCTAssertEqual(json["parallel_tool_calls"] as? Bool, true)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["content"] as? String, "You are Grok, a helpful AI assistant.\n\nBe terse.")
        XCTAssertNotNil(messages.last?["content"] as? [[String: Any]], "vision chat models get image parts")
    }

    func testGrokImagineModelsNeverReceiveImageParts() async throws {
        ProviderStub.enqueue(.json(["choices": [["message": ["content": "x"]]]]))
        _ = try await CloudModelClient().makeGrokRequest(prompt: "p", model: "grok-imagine-image", apiKey: "k", imageData: Data([1]))
        let last = (sent.json?["messages"] as? [[String: Any]])?.last
        XCTAssertEqual(last?["content"] as? String, "p")
    }

    func testGrokNonStreamingErrorShapes() async {
        ProviderStub.enqueue(.text("nope", status: 500))
        await expectError({ try await CloudModelClient().makeGrokRequest(prompt: "p", model: "grok-4.5", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.json(["choices": []]))
        await expectError({ try await CloudModelClient().makeGrokRequest(prompt: "p", model: "grok-4.5", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    func testGrokStreamingToleratesCRLFNoSpaceDataAndToolDeltas() async throws {
        let body = [
            "data:{\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"}}]}\r\n\r\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t\",\"type\":\"function\",\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"q\\\":\"}}]}}]}\r\n\r\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"TODO\\\"}\"}}]}}]}\n\n",
            ": comment line\n",
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":4}}\n\n",
            "data: [DONE]\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"after done is ignored\"}}]}\n\n",
        ].joined()
        ProviderStub.enqueue(.text(body))
        let client = CloudModelClient()
        let reply = try await client.makeGrokRequestStreaming(prompt: "find todos", model: "grok-4.6", apiKey: "k",
                                                              tools: [["type": "function"]])
        XCTAssertTrue(reply.contains("grep"), reply)
        XCTAssertTrue(reply.contains("TODO"), reply)
        XCTAssertFalse(reply.contains("after done"))
        XCTAssertEqual(client.lastInputTokens, 11)
        XCTAssertEqual(client.lastOutputTokens, 4)
        XCTAssertEqual(sent.json?["stream"] as? Bool, true)
    }

    func testGrokStreamingAcceptsAFullMessageAndAnUnterminatedLastLine() async throws {
        // Some gateways answer a "stream" with one complete message object and
        // never send a trailing newline or [DONE].
        let body = #"data: {"choices":[{"message":{"content":"Whole answer","tool_calls":[{"function":{"name":"ls","arguments":"{}"}}]}}]}"#
        ProviderStub.enqueue(.text(body))
        let reply = try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k",
                                                                          imageDataArray: [Data([1])])
        XCTAssertTrue(reply.hasPrefix("Whole answer"), reply)
        XCTAssertTrue(reply.contains("ls"))
        let last = (sent.json?["messages"] as? [[String: Any]])?.last
        XCTAssertNotNil(last?["content"] as? [[String: Any]], "grok-4.5 is a vision chat model")
    }

    func testGrokStreamingNoSpaceUnterminatedTailAndEmptyReply() async throws {
        ProviderStub.enqueue(.text(#"data:{"choices":[{"delta":{"content":"tail"}}]}"#))
        let reply = try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k")
        XCTAssertEqual(reply, "tail")

        ProviderStub.enqueue(.text("data: [DONE]\n\n"))
        let empty = try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k")
        XCTAssertEqual(empty, "...")
    }

    func testGrokStreamingErrors() async {
        ProviderStub.enqueue(.json(["error": ["message": "spending limit reached"]], status: 403))
        await expectError({ try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Grok API Error: spending limit reached (Model: grok-4.5)")
        }
        ProviderStub.enqueue(.text("", status: 503))
        await expectError({ try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 503)
        }
    }

    // MARK: - Gemini

    func testGeminiStreamingParsesObjectsSplitAcrossReads() async throws {
        let body = """
        [{"candidates":[{"content":{"parts":[{"text":"Bon"}]}}],"usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":1}}
        ,{"candidates":[{"content":{"parts":[{"text":"jour {braces} ok"}]}}],"usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":5}}
        ]
        """
        ProviderStub.enqueue(.text(body))
        let client = CloudModelClient()
        let reply = try await client.makeGeminiRequestStreaming(
            prompt: "hello in French", model: "gemini-3.5-flash", apiKey: "AIza",
            history: [Ari.Chat(role: .user, content: "hi"), Ari.Chat(role: .bot, content: "hey")],
            imageDataArray: [Data([4])], systemPrompt: "Short.", maxTokens: 999)
        XCTAssertEqual(reply, "Bonjour {braces} ok")
        XCTAssertEqual(client.lastInputTokens, 3)
        XCTAssertEqual(client.lastOutputTokens, 5)
        XCTAssertEqual(sent.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash:streamGenerateContent")
        XCTAssertEqual(sent.header("x-goog-api-key"), "AIza")
        let json = try XCTUnwrap(sent.json)
        XCTAssertEqual((json["generationConfig"] as? [String: Any])?["maxOutputTokens"] as? Int, 999)
        let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.map { $0["role"] as? String }, ["user", "model", "user"])
        let parts = try XCTUnwrap(contents.last?["parts"] as? [[String: Any]])
        XCTAssertEqual((parts.last?["inline_data"] as? [String: Any])?["mime_type"] as? String, "image/jpeg")
    }

    func testGeminiStreamingInBandErrorEmptyStreamAndHTTPErrors() async {
        ProviderStub.enqueue(.text(#"[{"error":{"code":400,"message":"Request contains an invalid argument."}}]"#))
        await expectError({ try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Gemini: Request contains an invalid argument.")
        }

        ProviderStub.enqueue(.text("[]"))
        let reply = try? await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k")
        XCTAssertEqual(reply, "...")

        ProviderStub.enqueue(.json(["error": ["message": "API key expired"]], status: 400))
        await expectError({ try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k") }) {
            XCTAssertEqual(self.apiMessage($0), "Gemini API Error: API key expired (Model: gemini-3.5-flash)")
        }
        ProviderStub.enqueue(.text("busy", status: 503))
        await expectError({ try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 503)
        }
    }

    func testGeminiNonStreamingImagesAndErrorShapes() async throws {
        ProviderStub.enqueue(.json(["candidates": [["content": ["parts": [["text": "seen"]]]]]]))
        let reply = try await CloudModelClient().makeGeminiRequest(prompt: "p", model: "gemini-3.5-flash", apiKey: "k",
                                                                   imageData: Data([8]), systemPrompt: "S")
        XCTAssertEqual(reply, "seen")
        let parts = (sent.json?["contents"] as? [[String: Any]])?.last?["parts"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)

        ProviderStub.enqueue(.text("down", status: 500))
        await expectError({ try await CloudModelClient().makeGeminiRequest(prompt: "p", model: "gemini-3.5-flash", apiKey: "k") }) {
            XCTAssertEqual(self.httpCode($0), 500)
        }
        ProviderStub.enqueue(.json(["promptFeedback": ["blockReason": "SAFETY"]]))
        await expectError({ try await CloudModelClient().makeGeminiRequest(prompt: "p", model: "gemini-3.5-flash", apiKey: "k") }) {
            guard case ModelError.invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }
}
