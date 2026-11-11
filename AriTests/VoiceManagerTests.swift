//
//  VoiceManagerTests.swift
//  AriTests
//
//  VoiceManager owns the microphone and speech recognizer. Tests never open
//  either: `captureStartOverride` stands in for the audio-engine/recognizer
//  startup, so the conversation state machine, utterance publishing, pause
//  detection and the level meter are exercised without hardware or the
//  microphone / speech permission prompts.
//

import XCTest
import AVFoundation
@testable import Ari

@MainActor
final class VoiceManagerTests: XCTestCase {

    private var voice: VoiceManager!
    private var captureStarts = 0

    override func setUp() {
        super.setUp()
        voice = VoiceManager()
        captureStarts = 0
        voice.captureStartOverride = { [unowned self] in self.captureStarts += 1 }
    }

    override func tearDown() {
        voice.stopConversationMode()
        voice.stopListening()
        voice = nil
        super.tearDown()
    }

    // MARK: Conversation mode

    func testStartConversationModeTogglesAndOpensTheMic() {
        var toggles: [Bool] = []
        voice.onConversationModeToggle = { toggles.append($0) }
        voice.startConversationMode()
        XCTAssertTrue(voice.conversationMode)
        XCTAssertTrue(voice.isListening)
        XCTAssertTrue(voice.isRecording)
        XCTAssertEqual(toggles, [true])
        XCTAssertEqual(captureStarts, 1)
    }

    func testStartConversationModeIsIdempotent() {
        voice.startConversationMode()
        voice.startConversationMode()
        XCTAssertEqual(captureStarts, 1)
    }

    func testStopConversationModeClosesTheMicAndNotifies() {
        var toggles: [Bool] = []
        voice.onConversationModeToggle = { toggles.append($0) }
        voice.startConversationMode()
        voice.stopConversationMode()
        XCTAssertFalse(voice.conversationMode)
        XCTAssertFalse(voice.isListening)
        XCTAssertFalse(voice.isRecording)
        XCTAssertEqual(toggles, [true, false])
    }

    func testStopConversationModeWhenNotInOneDoesNothing() {
        var toggles: [Bool] = []
        voice.onConversationModeToggle = { toggles.append($0) }
        voice.stopConversationMode()
        XCTAssertTrue(toggles.isEmpty)
    }

    func testSingleRecordingIsRefusedDuringConversationMode() {
        voice.startConversationMode()
        voice.startSingleRecording()
        XCTAssertEqual(captureStarts, 1)
    }

    func testSingleRecordingStartsListeningOutsideConversationMode() {
        voice.transcribedText = "stale words"
        voice.startSingleRecording()
        XCTAssertTrue(voice.isListening)
        XCTAssertEqual(voice.transcribedText, "", "a new recording starts from a clean transcript")
        XCTAssertFalse(voice.conversationMode)
    }

    func testStartListeningWhileAlreadyListeningDoesNotRestartCapture() {
        voice.startSingleRecording()
        voice.startListening()
        XCTAssertEqual(captureStarts, 1)
    }

    func testStopListeningWhenIdleIsHarmless() {
        voice.stopListening()
        XCTAssertFalse(voice.isListening)
    }

    // MARK: Finished utterances

    func testPauseInConversationModePublishesExactlyOneUtteranceAndClearsTranscript() {
        var delivered: [String] = []
        voice.onTranscriptionComplete = { delivered.append($0) }
        voice.startConversationMode()
        voice.transcribedText = "what is the weather"

        voice.pauseForAIResponse()

        XCTAssertEqual(voice.completedUtterance?.text, "what is the weather")
        XCTAssertEqual(delivered, ["what is the weather"])
        XCTAssertEqual(voice.transcribedText, "")
        XCTAssertFalse(voice.isListening, "the mic closes while the AI answers")
        XCTAssertTrue(voice.conversationMode, "pausing for a reply does not leave conversation mode")
    }

    func testPauseWithNothingSaidPublishesNothing() {
        voice.startConversationMode()
        voice.pauseForAIResponse()
        XCTAssertNil(voice.completedUtterance)
        XCTAssertTrue(voice.isListening)
    }

    func testPauseOutsideConversationModeIsIgnored() {
        voice.transcribedText = "hello"
        voice.pauseForAIResponse()
        XCTAssertNil(voice.completedUtterance)
    }

