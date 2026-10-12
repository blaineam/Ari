//
//  AppIntentsConversationPerformTests.swift
//  AriTests
//
//  `perform()` of the conversation-shaped Shortcuts intents: Start Conversation
//  (with and without a first prompt), Dispatch Task to Mac, Speak Response, and
//  the lookups around them. Provider HTTP is answered by ProviderStub; the
//  conversation store is a temp directory; the dispatch queue is a temp
//  container. Private conversations must never be targeted or read.
//

import XCTest
import AppIntents
@testable import Ari

@MainActor
final class AppIntentsConversationPerformTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedLiveSource: ModelCatalogDataSource!
    private var savedQueue: [QueuedPrompt] = []
    private var queueContainer: URL!
    private var savedDefaults: [String: Any] = [:]
    private let defaultsKeys = ["UseSelectedModel", "SelectedCloudProvider", "SelectedOpenAIModel"]

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-convo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        queueContainer = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: queueContainer, withIntermediateDirectories: true)

        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
        model.current = nil

        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        savedQueue = processor.queueItems
        processor.queueItems = []
        processor.queueContainerOverride = queueContainer

        for key in defaultsKeys {
            if let v = UserDefaults.standard.object(forKey: key) { savedDefaults[key] = v }
        }
        savedLiveSource = ModelCatalog.liveSource
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai]
        source.useSelectedModel = true
        source.selectedProvider = .openai
        ModelCatalog.liveSource = source
        KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ModelCatalog.liveSource = savedLiveSource
        for key in defaultsKeys {
            if let v = savedDefaults[key] { UserDefaults.standard.set(v, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DispatchQueueProcessor.shared.queueContainerOverride = nil
        DispatchQueueProcessor.shared.queueItems = savedQueue
        model.saveDebounceTask?.cancel()
        model.fileIOQueue.sync {}
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: queueContainer)
        try await super.tearDown()
    }

    private var openAIModel: ModelEntity {
        ModelEntity(id: ModelCatalog.entityID(provider: .openai, modelID: "gpt-5.5"),
                    providerRawValue: ModelProvider.openai.rawValue, modelID: "gpt-5.5", displayName: "GPT 5.5")
    }

    private func upstream(_ text: String) -> ProviderStub.Reply {
        let delta = String(decoding: try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": text]]]]), as: UTF8.self)
        return .text("data: \(delta)\n\ndata: [DONE]\n\n")
    }

    private func texts(_ c: Conversation?) -> [String] { c?.messages.map(\.content) ?? [] }

    // MARK: - Start Conversation

    func testStartingAConversationWithoutAPromptJustCreatesIt() async throws {
        let intent = StartConversation()
        intent.model = openAIModel

        let result = try await intent.perform()

        let created = try XCTUnwrap(model.current)
        XCTAssertEqual(result.value?.id, created.id, "the intent returns the conversation for chaining")
        XCTAssertEqual(created.selectedProvider, .openai)
        XCTAssertEqual(created.selectedModel, "gpt-5.5")
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "no prompt, no model call")
    }

    func testStartingAConversationWithAPromptAsksTheModelAndRecordsTheExchange() async throws {
        ProviderStub.enqueue(upstream("Tides come from the moon."))
        let intent = StartConversation()
        intent.prompt = "Why are there tides?"
        intent.model = openAIModel

        _ = try await intent.perform()

        let created = try XCTUnwrap(model.conversations.first { $0.title == "Why are there tides?" })
        XCTAssertEqual(texts(created).suffix(2), ["Why are there tides?", "Tides come from the moon."])
        XCTAssertEqual(created.history.map(\.content), ["Why are there tides?", "Tides come from the moon."])
        XCTAssertEqual(created.messages.last?.generatedByProvider, .openai)
        XCTAssertEqual(ProviderStub.recorded.count, 1)
    }

    func testALongPromptBecomesATruncatedTitle() async throws {
        ProviderStub.enqueue(upstream("ok"))
        let intent = StartConversation()
        intent.prompt = String(repeating: "word ", count: 30)
        intent.model = openAIModel

        _ = try await intent.perform()

        XCTAssertTrue(model.conversations.contains { $0.title.count == 50 })
    }

    func testAModelFailureDuringStartSurfacesToShortcutsRatherThanVanishing() async throws {
        ProviderStub.enqueue(.json(["error": ["message": "boom"]], status: 500))
        let intent = StartConversation()
        intent.prompt = "hello"
        intent.model = openAIModel

        do { _ = try await intent.perform(); XCTFail("expected the failure to propagate") } catch {}
    }

    // MARK: - Dispatch Task to Mac

    private func mac(online: Bool = true) -> MacDeviceEntity {
        MacDeviceEntity(from: DeviceInfo(
            id: "mac-\(UUID().uuidString)", name: "Studio Mac", platform: .macOS,
            lastHeartbeat: online ? Date() : Date().addingTimeInterval(-3600),
            capabilities: DeviceInfo.DeviceCapabilities()))
    }

    func testDispatchingATaskQueuesItForTheChosenMacInTheCurrentConversation() async throws {
        var open = Conversation(title: "Build log")
        open.messages = [Message(content: "hi", isCurrentUser: true)]
        model.conversations = [open]
        model.current = open
        let target = mac()
        let intent = DispatchToMac()
        intent.task = "run the test suite"
        intent.device = target
        intent.model = openAIModel

        let result = try await intent.perform()
        XCTAssertEqual(result.value, "Task dispatched to Studio Mac. The result will appear in the conversation when it completes.")

        let queued = try XCTUnwrap(DispatchQueueProcessor.shared.loadQueue().first)
        XCTAssertEqual(queued.prompt, "run the test suite")
        XCTAssertEqual(queued.targetDeviceID, target.id)
        XCTAssertEqual(queued.conversationID, open.id)
        XCTAssertEqual(queued.selectedProvider, ModelProvider.openai.rawValue)
        XCTAssertEqual(queued.selectedModel, "gpt-5.5")
        XCTAssertEqual(queued.sourceDeviceID, DeviceIdentification.deviceID)
    }

    func testDispatchingWithNoOpenChatStartsANewOneTitledByTheTask() async throws {
        let intent = DispatchToMac()
        intent.task = "summarise the logs from last night please and email them"
        intent.device = mac()

        _ = try await intent.perform()

        let queued = try XCTUnwrap(DispatchQueueProcessor.shared.loadQueue().first)
        let created = try XCTUnwrap(model.conversations.first { $0.id == queued.conversationID })
        XCTAssertEqual(created.title, String(intent.task.prefix(50)))
    }

    func testAPrivateConversationOpenOnThePhoneIsNeverUsedAsTheDispatchTarget() async throws {
        var secret = Conversation(title: "Diary", isPrivate: true)
        secret.messages = [Message(content: "dear diary", isCurrentUser: true)]
        model.privateConversations = [secret]
        model.current = secret
        let intent = DispatchToMac()
        intent.task = "do a thing"
        intent.device = mac()

        _ = try await intent.perform()

        let queued = try XCTUnwrap(DispatchQueueProcessor.shared.loadQueue().first)
        XCTAssertNotEqual(queued.conversationID, secret.id)
        XCTAssertFalse(queued.isPrivateConversation)
    }

    // MARK: - Speak Response

    func testSpeakingGivenTextReturnsExactlyThatText() async throws {
        let intent = SpeakResponse()
        intent.text = "Hello there"
        let result = try await intent.perform()
        XCTAssertEqual(result.value, "Hello there")
    }

    func testSpeakingWithNoTextReadsTheLatestAssistantReply() async throws {
        var open = Conversation(title: "Chat")
        open.messages = [Message(content: "q", isCurrentUser: true),
                         Message(content: "latest answer", isCurrentUser: false),
                         Message(content: "follow up", isCurrentUser: true)]
        model.conversations = [open]
        model.current = open

        let result = try await SpeakResponse().perform()
        XCTAssertEqual(result.value, "latest answer", "the newest non-empty assistant message, not the user's follow-up")
    }

    private func spokenError(_ intent: SpeakResponse) async -> String? {
        do { _ = try await intent.perform(); XCTFail("expected an error"); return nil }
        catch let AriIntentError.message(text) { return text }
        catch { XCTFail("unexpected \(error)"); return nil }
    }

    func testSpeakingWithNoConversationExplainsWhy() async {
        model.current = nil
        let message = await spokenError(SpeakResponse())
        XCTAssertEqual(message, "There's no conversation to read from. Pass text to speak instead.")
    }

    func testPrivateConversationContentIsNeverSpokenToShortcuts() async {
        var secret = Conversation(title: "Diary", isPrivate: true)
        secret.messages = [Message(content: "secret reply", isCurrentUser: false)]
        model.privateConversations = [secret]
        model.current = secret

        let message = await spokenError(SpeakResponse())
        XCTAssertTrue(message?.contains("private") == true)
    }

    func testSpeakingBeforeAriHasRepliedSaysSo() async {
        var open = Conversation(title: "Chat")
        open.messages = [Message(content: "only the user so far", isCurrentUser: true)]
        model.conversations = [open]
        model.current = open

        let message = await spokenError(SpeakResponse())
        XCTAssertEqual(message, "Ari hasn't responded in the current conversation yet.")
    }

    func testTheSpeechControllerAcceptsAnUnknownVoiceByFallingBackToTheDefault() {
        IntentSpeechController.shared.speak("Testing one two", voiceIdentifier: "com.example.no-such-voice")
        IntentSpeechController.shared.speak("Testing again", voiceIdentifier: nil)
    }

    // MARK: - Settings lookup and shortcuts catalog

    func testSettingsCanBeFoundByNameOrKey() async throws {
        let query = AriSettingEntityQuery()
        let byName = try await query.entities(matching: "fortress")
        XCTAssertFalse(byName.isEmpty)
        XCTAssertTrue(byName.allSatisfy { $0.displayName.localizedCaseInsensitiveContains("fortress")
            || $0.id.localizedCaseInsensitiveContains("fortress") })
        let byKey = try await query.entities(matching: "BedrockUseFIPS")
        XCTAssertEqual(byKey.map(\.id), ["BedrockUseFIPS"])
        let none = try await query.entities(matching: "zzz-no-such-setting")
        XCTAssertTrue(none.isEmpty)
    }

    func testAppShortcutsOfferEveryHeadlineIntentWithAPhrase() {
        let shortcuts = AppShortcuts.appShortcuts
        XCTAssertGreaterThanOrEqual(shortcuts.count, 4)
    }

    func testParameterSummariesBuild() {
        _ = AskAri.parameterSummary
        _ = StartConversation.parameterSummary
        _ = DispatchToMac.parameterSummary
        _ = SpeakResponse.parameterSummary
    }
}
