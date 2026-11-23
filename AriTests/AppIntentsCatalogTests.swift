//
//  AppIntentsCatalogTests.swift
//  AriTests
//
//  Hermetic tests for the App Intents capability catalog:
//  - ModelCatalog / ModelEntityQuery mechanics (mocked data source — no
//    Keychain, no MLX, no FoundationModels, no network)
//  - Settings catalog secret-blocking + validation
//  - Private-conversation enforcement policy
//  - Document text extraction + caps
//  - Platform gating of the code-session intents
//

import XCTest
import PDFKit
@testable import Ari

// MARK: - Mock data source

struct MockModelCatalogDataSource: ModelCatalogDataSource {
    var apiKeys: Set<ModelProvider> = []
    var bedrockConfigured = false
    var appleIntelligenceAvailable = false
    var fortressModeEnabled = false
    var localModels: [String] = ["gemma-4-e2b-it-4bit"]
    var configuredOllamaModel = "llama3.2"
    var customEndpointModels: [String] = []
    var customEndpointConfigured = false
    var configuredCustomEndpointModel = ""
    var drawThingsServerConfigured = false
    var selectedDrawThingsModel = "draw-things"
    var comfyUIConfigured = false
    var selectedComfyUIModel = ""
    var localAIConfigured = false
    var selectedLocalAIModel = ""
    var useSelectedModel = false
    var selectedProvider: ModelProvider = .local
    var selectedModels: [ModelProvider: String] = [:]

    func hasAPIKey(_ provider: ModelProvider) -> Bool { apiKeys.contains(provider) }
    func downloadedLocalModelNames() -> [String] { localModels }
    func selectedModelID(for provider: ModelProvider) -> String {
        if let explicit = selectedModels[provider] { return explicit }
        switch provider {
        case .local: return localModels.first ?? "gemma-4-e2b-it-4bit"
        case .appleIntelligence: return ModelCatalog.appleIntelligenceModelID
        case .openai: return "gpt-5.5"
        case .anthropic: return "claude-sonnet-4-6"
        case .grok: return "grok-4.3"
        case .gemini: return "gemini-2.5-flash"
        case .ollama: return configuredOllamaModel
        case .openAICompatible: return configuredCustomEndpointModel
        case .bedrock: return "anthropic.claude-sonnet-5-5"
        case .drawThings: return selectedDrawThingsModel
        case .comfyUI: return selectedComfyUIModel
        case .localAI: return selectedLocalAIModel
        case .claudeAgent: return "sonnet"
        }
    }
}

// MARK: - ModelCatalog

final class ModelCatalogTests: XCTestCase {

    private func providers(in entities: [ModelEntity]) -> Set<String> {
        Set(entities.map(\.providerRawValue))
    }

    func testBareDeviceListsOnlyLocalAndOllama() {
        let source = MockModelCatalogDataSource()
        let entities = ModelCatalog.entities(from: source)
        XCTAssertEqual(
            providers(in: entities),
            [ModelProvider.local.rawValue, ModelProvider.ollama.rawValue]
        )
        XCTAssertTrue(entities.contains { $0.modelID == "gemma-4-e2b-it-4bit" })
    }

    func testAppleIntelligenceIncludedOnlyWhenAvailable() {
        var source = MockModelCatalogDataSource()
        XCTAssertFalse(ModelCatalog.entities(from: source).contains {
            $0.providerRawValue == ModelProvider.appleIntelligence.rawValue
        })

        source.appleIntelligenceAvailable = true
        let entities = ModelCatalog.entities(from: source)
        let apple = entities.filter { $0.providerRawValue == ModelProvider.appleIntelligence.rawValue }
        XCTAssertEqual(apple.count, 1)
        XCTAssertEqual(apple.first?.modelID, ModelCatalog.appleIntelligenceModelID)
        // Apple Intelligence leads the catalog.
        XCTAssertEqual(entities.first?.providerRawValue, ModelProvider.appleIntelligence.rawValue)
    }

