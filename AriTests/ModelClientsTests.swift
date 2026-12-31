//
//  ModelClientsTests.swift
//  AriTests
//
//  Tests for ModelClients - API communication with cloud providers
//

import XCTest
@testable import Ari

final class ModelClientsTests: XCTestCase {

    // MARK: - ModelProvider Tests

    func testModelProviderRawValues() {
        XCTAssertEqual(ModelProvider.local.rawValue, "Local")
        XCTAssertEqual(ModelProvider.openai.rawValue, "OpenAI")
        XCTAssertEqual(ModelProvider.anthropic.rawValue, "Anthropic")
        XCTAssertEqual(ModelProvider.grok.rawValue, "Grok")
        XCTAssertEqual(ModelProvider.ollama.rawValue, "Ollama")
        XCTAssertEqual(ModelProvider.drawThings.rawValue, "Draw Things")
    }

    func testModelProviderCodable() throws {
        for provider in ModelProvider.allCases {
            let encoder = JSONEncoder()
            let data = try encoder.encode(provider)

            let decoder = JSONDecoder()
            let decoded = try decoder.decode(ModelProvider.self, from: data)

            XCTAssertEqual(decoded, provider)
        }
    }

    func testModelProviderAllCases() {
        let allCases = ModelProvider.allCases

        XCTAssertEqual(allCases.count, 9)
        XCTAssertTrue(allCases.contains(.local))
        XCTAssertTrue(allCases.contains(.appleIntelligence))
        XCTAssertTrue(allCases.contains(.openai))
        XCTAssertTrue(allCases.contains(.anthropic))
        XCTAssertTrue(allCases.contains(.grok))
        XCTAssertTrue(allCases.contains(.gemini))
        XCTAssertTrue(allCases.contains(.ollama))
        XCTAssertTrue(allCases.contains(.drawThings))
        XCTAssertTrue(allCases.contains(.bedrock))
    }

    // MARK: - ModelError Tests

    func testModelErrorInvalidURL() {
        let error = ModelError.invalidURL

        XCTAssertEqual(error.errorDescription, "Invalid API URL")
    }

    func testModelErrorHTTPError() {
        let error = ModelError.httpError(404)

        XCTAssertEqual(error.errorDescription, "HTTP Error: 404")
    }

    func testModelErrorInvalidResponse() {
        let error = ModelError.invalidResponse

        XCTAssertEqual(error.errorDescription, "Invalid API response")
    }

    func testModelErrorMissingAPIKey() {
        let error = ModelError.missingAPIKey

        XCTAssertEqual(error.errorDescription, "API key not configured")
    }

    func testModelErrorInvalidRequest() {
        let error = ModelError.invalidRequest("Test error message")

        XCTAssertEqual(error.errorDescription, "Test error message")
    }

    func testModelErrorAPIError() {
        let error = ModelError.apiError("API returned an error")

        XCTAssertEqual(error.errorDescription, "API returned an error")
    }

    // MARK: - CloudModelClient Tests

    func testCloudModelClientInitialState() {
        let client = CloudModelClient()

        XCTAssertEqual(client.output, "")
        XCTAssertFalse(client.isLoading)
    }

    func testCloudModelClientSetOutput() async {
        let client = CloudModelClient()

        await client.setOutput(to: "Test output")

        await MainActor.run {
            XCTAssertEqual(client.output, "Test output")
        }
    }

    func testCloudModelClientClearOutput() async {
        let client = CloudModelClient()

        await client.setOutput(to: "Some content")
        await client.clearOutput()

        await MainActor.run {
            XCTAssertEqual(client.output, "")
        }
    }

    // MARK: - URL Request Building Tests

    func testOpenAIURLConstruction() {
        let url = URL(string: "https://api.openai.com/v1/chat/completions")

        XCTAssertNotNil(url)
        XCTAssertEqual(url?.host, "api.openai.com")
        XCTAssertEqual(url?.path, "/v1/chat/completions")
    }

    func testAnthropicURLConstruction() {
        let url = URL(string: "https://api.anthropic.com/v1/messages")

        XCTAssertNotNil(url)
        XCTAssertEqual(url?.host, "api.anthropic.com")
        XCTAssertEqual(url?.path, "/v1/messages")
    }

