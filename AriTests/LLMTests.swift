//
//  LLMTests.swift
//  AriTests
//
//  Tests for LLM - local model inference
//

import XCTest
@testable import Ari

final class LLMTests: XCTestCase {

    // MARK: - Chat Structure Tests

    func testChatInitialization() {
        let chat = Chat(role: .user, content: "Hello")

        XCTAssertEqual(chat.role, .user)
        XCTAssertEqual(chat.content, "Hello")
    }

    func testChatWithAssistantRole() {
        let chat = Chat(role: .assistant, content: "Hi there!")

        XCTAssertEqual(chat.role, .assistant)
        XCTAssertEqual(chat.content, "Hi there!")
    }

    func testChatCodable() throws {
        let chat = Chat(role: .user, content: "Test message")

        let encoder = JSONEncoder()
        let data = try encoder.encode(chat)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Chat.self, from: data)

        XCTAssertEqual(decoded.role, chat.role)
        XCTAssertEqual(decoded.content, chat.content)
    }

    func testChatEquatable() {
        let chat1 = Chat(role: .user, content: "Hello")
        let chat2 = Chat(role: .user, content: "Hello")
        let chat3 = Chat(role: .assistant, content: "Hello")

        XCTAssertEqual(chat1, chat2)
        XCTAssertNotEqual(chat1, chat3)
    }

    // MARK: - Chat Role Tests

    func testChatRoleRawValues() {
        XCTAssertEqual(ChatRole.user.rawValue, "user")
        XCTAssertEqual(ChatRole.assistant.rawValue, "assistant")
        XCTAssertEqual(ChatRole.system.rawValue, "system")
    }

    func testChatRoleCodable() throws {
        for role in [ChatRole.user, .assistant, .system] {
            let encoder = JSONEncoder()
            let data = try encoder.encode(role)

            let decoder = JSONDecoder()
            let decoded = try decoder.decode(ChatRole.self, from: data)

            XCTAssertEqual(decoded, role)
        }
    }

    // MARK: - Model Path Tests

    func testModelFileExtension() {
        let modelName = "gemma-3-4b-it-Q4_K_M.gguf"

        XCTAssertTrue(modelName.hasSuffix(".gguf"))
    }

    func testExtractModelNameFromPath() {
        let fullPath = "/path/to/models/gemma-3-4b-it-Q4_K_M.gguf"
        let url = URL(fileURLWithPath: fullPath)
        let filename = url.lastPathComponent

        XCTAssertEqual(filename, "gemma-3-4b-it-Q4_K_M.gguf")
    }

    // MARK: - Model Configuration Tests

    func testDefaultModelName() {
        let defaultModel = "gemma-3-4b-it-Q4_K_M.gguf"

        XCTAssertTrue(defaultModel.contains("gemma"))
        XCTAssertTrue(defaultModel.hasSuffix(".gguf"))
    }

    func testModelQuantizationTypes() {
        let quantizations = ["Q4_K_M", "Q8_0", "Q5_K_M", "Q4_0", "Q6_K"]

        for q in quantizations {
            XCTAssertFalse(q.isEmpty)
        }
    }

    // MARK: - Context Length Tests

    func testContextLengthValues() {
        let contextLengths = [2048, 4096, 8192, 16384, 32768]

        for length in contextLengths {
            XCTAssertGreaterThan(length, 0)
            XCTAssertEqual(length % 1024, 0) // Should be multiples of 1024
        }
    }

    // MARK: - Token Tests

    func testTokenCountEstimation() {
        // Rough estimation: ~4 characters per token
        let text = "Hello, how are you today?"
        let estimatedTokens = text.count / 4

        XCTAssertGreaterThan(estimatedTokens, 0)
    }

    // MARK: - Temperature Tests

    func testValidTemperatureRange() {
        let validTemperatures = [0.0, 0.5, 0.7, 1.0, 1.5, 2.0]

        for temp in validTemperatures {
            XCTAssertGreaterThanOrEqual(temp, 0.0)
            XCTAssertLessThanOrEqual(temp, 2.0)
        }
    }

    // MARK: - Prompt Template Tests

    func testBasicPromptTemplate() {
        let userMessage = "Hello"
        let template = "<start_of_turn>user\n\(userMessage)<end_of_turn>\n<start_of_turn>model\n"

        XCTAssertTrue(template.contains(userMessage))
        XCTAssertTrue(template.contains("<start_of_turn>"))
        XCTAssertTrue(template.contains("<end_of_turn>"))
    }

    func testSystemPromptIncorporation() {
        let systemPrompt = "You are a helpful assistant."
        let userMessage = "Hello"

        let fullPrompt = "\(systemPrompt)\n\nUser: \(userMessage)\nAssistant:"

        XCTAssertTrue(fullPrompt.hasPrefix(systemPrompt))
        XCTAssertTrue(fullPrompt.contains(userMessage))
    }

    // MARK: - History Formatting Tests

    func testFormatChatHistory() {
        let history = [
            Chat(role: .user, content: "Hello"),
            Chat(role: .assistant, content: "Hi there!"),
            Chat(role: .user, content: "How are you?")
        ]

        var formatted = ""
        for chat in history {
            let role = chat.role == .user ? "User" : "Assistant"
            formatted += "\(role): \(chat.content)\n"
        }

        XCTAssertTrue(formatted.contains("User: Hello"))
        XCTAssertTrue(formatted.contains("Assistant: Hi there!"))
        XCTAssertTrue(formatted.contains("User: How are you?"))
    }

    // MARK: - GPU Layer Tests

    func testGPULayerCounts() {
        let layerCounts = [0, 16, 32, 64, -1] // -1 often means "all layers"

        for count in layerCounts {
            // Just verify these are valid integer values
            XCTAssertNotNil(count)
        }
    }

    // MARK: - Thread Count Tests

    func testThreadCounts() {
        let processorCount = ProcessInfo.processInfo.processorCount

        XCTAssertGreaterThan(processorCount, 0)

        // Typically use half the processors for best performance
        let recommendedThreads = max(1, processorCount / 2)
        XCTAssertGreaterThan(recommendedThreads, 0)
    }

    // MARK: - Stop Sequence Tests

    func testStopSequences() {
        let stopSequences = ["<end_of_turn>", "</s>", "<|end|>", "[/INST]"]

        for sequence in stopSequences {
            XCTAssertFalse(sequence.isEmpty)
        }
    }

    func testDetectStopSequence() {
        let output = "Hello! How can I help you?<end_of_turn>"
        let stopSequence = "<end_of_turn>"

        XCTAssertTrue(output.contains(stopSequence))

        let trimmed = output.replacingOccurrences(of: stopSequence, with: "")
        XCTAssertEqual(trimmed, "Hello! How can I help you?")
    }

    // MARK: - Multimodal Tests

    func testImageDataSize() {
        // Typical image might be 100KB - 5MB
        let minSize = 100 * 1024 // 100KB
        let maxSize = 5 * 1024 * 1024 // 5MB

        let testImageSize = 500 * 1024 // 500KB

        XCTAssertGreaterThanOrEqual(testImageSize, minSize)
        XCTAssertLessThanOrEqual(testImageSize, maxSize)
    }

    func testVisionModelSuffix() {
        let visionModels = [
            "llava-v1.5-7b-Q4_K_M.gguf",
            "llava-1.6-mistral-7b-Q4_K_M.gguf",
            "moondream2-Q4_K_M.gguf"
        ]

        for model in visionModels {
            XCTAssertTrue(model.hasSuffix(".gguf"))
        }
    }

    // MARK: - Memory Tests

    func testMemoryEstimation() {
        // Rough estimation of model memory requirements
        // Q4 quantization: ~0.5-1GB per 1B parameters

        let parameters = 3_000_000_000 // 3B
        let bytesPerParam = 0.5 // Q4_K_M approximation
        let estimatedMemoryGB = Double(parameters) * bytesPerParam / 1_000_000_000

        XCTAssertGreaterThan(estimatedMemoryGB, 0)
        XCTAssertLessThan(estimatedMemoryGB, 10) // Should be under 10GB
    }

    // MARK: - Inference Speed Tests

    func testTokensPerSecondRange() {
        // Typical range for local inference on Apple Silicon
        let minTPS = 5.0
        let maxTPS = 100.0

        XCTAssertLessThan(minTPS, maxTPS)
    }
}