    func testNewlyDownloadedLocalModelsAppearAutomatically() {
        var source = MockModelCatalogDataSource()
        source.localModels = ["gemma-4-e2b-it-4bit", "Qwen3-4B-4bit"]
        let locals = ModelCatalog.entities(from: source)
            .filter { $0.providerRawValue == ModelProvider.local.rawValue }
            .map(\.modelID)
        XCTAssertEqual(locals, ["gemma-4-e2b-it-4bit", "Qwen3-4B-4bit"])
    }

    func testCloudProvidersRequireAPIKeys() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai, .anthropic]
        let present = providers(in: ModelCatalog.entities(from: source))
        XCTAssertTrue(present.contains(ModelProvider.openai.rawValue))
        XCTAssertTrue(present.contains(ModelProvider.anthropic.rawValue))
        XCTAssertFalse(present.contains(ModelProvider.grok.rawValue))
        XCTAssertFalse(present.contains(ModelProvider.gemini.rawValue))
    }

    func testBedrockAndDrawThingsInclusion() {
        var source = MockModelCatalogDataSource()
        source.bedrockConfigured = true
        source.drawThingsServerConfigured = true
        source.selectedDrawThingsModel = "flux-dev"
        let entities = ModelCatalog.entities(from: source)
        XCTAssertTrue(entities.contains { $0.providerRawValue == ModelProvider.bedrock.rawValue })
        XCTAssertTrue(entities.contains {
            $0.providerRawValue == ModelProvider.drawThings.rawValue && $0.modelID == "flux-dev"
        })
    }

    func testFortressModeFiltersNonPrivateProviders() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai, .anthropic, .grok, .gemini]
        source.bedrockConfigured = true
        source.drawThingsServerConfigured = true
        source.fortressModeEnabled = true

        let present = providers(in: ModelCatalog.entities(from: source))
        // Blocked (third-party cloud)
        for blocked in [ModelProvider.openai, .anthropic, .grok, .gemini] {
            XCTAssertFalse(present.contains(blocked.rawValue), "\(blocked) must be hidden under Fortress Mode")
        }
        // Allowed (private providers)
        for allowed in [ModelProvider.local, .ollama, .bedrock, .drawThings] {
            XCTAssertTrue(present.contains(allowed.rawValue), "\(allowed) must remain under Fortress Mode")
        }
    }

    func testDefaultEntityMatchesCurrentAppSelection() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.anthropic]
        source.useSelectedModel = true
        source.selectedProvider = .anthropic
        source.selectedModels[.anthropic] = "claude-opus-4-6"

        let def = ModelCatalog.defaultEntity(from: source)
        XCTAssertEqual(def?.providerRawValue, ModelProvider.anthropic.rawValue)
        XCTAssertEqual(def?.modelID, "claude-opus-4-6")
    }

    func testDefaultEntityFallsBackWhenSelectionUnavailable() {
        var source = MockModelCatalogDataSource()
        // Selected provider has no API key → selection not in catalog.
        source.useSelectedModel = true
        source.selectedProvider = .openai
        let def = ModelCatalog.defaultEntity(from: source)
        XCTAssertNotNil(def)
        XCTAssertNotEqual(def?.providerRawValue, ModelProvider.openai.rawValue)
    }

    func testDefaultEntityUsesLocalWhenCloudDisabled() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai]
        source.useSelectedModel = false
        source.localModels = ["gemma-4-e2b-it-4bit"]
        let def = ModelCatalog.defaultEntity(from: source)
        XCTAssertEqual(def?.providerRawValue, ModelProvider.local.rawValue)
        XCTAssertEqual(def?.modelID, "gemma-4-e2b-it-4bit")
    }

    func testEntityIDRoundTrip() {
        let id = ModelCatalog.entityID(provider: .bedrock, modelID: "anthropic.claude-sonnet-5-5")
        let parsed = ModelCatalog.parseEntityID(id)
        XCTAssertEqual(parsed?.provider, .bedrock)
        XCTAssertEqual(parsed?.modelID, "anthropic.claude-sonnet-5-5")
        XCTAssertNil(ModelCatalog.parseEntityID("garbage"))
        XCTAssertNil(ModelCatalog.parseEntityID("NotAProvider::model"))
        XCTAssertNil(ModelCatalog.parseEntityID("OpenAI::"))
    }

    func testImageGenerationModelClassification() {
        XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: .openai, modelID: "gpt-image-1.5"))
        XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: .grok, modelID: "grok-imagine-image"))
        XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: .gemini, modelID: "imagen-4"))
        XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: .drawThings, modelID: "anything"))
        XCTAssertFalse(ModelCatalog.isImageGenerationModel(provider: .openai, modelID: "gpt-5.5"))
        XCTAssertFalse(ModelCatalog.isImageGenerationModel(provider: .grok, modelID: "grok-imagine-video"))
        XCTAssertFalse(ModelCatalog.isImageGenerationModel(provider: .anthropic, modelID: "claude-sonnet-4-6"))
    }
}