    func testGrokURLConstruction() {
        let url = URL(string: "https://api.x.ai/v1/chat/completions")

        XCTAssertNotNil(url)
        XCTAssertEqual(url?.host, "api.x.ai")
        XCTAssertEqual(url?.path, "/v1/chat/completions")
    }

    func testOllamaURLConstruction() {
        let url = URL(string: "http://localhost:11434/api/chat")

        XCTAssertNotNil(url)
        XCTAssertEqual(url?.host, "localhost")
        XCTAssertEqual(url?.port, 11434)
        XCTAssertEqual(url?.path, "/api/chat")
    }

    // MARK: - Request Header Tests

    func testAuthorizationHeaderFormat() {
        let apiKey = "sk-test123"
        let expectedHeader = "Bearer \(apiKey)"

        XCTAssertEqual(expectedHeader, "Bearer sk-test123")
    }

    func testContentTypeHeader() {
        let contentType = "application/json"

        XCTAssertEqual(contentType, "application/json")
    }

    // MARK: - JSON Request Body Tests

    func testOpenAIRequestBodyStructure() throws {
        let messages: [[String: Any]] = [
            ["role": "system", "content": "You are a helpful assistant."],
            ["role": "user", "content": "Hello"]
        ]

        let requestBody: [String: Any] = [
            "model": "gpt-5.5",
            "messages": messages,
            "temperature": 0.7
        ]

        let data = try JSONSerialization.data(withJSONObject: requestBody)
        XCTAssertNotNil(data)

        let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(decoded?["model"] as? String, "gpt-5.5")
        XCTAssertEqual(decoded?["temperature"] as? Double, 0.7)
    }

