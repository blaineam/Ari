//
//  PhotoInfillTests.swift
//  AriTests
//
//  Which engine Photo Studio's "repaint from a description" uses, and which
//  model within it: following the app's own selection (read through
//  ModelProvider, never its display spelling), credentials per engine with a
//  reason someone can act on when one is missing, and the studio's own model
//  choice taking precedence over the app's. The installed repaint is checked
//  up to the point it would reach a provider. Defaults and keychain entries
//  touched here are restored afterwards.
//

import XCTest
@testable import Ari

@MainActor
final class PhotoInfillTests: XCTestCase {

    // A defaults suite of its own: the test host is the running app, and
    // flipping its real "UseSelectedModel" makes the live chat rebuild its
    // bot underneath the tests.
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let keychainKeys = [
        KeychainManager.openAIAPIKey, KeychainManager.geminiAPIKey,
        KeychainManager.grokAPIKey, KeychainManager.grokOAuthAccessToken,
    ]
    private var savedKeychain: [String: String] = [:]
    private var savedRepaint: PhotoGenerativeInfill.Repaint?

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PhotoInfillTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        for key in keychainKeys {
            if let value = KeychainManager.shared.getString(forKey: key) { savedKeychain[key] = value }
            _ = KeychainManager.shared.delete(forKey: key)
        }
        savedRepaint = PhotoGenerativeInfill.repaint
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        for key in keychainKeys { _ = KeychainManager.shared.delete(forKey: key) }
        for (key, value) in savedKeychain { _ = KeychainManager.shared.setString(value, forKey: key) }
        PhotoGenerativeInfill.repaint = savedRepaint
        try await super.tearDown()
    }

    private func follow(_ provider: ModelProvider?) {
        defaults.set(provider != nil, forKey: "UseSelectedModel")
        if let provider { defaults.set(provider.rawValue, forKey: "SelectedCloudProvider") }
    }

    private func resolved() -> PhotoInfillEngine { PhotoInfillResolver.resolve(.followsChat, defaults: defaults) }

    // MARK: Engine

    func testFollowingTheAppsSelection() {
        follow(nil)
        XCTAssertEqual(resolved(), .drawThings, "local selection: Draw Things")
        follow(.openai)
        XCTAssertEqual(resolved(), .openAI)
        follow(.grok)
        XCTAssertEqual(resolved(), .grok)
        follow(.gemini)
        XCTAssertEqual(resolved(), .gemini)
        follow(.anthropic)
        XCTAssertEqual(resolved(), .drawThings, "a provider that can't paint")
        defaults.set("grok", forKey: "SelectedCloudProvider")
        XCTAssertEqual(resolved(), .drawThings,
                       "the stored value is the display spelling; a lowercase id is not a provider")
        XCTAssertEqual(PhotoInfillResolver.resolve(.gemini, defaults: defaults), .gemini, "a pinned engine is kept")
    }

    func testProvidersAndDescriptions() {
        XCTAssertEqual(PhotoInfillResolver.provider(for: .openAI), .openai)
        XCTAssertEqual(PhotoInfillResolver.provider(for: .grok), .grok)
        XCTAssertEqual(PhotoInfillResolver.provider(for: .gemini), .gemini)
        XCTAssertEqual(PhotoInfillResolver.provider(for: .drawThings), .drawThings)
        XCTAssertNil(PhotoInfillResolver.provider(for: .followsChat))
        XCTAssertEqual(PhotoInfillResolver.description(of: .grok), PhotoInfillEngine.grok.label)
        follow(.openai)
        XCTAssertTrue(PhotoInfillResolver.description(of: .followsChat, defaults: defaults)
            .contains(PhotoInfillEngine.openAI.label))
    }

    // MARK: Credentials

    func testEachEngineSaysWhichCredentialIsMissing() {
        XCTAssertNil(PhotoInfillResolver.unavailableReason(for: .drawThings), "local needs no key")
        XCTAssertNil(PhotoInfillResolver.credential(for: .drawThings))
        XCTAssertEqual(PhotoInfillResolver.unavailableReason(for: .openAI), "No OpenAI API key — add one in Settings.")
        XCTAssertEqual(PhotoInfillResolver.unavailableReason(for: .gemini), "No Gemini API key — add one in Settings.")
        XCTAssertEqual(PhotoInfillResolver.unavailableReason(for: .grok),
                       "No xAI credentials — add a console API key or sign in with SuperGrok in Settings.")
        follow(.gemini)
        XCTAssertEqual(PhotoInfillResolver.unavailableReason(for: .followsChat, defaults: defaults), "No Gemini API key — add one in Settings.",
                       "the followed engine is the one checked")
    }

    func testAStoredKeyMakesAnEngineAvailable() {
        _ = KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        _ = KeychainManager.shared.setString("gm-test", forKey: KeychainManager.geminiAPIKey)
        XCTAssertEqual(PhotoInfillResolver.credential(for: .openAI), "sk-test")
        XCTAssertEqual(PhotoInfillResolver.credential(for: .gemini), "gm-test")
        XCTAssertNil(PhotoInfillResolver.unavailableReason(for: .openAI))
        XCTAssertNil(PhotoInfillResolver.unavailableReason(for: .gemini))
    }

    // MARK: Model choice

    func testTheStudiosOwnChoiceThenTheAppsThenTheFirst() throws {
        let images = PhotoModelCatalog.choices(for: .openAI, defaults: defaults)
        XCTAssertFalse(images.isEmpty)
        XCTAssertTrue(images.allSatisfy { $0.id.hasPrefix("gpt-image-") })
        XCTAssertEqual(PhotoModelCatalog.selected(for: .openAI, defaults: defaults), images.first?.id,
                       "nothing chosen: the first")

        let last = try XCTUnwrap(images.last?.id)
        defaults.set(last, forKey: "SelectedOpenAIModel")
        XCTAssertEqual(PhotoModelCatalog.selected(for: .openAI, defaults: defaults), last, "the app's selection when it paints")
        defaults.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        XCTAssertEqual(PhotoModelCatalog.selected(for: .openAI, defaults: defaults), images.first?.id,
                       "a chat model is not a choice")

        PhotoModelCatalog.choose(images[0].id, for: .openAI, defaults: defaults)
        defaults.set(last, forKey: "SelectedOpenAIModel")
        XCTAssertEqual(PhotoModelCatalog.selected(for: .openAI, defaults: defaults), images[0].id, "the studio's choice wins")
        XCTAssertEqual(PhotoModelCatalog.storageKey(for: .openAI), "PhotoStudio_Model_openAI")
        defaults.set("not-a-model", forKey: "PhotoStudio_Model_openAI")
        XCTAssertEqual(PhotoModelCatalog.selected(for: .openAI, defaults: defaults), last,
                       "a stored choice that's no longer offered is passed over")
    }

    func testEachHostedEngineOffersOnlyItsImageModels() {
        XCTAssertTrue(PhotoModelCatalog.choices(for: .grok).allSatisfy { $0.id.hasPrefix("grok-imagine-image") })
        XCTAssertFalse(PhotoModelCatalog.choices(for: .grok).isEmpty)
        XCTAssertTrue(PhotoModelCatalog.choices(for: .gemini).allSatisfy { ModelSelectionHelper.isGeminiImageModel($0.id) })
        XCTAssertTrue(PhotoModelCatalog.choices(for: .gemini).contains { $0.id == "gemini-nano-banana-2.1" })
        follow(.grok)
        XCTAssertEqual(PhotoModelCatalog.choices(for: .followsChat, defaults: defaults), PhotoModelCatalog.choices(for: .grok),
                       "following the app lists the followed engine's models")
        XCTAssertEqual(PhotoModelCatalog.storageKey(for: .followsChat, defaults: defaults), "PhotoStudio_Model_grok")
    }

    // MARK: The installed repaint

    private func picture() -> CGImage {
        FrameBytes.image(fromRGBA: [UInt8](repeating: 120, count: 16 * 16 * 4), width: 16, height: 16)!
    }

    func testTheInstalledRepaintRefusesBeforeReachingAProvider() async throws {
        PhotoInfillInstaller.install()
        let repaint = try XCTUnwrap(PhotoGenerativeInfill.repaint)
        XCTAssertEqual(PhotoGenerativeInfill.resolve?(.openAI), .openAI)
        XCTAssertNotNil(PhotoGenerativeInfill.describe?(.gemini))
        XCTAssertEqual(PhotoGenerativeInfill.unavailableReason?(.openAI), "No OpenAI API key — add one in Settings.")
        XCTAssertTrue(PhotoGenerativeInfill.isAvailable)

        var mask = PhotoMask(width: 16, height: 16)
        mask.fillAll()
        do {
            _ = try await repaint("sky", picture(), CGRect(x: 0, y: 0, width: 8, height: 8), mask, .openAI)
            XCTFail("no key, no request")
        } catch MediaEnhancementError.unsupported(let reason) {
            XCTAssertEqual(reason, "No OpenAI API key — add one in Settings.")
        }

        do {
            _ = try await repaint("sky", picture(), CGRect(x: 40, y: 40, width: 8, height: 8), mask, .openAI)
            XCTFail("a region off the picture can't be sent")
        } catch MediaEnhancementError.processingFailed(let detail) {
            XCTAssertEqual(detail, "couldn't prepare the region")
        }
    }
}