// MARK: - ModelEntityQuery (resolution mechanics over a mocked source)

@MainActor
final class ModelEntityQueryTests: XCTestCase {
    private var savedSource: ModelCatalogDataSource!

    override func setUp() {
        super.setUp()
        savedSource = ModelCatalog.liveSource
        var mock = MockModelCatalogDataSource()
        mock.apiKeys = [.anthropic]
        mock.localModels = ["gemma-4-e2b-it-4bit", "Qwen3-4B-4bit"]
        ModelCatalog.liveSource = mock
    }

    override func tearDown() {
        ModelCatalog.liveSource = savedSource
        super.tearDown()
    }

    func testSuggestedEntitiesReflectMockedCatalog() async throws {
        let suggested = try await ModelEntityQuery().suggestedEntities()
        XCTAssertTrue(suggested.contains { $0.modelID == "Qwen3-4B-4bit" })
        XCTAssertTrue(suggested.contains { $0.modelID == "claude-sonnet-4-6" })
        XCTAssertFalse(suggested.contains { $0.providerRawValue == ModelProvider.openai.rawValue })
    }

    func testEntitiesForIdentifiersResolvesOnlyAvailableModels() async throws {
        let query = ModelEntityQuery()
        let goodID = ModelCatalog.entityID(provider: .local, modelID: "Qwen3-4B-4bit")
        let staleID = ModelCatalog.entityID(provider: .openai, modelID: "gpt-5.5") // no key → not available
        let resolved = try await query.entities(for: [goodID, staleID])
        XCTAssertEqual(resolved.map(\.id), [goodID])
    }

    func testStringMatchingSearchesNameModelAndProvider() async throws {
        let query = ModelEntityQuery()
        let byModel = try await query.entities(matching: "qwen")
        XCTAssertTrue(byModel.contains { $0.modelID == "Qwen3-4B-4bit" })
        let byProvider = try await query.entities(matching: "anthropic")
        XCTAssertFalse(byProvider.isEmpty)
        XCTAssertTrue(byProvider.allSatisfy { $0.providerRawValue == ModelProvider.anthropic.rawValue })
    }

    func testDefaultResultIsCurrentSelection() async {
        var mock = MockModelCatalogDataSource()
        mock.apiKeys = [.anthropic]
        mock.useSelectedModel = true
        mock.selectedProvider = .anthropic
        mock.selectedModels[.anthropic] = "claude-haiku-4-5-20251001"
        ModelCatalog.liveSource = mock

        let def = await ModelEntityQuery().defaultResult()
        XCTAssertEqual(def?.modelID, "claude-haiku-4-5-20251001")
    }
}

// MARK: - Settings catalog: secrets + validation

final class AriSettingsCatalogTests: XCTestCase {

    func testNoCatalogEntryLooksLikeASecret() {
        for definition in AriSettingsCatalog.all {
            XCTAssertFalse(
                AriSettingsCatalog.isSecretKey(definition.id),
                "Catalog entry \(definition.id) matches a secret pattern — it must not be exposed"
            )
        }
    }