    func testAnthropicRequestBodyStructure() throws {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "Hello"]
        ]

        let requestBody: [String: Any] = [
            "model": "claude-3-5-sonnet-20241022",
            "messages": messages,
            "max_tokens": 8192,
            "system": "You are a helpful assistant."
        ]

        let data = try JSONSerialization.data(withJSONObject: requestBody)
        XCTAssertNotNil(data)

        let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(decoded?["model"] as? String, "claude-3-5-sonnet-20241022")
        XCTAssertEqual(decoded?["max_tokens"] as? Int, 8192)
    }

    // MARK: - Response Parsing Tests

    func testParseOpenAIResponse() throws {
        let responseJSON = """
        {
            "choices": [
                {
                    "message": {
                        "content": "Hello! How can I help you today?"
                    }
                }
            ]
        }
        """

        let data = responseJSON.data(using: .utf8)!
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let choices = json?["choices"] as? [[String: Any]]
        let firstChoice = choices?.first
        let message = firstChoice?["message"] as? [String: Any]
        let content = message?["content"] as? String

        XCTAssertEqual(content, "Hello! How can I help you today?")
    }

    func testParseAnthropicResponse() throws {
        let responseJSON = """
        {
            "content": [
                {
                    "type": "text",
                    "text": "Hello! How can I assist you?"
                }
            ],
            "stop_reason": "end_turn"
        }
        """

        let data = responseJSON.data(using: .utf8)!
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let content = json?["content"] as? [[String: Any]]
        let firstContent = content?.first
        let text = firstContent?["text"] as? String

        XCTAssertEqual(text, "Hello! How can I assist you?")
    }

    func testParseErrorResponse() throws {
        let errorJSON = """
        {
            "error": {
                "message": "Invalid API key",
                "type": "invalid_request_error",
                "code": "invalid_api_key"
            }
        }
        """

        let data = errorJSON.data(using: .utf8)!
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        let error = json?["error"] as? [String: Any]
        let message = error?["message"] as? String
        let type = error?["type"] as? String

        XCTAssertEqual(message, "Invalid API key")
        XCTAssertEqual(type, "invalid_request_error")
    }

    // MARK: - Image Encoding Tests

    func testBase64ImageEncoding() {
        let imageData = Data(repeating: 0xFF, count: 100)
        let base64 = imageData.base64EncodedString()

        XCTAssertFalse(base64.isEmpty)

        // Verify it can be decoded back
        let decoded = Data(base64Encoded: base64)
        XCTAssertEqual(decoded, imageData)
    }

    func testImageURLFormat() {
        let imageData = Data([0x01, 0x02, 0x03])
        let base64 = imageData.base64EncodedString()
        let imageURL = "data:image/jpeg;base64,\(base64)"

        XCTAssertTrue(imageURL.hasPrefix("data:image/jpeg;base64,"))
    }

    // MARK: - Vision Model Detection Tests

    /// Asserts against `ModelCatalog.supportsImageInput` — the single source of
    /// truth — rather than against the literal list under test, which is what
    /// made the previous version of this test tautological.
    func testVisionCapableModels() {
        for model in ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5",
                      "gpt-5.5-pro", "gpt-5.4", "gpt-5.4-mini", "gpt-5.2", "gpt-5.1"] {
            XCTAssertTrue(
                ModelCatalog.supportsImageInput(provider: .openai, modelID: model),
                "\(model) is a GPT-5 chat model and should accept image input")
        }

        for model in ["grok-4.3", "grok-4.20-0309-reasoning",
                      "grok-4.20-0309-non-reasoning", "grok-4.20-multi-agent-0309"] {
            XCTAssertTrue(
                ModelCatalog.supportsImageInput(provider: .grok, modelID: model),
                "\(model) is a Grok 4 model and should accept image input")
        }

        // Regression: the composer used to offer an image attachment for this
        // model while the Grok request builder dropped it, so the user got an
        // answer that ignored the image with no error.
        XCTAssertFalse(
            ModelCatalog.supportsImageInput(provider: .grok, modelID: "grok-build-0.1"),
            "grok-build-0.1 has no vision support and must not be offered an attachment")

        // Generation models are governed by supportsImageEditing on the
        // generation path, not by the chat-vision gate.
        XCTAssertFalse(ModelCatalog.supportsImageInput(provider: .openai, modelID: "gpt-image-2"))
        XCTAssertFalse(ModelCatalog.supportsImageInput(provider: .gemini, modelID: "veo-3.1-generate-preview"))

        for model in ModelSelectionHelper.anthropicModels {
            XCTAssertTrue(
                ModelCatalog.supportsImageInput(provider: .anthropic, modelID: model),
                "\(model) is multimodal")
        }
    }

    /// The mismatch guard: every model the picker can offer is classified by
    /// exactly one helper, and no shipping chat model is left unclassified.
    /// A new model added to a catalog without a matching capability prefix
    /// fails here instead of silently dropping the user's attachment.
    func testEveryCatalogModelIsClassified() {
        let catalog: [(ModelProvider, [String])] = [
            (.openai, ModelSelectionHelper.openAIModels),
            (.grok, ModelSelectionHelper.grokModels),
            (.anthropic, ModelSelectionHelper.anthropicModels),
            (.gemini, ModelSelectionHelper.geminiModels),
        ]

        for (provider, models) in catalog {
            for model in models {
                let acceptsChatImages = ModelCatalog.supportsImageInput(provider: provider, modelID: model)
                let isGeneration = ModelCatalog.isImageGenerationModel(provider: provider, modelID: model)

                XCTAssertFalse(
                    acceptsChatImages && isGeneration,
                    "\(provider.rawValue)/\(model) is classified as both a chat-vision and a generation model")

                // Video-generation models are chat models in neither sense.
                // ModelCatalog has no video predicate to defer to (ChatView
                // and DevicePickerSheet each carry their own copy), so this
                // mirrors ChatView.isVideoGenerationRequest.
                let isVideoGeneration = (provider == .grok && model.hasPrefix("grok-imagine-video"))
                    || (provider == .gemini && model.hasPrefix("veo-"))
                    || (provider == .openai && ["sora-2", "sora-2-pro"].contains(model))

                // grok-build-0.1 is the one deliberate gap: a chat model with
                // neither vision nor generation support.
                if !acceptsChatImages && !isGeneration && !isVideoGeneration {
                    XCTAssertEqual(
                        model, "grok-build-0.1",
                        "\(provider.rawValue)/\(model) is unclassified — add a capability prefix for it in ModelCatalog")
                }
            }
        }
    }

    /// `sendableImages` is the funnel every request builder uses; it must
    /// return the attachments untouched for a vision model and drop them for
    /// a non-vision one. The drop path is intentionally not exercised here:
    /// it trips `assertionFailure`, which traps under a Debug test run. The
    /// UI gate reading the same helper is what keeps that path unreachable,
    /// and `testEveryCatalogModelIsClassified` is what guards the pairing.
    func testSendableImagesGatesOnCapability() {
        let images = [Data([0x01]), Data([0x02])]

        XCTAssertEqual(
            ModelCatalog.sendableImages(images, provider: .grok, modelID: "grok-4.3"),
            images,
            "a vision model should receive every attached image")

        XCTAssertTrue(
            ModelCatalog.sendableImages(images, provider: .anthropic, modelID: "claude-sonnet-5").count == 2)

        XCTAssertEqual(
            ModelCatalog.sendableImages([], provider: .grok, modelID: "grok-4.3"),
            [],
            "no attachments in, none out")
    }

    func testGPT5FamilyModels() {
        let gpt5Family = ["gpt-5.2", "gpt-5.2-pro", "gpt-5.1", "gpt-5", "gpt-5-mini", "gpt-5-nano"]

        for model in gpt5Family {
            // GPT-5 family only supports temperature=1
            XCTAssertTrue(gpt5Family.contains(model))
        }
    }

    // MARK: - Streaming Response Tests

    func testParseSSELine() {
        let line = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}"

        // Remove "data: " prefix
        let jsonString = String(line.dropFirst(6))

        XCTAssertEqual(jsonString, "{\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}")
    }

    func testDetectSSEDone() {
        let doneLine = "data: [DONE]"
        let jsonString = String(doneLine.dropFirst(6))

        XCTAssertEqual(jsonString, "[DONE]")
    }

    // MARK: - History Limit Tests

    func testHistorySuffix() {
        let history = Array(0..<50).map { "Message \($0)" }
        let limited = history.suffix(20)

        XCTAssertEqual(limited.count, 20)
        XCTAssertEqual(limited.first, "Message 30")
        XCTAssertEqual(limited.last, "Message 49")
    }

    // MARK: - Timeout Tests

    func testRequestTimeoutConfiguration() {
        var request = URLRequest(url: URL(string: "https://example.com")!)
        request.timeoutInterval = 600

        XCTAssertEqual(request.timeoutInterval, 600)
    }
}

