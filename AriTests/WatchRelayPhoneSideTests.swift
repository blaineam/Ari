//
//  WatchRelayPhoneSideTests.swift
//  AriTests
//
//  The iPhone half of the Apple Watch relay beyond the pure router: which
//  conversation a watch exchange lands in (and that it never lands in a private
//  one), the history sent as context, the model list reply, the background
//  Metal guard, and the WCSession delegate entry points driven directly.
//
//  Runs against a temp directory standing in for the iCloud container so no
//  real conversation is touched; the stored "Apple Watch" id lives in
//  UserDefaults and is saved and restored around every test.
//

import XCTest
import WatchConnectivity
@testable import Ari

@MainActor
final class WatchConversationStoreTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedStoredID: Any?
    private let store = WatchConversationStore()

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        savedStoredID = UserDefaults.standard.object(forKey: WatchConversationStore.storedIDDefaultsKey)
        UserDefaults.standard.removeObject(forKey: WatchConversationStore.storedIDDefaultsKey)
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
        model.current = nil
    }

    override func tearDown() async throws {
        model.saveDebounceTask?.cancel()
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        if let savedStoredID {
            UserDefaults.standard.set(savedStoredID, forKey: WatchConversationStore.storedIDDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: WatchConversationStore.storedIDDefaultsKey)
        }
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func regular(_ title: String, history: Int = 0, isPrivate: Bool = false) -> Conversation {
        var conversation = Conversation(title: title, isPrivate: isPrivate)
        conversation.history = (0..<history).map {
            Ari.Chat(role: $0 % 2 == 0 ? .user : .bot, content: "turn \($0)")
        }
        return conversation
    }

    private var storedID: UUID? {
        UserDefaults.standard.string(forKey: WatchConversationStore.storedIDDefaultsKey).flatMap(UUID.init(uuidString:))
    }

    // MARK: - Where exchanges land

    func testWithNoSuitableConversationADedicatedWatchConversationIsCreated() throws {
        let id = try XCTUnwrap(store.appendExchange(question: "what time is it", response: "noon",
                                                    providerRawValue: ModelProvider.openai.rawValue, modelID: "gpt-x"))

        let created = try XCTUnwrap((model.conversations + model.privateConversations).first { $0.id == id })
        XCTAssertEqual(created.title, WatchConversationPolicy.title)
        XCTAssertFalse(created.isPrivate, "the watch never writes into the private section")
        XCTAssertEqual(created.messages.suffix(2).map(\.content), ["what time is it", "noon"])
        XCTAssertEqual(created.messages.last?.generatedByProvider, .openai)
        XCTAssertEqual(created.messages.last?.generatedByModel, "gpt-x")
        XCTAssertEqual(storedID, id, "the dedicated conversation is remembered for next time")
    }

    func testASecondExchangeReusesTheSameConversation() throws {
        let first = try XCTUnwrap(store.appendExchange(question: "one", response: "1", providerRawValue: "openai", modelID: "m"))
        model.current = nil
        let second = try XCTUnwrap(store.appendExchange(question: "two", response: "2", providerRawValue: "openai", modelID: "m"))

        XCTAssertEqual(first, second)
        let conversation = try XCTUnwrap(model.conversations.first { $0.id == first })
        XCTAssertEqual(conversation.messages.suffix(4).map(\.content), ["one", "1", "two", "2"])
    }

    func testAnExchangePiggybacksOnTheChatTheUserHasOpenWithoutHijackingTheWatchHome() throws {
        var open = regular("Trip planning")
        open.messages = [Message(content: "hi", isCurrentUser: true)]
        model.conversations = [open]
        model.current = open

        let id = try XCTUnwrap(store.appendExchange(question: "q", response: "a", providerRawValue: "openai", modelID: "m"))

        XCTAssertEqual(id, open.id)
        XCTAssertNil(storedID, "only the Apple Watch conversation becomes the remembered home")
        XCTAssertEqual(model.conversations.first { $0.id == open.id }?.messages.suffix(2).map(\.content), ["q", "a"])
    }

    func testAPrivateConversationOpenOnThePhoneIsNeverTargeted() throws {
        let secret = regular("Secret", isPrivate: true)
        model.privateConversations = [secret]
        model.current = secret

        let id = try XCTUnwrap(store.appendExchange(question: "q", response: "a", providerRawValue: "openai", modelID: "m"))

        XCTAssertNotEqual(id, secret.id)
        XCTAssertEqual(model.privateConversations.first?.messages.count, secret.messages.count,
                       "nothing was appended to the private conversation")
    }

    func testAnUnknownProviderRawValueFallsBackToLocalWhenRecording() throws {
        let id = try XCTUnwrap(store.appendExchange(question: "q", response: "a", providerRawValue: "no-such-provider", modelID: "m"))
        let conversation = try XCTUnwrap(model.conversations.first { $0.id == id })
        XCTAssertEqual(conversation.messages.last?.generatedByProvider, .local)
    }

    // MARK: - History context

    func testRecentHistoryIsEmptyWhenThereIsNothingToContinue() {
        XCTAssertEqual(store.recentHistory().count, 0)
    }

    func testRecentHistoryIsCappedToTheNewestTurns() {
        var open = regular("Long chat", history: WatchConversationStore.historyCap + 5)
        open.messages = [Message(content: "x", isCurrentUser: true)]
        model.conversations = [open]
        model.current = open

        let history = store.recentHistory()

        XCTAssertEqual(history.count, WatchConversationStore.historyCap)
        XCTAssertEqual(history.last?.content, "turn \(WatchConversationStore.historyCap + 4)")
        XCTAssertEqual(history.first?.content, "turn 5")
    }

    func testRecentHistoryNeverReadsAPrivateConversation() {
        var secret = regular("Secret", history: 4, isPrivate: true)
        secret.messages = [Message(content: "x", isCurrentUser: true)]
        model.privateConversations = [secret]
        model.current = secret

        XCTAssertTrue(store.recentHistory().isEmpty)
    }
}

