//
//  AppIntentsEntityQueryTests.swift
//  AriTests
//
//  The pickers Shortcuts shows for Ari's intents: models, image models, image
//  edit models, Macs, voices, settings; what each entity says about itself; and
//  Open Conversation. Models come from a fixed catalog source, so the lists are
//  deterministic.
//

import XCTest
import AppIntents
@testable import Ari

@MainActor
final class AppIntentsEntityQueryTests: XCTestCase {

    private var savedLiveSource: ModelCatalogDataSource!
    private var savedRegistered: [DeviceInfo] = []
    private var savedConversations: [Conversation] = []
    private var savedCurrent: Conversation?

    override func setUp() async throws {
        try await super.setUp()
        // The app started the registry's 10-second refresh timers when the test
        // host launched; a tick landing mid-test replaces `registeredDevices`
        // with whatever is on disk and fails any test that seeded it.
        AriHelpersRegistry.shared.stop()
        savedLiveSource = ModelCatalog.liveSource
        savedRegistered = AriHelpersRegistry.shared.registeredDevices
        savedConversations = ChatModel.shared.conversations
        savedCurrent = ChatModel.shared.current
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai, .grok, .gemini]
        source.drawThingsServerConfigured = true
        ModelCatalog.liveSource = source
    }

    override func tearDown() async throws {
        ModelCatalog.liveSource = savedLiveSource
        AriHelpersRegistry.shared.registeredDevices = savedRegistered
        ChatModel.shared.saveDebounceTask?.cancel()
        ChatModel.shared.conversations = savedConversations
        ChatModel.shared.current = savedCurrent
        try await super.tearDown()
    }

    // MARK: - Chat models

    func testTheModelPickerListsTheCatalogAndResolvesByID() async throws {
        let query = ModelEntityQuery()
        let all = ModelCatalog.entities(from: ModelCatalog.liveSource)
        XCTAssertFalse(all.isEmpty)
        let first = try XCTUnwrap(all.first)

        let found = try await query.entities(for: [first.id, "OpenAI::not-in-the-catalog"])
        XCTAssertEqual(found.map(\.id), [first.id], "ids that aren't offered resolve to nothing")
    }

    func testModelEntitiesDescribeThemselvesWithNameAndProvider() throws {
        let entity = ModelEntity(id: "OpenAI::gpt-5.5", providerRawValue: "OpenAI", modelID: "gpt-5.5", displayName: "GPT 5.5")
        XCTAssertEqual(String(localized: entity.displayRepresentation.title), "GPT 5.5")
        XCTAssertEqual(entity.provider, .openai)
        XCTAssertNil(ModelEntity(id: "x", providerRawValue: "Nope", modelID: "m", displayName: "d").provider)
    }

    // MARK: - Image models

    func testImageModelPickerOffersOnlyImageCapableModels() async throws {
        let query = ImageModelEntityQuery()
        let suggested = try await query.suggestedEntities()

        XCTAssertFalse(suggested.isEmpty)
        for entity in suggested {
            XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: try XCTUnwrap(entity.provider), modelID: entity.modelID),
                          "\(entity.id) cannot make images")
        }
        let byID = try await query.entities(for: [suggested[0].id, "x"])
        XCTAssertEqual(byID.map(\.id), [suggested[0].id])
    }

    func testImageModelSearchMatchesNameModelOrProvider() async throws {
        let query = ImageModelEntityQuery()
        let suggested = try await query.suggestedEntities()
        let sample = try XCTUnwrap(suggested.first)

        let byModel = try await query.entities(matching: sample.modelID)
        XCTAssertTrue(byModel.contains { $0.id == sample.id })
        let byProvider = try await query.entities(matching: sample.providerRawValue.uppercased())
        XCTAssertTrue(byProvider.contains { $0.id == sample.id }, "matching ignores case")
        let none = try await query.entities(matching: "zzz-no-match")
        XCTAssertTrue(none.isEmpty)
    }

    func testTheDefaultImageModelIsOneTheUserCouldPick() async throws {
        let suggested = try await ImageModelEntityQuery().suggestedEntities().map(\.id)
        let chosen = await ImageModelEntityQuery().defaultResult()
        XCTAssertTrue(suggested.contains(try XCTUnwrap(chosen).id))
        XCTAssertEqual(chosen?.asModelEntity.id, chosen?.id)
        XCTAssertEqual(String(localized: try XCTUnwrap(chosen).displayRepresentation.title), chosen?.displayName)
    }

    func testEditModelPickerNeverOffersGenerateOnlyProviders() async throws {
        let query = ImageEditModelEntityQuery()
        let suggested = try await query.suggestedEntities()

        XCTAssertFalse(suggested.isEmpty)
        XCTAssertFalse(suggested.contains { $0.provider == .drawThings }, "Draw Things only generates in Ari")
        let sample = try XCTUnwrap(suggested.first)
        let byID = try await query.entities(for: [sample.id])
        XCTAssertEqual(byID.map(\.id), [sample.id])
        let matched = try await query.entities(matching: sample.modelID)
        XCTAssertTrue(matched.contains { $0.id == sample.id })
        let defaultEdit = await query.defaultResult()
        XCTAssertTrue(suggested.map(\.id).contains(try XCTUnwrap(defaultEdit).id))
        XCTAssertEqual(defaultEdit?.asModelEntity.modelID, defaultEdit?.modelID)
        XCTAssertEqual(String(localized: try XCTUnwrap(defaultEdit).displayRepresentation.title), defaultEdit?.displayName)
    }

    // MARK: - Macs

    private func device(_ name: String, platform: DeviceInfo.DevicePlatform, online: Bool) -> DeviceInfo {
        DeviceInfo(id: "dev-\(UUID().uuidString)", name: name, platform: platform,
                   lastHeartbeat: online ? Date() : Date().addingTimeInterval(-3600),
                   capabilities: DeviceInfo.DeviceCapabilities())
    }

    func testMacEntitiesDescribeNameAndOnlineState() {
        let online = MacDeviceEntity(from: device("Studio", platform: .macOS, online: true))
        let offline = MacDeviceEntity(from: device("Old Mac", platform: .macOS, online: false))
        XCTAssertTrue(online.isOnline)
        XCTAssertFalse(offline.isOnline)
        XCTAssertEqual(String(localized: online.displayRepresentation.title), "Studio")
        XCTAssertNotEqual(String(localized: online.displayRepresentation.subtitle ?? ""),
                          String(localized: offline.displayRepresentation.subtitle ?? ""))
    }

    func testTheMacPickerQueriesRefreshTheRegistryAndOnlyEverReturnMacs() async throws {
        // The query refreshes the registry from the iCloud container first, so
        // what it returns is whatever that holds (nothing, in a test host).
        // The rule under test: nothing it returns is anything but a Mac.
        let query = MacDeviceEntityQuery()

        let suggested = try await query.suggestedEntities()
        let registered = Dictionary(uniqueKeysWithValues: AriHelpersRegistry.shared.registeredDevices.map { ($0.id, $0) })
        for entity in suggested {
            XCTAssertEqual(registered[entity.id]?.platform, .macOS, "\(entity.name) is not a Mac")
        }
        let byID = try await query.entities(for: ["not-a-registered-device"])
        XCTAssertTrue(byID.isEmpty)
        let none = try await query.entities(matching: "no-such-mac-\(UUID().uuidString)")
        XCTAssertTrue(none.isEmpty)
    }

    // MARK: - Voices and settings

    func testVoiceAndSettingEntitiesDescribeThemselves() async throws {
        let voices = try await SpeechVoiceEntityQuery().suggestedEntities()
        if let voice = voices.first {
            XCTAssertEqual(String(localized: voice.displayRepresentation.title), voice.name)
        }
        let settings = try await AriSettingEntityQuery().suggestedEntities()
        let sample = try XCTUnwrap(settings.first)
        XCTAssertEqual(String(localized: sample.displayRepresentation.title), sample.displayName)
        let byID = try await AriSettingEntityQuery().entities(for: [sample.id, "no-such-setting"])
        XCTAssertEqual(byID.map(\.id), [sample.id])
    }

    // MARK: - Open Conversation, errors, files

    func testOpenConversationSelectsItInTheApp() async throws {
        var target = Conversation(title: "Open me")
        target.messages = [Message(content: "hi", isCurrentUser: true)]
        ChatModel.shared.conversations = [Conversation(title: "Other"), target]
        ChatModel.shared.current = ChatModel.shared.conversations.first

        let intent = OpenConversation()
        intent.conversation = ConversationEntity(from: target)
        _ = try await intent.perform()

        XCTAssertEqual(ChatModel.shared.current?.id, target.id)
    }

    func testIntentErrorsCarryTheirTextToShortcuts() {
        let error = AriIntentError.message("Please set your OpenAI API key in Ari's settings.")
        XCTAssertEqual(error.errorDescription, "Please set your OpenAI API key in Ari's settings.")
        XCTAssertEqual(String(localized: error.localizedStringResource), "Please set your OpenAI API key in Ari's settings.")
    }

    func testParameterSummariesForTheImageAndDocumentIntentsBuild() {
        _ = GenerateImage.parameterSummary
        _ = EditImage.parameterSummary
        _ = AnalyzeDocuments.parameterSummary
        _ = OpenConversation.parameterSummary
        _ = GetSetting.parameterSummary
        _ = SetSetting.parameterSummary
    }
}
