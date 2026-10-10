//
//  ProviderRegressionTests.swift
//  AriTests
//
//  Bugs the provider wire tests turned up, pinned so they stay fixed.
//

import XCTest
@testable import Ari

final class ProviderRegressionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ProviderStub.install()
    }

    override func tearDown() {
        ProviderStub.uninstall()
        super.tearDown()
    }

    // MARK: Gemini streaming

    /// The Gemini stream reader decoded one byte at a time, and a lone byte of
    /// a multi-byte UTF-8 character is not a string — so every accented
    /// letter, CJK character and emoji was silently dropped from the reply.
    func testGeminiStreamingKeepsNonASCIIText() async throws {
        ProviderStub.enqueue(.text(#"[{"candidates":[{"content":{"parts":[{"text":"Café, 東京, naïve 👋"}]}}]}]"#))
        let reply = try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k")
        XCTAssertEqual(reply, "Café, 東京, naïve 👋")
    }

    /// Objects were split by counting braces, including braces inside string
    /// values. A streamed chunk of code is exactly where an unbalanced `{`
    /// shows up, and it swallowed that chunk and every one after it.
    func testGeminiStreamingIgnoresBracesInsideStrings() async throws {
        let body = """
        [{"candidates":[{"content":{"parts":[{"text":"func f() {"}]}}]}
        ,{"candidates":[{"content":{"parts":[{"text":"\\n    print(\\"}\\")\\n"}]}}]}
        ,{"candidates":[{"content":{"parts":[{"text":"}"}]}}]}
        ]
        """
        ProviderStub.enqueue(.text(body))
        let reply = try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k")
        XCTAssertEqual(reply, "func f() {\n    print(\"}\")\n}")
    }

    // MARK: Bedrock inference profiles

    /// A geographic inference-profile id ("us.meta.llama…") was routed by its
    /// "us." prefix rather than its vendor, so it got the Anthropic Messages
    /// body Llama/Titan/Mistral reject, and "us.anthropic.claude-opus-4-7…"
    /// slipped past the temperature gate that model 400s on.
    func testBedrockProfileIdsAreRoutedByTheirVendor() async throws {
        ProviderStub.enqueue(.json(["generation": "llama"]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "us.meta.llama3-1-70b-instruct-v1:0",
                                                            region: .usEast1, bearerToken: "t")
        XCTAssertNotNil(ProviderStub.last?.json?["prompt"], "Llama gets its prompt-template body")
        XCTAssertNil(ProviderStub.last?.json?["messages"])

        ProviderStub.enqueue(.json(["content": [["text": "claude"]]]))
        _ = try await CloudModelClient().makeBedrockRequest(prompt: "p", model: "eu.anthropic.claude-opus-4-7-v1:0",
                                                            region: .euWest1, bearerToken: "t")
        XCTAssertNotNil(ProviderStub.last?.json?["messages"])
        XCTAssertNil(ProviderStub.last?.json?["temperature"], "Opus 4.7 rejects temperature however it is addressed")
        XCTAssertEqual(ProviderStub.last?.request.url?.path, "/model/eu.anthropic.claude-opus-4-7-v1:0/invoke",
                      "the profile id itself is still sent unchanged")
    }

    // MARK: CRLF event streams

    /// Swift treats "\r\n" as ONE Character, so `firstIndex(of: "\n")` never
    /// finds the end of a CRLF-terminated SSE line. The line ran on into the
    /// next event and the JSON parser kept only the first object, silently
    /// dropping the event after every CRLF line — here, a tool call's name.
    func testGrokStreamingSplitsCRLFLines() async throws {
        let body = "data: {\"choices\":[{\"delta\":{\"content\":\"Checking\"}}]}\r\n\r\n"
            + "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"list_files\",\"arguments\":\"{}\"}}]}}]}\r\n\r\n"
            + "data: [DONE]\r\n\r\n"
        ProviderStub.enqueue(.text(body))
        let reply = try await CloudModelClient().makeGrokRequestStreaming(prompt: "p", model: "grok-4.5", apiKey: "k")
        XCTAssertTrue(reply.hasPrefix("Checking"), reply)
        XCTAssertTrue(reply.contains("list_files"), reply)
    }

    func testCustomEndpointStreamingSplitsCRLFLines() async throws {
        let body = "data: {\"model\":\"served\",\"choices\":[{\"delta\":{\"content\":\"one \"}}]}\r\n\r\n"
            + "data: {\"choices\":[{\"delta\":{\"content\":\"two\"}}]}\r\n\r\n"
            + "data: [DONE]\r\n\r\n"
        ProviderStub.enqueue(.text(body))
        let reply = try await CloudModelClient().makeCustomOpenAIRequestStreaming(prompt: "p", model: "m", baseURL: "localhost:1234")
        XCTAssertEqual(reply, "one two")
    }

    // MARK: Custom endpoint registry

    /// remove(id:) asked resolve() whether the selection pointed at the
    /// endpoint AFTER deleting it, and resolve() hands a dangling selection to
    /// the first remaining endpoint — so the stale selection always survived.
    func testRemovingAnEndpointClearsASelectionThatPointedAtIt() {
        let keys = [CustomEndpointRegistry.endpointsKey, CustomEndpointSettings.selectedModelKey]
        let saved = SavedDefaults(keys)
        defer { saved.restore() }
        CustomEndpointRegistry.endpoints = [
            CustomEndpoint(id: "reg-a", baseURL: "http://localhost:1234"),
            CustomEndpoint(id: "reg-b", baseURL: "http://localhost:8080"),
        ]
        CustomEndpointSettings.selectedModel = "reg-b::qwen3"
        CustomEndpointRegistry.remove(id: "reg-b")
        XCTAssertEqual(CustomEndpointSettings.selectedModel, "")

        CustomEndpointSettings.selectedModel = "reg-a::gemma"
        CustomEndpointRegistry.endpoints.append(CustomEndpoint(id: "reg-c", baseURL: "http://localhost:9090"))
        CustomEndpointRegistry.remove(id: "reg-c")
        XCTAssertEqual(CustomEndpointSettings.selectedModel, "reg-a::gemma", "other selections are left alone")
    }
}