    func testEveryKeychainSecretKeyIsBlockedByThePatternGuard() {
        // All of Ari's Keychain-backed secrets must trip the guard, so even
        // a future catalog mistake could not surface them.
        let secretKeys = [
            KeychainManager.openAIAPIKey,
            KeychainManager.grokAPIKey,
            KeychainManager.anthropicAPIKey,
            KeychainManager.geminiAPIKey,
            KeychainManager.drawThingsSharedSecret,
            KeychainManager.bedrockAccessKeyID,
            KeychainManager.bedrockSecretAccessKey,
            KeychainManager.bedrockSessionToken,
            KeychainManager.bedrockAPIKey,
            KeychainManager.huggingFaceTokenKey,
            KeychainManager.encryptionPassphraseKey,
            KeychainManager.encryptionPassphraseHistoryKey,
            KeychainManager.trialRegistrySecretKey
        ]
        for key in secretKeys {
            XCTAssertTrue(AriSettingsCatalog.isSecretKey(key), "\(key) must be classified secret")
        }
        // And none of them may be in the catalog at all.
        let catalogIDs = Set(AriSettingsCatalog.all.map(\.id))
        for key in secretKeys {
            XCTAssertFalse(catalogIDs.contains(key))
        }
    }

    func testBooleanNormalization() throws {
        let definition = AriSettingsCatalog.definition(for: "UseSelectedModel")!
        XCTAssertEqual(try AriSettingsCatalog.normalize("true", for: definition), .boolean(true))
        XCTAssertEqual(try AriSettingsCatalog.normalize("YES", for: definition), .boolean(true))
        XCTAssertEqual(try AriSettingsCatalog.normalize("1", for: definition), .boolean(true))
        XCTAssertEqual(try AriSettingsCatalog.normalize("off", for: definition), .boolean(false))
        XCTAssertEqual(try AriSettingsCatalog.normalize(" false ", for: definition), .boolean(false))
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("banana", for: definition))
    }

    func testChoiceNormalizationIsCaseInsensitiveAndCanonical() throws {
        let definition = AriSettingsCatalog.definition(for: "SelectedCloudProvider")!
        XCTAssertEqual(
            try AriSettingsCatalog.normalize("apple intelligence", for: definition),
            .string("Apple Intelligence")
        )
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("SkyNet", for: definition)) { error in
            // The error should help the user by listing valid values.
            let text = (error as? AriIntentError)?.errorDescription ?? ""
            XCTAssertTrue(text.contains("OpenAI"))
        }
    }

    func testModelChoiceValidation() throws {
        let definition = AriSettingsCatalog.definition(for: "SelectedAnthropicModel")!
        XCTAssertEqual(
            try AriSettingsCatalog.normalize("claude-sonnet-4-6", for: definition),
            .string("claude-sonnet-4-6")
        )
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("claude-1", for: definition))
    }

    func testURLValidation() throws {
        let definition = AriSettingsCatalog.definition(for: "Ollama_Base_URL")!
        XCTAssertEqual(
            try AriSettingsCatalog.normalize("http://localhost:11434", for: definition),
            .string("http://localhost:11434")
        )
        XCTAssertEqual(
            try AriSettingsCatalog.normalize("https://my-server.local:8080", for: definition),
            .string("https://my-server.local:8080")
        )
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("ftp://nope", for: definition))
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("not a url", for: definition))
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("file:///etc/passwd", for: definition))
    }

    func testTextValidationRejectsEmpty() {
        let definition = AriSettingsCatalog.definition(for: "SelectedOllamaModel")!
        XCTAssertThrowsError(try AriSettingsCatalog.normalize("   ", for: definition))
    }

    func testFortressSettingsAreMarkedFortressManaged() {
        XCTAssertTrue(AriSettingsCatalog.definition(for: "FortressMode_Enabled")?.fortressManaged ?? false)
        XCTAssertTrue(AriSettingsCatalog.definition(for: "FortressMode_GovCloudOnly")?.fortressManaged ?? false)
        // Nothing else should be.
        let others = AriSettingsCatalog.all.filter { $0.fortressManaged && !$0.id.hasPrefix("FortressMode_") }
        XCTAssertTrue(others.isEmpty)
    }

    func testUnknownSettingHasNoDefinition() {
        XCTAssertNil(AriSettingsCatalog.definition(for: "ari-openai-api-key"))
        XCTAssertNil(AriSettingsCatalog.definition(for: "TotallyMadeUp"))
    }
}