// MARK: - Model list, background guard and the WCSession entry points

@MainActor
final class WatchRelayPhoneEntryPointTests: XCTestCase {

    func testModelListReplyDescribesTheEnabledCatalogForTheWatchPicker() throws {
        let reply = WatchModelCatalogProvider.modelListReply()

        let parsed = try XCTUnwrap(WatchModelListMessage.parseReply(reply))
        let ids = parsed.models.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "each model appears once")
        if let defaultID = parsed.defaultModelID {
            XCTAssertTrue(ids.contains(defaultID), "the default the picker preselects must be one it lists")
        }
    }

    func testCloudProvidersAreAlwaysAllowedThroughTheBackgroundGuard() throws {
        for provider: ModelProvider in [.openai, .anthropic, .gemini] {
            XCTAssertNoThrow(try MetalBackgroundGuard.assertForegroundIfMetal(provider))
        }
    }

    func testLocalInferenceIsBlockedExactlyWhenTheAppIsBackgrounded() {
        let backgrounded = UIApplication.shared.applicationState == .background
        do {
            try MetalBackgroundGuard.assertForegroundIfMetal(.local)
            XCTAssertFalse(backgrounded, "local Metal work must not run while backgrounded")
        } catch {
            XCTAssertTrue(backgrounded)
            XCTAssertTrue(error.localizedDescription.contains("Open Ari"),
                          "the watch is told what to do instead of the process being killed")
        }
    }

    func testApplicationStateIsReadableOnTheMainThread() {
        XCTAssertEqual(PhoneWatchSessionManager.applicationStateRawValue(), UIApplication.shared.applicationState.rawValue)
    }

    func testApplicationStateIsReportedAsUnreadableOffTheMainThread() async {
        let value = await Task.detached { PhoneWatchSessionManager.applicationStateRawValue() }.value
        XCTAssertEqual(value, -1)
    }

    func testTheModelListRequestIsAnsweredThroughTheReplyHandler() async throws {
        guard WCSession.isSupported() else { throw XCTSkip("WatchConnectivity is unavailable on this runtime") }
        let replied = expectation(description: "model list reply")
        var reply: [String: Any] = [:]

        PhoneWatchSessionManager.shared.session(WCSession.default, didReceiveMessage: WatchModelListMessage.request()) {
            reply = $0
            replied.fulfill()
        }
        await fulfillment(of: [replied], timeout: 10)

        XCTAssertNotNil(WatchModelListMessage.parseReply(reply))
    }

    func testAMalformedLiveQuestionIsStillAckedBeforeAnyWork() async throws {
        guard WCSession.isSupported() else { throw XCTSkip("WatchConnectivity is unavailable on this runtime") }
        PhoneWatchSessionManager.shared.activate()   // registers the router, as AriApp.init does
        let acked = expectation(description: "ack")
        var frame: [String: Any]?
        let message: [String: Any] = [WatchRelayKey.type: "garbage"]

        PhoneWatchSessionManager.shared.session(WCSession.default, didReceiveMessage: message) {
            frame = $0
            acked.fulfill()
        }
        await fulfillment(of: [acked], timeout: 10)

        XCTAssertEqual(frame.map { $0.isEmpty }, false, "the watch's reply handler is satisfied immediately")
    }

    func testAQueuedUserInfoThatIsNotAnAskIsIgnored() {
        // Must return without routing anything (a stray transfer from another feature).
        PhoneWatchSessionManager.shared.session(WCSession.default, didReceiveUserInfo: ["unrelated": 1])
    }
}

// MARK: - The live backend the router uses on the phone

@MainActor
final class WatchLiveBackendTests: XCTestCase {

    private var savedLiveSource: ModelCatalogDataSource!

