//
//  SpokenReplyEngineTests.swift
//  AriTests
//
//  Hermetic tests for the watch spoken-reply fix (build 556 USER QA):
//  the toggle→speak state machine with a mocked synthesizer and a mocked
//  audio session — no AVFoundation, no audio hardware, no WCSession.
//
//  The bug: AVSpeechSynthesizer.speak() on watchOS is silent without an
//  ACTIVE .playback audio session, and watch session activation is async.
//  These tests pin the activate-THEN-speak ordering, first-utterance
//  reliability, stale-activation handling, and deactivate-after-speech.
//

import XCTest
@preconcurrency @testable import Ari

// MARK: - Mocks

@MainActor
private final class MockSynthesizer: SpokenReplySynthesizing {
    var onUtteranceFinished: (@MainActor () -> Void)?
    var spoken: [String] = []
    var stopCount = 0
    /// Mirror AVSpeechSynthesizer: stopSpeaking fires the didCancel
    /// delegate callback for an in-flight utterance.
    var firesCancelCallbackOnStop = false

    func speakUtterance(_ text: String) {
        spoken.append(text)
    }

    func stopSpeakingNow() {
        stopCount += 1
        if firesCancelCallbackOnStop {
            onUtteranceFinished?()
        }
    }

    func finishCurrentUtterance() {
        onUtteranceFinished?()
    }
}

@MainActor
private final class MockAudioSession: SpokenReplyAudioSessionControlling {
    var activateCount = 0
    var deactivateCount = 0
    /// Activation completions held until the test delivers them —
    /// faithfully models the ASYNC watchOS activate call.
    var pendingCompletions: [@MainActor (Bool) -> Void] = []

    func activatePlayback(_ completion: @escaping @MainActor (Bool) -> Void) {
        activateCount += 1
        pendingCompletions.append(completion)
    }

    func deactivate() {
        deactivateCount += 1
    }

    func completeNextActivation(success: Bool) {
        guard !pendingCompletions.isEmpty else { return }
        pendingCompletions.removeFirst()(success)
    }
}

// MARK: - Tests

@MainActor
final class SpokenReplyEngineTests: XCTestCase {

    private var synthesizer: MockSynthesizer!
    private var session: MockAudioSession!
    private var engine: SpokenReplyEngine!

    override func setUp() async throws {
        synthesizer = MockSynthesizer()
        session = MockAudioSession()
        engine = SpokenReplyEngine(synthesizer: synthesizer, audioSession: session, isEnabled: true)
    }

    // MARK: Toggle → speak gate

    func testDisabledToggleNeverTouchesAudio() {
        engine.setEnabled(false)
        engine.speak("Hello from Ari")
        XCTAssertEqual(session.activateCount, 0)
        XCTAssertTrue(synthesizer.spoken.isEmpty)
        XCTAssertEqual(engine.state, .idle)
    }

    func testToggleOnThenReplySpeaks_ToggleOffThenReplyDoesNot() {
        engine.speak("first reply")
        session.completeNextActivation(success: true)
        XCTAssertEqual(synthesizer.spoken, ["first reply"])
        synthesizer.finishCurrentUtterance()

        engine.setEnabled(false)
        engine.speak("second reply")
        session.completeNextActivation(success: true) // nothing pending — no-op
        XCTAssertEqual(synthesizer.spoken, ["first reply"], "replies must not be spoken while the toggle is off")
    }

    func testDisablingMidSpeechStopsAndReleasesSession() {
        engine.speak("long reply")
        session.completeNextActivation(success: true)
        XCTAssertEqual(engine.state, .speaking)

        engine.setEnabled(false)
        XCTAssertGreaterThanOrEqual(synthesizer.stopCount, 1)
        XCTAssertEqual(session.deactivateCount, 1)
        XCTAssertEqual(engine.state, .idle)
    }

    // MARK: Activate-then-speak ordering (the silent-watch bug)

    func testSpeakWaitsForAsyncActivationBeforeUttering() {
        engine.speak("The Barn Owl screeches at night")

        // Activation requested but NOT complete — nothing spoken yet.
        XCTAssertEqual(session.activateCount, 1)
        XCTAssertTrue(synthesizer.spoken.isEmpty, "speaking before the session is active is a silent no-op on watchOS")
        XCTAssertEqual(engine.state, .activating)

        session.completeNextActivation(success: true)
        XCTAssertEqual(synthesizer.spoken, ["The Barn Owl screeches at night"])
        XCTAssertEqual(engine.state, .speaking)
    }

    func testActivationFailureSpeaksNothingAndReturnsToIdle() {
        engine.speak("reply")
        session.completeNextActivation(success: false)
        XCTAssertTrue(synthesizer.spoken.isEmpty)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(session.deactivateCount, 0, "a session that never activated must not be deactivated")

        // The engine recovers: the next reply re-attempts activation.
        engine.speak("retry")
        XCTAssertEqual(session.activateCount, 2)
        session.completeNextActivation(success: true)
        XCTAssertEqual(synthesizer.spoken, ["retry"])
    }

    func testLatestReplyWinsWhileActivationIsInFlight() {
        engine.speak("stale partial reply")
        engine.speak("final reply")
        XCTAssertEqual(session.activateCount, 1, "one session bring-up serves the latest reply")

        session.completeNextActivation(success: true)
        XCTAssertEqual(synthesizer.spoken, ["final reply"])
    }

    func testStopDuringActivationInvalidatesStaleCompletion() {
        engine.speak("reply")
        engine.stop()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(session.deactivateCount, 1)

        // The async activation completes AFTER the stop — must be ignored.
        session.completeNextActivation(success: true)
        XCTAssertTrue(synthesizer.spoken.isEmpty)
        XCTAssertEqual(engine.state, .idle)
    }

    // MARK: Session lifecycle

    func testFinishedUtteranceDeactivatesSessionAndNextReplyReactivates() {
        engine.speak("first")
        session.completeNextActivation(success: true)
        synthesizer.finishCurrentUtterance()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(session.deactivateCount, 1, "release the session when speech is done")

        engine.speak("second")
        XCTAssertEqual(session.activateCount, 2, "a fresh reply needs a fresh activation")
        session.completeNextActivation(success: true)
        XCTAssertEqual(synthesizer.spoken, ["first", "second"])
    }

    func testReplyWhileSpeakingReplacesUtteranceWithoutReactivation() {
        synthesizer.firesCancelCallbackOnStop = true // AVSpeechSynthesizer fires didCancel
        engine.speak("first")
        session.completeNextActivation(success: true)

        engine.speak("second")
        XCTAssertEqual(synthesizer.spoken, ["first", "second"])
        XCTAssertEqual(session.activateCount, 1, "session is already active — no second activation")
        XCTAssertEqual(session.deactivateCount, 0, "the cancel callback from replacement must not tear the session down")
        XCTAssertEqual(engine.state, .speaking)

        synthesizer.finishCurrentUtterance()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(session.deactivateCount, 1)
    }

    func testEmptyTextIsIgnored() {
        engine.speak("")
        XCTAssertEqual(session.activateCount, 0)
        XCTAssertEqual(engine.state, .idle)
    }

    func testStopWhenIdleDoesNotTouchSession() {
        engine.stop()
        XCTAssertEqual(session.deactivateCount, 0)
        XCTAssertEqual(engine.state, .idle)
    }
}