// MARK: - Private-conversation enforcement

final class AppIntentPrivacyPolicyTests: XCTestCase {

    func testPrivateConversationsCanNeverBeTargeted() {
        var regular = Conversation()
        regular.title = "Regular"
        var priv = Conversation()
        priv.title = "Secret"
        priv.isPrivate = true

        XCTAssertTrue(AppIntentPrivacyPolicy.canTarget(regular))
        XCTAssertFalse(AppIntentPrivacyPolicy.canTarget(priv))

        let resolvable = AppIntentPrivacyPolicy.resolvable([regular, priv])
        XCTAssertEqual(resolvable.map(\.title), ["Regular"])
    }
}

// MARK: - Document text extraction

final class IntentDocumentTextExtractorTests: XCTestCase {

    func testPlainTextExtraction() {
        let data = Data("Hello, documents!".utf8)
        XCTAssertEqual(
            IntentDocumentTextExtractor.extractText(filename: "notes.txt", data: data),
            "Hello, documents!"
        )
    }

    func testSourceCodeExtraction() {
        let data = Data("func main() {}\n".utf8)
        XCTAssertEqual(
            IntentDocumentTextExtractor.extractText(filename: "main.swift", data: data),
            "func main() {}\n"
        )
    }

    func testCorruptPDFReturnsNil() {
        let bogus = Data("%PDF-1.7 not really a pdf".utf8)
        XCTAssertNil(IntentDocumentTextExtractor.extractText(filename: "broken.pdf", data: bogus))
    }

    func testPromptContextUsesInAppAttachmentFormat() {
        let context = IntentDocumentTextExtractor.promptContext(
            documents: [("a.txt", "alpha"), ("b.txt", "beta")]
        )
        XCTAssertTrue(context.contains("--- File: a.txt ---"))
        XCTAssertTrue(context.contains("--- End of a.txt ---"))
        XCTAssertTrue(context.contains("alpha"))
        XCTAssertTrue(context.contains("--- File: b.txt ---"))
        XCTAssertTrue(context.contains("beta"))
    }

    func testPerFileCapTruncates() {
        let huge = String(repeating: "x", count: IntentDocumentTextExtractor.perFileCharacterCap + 5_000)
        let context = IntentDocumentTextExtractor.promptContext(documents: [("big.txt", huge)])
        XCTAssertTrue(context.contains("[…truncated]"))
        XCTAssertLessThan(context.count, huge.count)
    }

    func testTotalCapStopsAddingDocuments() {
        let chunk = String(repeating: "y", count: IntentDocumentTextExtractor.perFileCharacterCap)
        let docs = (0..<6).map { ("doc\($0).txt", chunk) }
        let context = IntentDocumentTextExtractor.promptContext(documents: docs)
        XCTAssertTrue(context.contains("[…additional documents truncated]"))
        XCTAssertLessThanOrEqual(
            context.count,
            IntentDocumentTextExtractor.totalCharacterCap + 100 // cap + truncation marker
        )
        XCTAssertFalse(context.contains("--- File: doc5.txt ---"))
    }
}

// MARK: - Platform gating

final class AppIntentsPlatformGatingTests: XCTestCase {

    func testCodeSessionIntentMatchesPlatform() {
        #if os(macOS)
        // macOS gets the local code-session intent…
        XCTAssertNotNil(RunCodeSession())
        #else
        // …iOS gets the remote-dispatch-to-Mac variant instead.
        XCTAssertNotNil(DispatchToMac())
        XCTAssertNotNil(MacDeviceEntityQuery())
        #endif
    }
}
