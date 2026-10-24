//
//  CarPlayVoiceTests.swift
//  AriTests
//
//  Hermetic tests for the CarPlay voice loop: the state machine runs against
//  mocks (no audio hardware, no CarPlay, no model), the policy functions are
//  pure.
//

#if os(iOS)
import AVFoundation
import XCTest
@testable import Ari

@MainActor
final class CarPlayVoiceSessionTests: XCTestCase {

    // MARK: Mocks

    @MainActor final class MockListener: CarPlayListening {
        var onUtterance: (@MainActor @Sendable (String) -> Void)?
        var onFailure: (@MainActor @Sendable (CarPlayListenFailure) -> Void)?
        var startCount = 0
        var stopCount = 0
        func start(onUtterance: @escaping @MainActor @Sendable (String) -> Void,
                   onFailure: @escaping @MainActor @Sendable (CarPlayListenFailure) -> Void) {
            startCount += 1
            self.onUtterance = onUtterance
            self.onFailure = onFailure
        }
        func stop() { stopCount += 1 }
    }

    @MainActor final class MockSpeaker: CarPlaySpeaking {
        var spoken: [String] = []
        var completion: (@MainActor @Sendable () -> Void)?
        var stopCount = 0
        func speak(_ text: String, completion: @escaping @MainActor @Sendable () -> Void) {
            spoken.append(text)
            self.completion = completion
        }
        func stop() { stopCount += 1; completion = nil }
    }

    @MainActor final class MockCues: CarPlayCuePlaying {
        var played: [CarPlayCue] = []
        var thinking = false
        var active = false
        func play(_ cue: CarPlayCue) { played.append(cue) }
        func startThinking() { thinking = true }
        func stopThinking() { thinking = false }
        func conversationDidStart() { active = true }
        func conversationDidEnd() { active = false }
    }

    @MainActor final class MockInference: CarPlayInferring {
        var result: Result<String, Error> = .success("It is sunny.")
        var asked: [String] = []
        var gate: CheckedContinuation<Void, Never>?
        var holdAnswer = false
        func answer(_ utterance: String) async throws -> String {
            asked.append(utterance)
            if holdAnswer {
                await withCheckedContinuation { gate = $0 }
            }
            try Task.checkCancellation()
            return try result.get()
        }
    }

    private var listener: MockListener!
    private var speaker: MockSpeaker!
    private var cues: MockCues!
    private var inference: MockInference!
    private var session: CarPlayVoiceSession!
    private var states: [CarPlayVoiceState] = []

    override func setUp() {
        listener = MockListener(); speaker = MockSpeaker(); cues = MockCues(); inference = MockInference()
        session = CarPlayVoiceSession(listener: listener, speaker: speaker, cues: cues, inference: inference)
        states = []
        session.onStateChange = { [unowned self] in states.append($0) }
    }

    /// Lets the inference Task run to its next suspension/finish.
    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    // MARK: Tests

    func testFullTurnListensThinksSpeaksThenListensAgain() async {
        session.talk()
        XCTAssertEqual(session.state, .listening)
        XCTAssertTrue(cues.active)
        XCTAssertEqual(cues.played, [.listening])

        listener.onUtterance?("what's the weather")
        XCTAssertEqual(session.state, .thinking)
        XCTAssertTrue(cues.thinking)
        await settle()

        XCTAssertEqual(inference.asked, ["what's the weather"])
        XCTAssertEqual(session.state, .speaking)
        XCTAssertFalse(cues.thinking)
        XCTAssertEqual(speaker.spoken, ["It is sunny."])

        speaker.completion?()
        XCTAssertEqual(session.state, .listening, "hands-free: floor returns to the driver")
        XCTAssertEqual(listener.startCount, 2)
        XCTAssertEqual(states, [.listening, .thinking, .speaking, .listening])
    }

    func testTwoSilentListensReturnToReadyAndReleaseAudio() {
        session.talk()
        listener.onUtterance?("")
        XCTAssertEqual(session.state, .listening)
        XCTAssertEqual(listener.startCount, 2)
        listener.onUtterance?("   ")
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(cues.active)
        XCTAssertTrue(inference.asked.isEmpty)
    }

    func testStopCancelsInFlightAnswerAndDropsItsReply() async {
        inference.holdAnswer = true
        session.talk()
        listener.onUtterance?("long question")
        await settle()
        session.stop()
        inference.gate?.resume()
        await settle()
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(speaker.spoken.isEmpty, "a cancelled answer must never be spoken")
        XCTAssertFalse(cues.active)
    }

    func testSkipCutsSpeechAndListensImmediately() async {
        session.talk()
        listener.onUtterance?("hi")
        await settle()
        XCTAssertEqual(session.state, .speaking)
        session.skip()
        XCTAssertEqual(session.state, .listening)
        XCTAssertGreaterThanOrEqual(speaker.stopCount, 1)
    }

    func testSkipIsIgnoredWhenNotSpeaking() {
        session.talk()
        session.skip()
        XCTAssertEqual(session.state, .listening)
        XCTAssertEqual(listener.startCount, 1)
    }

    func testInferenceErrorIsSpokenThenReady() async {
        inference.result = .failure(AriIntentError.message("No model."))
        session.talk()
        listener.onUtterance?("hello")
        await settle()
        XCTAssertEqual(session.state, .unavailable("No model."))
        XCTAssertEqual(speaker.spoken, ["No model."])
        XCTAssertEqual(cues.played.last, .failure)
        speaker.completion?()
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(cues.active)
        XCTAssertEqual(listener.startCount, 1, "no retry loop after an error")
    }