    override func setUp() async throws {
        try await super.setUp()
        savedLiveSource = ModelCatalog.liveSource
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai]
        source.useSelectedModel = true
        source.selectedProvider = .openai
        ModelCatalog.liveSource = source
        KeychainManager.shared.setString("sk-watch", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ModelCatalog.liveSource = savedLiveSource
        try await super.tearDown()
    }

    private func upstream(_ text: String) -> ProviderStub.Reply {
        let delta = String(decoding: try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": text]]]]), as: UTF8.self)
        return .text("data: \(delta)\n\ndata: [DONE]\n\n")
    }

    func testTheWatchQuestionIsAnsweredByTheAppsCurrentModelWhenNoneIsRequested() async throws {
        ProviderStub.enqueue(upstream("It is noon."))

        let result = try await LiveWatchInferenceBackend().respond(to: "time?", history: [], requestedModelEntityID: nil)

        XCTAssertEqual(result.text, "It is noon.")
        XCTAssertEqual(result.providerRawValue, ModelProvider.openai.rawValue)
        XCTAssertEqual(result.modelID, "gpt-5.5")
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer sk-watch")
    }

    func testARequestedModelStillInTheCatalogIsHonoured() async throws {
        ProviderStub.enqueue(upstream("ok"))
        let requested = ModelCatalog.entityID(provider: .openai, modelID: "gpt-5.5")

        let result = try await LiveWatchInferenceBackend().respond(to: "q", history: [], requestedModelEntityID: requested)

        XCTAssertEqual(result.modelID, "gpt-5.5")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "gpt-5.5")
    }

    func testARequestedModelThatWasDisabledFallsBackToTheCurrentSelection() async throws {
        ProviderStub.enqueue(upstream("fallback"))

        let result = try await LiveWatchInferenceBackend().respond(
            to: "q", history: [], requestedModelEntityID: ModelCatalog.entityID(provider: .anthropic, modelID: "claude-gone"))

        XCTAssertEqual(result.providerRawValue, ModelProvider.openai.rawValue, "no key for Anthropic: the request cannot be honoured")
        XCTAssertEqual(result.text, "fallback")
    }

    func testAMissingKeyReachesTheWatchAsAReadableMessage() async {
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        do {
            _ = try await LiveWatchInferenceBackend().respond(to: "q", history: [], requestedModelEntityID: nil)
            XCTFail("expected an error")
        } catch let AriIntentError.message(text) {
            XCTAssertTrue(text.contains("OpenAI API key"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}

// MARK: - Questions the watch queued while the phone was out of reach

@MainActor
final class WatchQueuedQuestionTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedLiveSource: ModelCatalogDataSource!
    private var savedStoredID: Any?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("watch-queued-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        savedStoredID = UserDefaults.standard.object(forKey: WatchConversationStore.storedIDDefaultsKey)
        UserDefaults.standard.removeObject(forKey: WatchConversationStore.storedIDDefaultsKey)
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
        model.current = nil

        savedLiveSource = ModelCatalog.liveSource
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai]
        source.useSelectedModel = true
        source.selectedProvider = .openai
        ModelCatalog.liveSource = source
        KeychainManager.shared.setString("sk-queued", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ModelCatalog.liveSource = savedLiveSource
        model.saveDebounceTask?.cancel()
        model.fileIOQueue.sync {}
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        if let savedStoredID {
            UserDefaults.standard.set(savedStoredID, forKey: WatchConversationStore.storedIDDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: WatchConversationStore.storedIDDefaultsKey)
        }
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testAQueuedQuestionIsAnsweredAndRecordedOnThePhone() async throws {
        guard WCSession.isSupported() else { throw XCTSkip("WatchConnectivity is unavailable on this runtime") }
        let delta = String(decoding: try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": "Queued answer."]]]]), as: UTF8.self)
        ProviderStub.enqueue(.text("data: \(delta)\n\ndata: [DONE]\n\n"))
        PhoneWatchSessionManager.shared.activate()   // registers the router, as AriApp.init does

        PhoneWatchSessionManager.shared.session(
            WCSession.default, didReceiveUserInfo: WatchRelayRequest(prompt: "queued while away").dictionary)

        let deadline = Date().addingTimeInterval(20)
        func recorded() -> Conversation? {
            model.conversations.first { $0.messages.contains { $0.content == "Queued answer." } }
        }
        while recorded() == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let conversation = try XCTUnwrap(recorded(), "the answer was never persisted")
        XCTAssertEqual(conversation.title, WatchConversationPolicy.title)
        XCTAssertEqual(conversation.messages.suffix(2).map(\.content), ["queued while away", "Queued answer."],
                       "the wrist-brevity instruction is wire plumbing and is not stored with the question")
    }

    func testAQueuedMessageOfAnotherTypeIsIgnored() async {
        PhoneWatchSessionManager.shared.session(WCSession.default, didReceiveUserInfo: ["type": "something-else"])
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }
}