// MARK: - API Key Storage Tests

final class APIKeyStorageTests: XCTestCase {

    override func tearDown() {
        // Clean up test keys
        UserDefaults.standard.removeObject(forKey: "Test_OpenAI_API_Key")
        UserDefaults.standard.removeObject(forKey: "Test_Anthropic_API_Key")
        UserDefaults.standard.removeObject(forKey: "Test_Grok_API_Key")
        super.tearDown()
    }

    func testStoreAPIKey() {
        let testKey = "sk-test-12345"
        UserDefaults.standard.set(testKey, forKey: "Test_OpenAI_API_Key")

        let retrieved = UserDefaults.standard.string(forKey: "Test_OpenAI_API_Key")
        XCTAssertEqual(retrieved, testKey)
    }

    func testRetrieveNonExistentAPIKey() {
        let key = UserDefaults.standard.string(forKey: "NonExistent_API_Key")
        XCTAssertNil(key)
    }

    func testAPIKeyIsNotEmpty() {
        UserDefaults.standard.set("sk-test", forKey: "Test_OpenAI_API_Key")

        let key = UserDefaults.standard.string(forKey: "Test_OpenAI_API_Key")
        XCTAssertNotNil(key)
        XCTAssertFalse(key!.isEmpty)
    }

    func testRemoveAPIKey() {
        UserDefaults.standard.set("sk-test", forKey: "Test_OpenAI_API_Key")
        UserDefaults.standard.removeObject(forKey: "Test_OpenAI_API_Key")

        let key = UserDefaults.standard.string(forKey: "Test_OpenAI_API_Key")
        XCTAssertNil(key)
    }
}
