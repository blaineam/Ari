//
//  SpeechManagerTests.swift
//  AriTests
//
//  SpeechManager reads replies aloud, either live through the system
//  synthesiser or sentence-by-sentence through Mi Speaks. The synthesiser is
//  replaced by a recording subclass (no audio is ever produced) and the Mi
//  Speaks bridge by one over a temp container, so the sentence splitter, the
//  fallback ladder and the completion/hand-back bookkeeping run for real.
//

import XCTest
import AVFoundation
@testable import Ari

/// Records what would have been spoken instead of making sound.
final class RecordingSynthesizer: AVSpeechSynthesizer {
    var spoken: [AVSpeechUtterance] = []
    var stopRequests: [AVSpeechBoundary] = []
    var speakingFlag = false

    override func speak(_ utterance: AVSpeechUtterance) {
        spoken.append(utterance)
        speakingFlag = true
    }

    @discardableResult
    override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopRequests.append(boundary)
        speakingFlag = false
        return true
    }

    override var isSpeaking: Bool { speakingFlag }
}

@MainActor
final class SpeechManagerTests: XCTestCase {

    private var synth: RecordingSynthesizer!
    private var container: URL!
    private var suite: UserDefaults!
    private var suiteName: String!
    private var bridgeInstalled = false
    private var requests: [MiSpeaksBridge.Job] = []
    private var respond: (@MainActor (MiSpeaksBridge.Job, URL) -> Void)?
    private var savedDefaults: [(String, Any?)] = []