    func testListenFailureSpeaksReason() {
        session.talk()
        listener.onFailure?(.permissionDenied)
        XCTAssertEqual(session.state, .unavailable(CarPlayListenFailure.permissionDenied.message))
        XCTAssertEqual(speaker.spoken, [CarPlayListenFailure.permissionDenied.message])
    }

    func testStaleListenerCallbackAfterStopIsIgnored() {
        session.talk()
        let stale = listener.onUtterance
        session.stop()
        stale?("ghost")
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(inference.asked.isEmpty)
    }

    func testTeardownReleasesEverything() {
        session.talk()
        session.teardown()
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(cues.active)
        XCTAssertGreaterThanOrEqual(listener.stopCount, 1)
    }
}

final class CarPlayVoicePolicyTests: XCTestCase {

    private func entity(_ provider: ModelProvider, _ model: String) -> ModelEntity {
        ModelEntity(id: ModelCatalog.entityID(provider: provider, modelID: model),
                    providerRawValue: provider.rawValue, modelID: model, displayName: model)
    }

    private var catalog: [ModelEntity] {
        [entity(.appleIntelligence, "apple-intelligence"), entity(.local, "gemma"),
         entity(.openai, "gpt-5.5"), entity(.ollama, "llama"), entity(.openAICompatible, "custom"),
         entity(.openai, "gpt-image-1"), entity(.drawThings, "dt")]
    }

    func testPrefersExplicitCarPlayChoice() {
        let pick = CarPlayVoicePolicy.chooseModel(
            catalog: catalog, preferredID: "OpenAI::gpt-5.5", defaultID: "Local::gemma",
            requiresMetal: { $0 == .local }, canRunMetal: true)
        XCTAssertEqual(pick?.modelID, "gpt-5.5")
    }

    func testFallsBackToAppDefaultThenRank() {
        let appDefault = CarPlayVoicePolicy.chooseModel(
            catalog: catalog, preferredID: nil, defaultID: "Ollama::llama",
            requiresMetal: { $0 == .local }, canRunMetal: true)
        XCTAssertEqual(appDefault?.modelID, "llama")

        let ranked = CarPlayVoicePolicy.chooseModel(
            catalog: catalog, preferredID: nil, defaultID: nil,
            requiresMetal: { $0 == .local }, canRunMetal: true)
        XCTAssertEqual(ranked?.modelID, "custom", "a self-hosted endpoint outranks everything")
    }

    func testLockedPhoneNeverPicksMetalEvenIfPreferredOrDefault() {
        let pick = CarPlayVoicePolicy.chooseModel(
            catalog: catalog, preferredID: "Local::gemma", defaultID: "Local::gemma",
            requiresMetal: { $0 == .local }, canRunMetal: false)
        XCTAssertNotEqual(pick?.providerRawValue, ModelProvider.local.rawValue)
        XCTAssertNotNil(pick)
    }

    func testOnlyMetalModelsAndLockedPhoneYieldsNil() {
        let pick = CarPlayVoicePolicy.chooseModel(
            catalog: [entity(.local, "gemma")], preferredID: nil, defaultID: nil,
            requiresMetal: { $0 == .local }, canRunMetal: false)
        XCTAssertNil(pick)
    }

    func testImageModelsAreNeverChosen() {
        let pick = CarPlayVoicePolicy.chooseModel(
            catalog: [entity(.openai, "gpt-image-1"), entity(.drawThings, "dt")],
            preferredID: "OpenAI::gpt-image-1", defaultID: nil,
            requiresMetal: { _ in false }, canRunMetal: true)
        XCTAssertNil(pick)
    }

    func testSpokenTextStripsMarkdownLinksAndUrls() {
        let reply = "# Weather\n- **Sunny** today, see [the forecast](https://example.com/x) or https://example.com/y.\n- Mild."
        let spoken = CarPlayVoicePolicy.spokenText(from: reply)
        XCTAssertFalse(spoken.contains("*")); XCTAssertFalse(spoken.contains("#"))
        XCTAssertFalse(spoken.contains("http")); XCTAssertFalse(spoken.contains("["))
        XCTAssertTrue(spoken.contains("Sunny today, see the forecast"))
    }

    func testSpokenTextDropsCodeAndSaysSo() {
        let spoken = CarPlayVoicePolicy.spokenText(from: "Use this:\n```swift\nprint(1)\n```\nDone.")
        XCTAssertFalse(spoken.contains("print"))
        XCTAssertTrue(spoken.hasSuffix("I left some code on your iPhone."))
    }

    func testSpokenTextTrimsAtSentenceBoundary() {
        let sentence = "This is a sentence that goes on a bit. "
        let long = String(repeating: sentence, count: 40)
        let spoken = CarPlayVoicePolicy.spokenText(from: long)
        XCTAssertLessThanOrEqual(spoken.count, CarPlayVoicePolicy.maxSpokenCharacters)
        XCTAssertTrue(spoken.hasSuffix("."))
    }

    func testSpokenTextOfEmptyOrMarkupOnlyIsEmpty() {
        XCTAssertEqual(CarPlayVoicePolicy.spokenText(from: "  \n "), "")
        XCTAssertEqual(CarPlayVoicePolicy.spokenText(from: "```\nprint(1)\n```"), "I left some code on your iPhone.")
    }

    func testDecorationAppendsBrevityInstructionAfterTheQuestion() {
        let decorated = CarPlayVoicePolicy.decorate("What is 2+2?")
        XCTAssertTrue(decorated.hasPrefix("What is 2+2?"))
        XCTAssertTrue(decorated.contains("CarPlay"))
    }

    func testCueWavIsValidAndPlayable() throws {
        let data = CarPlayCuePlayer.wav(notes: [(660, 0.05)])
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(data.count, 44 + Int(0.05 * 44100) * 2)
        _ = try AVAudioPlayer(data: data)
    }
}

#endif
