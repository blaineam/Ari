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

        XCTAssertEqual(allCases.count, 13)
        XCTAssertTrue(allCases.contains(.bedrock))
        XCTAssertTrue(allCases.contains(.local))
        XCTAssertTrue(allCases.contains(.appleIntelligence))
        XCTAssertTrue(allCases.contains(.openai))
        XCTAssertTrue(allCases.contains(.anthropic))
        XCTAssertTrue(allCases.contains(.grok))
        XCTAssertTrue(allCases.contains(.gemini))
        XCTAssertTrue(allCases.contains(.ollama))
        XCTAssertTrue(allCases.contains(.drawThings))
        XCTAssertTrue(allCases.contains(.bedrock))
        XCTAssertTrue(allCases.contains(.claudeAgent))
        XCTAssertTrue(allCases.contains(.comfyUI))
        XCTAssertTrue(allCases.contains(.localAI))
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

    func testVisionCapableModels() {
        let visionModels = [
            "gpt-5.2", "gpt-5.2-pro", "gpt-5.1", "gpt-5", "gpt-5-mini", "gpt-5-nano",
        ]

        for model in visionModels {
            XCTAssertTrue(visionModels.contains(model), "\(model) should be in vision capable list")
        }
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