    private let defaultKeys = [SpeechManager.neuralRepliesKey, "Speech_PreferMiSpeaks",
                               SpeechManager.chosenVoiceKey, "Speech_MiSpeaksVoice", "Speech_Rate"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        synth = RecordingSynthesizer()
        container = FileManager.default.temporaryDirectory.appendingPathComponent("Speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        suiteName = "test.speech.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        suite.set(true, forKey: "hasPremium")
        bridgeInstalled = false
        requests = []
        respond = nil
        savedDefaults = defaultKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for key in defaultKeys { UserDefaults.standard.removeObject(forKey: key) }
        SpeechManager.forgetResolvedVoice()
    }

    override func tearDownWithError() throws {
        for (key, value) in savedDefaults {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        SpeechManager.forgetResolvedVoice()
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: container)
        try super.tearDownWithError()
    }

    private func makeBridge() -> MiSpeaksBridge {
        MiSpeaksBridge(environment: .init(
            isInstalled: { [unowned self] in self.bridgeInstalled },
            sharedContainer: { [unowned self] in self.container },
            defaults: { [unowned self] in self.suite },
            open: { [unowned self] url in
                guard let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "job" })?.value else { return }
                let inbox = self.container.appendingPathComponent("Ari/jobs")
                guard let data = try? Data(contentsOf: inbox.appendingPathComponent("\(id).json")),
                      let job = try? JSONDecoder().decode(MiSpeaksBridge.Job.self, from: data) else { return }
                self.requests.append(job)
                self.respond?(job, inbox)
            }))
    }

    private func makeManager(neural: Bool = false) -> SpeechManager {
        bridgeInstalled = neural
        return SpeechManager(synthesizer: synth, bridge: makeBridge())
    }

    private func finish(_ job: MiSpeaksBridge.Job, in inbox: URL, filename: String? = nil, failure: String? = nil) {
        var done = job
        done.resultFilename = filename
        done.failure = failure
        try? JSONEncoder().encode(done).write(to: inbox.appendingPathComponent("\(job.id).done.json"))
    }

    // MARK: Sentence splitting

    private func drain(_ text: String) -> (sentences: [String], rest: String) {
        var buffer = text
        let sentences = SpeechManager.drainSentences(from: &buffer)
        return (sentences, buffer)
    }

    func testSplitsOnTerminatorsFollowedByWhitespaceAndKeepsTheTail() {
        let out = drain("Hello world. How are you? Fine thanks")
        XCTAssertEqual(out.sentences, ["Hello world.", "How are you?"])
        XCTAssertEqual(out.rest, " Fine thanks", "the tail keeps the whitespace that followed the last break")
    }

    func testTerminatorAtEndOfBufferWaitsForMoreText() {
        let out = drain("Is this finished?")
        XCTAssertEqual(out.sentences, [], "a '?' at the very end might be followed by more; keep it buffered")
        XCTAssertEqual(out.rest, "Is this finished?")
    }

    func testDecimalsAreNotSentenceBreaks() {
        let out = drain("Pi is 3.14 roughly. Next one")
        XCTAssertEqual(out.sentences, ["Pi is 3.14 roughly."])
    }

    func testAbbreviationsAreNotSentenceBreaks() {
        XCTAssertEqual(drain("Use a tool, e.g. this one. Then more").sentences, ["Use a tool, e.g. this one."])
        XCTAssertEqual(drain("Dr. Smith arrived. Then left").sentences, ["Dr. Smith arrived."])
        XCTAssertEqual(drain("It was made in the U.S. last year. Ok").sentences, ["It was made in the U.S. last year."])
        XCTAssertEqual(drain("Cats vs. dogs is old. Ok").sentences, ["Cats vs. dogs is old."])
    }

    func testParagraphBreaksEndSentencesButASoftNewlineDoesNot() {
        // A newline only ends a sentence when more whitespace follows it, so a
        // wrapped line inside a paragraph is not read as two sentences.
        let out = drain("First line\n\nSecond line\nthird")
        XCTAssertEqual(out.sentences, ["First line"])
        XCTAssertEqual(out.rest, "\nSecond line\nthird")

        let paragraphs = drain("One\n\nTwo\n\n")
        XCTAssertEqual(paragraphs.sentences, ["One", "Two"], "blank lines produce no empty sentences")
        XCTAssertEqual(paragraphs.rest, "\n")
    }

    func testExclamationEndsSentenceAndEmptyInputIsEmpty() {
        XCTAssertEqual(drain("Wow! Great").sentences, ["Wow!"])
        let empty = drain("")
        XCTAssertEqual(empty.sentences, [])
        XCTAssertEqual(empty.rest, "")
    }

    func testEndsInAbbreviationRules() {
        XCTAssertTrue(SpeechManager.endsInAbbreviation("see Mr."))
        XCTAssertTrue(SpeechManager.endsInAbbreviation("e.g."))
        XCTAssertTrue(SpeechManager.endsInAbbreviation("approx."))
        XCTAssertFalse(SpeechManager.endsInAbbreviation("the end."))
        XCTAssertFalse(SpeechManager.endsInAbbreviation("no full stop"), "no trailing period means it cannot be an abbreviation")
        XCTAssertFalse(SpeechManager.endsInAbbreviation(""))
    }

    // MARK: Live speech

    func testEmptyTextIsIgnored() {
        let manager = makeManager()
        manager.speak("")
        XCTAssertTrue(synth.spoken.isEmpty)
        XCTAssertFalse(manager.isSpeaking)
    }

    func testSpeakUsesTheSystemSynthesiserWithBoostedRateAndPreferredVoice() {
        let manager = makeManager()
        manager.speak("Hello there")
        let utterance = try? XCTUnwrap(synth.spoken.first)
        XCTAssertEqual(synth.spoken.count, 1)
        XCTAssertEqual(utterance?.speechString, "Hello there")
        XCTAssertEqual(utterance?.rate, min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.25))
        XCTAssertEqual(utterance?.voice?.identifier, SpeechManager.preferredVoice()?.identifier)
        XCTAssertTrue(manager.isSpeaking)
    }

    func testNeuralSettingOffMeansSystemVoiceEvenWhenMiSpeaksIsReady() {
        UserDefaults.standard.set(false, forKey: SpeechManager.neuralRepliesKey)
        let manager = makeManager(neural: true)
        manager.speak("Straight to the system voice. Really")
        XCTAssertEqual(synth.spoken.map(\.speechString), ["Straight to the system voice. Really"])
        XCTAssertTrue(requests.isEmpty)
    }

    func testStopSpeakingSilencesAndResets() {
        let manager = makeManager()
        manager.speak("Talking")
        manager.stopSpeaking()
        XCTAssertEqual(synth.stopRequests, [.immediate])
        XCTAssertFalse(manager.isSpeaking)
    }

    func testDelegateStartMarksSpeaking() async {
        let manager = makeManager()
        manager.speechSynthesizer(synth, didStart: AVSpeechUtterance(string: "x"))
        await Task.yield()
        XCTAssertTrue(manager.isSpeaking)
    }

    func testFinishRunsCompletionThenClearsSpeakingAndReportsAllDone() {
        let manager = makeManager()
        let completion = expectation(description: "completion")
        let allDone = expectation(description: "all speech complete")
        manager.onAllSpeechComplete = { allDone.fulfill() }
        manager.speak("A reply", completion: { completion.fulfill() })
        synth.speakingFlag = false

        manager.speechSynthesizer(synth, didFinish: synth.spoken[0])
        wait(for: [completion, allDone], timeout: 5, enforceOrder: true)
        XCTAssertFalse(manager.isSpeaking)
    }

    func testFinishWhileMoreIsQueuedDoesNotDeclareTheTurnOver() {
        let manager = makeManager()
        var allDone = false
        manager.onAllSpeechComplete = { allDone = true }
        let completion = expectation(description: "completion of the finished utterance")
        manager.speak("One", completion: { completion.fulfill() })
        synth.speakingFlag = true   // a second utterance is still queued in the synthesiser

        manager.speechSynthesizer(synth, didFinish: synth.spoken[0])
        wait(for: [completion], timeout: 5)
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { settled.fulfill() }   // 0.1s inside the manager, with margin
        wait(for: [settled], timeout: 5)
        XCTAssertFalse(allDone)
        XCTAssertTrue(manager.isSpeaking)
    }

    func testCancelClearsSpeakingRunsCompletionAndHandsBackToVoice() {
        let manager = makeManager()
        let completion = expectation(description: "completion")
        manager.speak("Interrupted", completion: { completion.fulfill() })
        manager.speechSynthesizer(synth, didCancel: synth.spoken[0])
        wait(for: [completion], timeout: 5)
        XCTAssertFalse(manager.isSpeaking)
    }

    func testFinishedReplyResumesConversationModeListening() {
        let manager = makeManager()
        let voice = VoiceManager()
        let listening = expectation(description: "voice manager resumed listening")
        voice.captureStartOverride = { listening.fulfill() }
        voice.conversationMode = true
        manager.setVoiceManager(voice)

        manager.speak("Answer")
        manager.setAIResponseComplete(true)
        synth.speakingFlag = false
        manager.speechSynthesizer(synth, didFinish: synth.spoken[0])
        wait(for: [listening], timeout: 10)   // VoiceManager waits a second before reopening the mic
        voice.stopConversationMode()
    }

    // MARK: Voice selection

    func testAvailableVoicesAreSortedBestQualityThenName() {
        let voices = SpeechManager.availableVoices()
        for (a, b) in zip(voices, voices.dropFirst()) {
            if a.quality.rawValue == b.quality.rawValue {
                XCTAssertLessThanOrEqual(a.name, b.name)
            } else {
                XCTAssertGreaterThan(a.quality.rawValue, b.quality.rawValue)
            }
        }
    }

    func testChosenVoiceWinsAndForgettingItRestoresTheDefault() throws {
        guard let chosen = SpeechManager.availableVoices().last else {
            return  // an image with no installed voices has nothing to choose
        }
        UserDefaults.standard.set(chosen.identifier, forKey: SpeechManager.chosenVoiceKey)
        SpeechManager.forgetResolvedVoice()
        XCTAssertEqual(SpeechManager.preferredVoice()?.identifier, chosen.identifier)

        // Cached until told otherwise: changing the setting alone has no effect.
        UserDefaults.standard.removeObject(forKey: SpeechManager.chosenVoiceKey)
        XCTAssertEqual(SpeechManager.preferredVoice()?.identifier, chosen.identifier)
        SpeechManager.forgetResolvedVoice()
        XCTAssertNotNil(SpeechManager.preferredVoice(), "with voices installed the default pick must resolve")
    }

    func testUninstalledChosenVoiceFallsBackInsteadOfSpeakingWithNone() {
        UserDefaults.standard.set("com.example.voice.that.does.not.exist", forKey: SpeechManager.chosenVoiceKey)
        SpeechManager.forgetResolvedVoice()
        let voice = SpeechManager.preferredVoice()
        XCTAssertNotEqual(voice?.identifier, "com.example.voice.that.does.not.exist")
        if !SpeechManager.availableVoices().isEmpty {
            XCTAssertNotNil(voice, "with voices installed a stale choice must fall back to one of them")
        }
    }

    func testWarmVoiceCacheResolvesOffTheMainThread() {
        let resolved = expectation(description: "warm")
        SpeechManager.warmVoiceCache()
        DispatchQueue.global(qos: .utility).async {
            _ = SpeechManager.preferredVoice()
            resolved.fulfill()
        }
        wait(for: [resolved], timeout: 10)
    }

    // MARK: Neural replies

    func testNeuralRenderFailureFallsBackLiveWithTheWholeUnsaidRemainder() {
        respond = { [unowned self] job, inbox in self.finish(job, in: inbox, failure: "no engine") }
        let manager = makeManager(neural: true)
        let live = expectation(description: "remainder spoken live")
        synth.speakingFlag = false

        manager.speak("First sentence. Second part still arriv")
        // The first sentence is rendered, refused, and handed to the system voice
        // together with the unfinished text — one voice for the whole reply.
        pollUntil({ !self.synth.spoken.isEmpty }, fulfilling: live)
        wait(for: [live], timeout: 10)
        XCTAssertEqual(synth.spoken.map(\.speechString), ["First sentence. Second part still arriv"])
        XCTAssertEqual(requests.map(\.text), ["First sentence."])
    }

    func testUnfinishedTailQueuedBeforeTheFailureIsStillSpoken() {
        respond = { [unowned self] job, inbox in self.finish(job, in: inbox, failure: "no engine") }
        let manager = makeManager(neural: true)
        let live = expectation(description: "fallback speech")
        manager.speak("One. Partial")
        // The reply ends before the first render comes back: the tail joins the queue,
        // then the failure sweeps queue and tail into one live utterance.
        manager.setAIResponseComplete(true)
        pollUntil({ !self.synth.spoken.isEmpty }, fulfilling: live)
        wait(for: [live], timeout: 10)
        XCTAssertEqual(synth.spoken.map(\.speechString), ["One. Partial"])

        // Later chunks of the same reply skip the dead renderer entirely.
        manager.speak("A later chunk")
        XCTAssertEqual(synth.spoken.last?.speechString, "A later chunk")
        manager.stopSpeaking()
    }

    func testNeuralRenderOfUnplayableAudioStillFinishesTheTurn() {
        respond = { [unowned self] job, inbox in
            try? Data("not audio".utf8).write(to: self.container.appendingPathComponent("\(job.id).caf"))
            self.finish(job, in: inbox, filename: "\(job.id).caf")
        }
        UserDefaults.standard.set("af_heart", forKey: "Speech_MiSpeaksVoice")
        UserDefaults.standard.set(0.6, forKey: "Speech_Rate")
        let manager = makeManager(neural: true)
        let allDone = expectation(description: "turn complete")
        let completion = expectation(description: "completion handler")
        manager.onAllSpeechComplete = { allDone.fulfill() }

        manager.speak("Hello there. More to say", completion: { completion.fulfill() })
        manager.setAIResponseComplete(true)
        wait(for: [allDone, completion], timeout: 15)

        XCTAssertEqual(requests.map(\.text), ["Hello there.", "More to say"], "sentences render one at a time, in order")
        XCTAssertEqual(Set(requests.map(\.voiceID)), ["af_heart"])
        XCTAssertEqual(Set(requests.map(\.rate)), [0.6])
        XCTAssertTrue(synth.spoken.isEmpty, "a working renderer never falls back to the system voice")
        XCTAssertFalse(manager.isSpeaking)
    }

    func testStopSpeakingDiscardsQueuedNeuralWork() {
        let manager = makeManager(neural: true)
        manager.speak("Queued one. Queued two. ")
        manager.stopSpeaking()
        XCTAssertFalse(manager.isSpeaking)
        XCTAssertEqual(synth.stopRequests, [.immediate])
    }

    // MARK: helpers

    /// Fulfils `expectation` once `condition` holds, checked on the main run loop each turn
    /// (no fixed delay: the test proceeds the moment the state is reached).
    private func pollUntil(_ condition: @escaping @MainActor () -> Bool, fulfilling expectation: XCTestExpectation) {
        func check() {
            if condition() { expectation.fulfill() } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { check() } }
            }
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { check() } }
    }
}
