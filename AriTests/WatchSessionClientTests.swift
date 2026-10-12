//
//  WatchSessionClientTests.swift
//  AriTests
//
//  The watch app's WatchSessionClient and WatchSpeaker are compiled into this
//  bundle (see the AriTests Sources phase) so the glue between WCSession and
//  the transcript runs here against a fake transport and speaker: sending live
//  vs queued, ack and error fallbacks, streamed and final replies, timeout and
//  retry, the model picker, and the WCSessionDelegate callbacks.
//

import XCTest
import WatchConnectivity
@preconcurrency @testable import Ari

@MainActor
private final class FakeTransport: WatchTransport {
    var isReachable = true
    var isActivated = true
    private(set) var activatedDelegate: WCSessionDelegate?
    struct Sent {
        let message: [String: Any]
        let reply: (([String: Any]) -> Void)?
        let error: ((Error) -> Void)?
    }
    private(set) var sent: [Sent] = []
    private(set) var transferred: [[String: Any]] = []

    func activate(delegate: WCSessionDelegate) { activatedDelegate = delegate }
    func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?, errorHandler: ((Error) -> Void)?) {
        sent.append(Sent(message: message, reply: replyHandler, error: errorHandler))
    }
    func transferUserInfo(_ userInfo: [String: Any]) { transferred.append(userInfo) }
}

@MainActor
private final class FakeSpeaker: WatchSpeaking {
    private(set) var enabledStates: [Bool] = []
    private(set) var spoken: [String] = []
    private(set) var stops = 0
    func setEnabled(_ enabled: Bool) { enabledStates.append(enabled) }
    func speak(_ text: String) { spoken.append(text) }
    func stop() { stops += 1 }
}

@MainActor
final class WatchSessionClientTests: XCTestCase {

