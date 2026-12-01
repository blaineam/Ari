//
//  ElevenLabsVoiceTests.swift
//  AriTests
//
//  The ElevenLabs voice is the one that leaves the device, so what is tested
//  here is mostly when it must NOT be used. Nothing reaches the network or the
//  keychain: the store runs on a stubbed session and in-memory closures, and
//  SpeechManager gets a recording cloud voice.
//

import XCTest
import AVFoundation
import ElevenLabsVoice
@testable import Ari

private final class ElevenLabsStubProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ElevenLabsVoiceStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var storedKey: String?
    private var keyReads = 0
    private var fortress = false

    override func setUp() async throws {
        suiteName = "test.elevenlabs.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        storedKey = nil
        keyReads = 0
        fortress = false
        ElevenLabsStubProtocol.requests = []
        ElevenLabsStubProtocol.status = 200
        ElevenLabsStubProtocol.body = Data("AUDIO".utf8)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeStore() -> ElevenLabsVoiceStore {
        ElevenLabsVoiceStore(environment: .init(
            defaults: defaults,
            readKey: { [unowned self] in self.keyReads += 1; return self.storedKey },
            writeKey: { [unowned self] in self.storedKey = $0; return true },
            deleteKey: { [unowned self] in self.storedKey = nil },
            isFortressEnabled: { [unowned self] in self.fortress },
            makeClient: { key in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ElevenLabsStubProtocol.self]
                return ElevenLabsClient(apiKey: key, session: URLSession(configuration: configuration))
            }
        ))
    }

    private func readyStore() -> ElevenLabsVoiceStore {
        let store = makeStore()
        store.saveKey("test-key")
        store.select(ElevenLabsVoice(voiceId: "voice1", name: "One"))
        store.repliesEnabled = true
        return store
    }

    private func assertRenderRefused(_ store: ElevenLabsVoiceStore,
                                     with expected: ElevenLabsVoiceStore.Unavailable,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await store.render("Secret.", rate: 0.5)
            XCTFail("should have refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ElevenLabsVoiceStore.Unavailable, expected, file: file, line: line)
        }
        XCTAssertTrue(ElevenLabsStubProtocol.requests.isEmpty, "nothing may be sent", file: file, line: line)
    }

    func testOffByDefaultAndNeverTouchesTheKeychainWhileOff() {
        let store = makeStore()
        XCTAssertFalse(store.repliesEnabled)
        XCTAssertFalse(store.isReadyForReplies)
        XCTAssertEqual(keyReads, 0)
        XCTAssertEqual(store.model, .flash)
    }

    func testSavingAKeyAloneDoesNotTurnRepliesOn() async {
        let store = makeStore()
        XCTAssertTrue(store.saveKey("  test-key \n"))
        XCTAssertEqual(storedKey, "test-key")
        XCTAssertFalse(store.isReadyForReplies)
        await assertRenderRefused(store, with: .notSetUp)
    }

    func testFortressModeRefusesRepliesPreviewsAndVoiceLoading() async {
        let store = readyStore()
        XCTAssertTrue(store.isReadyForReplies)
        fortress = true
        XCTAssertFalse(store.isReadyForReplies)
        await assertRenderRefused(store, with: .fortressMode)
        do {
            _ = try await store.preview("Sample.", voiceID: "voice1", rate: 0.5)
            XCTFail("preview should have refused")
        } catch {}
        await store.loadVoices()
        XCTAssertTrue(ElevenLabsStubProtocol.requests.isEmpty)
    }

    func testRenderUsesTheChosenVoiceAndModel() async throws {
        let store = readyStore()
        store.model = .multilingual
        let audio = try await store.render("Hello.", rate: 0.5)
        XCTAssertEqual(audio, Data("AUDIO".utf8))
        XCTAssertTrue(ElevenLabsStubProtocol.requests.first?.url?.path.hasSuffix("/text-to-speech/voice1") == true)
        XCTAssertEqual(ElevenLabsStubProtocol.requests.first?.value(forHTTPHeaderField: "xi-api-key"), "test-key")
        XCTAssertEqual(makeStore().model, .multilingual, "the choice is remembered")
    }

    func testRemovingTheKeyWithdrawsPermissionAndForgetsTheVoice() async {
        let store = readyStore()
        store.removeKey()
        XCTAssertNil(storedKey)
        XCTAssertFalse(store.hasKey)
        XCTAssertFalse(store.repliesEnabled)
        XCTAssertEqual(store.selectedVoiceID, "")
        await assertRenderRefused(store, with: .notSetUp)
    }

    func testAKeyThatArrivesLaterIsNoticed() {
        let store = makeStore()
        XCTAssertFalse(store.hasKey)
        storedKey = "synced-key"
        XCTAssertTrue(store.hasKey)
    }

    func testLoadingVoicesSortsAndSelectsOne() async {
        ElevenLabsStubProtocol.body = Data(
            #"{"voices":[{"voice_id":"z","name":"Zed"},{"voice_id":"a","name":"Amy"}],"has_more":false}"#.utf8)
        let store = makeStore()
        store.saveKey("test-key")
        await store.loadVoices()
        XCTAssertEqual(store.voices.map(\.name), ["Amy", "Zed"])
        XCTAssertEqual(store.selectedVoiceID, "a")
        XCTAssertNil(store.problem)
    }

    func testAFailureIsExplained() async {
        ElevenLabsStubProtocol.status = 401
        ElevenLabsStubProtocol.body = Data(#"{"detail":{"status":"quota_exceeded"}}"#.utf8)
        let store = readyStore()
        _ = try? await store.render("Hello.", rate: 0.5)
        XCTAssertEqual(store.problem, ElevenLabsVoiceStore.message(for: ElevenLabsError.quotaExceeded))
    }
}

@MainActor
private final class RecordingCloudVoice: CloudVoiceRendering {
    var isReadyForReplies = true
    var sent: [String] = []
    var error: Error?
    /// When set, a render waits here until cancelled, as a slow request would.
    var hang = false

    func render(_ text: String, rate: Double) async throws -> Data {
        sent.append(text)
        if hang { try await Task.sleep(nanoseconds: 30_000_000_000) }
        if let error { throw error }
        return Data("not really audio".utf8)
    }
}

@MainActor
final class SpeechManagerCloudVoiceTests: XCTestCase {

    private var synth: RecordingSynthesizer!
    private var cloud: RecordingCloudVoice!

    override func setUp() async throws {
        synth = RecordingSynthesizer()
        cloud = RecordingCloudVoice()
    }

    /// A bridge with Mi Speaks absent, so the only other voice is the system one.
    private func makeManager() -> SpeechManager {
        let bridge = MiSpeaksBridge(environment: .init(
            isInstalled: { false }, sharedContainer: { nil },
            defaults: { nil }, open: { _ in }))
        return SpeechManager(synthesizer: synth, bridge: bridge, cloudVoice: cloud)
    }

    private func wait(_ what: String, until condition: @escaping () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), what)
    }

    private func settle() async {
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    func testRepliesGoToTheCloudVoiceSentenceBySentence() async {
        let manager = makeManager()
        manager.speak("One. Two. ")
        manager.setAIResponseComplete(true)
        await wait("both sentences rendered") { self.cloud.sent == ["One.", "Two."] }
    }

    func testPrivateTextNeverReachesTheCloudVoice() async {
        let manager = makeManager()
        manager.speak("A secret. ", isPrivate: true)
        manager.setAIResponseComplete(true)
        await settle()
        XCTAssertEqual(cloud.sent, [])
        XCTAssertEqual(synth.spoken.map(\.speechString), ["A secret. "])
    }

    func testPrivateTextJoiningACloudReplyStaysOnTheDevice() async {
        let manager = makeManager()
        cloud.hang = true
        manager.speak("Public one. ")
        await wait("first sentence in flight") { self.cloud.sent.count == 1 }
        manager.speak("A secret. ", isPrivate: true)
        await settle()
        XCTAssertEqual(cloud.sent, ["Public one."])
        manager.stopSpeaking()
    }

    func testStoppingDoesNotReadTheCancelledSentenceAloud() async {
        let manager = makeManager()
        cloud.hang = true
        manager.speak("Stop me. And me. ")
        await wait("render in flight") { self.cloud.sent.count == 1 }
        manager.stopSpeaking()
        await settle()
        XCTAssertTrue(synth.spoken.isEmpty, "a cancelled render is not a failed voice")
        XCTAssertEqual(cloud.sent, ["Stop me."])
        XCTAssertFalse(manager.isSpeaking)
    }

    func testAFailureReadsEverythingLeftOnTheDevice() async {
        let manager = makeManager()
        cloud.error = ElevenLabsError.quotaExceeded
        manager.speak("One. Two. Thr")
        await wait("fell back") { !self.synth.spoken.isEmpty }
        XCTAssertEqual(synth.spoken.map(\.speechString), ["One. Two. Thr"])
        XCTAssertEqual(cloud.sent, ["One."])
    }

    func testWhenNotSetUpTheSystemVoiceReadsAndNothingIsSent() async {
        cloud.isReadyForReplies = false
        let manager = makeManager()
        manager.speak("Hello there. ")
        await settle()
        XCTAssertEqual(cloud.sent, [])
        XCTAssertEqual(synth.spoken.count, 1)
    }

    func testThePrivateFlagEndsWithTheReply() async {
        let manager = makeManager()
        manager.speak("A secret. ", isPrivate: true)
        manager.stopSpeaking()
        manager.setAIResponseComplete(false)
        manager.speak("Public. ")
        await wait("next reply uses the cloud voice") { self.cloud.sent == ["Public."] }
        manager.stopSpeaking()
    }
}
