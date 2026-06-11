//
//  ChatBackendTests.swift
//  AriTests
//
//  Tests for the swappable ChatModelBackend protocol layer: streaming
//  assembly, runtime backend selection/fallback, and availability mapping.
//  Uses a mock backend throughout — Foundation Models itself is unavailable
//  in CI/simulator, so nothing here touches the real system model.
//

import XCTest
@testable import Ari

// MARK: - Mock backend

/// Scriptable ChatModelBackend used to test the protocol layer without any
/// real model (Foundation Models or MLX).
final class MockChatBackend: ChatModelBackend {
    let displayName: String
    var availability: ChatBackendAvailability
    var scriptedDeltas: [String]
    var scriptedError: Error?

    /// Records of every streamResponse invocation: (prompt, history, instructions)
    private(set) var calls: [(prompt: String, history: [ChatBackendMessage], instructions: String?)] = []

    init(
        displayName: String = "Mock",
        availability: ChatBackendAvailability = .available,
        deltas: [String] = [],
        error: Error? = nil
    ) {
        self.displayName = displayName
        self.availability = availability
        self.scriptedDeltas = deltas
        self.scriptedError = error
    }

    func streamResponse(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error> {
        calls.append((prompt, history, instructions))
        let deltas = scriptedDeltas
        let error = scriptedError
        return AsyncThrowingStream { continuation in
            for delta in deltas {
                continuation.yield(delta)
            }
            if let error {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }
}

// MARK: - Tests

final class ChatBackendTests: XCTestCase {

    // MARK: Streaming assembly

    func testRespondAssemblesStreamedDeltasInOrder() async throws {
        let backend = MockChatBackend(deltas: ["Hel", "lo", ", ", "world", "!"])
        let result = try await backend.respond(to: "greet me", history: [], instructions: nil)
        XCTAssertEqual(result, "Hello, world!")
    }

    func testRespondWithEmptyStreamReturnsEmptyString() async throws {
        let backend = MockChatBackend(deltas: [])
        let result = try await backend.respond(to: "anything", history: [], instructions: nil)
        XCTAssertEqual(result, "")
    }

    func testRespondPropagatesStreamErrors() async {
        let backend = MockChatBackend(
            deltas: ["partial "],
            error: ChatBackendError.message("model exploded")
        )
        do {
            _ = try await backend.respond(to: "boom", history: [], instructions: nil)
            XCTFail("Expected respond to throw")
        } catch let error as ChatBackendError {
            XCTAssertEqual(error, .message("model exploded"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testStreamReceivesPromptHistoryAndInstructions() async throws {
        let backend = MockChatBackend(deltas: ["ok"])
        let history = [
            ChatBackendMessage(role: .user, content: "earlier question"),
            ChatBackendMessage(role: .assistant, content: "earlier answer"),
        ]
        _ = try await backend.respond(to: "follow-up", history: history, instructions: AriPersona.instructions)

        XCTAssertEqual(backend.calls.count, 1)
        XCTAssertEqual(backend.calls[0].prompt, "follow-up")
        XCTAssertEqual(backend.calls[0].history, history)
        XCTAssertEqual(backend.calls[0].instructions, AriPersona.instructions)
    }

    // MARK: Backend selection / fallback

    func testSelectorPicksPreferredBackendWhenAvailable() {
        let preferred = MockChatBackend(displayName: "Foundation", availability: .available)
        let fallback = MockChatBackend(displayName: "Local", availability: .available)
        let chosen = ChatBackendSelector.selectBackend(preferred: preferred, fallback: fallback)
        XCTAssertEqual(chosen.displayName, "Foundation")
    }

    func testSelectorFallsBackWhenPreferredUnavailable() {
        for reason: ChatBackendUnavailableReason in [
            .deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady,
        ] {
            let preferred = MockChatBackend(displayName: "Foundation", availability: .unavailable(reason))
            let fallback = MockChatBackend(displayName: "Local", availability: .available)
            let chosen = ChatBackendSelector.selectBackend(preferred: preferred, fallback: fallback)
            XCTAssertEqual(chosen.displayName, "Local", "Expected fallback for reason \(reason)")
        }
    }

    func testSelectorFallsBackEvenWhenFallbackAlsoUnavailable() {
        // The fallback is still returned so its own unavailability message
        // can be surfaced to the user.
        let preferred = MockChatBackend(displayName: "Foundation", availability: .unavailable(.modelNotReady))
        let fallback = MockChatBackend(displayName: "Local", availability: .unavailable(.modelNotDownloaded))
        let chosen = ChatBackendSelector.selectBackend(preferred: preferred, fallback: fallback)
        XCTAssertEqual(chosen.displayName, "Local")
    }

    func testDefaultBackendNeverReturnsUnavailableFoundationModel() {
        // In CI/simulator the system model is typically unavailable; this
        // must never crash and must return a usable backend object. It must
        // not trigger a model load either (availability checks are cheap).
        let backend = ChatBackendSelector.defaultBackend()
        if backend is LocalEngineBackend {
            // Expected on machines without Apple Intelligence.
            XCTAssertFalse(backend.displayName.isEmpty)
        } else {
            // Foundation Models was actually available — then it must report so.
            XCTAssertEqual(backend.availability, .available)
        }
    }

    // MARK: Availability mapping

    func testAvailabilityIsAvailableFlag() {
        XCTAssertTrue(ChatBackendAvailability.available.isAvailable)
        XCTAssertFalse(ChatBackendAvailability.unavailable(.modelNotReady).isAvailable)
    }

    func testEveryUnavailableReasonHasAHelpfulUserMessage() {
        let reasons: [ChatBackendUnavailableReason] = [
            .deviceNotEligible,
            .appleIntelligenceNotEnabled,
            .modelNotReady,
            .modelNotDownloaded,
            .other("custom detail"),
        ]
        for reason in reasons {
            XCTAssertFalse(reason.userMessage.isEmpty, "Reason \(reason) has empty user message")
        }
        XCTAssertEqual(ChatBackendUnavailableReason.other("custom detail").userMessage, "custom detail")
    }

    func testStatusDescription() {
        XCTAssertEqual(ChatBackendAvailability.available.statusDescription, "Ready")
        XCTAssertEqual(
            ChatBackendAvailability.unavailable(.deviceNotEligible).statusDescription,
            ChatBackendUnavailableReason.deviceNotEligible.userMessage
        )
    }

    func testBackendErrorDescriptions() {
        XCTAssertEqual(
            ChatBackendError.unavailable(.modelNotDownloaded).errorDescription,
            ChatBackendUnavailableReason.modelNotDownloaded.userMessage
        )
        XCTAssertEqual(ChatBackendError.message("boom").errorDescription, "boom")
    }

    // MARK: Transcript mapping

    func testChatBackendMessageMapsChatHistoryRoles() {
        // Fully qualified: the test target declares its own local `Chat`
        // helper type (TestHelpers/MockProtocols.swift) that would shadow
        // the app's Chat here.
        let chats = [
            Ari.Chat(role: .user, content: "hi"),
            Ari.Chat(role: .bot, content: "hello"),
        ]
        let mapped = ChatBackendMessage.from(chats)
        XCTAssertEqual(mapped, [
            ChatBackendMessage(role: .user, content: "hi"),
            ChatBackendMessage(role: .assistant, content: "hello"),
        ])
    }

    // MARK: Provider plumbing

    func testAppleIntelligenceProviderIsPrivateAndFortressAllowed() {
        XCTAssertTrue(ModelProvider.appleIntelligence.isPrivateProvider)
        XCTAssertTrue(FortressMode.allowedProviders.contains(.appleIntelligence))
    }

    func testAppleIntelligenceProviderRawValueRoundTrips() {
        // Conversations persist the provider raw value; make sure decoding works.
        XCTAssertEqual(ModelProvider(rawValue: "Apple Intelligence"), .appleIntelligence)
    }
}