    private var transport: FakeTransport!
    private var speaker: FakeSpeaker!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        transport = FakeTransport()
        speaker = FakeSpeaker()
        suite = "test.watchclient.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeClient(screenshot: Bool = false) -> WatchSessionClient {
        WatchSessionClient(transport: transport, speaker: speaker, defaults: defaults, screenshotMode: screenshot)
    }

    private func requestID(of message: [String: Any]) -> UUID {
        UUID(uuidString: message[WatchRelayKey.requestID] as! String)!
    }

    private func chunk(_ id: UUID, _ seq: Int, _ text: String, final: Bool = false, error: Bool = false,
                       conversation: UUID? = nil, model: String? = nil) -> [String: Any] {
        WatchRelayChunk(requestID: id, sequence: seq, text: text, isFinal: final, isError: error,
                        conversationID: conversation, modelName: model).dictionary
    }

    // MARK: Init

    func testInitActivatesTransportAndSeedsSpeakerFromPersistedToggle() {
        defaults.set(true, forKey: "WatchSpeakReplies")
        let client = makeClient()
        XCTAssertTrue(transport.activatedDelegate === client)
        XCTAssertTrue(client.speakReplies)
        XCTAssertEqual(speaker.enabledStates, [true])
        XCTAssertTrue(client.messages.isEmpty)
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testScreenshotModeLoadsCannedTranscriptWithoutTouchingTheSession() {
        let client = makeClient(screenshot: true)
        XCTAssertNil(transport.activatedDelegate)
        XCTAssertTrue(client.isPhoneReachable)
        XCTAssertEqual(client.messages.map(\.kind), [.user, .assistant])
        XCTAssertEqual(client.messages.last?.modelName, "Apple Intelligence")
    }

    func testScreenshotQueuedSceneShowsOfflineState() {
        defaults.set("queued", forKey: "AriScreenshotScene")
        let client = makeClient(screenshot: true)
        XCTAssertFalse(client.isPhoneReachable)
        XCTAssertEqual(client.messages.map(\.kind), [.user, .status])
    }

    func testScreenshotModeNeverAsksThePhoneForModels() {
        let client = makeClient(screenshot: true)
        client.refreshAvailableModels()
        XCTAssertTrue(transport.sent.isEmpty)
    }

    // MARK: Sending

    func testBlankPromptIsNotSent() {
        let client = makeClient()
        client.send(prompt: "  \n ")
        XCTAssertTrue(client.messages.isEmpty)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testReachableSendGoesLiveWithTrimmedPromptAndPinnedModel() {
        let client = makeClient()
        client.selectedModelID = "openai::gpt"
        client.send(prompt: "  What owl is that?  ")

        XCTAssertEqual(client.messages.map(\.text), ["What owl is that?"])
        XCTAssertEqual(client.messages[0].kind, .user)
        XCTAssertTrue(client.isAwaitingReply)
        XCTAssertTrue(transport.transferred.isEmpty)
        let request = WatchRelayRequest(dictionary: transport.sent[0].message)
        XCTAssertEqual(request?.prompt, "What owl is that?")
        XCTAssertEqual(request?.modelEntityID, "openai::gpt")
    }

    func testUnreachableSendQueuesForLaterAndExplainsAfterEachQuestion() {
        transport.isReachable = false
        let client = makeClient()
        client.send(prompt: "one")

        XCTAssertTrue(transport.sent.isEmpty, "nothing is sent live while the phone is away")
        XCTAssertEqual(transport.transferred.count, 1)
        XCTAssertEqual(WatchRelayRequest(dictionary: transport.transferred[0])?.prompt, "one")
        XCTAssertEqual(client.messages.map(\.kind), [.user, .status])
        XCTAssertTrue(client.isAwaitingReply)

        client.send(prompt: "two")
        XCTAssertEqual(transport.transferred.count, 2)
        XCTAssertEqual(client.messages.map(\.kind), [.user, .status, .user, .status])
    }

    func testNoTransportBehavesAsUnreachable() {
        let client = WatchSessionClient(transport: nil, speaker: speaker, defaults: defaults, screenshotMode: false)
        client.send(prompt: "hello")
        XCTAssertEqual(client.messages.map(\.kind), [.user, .status])
        client.refreshAvailableModels()
    }

    func testLiveSendErrorFallsBackToQueuedTransfer() async {
        let client = makeClient()
        client.send(prompt: "hello")
        let id = requestID(of: transport.sent[0].message)
        transport.sent[0].error?(NSError(domain: "WCErrorDomain", code: 7014))
        await Task.yield()

        XCTAssertEqual(transport.transferred.count, 1)
        XCTAssertEqual(requestID(of: transport.transferred[0]), id)
        XCTAssertEqual(client.messages.last?.kind, .status)
    }

    func testAckExtendsTimeoutButUnknownAckIsIgnored() async {
        let client = makeClient()
        client.send(prompt: "hello")
        let id = requestID(of: transport.sent[0].message)
        transport.sent[0].reply?(WatchRelayAckFrame.frame(for: transport.sent[0].message))
        await Task.yield()
        client.handleAck(requestID: UUID())     // stale ack for an unknown question
        XCTAssertTrue(client.isAwaitingReply)
        XCTAssertEqual(client.messages.count, 1, "an ack is not a transcript event")
        _ = id
    }

    // MARK: Receiving

    func testStreamedChunksGrowOneBubbleThenFinalizeIt() {
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        let conversation = UUID()

        client.handleIncoming(chunk(id, 0, "Barn "))
        XCTAssertEqual(client.messages.last?.text, "Barn ")
        XCTAssertEqual(client.messages.last?.isPending, true)

        client.handleIncoming(chunk(id, 1, "Owl", final: true, conversation: conversation, model: "Apple Intelligence"))
        XCTAssertEqual(client.messages.count, 2, "chunks update one bubble, they do not stack")
        XCTAssertEqual(client.messages.last?.text, "Barn Owl")
        XCTAssertEqual(client.messages.last?.isPending, false)
        XCTAssertEqual(client.messages.last?.modelName, "Apple Intelligence")
        XCTAssertEqual(client.conversationID, conversation)
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testOutOfOrderChunksStillAssemble() {
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        client.handleIncoming(chunk(id, 1, "world", final: true))
        client.handleIncoming(chunk(id, 0, "hello "))
        XCTAssertEqual(client.messages.last?.text, "hello world")
        XCTAssertEqual(client.messages.last?.isPending, false)
    }

    func testMalformedIncomingMessageIsIgnored() {
        let client = makeClient()
        client.handleIncoming(["garbage": 1])
        XCTAssertTrue(client.messages.isEmpty)
    }

    func testQueuedUserInfoAnswerIsHandledLikeALiveOne() async {
        transport.isReachable = false
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.transferred[0])
        client.session(WCSession.default, didReceiveUserInfo: chunk(id, 0, "answer", final: true))
        await Task.yield()
        XCTAssertEqual(client.messages.last?.text, "answer")
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testLiveMessageCallbackFeedsTheTranscript() async {
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        client.session(WCSession.default, didReceiveMessage: chunk(id, 0, "live", final: true))
        await Task.yield()
        XCTAssertEqual(client.messages.last?.text, "live")
    }

    // MARK: Speaking

    func testFinalReplyIsSpokenOnlyWhenEnabledAndNotAnError() {
        let client = makeClient()
        client.speakReplies = true
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        client.handleIncoming(chunk(id, 0, "spoken answer", final: true))
        XCTAssertEqual(speaker.spoken, ["spoken answer"])

        client.send(prompt: "again")
        let id2 = requestID(of: transport.sent[1].message)
        client.handleIncoming(chunk(id2, 0, "it broke", final: true, error: true))
        XCTAssertEqual(speaker.spoken, ["spoken answer"], "errors are shown, never read aloud")
        XCTAssertEqual(client.messages.last?.isError, true)
    }

    func testToggleIsPersistedAndForwardedToTheSpeaker() {
        let client = makeClient()
        client.speakReplies = true
        XCTAssertTrue(defaults.bool(forKey: "WatchSpeakReplies"))
        client.speakReplies = false
        XCTAssertFalse(defaults.bool(forKey: "WatchSpeakReplies"))
        XCTAssertEqual(speaker.enabledStates, [false, true, false])   // seed, on, off
    }

    func testRepliesAreSilentWhenToggleOff() {
        let client = makeClient()
        client.send(prompt: "q")
        client.handleIncoming(chunk(requestID(of: transport.sent[0].message), 0, "quiet", final: true))
        XCTAssertTrue(speaker.spoken.isEmpty)
    }

    func testStopSpeakingForwards() {
        let client = makeClient()
        client.stopSpeaking()
        XCTAssertEqual(speaker.stops, 1)
    }

    // MARK: Timeout and retry

    func testTimeoutTurnsTheSpinnerIntoAnErrorWithRetry() {
        let client = makeClient()
        client.send(prompt: "slow question")
        let id = requestID(of: transport.sent[0].message)

        client.replyTimedOut(requestID: id, prompt: "slow question")

        let bubble = client.messages.last
        XCTAssertEqual(bubble?.kind, .assistant)
        XCTAssertEqual(bubble?.isError, true)
        XCTAssertEqual(bubble?.retryPrompt, "slow question")
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testTimeoutAfterAnswerDoesNothing() {
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        client.handleIncoming(chunk(id, 0, "done", final: true))
        client.replyTimedOut(requestID: id, prompt: "q")
        XCTAssertEqual(client.messages.last?.text, "done")
        XCTAssertEqual(client.messages.last?.isError, false)
    }

    func testRealTimerFiresWhenNothingArrives() {
        let client = makeClient()
        client.replyTimeoutOverride = 0.01
        client.send(prompt: "never answered")
        let timedOut = expectation(description: "timeout bubble")
        func check() {
            if client.messages.contains(where: { $0.retryPrompt != nil }) { timedOut.fulfill() }
            else { DispatchQueue.main.async { MainActor.assumeIsolated { check() } } }
        }
        check()
        wait(for: [timedOut], timeout: 10)
        XCTAssertFalse(client.isAwaitingReply)
    }

    func testRetryReplacesTheErrorBubbleWithAFreshRequest() {
        let client = makeClient()
        client.send(prompt: "again please")
        let id = requestID(of: transport.sent[0].message)
        client.replyTimedOut(requestID: id, prompt: "again please")

        client.retry(messageID: id)

        XCTAssertNil(client.messages.first { $0.id == id && $0.kind == .assistant })
        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(WatchRelayRequest(dictionary: transport.sent[1].message)?.prompt, "again please")
        XCTAssertTrue(client.isAwaitingReply)
    }

    func testRetryOfABubbleWithoutRetryPromptIsIgnored() {
        let client = makeClient()
        client.send(prompt: "q")
        client.retry(messageID: client.messages[0].id)
        XCTAssertEqual(transport.sent.count, 1)
        client.retry(messageID: UUID())
        XCTAssertEqual(transport.sent.count, 1)
    }

    func testLateAnswerSupersedesTheTimeoutState() {
        let client = makeClient()
        client.send(prompt: "q")
        let id = requestID(of: transport.sent[0].message)
        client.replyTimedOut(requestID: id, prompt: "q")
        client.handleIncoming(chunk(id, 0, "better late", final: true))

        let bubble = client.messages.first { $0.id == id && $0.kind == .assistant }
        XCTAssertEqual(bubble?.text, "better late")
        XCTAssertEqual(bubble?.isError, false)
        XCTAssertNil(bubble?.retryPrompt)
    }

    // MARK: Model picker

    func testRefreshAsksPhoneAndAppliesReply() async {
        let client = makeClient()
        client.refreshAvailableModels()
        XCTAssertTrue(WatchModelListMessage.isRequest(transport.sent[0].message))

        transport.sent[0].reply?(WatchModelListMessage.reply(
            models: [WatchRelayModelInfo(id: "a::1", displayName: "Alpha"),
                     WatchRelayModelInfo(id: "b::2", displayName: "Beta")],
            defaultModelID: "b::2"))
        await Task.yield()

        XCTAssertEqual(client.availableModels.map(\.displayName), ["Alpha", "Beta"])
        XCTAssertEqual(client.defaultModelID, "b::2")
        XCTAssertEqual(client.selectedModelDisplayName, "Beta", "Automatic resolves to the phone's default")
        client.selectedModelID = "a::1"
        XCTAssertEqual(client.selectedModelDisplayName, "Alpha")
    }

    func testRefreshIsQuietWhileUnreachableOrNotActivated() {
        transport.isReachable = false
        let client = makeClient()
        client.refreshAvailableModels()
        transport.isReachable = true
        transport.isActivated = false
        client.refreshAvailableModels()
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testUnparseableModelReplyIsDropped() async {
        let client = makeClient()
        client.refreshAvailableModels()
        transport.sent[0].reply?(["nonsense": true])
        await Task.yield()
        XCTAssertTrue(client.availableModels.isEmpty)
    }

    func testPinnedModelThatVanishesFromThePhoneFallsBackToAutomatic() {
        let client = makeClient()
        client.selectedModelID = "gone::x"
        client.applyModelList([WatchRelayModelInfo(id: "a::1", displayName: "Alpha")], defaultModelID: "a::1")
        XCTAssertNil(client.selectedModelID)

        client.selectedModelID = "a::1"
        client.applyModelList([WatchRelayModelInfo(id: "a::1", displayName: "Alpha")], defaultModelID: nil)
        XCTAssertEqual(client.selectedModelID, "a::1")
        XCTAssertNil(client.defaultModelID)
    }

    // MARK: Delegate callbacks

    func testReachabilityChangeUpdatesStateAndRefreshesModels() async {
        let client = makeClient()
        transport.isReachable = false
        client.sessionReachabilityDidChange(WCSession.default)
        await Task.yield()
        XCTAssertFalse(client.isPhoneReachable)
        XCTAssertTrue(transport.sent.isEmpty)

        transport.isReachable = true
        client.sessionReachabilityDidChange(WCSession.default)
        await Task.yield()
        XCTAssertTrue(client.isPhoneReachable)
        XCTAssertEqual(transport.sent.count, 1, "becoming reachable pulls the phone's model list")
    }

    func testActivationCompletionReportsReachability() async {
        let client = makeClient()
        client.session(WCSession.default, activationDidCompleteWith: .activated, error: nil)
        await Task.yield()
        XCTAssertTrue(client.isPhoneReachable)
        XCTAssertEqual(transport.sent.count, 1)
    }
}

// MARK: - Speaker facade and audio glue

private enum Event: Equatable { case activate, deactivate, speak(String), stop }

@MainActor
private final class RecordingSynth: SpokenReplySynthesizing {
    var onUtteranceFinished: (@MainActor () -> Void)?
    var log: EventLog
    init(_ log: EventLog) { self.log = log }
    func speakUtterance(_ text: String) { log.events.append(.speak(text)) }
    func stopSpeakingNow() { log.events.append(.stop) }
}

@MainActor
private final class RecordingSession: SpokenReplyAudioSessionControlling {
    var log: EventLog
    init(_ log: EventLog) { self.log = log }
    func activatePlayback(_ completion: @escaping @MainActor (Bool) -> Void) {
        log.events.append(.activate)
        completion(true)
    }
    func deactivate() { log.events.append(.deactivate) }
}

@MainActor
private final class EventLog { var events: [Event] = [] }

@MainActor
final class WatchSpeakerTests: XCTestCase {

    private func makeSpeaker(enabled: Bool = false) -> (WatchSpeaker, EventLogProbe) {
        let log = EventLog()
        let engine = SpokenReplyEngine(synthesizer: RecordingSynth(log), audioSession: RecordingSession(log), isEnabled: enabled)
        return (WatchSpeaker(engine: engine), EventLogProbe(log))
    }

    func testDisabledSpeakerStaysSilent() {
        let (speaker, probe) = makeSpeaker()
        speaker.speak("hello")
        XCTAssertTrue(probe.events.isEmpty)
    }

    func testEnabledSpeakerActivatesThenSpeaksThenReleasesOnDisable() {
        let (speaker, probe) = makeSpeaker()
        speaker.setEnabled(true)
        speaker.speak("hello")
        XCTAssertEqual(probe.events, [.activate, .speak("hello")])

        speaker.setEnabled(false)
        XCTAssertTrue(probe.events.contains(.deactivate), "turning the toggle off releases the audio session")
    }

    func testStopSilencesAndReleases() {
        let (speaker, probe) = makeSpeaker(enabled: true)
        speaker.speak("hello")
        speaker.stop()
        XCTAssertEqual(probe.events.suffix(2), [.stop, .deactivate])
    }

    func testRealAudioSessionAdapterActivatesAndDeactivates() {
        let session = WatchSpokenReplyAudioSession()
        let activated = expectation(description: "activation completes")
        var success = false
        session.activatePlayback { ok in success = ok; activated.fulfill() }
        wait(for: [activated], timeout: 5)
        XCTAssertTrue(success)
        session.deactivate()
    }

    func testRealSynthesizerStopReportsCancellationAndIsSafeWhenIdle() {
        let synth = SystemSpokenReplySynthesizer()
        var finished = 0
        synth.onUtteranceFinished = { finished += 1 }
        synth.stopSpeakingNow()     // nothing playing: must not touch the (unstarted) engine
        XCTAssertEqual(finished, 1, "stop is a synchronous 'cancelled' signal for the engine")
    }

    func testRouteLogNeverCrashesWithoutAnOutputRoute() {
        WatchSpeakerRouteLog.log("test context")
    }
}

/// Read-only window onto the private log so test helpers can return it.
@MainActor
private struct EventLogProbe {
    private let log: EventLog
    init(_ log: EventLog) { self.log = log }
    var events: [Event] { log.events }
}
