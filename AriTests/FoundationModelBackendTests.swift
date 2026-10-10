//
//  FoundationModelBackendTests.swift
//  AriTests
//
//  The Apple Intelligence backend's deterministic parts: mapping the
//  framework's availability onto Ari's reasons, refusing to stream when the
//  model is unavailable, the Vision-assisted prompt for attached images,
//  rebuilding a multi-turn session from history, and the friendly messages
//  for the framework's generation errors. Whether the host simulator actually
//  has Apple Intelligence is pinned with the availability seam, so nothing
//  here runs the model.
//

import XCTest
@testable import Ari

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
final class FoundationModelBackendTests: XCTestCase {

    private func describing(_ text: String) -> MockVisionImageContextBuilder {
        MockVisionImageContextBuilder(returning: VisionImageContext(
            title: nil, transcript: text, tables: [], lists: [], barcodes: [], labels: ["receipt"]))
    }

    func testFrameworkAvailabilityMapsToAriReasons() {
        XCTAssertEqual(FoundationModelBackend.map(.available), .available)
        XCTAssertEqual(FoundationModelBackend.map(.unavailable(.deviceNotEligible)), .unavailable(.deviceNotEligible))
        XCTAssertEqual(FoundationModelBackend.map(.unavailable(.appleIntelligenceNotEnabled)), .unavailable(.appleIntelligenceNotEnabled))
        XCTAssertEqual(FoundationModelBackend.map(.unavailable(.modelNotReady)), .unavailable(.modelNotReady))
    }

    func testTheRealAvailabilityIsAlwaysOneOfAriStates() {
        let backend = FoundationModelBackend()
        switch backend.availability {
        case .available, .unavailable:
            break
        }
        XCTAssertEqual(backend.displayName, "Apple Intelligence")
        XCTAssertTrue([ChatBackendImageSupport.native, .visionAssisted].contains(backend.imageSupport))
    }

    func testAnUnavailableModelFailsTheStreamWithItsReason() async {
        for reason in [ChatBackendUnavailableReason.deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady] {
            let backend = FoundationModelBackend(availabilityOverride: .unavailable(reason))
            XCTAssertEqual(backend.availability, .unavailable(reason))
            do {
                for try await _ in backend.streamResponse(to: "hi", history: [], instructions: nil) {
                    XCTFail("no text may arrive from an unavailable model")
                }
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? ChatBackendError, .unavailable(reason))
            }
        }
    }

    func testImagesAreDescribedIntoThePromptOnTheVisionPath() async {
        let backend = FoundationModelBackend(imageContextBuilder: describing("TOTAL 12.50"))
        let unchanged = await backend.composePrompt("What's this?", images: [])
        XCTAssertEqual(unchanged, "What's this?")
        let composed = await backend.composePrompt("What did I pay?", images: [Data([0xFF, 0xD8])])
        XCTAssertTrue(composed.contains("TOTAL 12.50"), composed)
        XCTAssertTrue(composed.hasSuffix("What did I pay?"), "the user's question comes last")
    }

    func testCharacterBudgetIsBoundedWhenTheTokenizerIsAvailable() async {
        guard #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) else { return }
        let budget = await FoundationModelBackend.characterBudget(for: "short prompt", model: .default, default: 5_000)
        XCTAssertGreaterThanOrEqual(budget, FoundationModelBackend.minimumCharacterBudget)
        XCTAssertLessThanOrEqual(budget, 5_000)
    }

    func testSessionsAreRebuiltFromHistoryWithImageTurnsAnnotated() {
        let fresh = FoundationModelBackend.makeSession(history: [], instructions: "Be Ari.", tools: [])
        XCTAssertEqual(Array(fresh.transcript).count, 1, "just the instructions")

        let history = [
            ChatBackendMessage(role: .user, content: "Look at these", images: [Data([1]), Data([2])]),
            ChatBackendMessage(role: .assistant, content: "Two cats."),
            ChatBackendMessage(role: .user, content: "And this one?", images: [Data([3])]),
        ]
        let session = FoundationModelBackend.makeSession(history: history, instructions: "Be Ari.", tools: [])
        let entries = Array(session.transcript)
        XCTAssertEqual(entries.count, 4)

        func text(_ entry: Transcript.Entry) -> String {
            let segments: [Transcript.Segment]
            switch entry {
            case .instructions(let instructions): segments = instructions.segments
            case .prompt(let prompt): segments = prompt.segments
            case .response(let response): segments = response.segments
            default: segments = []
            }
            return segments.compactMap { segment -> String? in
                if case .text(let text) = segment { return text.content }
                return nil
            }.joined()
        }
        XCTAssertEqual(text(entries[0]), "Be Ari.")
        XCTAssertTrue(text(entries[1]).hasSuffix("(This turn included 2 attached images, no longer available in full detail.)"))
        XCTAssertEqual(text(entries[2]), "Two cats.")
        XCTAssertTrue(text(entries[3]).hasSuffix("(This turn included 1 attached image, no longer available in full detail.)"))
    }

    func testGenerationErrorsBecomeFriendlyMessages() {
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        func message(_ error: Error) -> String? {
            (FoundationModelBackend.friendlyError(error) as? ChatBackendError)?.errorDescription
        }
        XCTAssertTrue(message(LanguageModelSession.GenerationError.guardrailViolation(context))?.contains("safety guardrails") == true)
        XCTAssertTrue(message(LanguageModelSession.GenerationError.exceededContextWindowSize(context))?.contains("too long") == true)
        XCTAssertEqual(message(LanguageModelSession.GenerationError.assetsUnavailable(context)),
                       ChatBackendUnavailableReason.modelNotReady.userMessage)
        XCTAssertTrue(message(LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(context))?.contains("language") == true)
        XCTAssertTrue(message(LanguageModelSession.GenerationError.rateLimited(context))?.contains("rate-limiting") == true)
        XCTAssertTrue(message(LanguageModelSession.GenerationError.decodingFailure(context))?
            .hasPrefix("Apple Intelligence could not complete the request") == true)

        XCTAssertEqual(FoundationModelBackend.friendlyError(ChatBackendError.message("as is")) as? ChatBackendError, .message("as is"))
        let other = URLError(.cancelled)
        XCTAssertEqual((FoundationModelBackend.friendlyError(other) as? URLError)?.code, .cancelled, "foreign errors pass through")
    }
}
#endif