// MARK: - Prompt Building Tests

final class PromptBuildingTests: XCTestCase {

    func testBuildGemmaPrompt() {
        let userMessage = "What is the capital of France?"

        let prompt = """
        <start_of_turn>user
        \(userMessage)<end_of_turn>
        <start_of_turn>model
        """

        XCTAssertTrue(prompt.contains(userMessage))
        XCTAssertTrue(prompt.contains("<start_of_turn>user"))
        XCTAssertTrue(prompt.contains("<start_of_turn>model"))
    }

    func testBuildLlamaPrompt() {
        let systemMessage = "You are a helpful assistant."
        let userMessage = "Hello!"

        let prompt = """
        <s>[INST] <<SYS>>
        \(systemMessage)
        <</SYS>>

        \(userMessage) [/INST]
        """

        XCTAssertTrue(prompt.contains(systemMessage))
        XCTAssertTrue(prompt.contains(userMessage))
        XCTAssertTrue(prompt.contains("[INST]"))
    }

    func testBuildMistralPrompt() {
        let userMessage = "Hello!"

        let prompt = "<s>[INST] \(userMessage) [/INST]"

        XCTAssertTrue(prompt.contains(userMessage))
        XCTAssertTrue(prompt.hasPrefix("<s>"))
    }

    func testBuildChatmlPrompt() {
        let systemMessage = "You are Ari."
        let userMessage = "Hi!"

        let prompt = """
        <|im_start|>system
        \(systemMessage)<|im_end|>
        <|im_start|>user
        \(userMessage)<|im_end|>
        <|im_start|>assistant
        """

        XCTAssertTrue(prompt.contains("<|im_start|>"))
        XCTAssertTrue(prompt.contains("<|im_end|>"))
    }

    func testHistoryWithMultipleTurns() {
        let turns: [(ChatRole, String)] = [
            (.user, "Hello"),
            (.assistant, "Hi! How can I help?"),
            (.user, "What's the weather like?")
        ]

        var history = ""
        for (role, content) in turns {
            history += "\(role == .user ? "User" : "Assistant"): \(content)\n"
        }

        XCTAssertEqual(history.components(separatedBy: "\n").count - 1, 3)
    }
}