    func testEachUtteranceGetsAFreshIdentity() {
        voice.startConversationMode()
        voice.transcribedText = "same words"
        voice.pauseForAIResponse()
        let first = voice.completedUtterance
        voice.startListening()
        voice.transcribedText = "same words"
        voice.pauseForAIResponse()
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first?.id, voice.completedUtterance?.id,
                          "observers key off the id; identical text twice must still be two turns")
        XCTAssertEqual(first?.text, voice.completedUtterance?.text)
    }

    func testCompleteRecordingDeliversTranscriptAndStops() {
        var delivered: [String] = []
        voice.onTranscriptionComplete = { delivered.append($0) }
        voice.startSingleRecording()
        voice.transcribedText = "remind me tomorrow"
        voice.completeRecording()
        XCTAssertEqual(delivered, ["remind me tomorrow"])
        XCTAssertEqual(voice.completedUtterance?.text, "remind me tomorrow")
        XCTAssertFalse(voice.isListening)
    }

    func testCompleteRecordingWithSilenceDeliversNothing() {
        var delivered: [String] = []
        voice.onTranscriptionComplete = { delivered.append($0) }
        voice.startSingleRecording()
        voice.completeRecording()
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertNil(voice.completedUtterance)
        XCTAssertFalse(voice.isListening)
    }

    // MARK: Timers

    func testSilenceTimerCompletesASingleRecording() {
        voice.pauseThreshold = 0.01
        let done = expectation(description: "recording completed by silence")
        voice.onTranscriptionComplete = { text in
            XCTAssertEqual(text, "spoken then quiet")
            done.fulfill()
        }
        voice.startSingleRecording()
        voice.transcribedText = "spoken then quiet"
        voice.resetSilenceTimer()
        wait(for: [done], timeout: 5)
        XCTAssertFalse(voice.isListening)
    }

    func testSilenceTimerPausesForTheAIInConversationMode() {
        voice.pauseThreshold = 0.01
        let done = expectation(description: "turn handed to the AI")
        voice.onTranscriptionComplete = { _ in done.fulfill() }
        voice.startConversationMode()
        voice.transcribedText = "ask something"
        voice.resetSilenceTimer()
        wait(for: [done], timeout: 5)
        XCTAssertTrue(voice.conversationMode)
        XCTAssertFalse(voice.isListening)
    }

    func testIdleTimeoutEndsConversationMode() {
        voice.conversationTimeoutThreshold = 0.01
        let ended = expectation(description: "conversation ended by idle timeout")
        voice.onConversationModeToggle = { if !$0 { ended.fulfill() } }
        voice.startConversationMode()
        voice.startConversationTimeoutTimer()
        wait(for: [ended], timeout: 5)
        XCTAssertFalse(voice.conversationMode)
    }

    func testResetTimeoutOnlyArmsInsideConversationMode() {
        voice.conversationTimeoutThreshold = 0.01
        var toggles: [Bool] = []
        voice.onConversationModeToggle = { toggles.append($0) }
        voice.resetConversationTimeoutTimer()        // not in conversation mode: no timer
        let quiet = expectation(description: "quiet")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { quiet.fulfill() }
        wait(for: [quiet], timeout: 5)
        XCTAssertTrue(toggles.isEmpty)
    }

    func testResumeAfterAIReplyReopensTheMicInConversationMode() {
        let reopened = expectation(description: "mic reopened")
        voice.captureStartOverride = { reopened.fulfill() }
        voice.conversationMode = true
        voice.resumeListeningInConversationMode()
        wait(for: [reopened], timeout: 10)   // VoiceManager pauses one second before reopening
        XCTAssertTrue(voice.isListening)
    }

    func testResumeOutsideConversationModeDoesNothing() {
        voice.resumeListeningInConversationMode()
        XCTAssertEqual(captureStarts, 0)
    }

    // MARK: Level meter

    private func buffer(filledWith value: Float, frames: AVAudioFrameCount = 1024) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { samples[i] = value }
        return buffer
    }

    func testAudioLevelIsRMSDecibels() async {
        let before = voice.currentAudioLevel
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.5))
        let level = await publishedLevel(changingFrom: before)
        XCTAssertEqual(level, 20 * log10(0.5), accuracy: 0.01)
    }

    func testSilentBufferClampsInsteadOfPublishingNegativeInfinity() async {
        let before = voice.currentAudioLevel
        voice.updateAudioLevel(buffer: buffer(filledWith: 0))
        let level = await publishedLevel(changingFrom: before)
        XCTAssertEqual(level, -160)
        XCTAssertTrue(voice.currentAudioLevel.isFinite)
    }

    /// The level is republished from a main-actor Task, so one `Task.yield()` is
    /// not guaranteed to see it on a loaded host. Bounded: gives up after ~2 s.
    private func publishedLevel(changingFrom before: Float) async -> Float {
        let deadline = Date().addingTimeInterval(2)
        while voice.currentAudioLevel == before, Date() < deadline { await Task.yield() }
        return voice.currentAudioLevel
    }

    // The throttle is checked on an explicit clock: with the real one, a slow
    // simulator could let 80 ms pass between two back-to-back calls (Soren,
    // 2026-11-11: the second buffer published -20 dB over the first's -6 dB).
    func testLevelUpdatesAreThrottled() async {
        let t0 = Date()
        let before = voice.currentAudioLevel
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.5), now: t0)
        let first = await publishedLevel(changingFrom: before)
        XCTAssertEqual(first, 20 * log10(0.5), accuracy: 0.01)
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.1), now: t0.addingTimeInterval(0.04))   // inside the 80 ms window
        await Task.yield()
        XCTAssertEqual(voice.currentAudioLevel, first, "the tap fires ~43x/s; the meter may not republish that fast")
    }

    func testLevelRepublishesOnceTheWindowHasPassed() async {
        let t0 = Date()
        let before = voice.currentAudioLevel
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.5), now: t0)
        let first = await publishedLevel(changingFrom: before)
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.1), now: t0.addingTimeInterval(0.1))
        let second = await publishedLevel(changingFrom: first)
        XCTAssertEqual(second, 20 * log10(0.1), accuracy: 0.01)
    }

    func testEmptyBufferIsIgnored() async {
        let before = voice.currentAudioLevel
        voice.updateAudioLevel(buffer: buffer(filledWith: 0.5, frames: 0))
        await Task.yield()
        XCTAssertEqual(voice.currentAudioLevel, before)
    }

    func testUtteranceEquality() {
        let a = VoiceManager.Utterance(text: "x")
        XCTAssertEqual(a, a)
        XCTAssertNotEqual(a, VoiceManager.Utterance(text: "x"))
    }
}
