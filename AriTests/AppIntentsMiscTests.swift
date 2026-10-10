//
//  AppIntentsMiscTests.swift
//  AriTests
//
//  The smaller App Intents: conversation lookup (regular conversations only),
//  Look at Something's launch request, Analyze Documents end to end through
//  the router, and the voice picker for Speak Response.
//

import XCTest
import AppIntents
import AVFoundation
import CoreSpotlight
@testable import Ari

@MainActor
final class AppIntentsMiscTests: XCTestCase {

    private var defaults: SavedDefaults!
    private var inserted: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        defaults = SavedDefaults(["FortressMode_Enabled", "FortressMode_AdminLocked"])
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        for id in inserted { ChatModel.shared.conversations.removeAll { $0.id == id } }
        inserted = []
        KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        defaults.restore()
        try await super.tearDown()
    }

    private func insert(title: String, isPrivate: Bool = false) -> Conversation {
        var conversation = Conversation()
        conversation.title = title
        conversation.isPrivate = isPrivate
        ChatModel.shared.conversations.insert(conversation, at: 0)
        inserted.append(conversation.id)
        return conversation
    }

    func testConversationLookupNeverSurfacesPrivateConversations() async throws {
        let tag = UUID().uuidString.prefix(8)
        let open = insert(title: "Trip planning \(tag)")
        let secret = insert(title: "Trip diary \(tag)", isPrivate: true)
        let query = ConversationEntityQuery()

        let found = try await query.entities(for: [open.id, secret.id])
        XCTAssertEqual(found.map(\.id), [open.id])
        XCTAssertEqual(found.first?.title, "Trip planning \(tag)")

        let matched = try await query.entities(matching: String(tag))
        XCTAssertEqual(matched.map(\.id), [open.id])
        let suggested = try await query.suggestedEntities()
        XCTAssertLessThanOrEqual(suggested.count, 10)
        XCTAssertFalse(suggested.contains { $0.id == secret.id })

        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        let underFortress = try await query.entities(matching: String(tag))
        XCTAssertTrue(underFortress.isEmpty, "Fortress Mode hides every conversation from Shortcuts")
        XCTAssertEqual(ConversationEntity(from: open).attributeSet.title, open.title)
        XCTAssertEqual(AppIntentPrivacyPolicy.resolvable([open, secret]).map(\.id), [open.id])
    }

    func testLookAtSomethingLeavesARequestForTheChat() async throws {
        let posted = expectation(forNotification: LiveLookLaunch.notification, object: nil)
        _ = try await LookAtSomething().perform()
        // The running chat (the test host) may take the request as soon as it
        // is posted, so the notification is what's asserted here.
        await fulfillment(of: [posted], timeout: 5)
    }

    func testAnalyzeDocumentsSendsTheTextAndNamesWhatItCouldNotRead() async throws {
        KeychainManager.shared.setString("sk", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"Two obligations.\"}}]}\n\ndata: [DONE]\n\n"))
        let intent = AnalyzeDocuments()
        intent.files = [
            IntentFile(data: Data("The tenant shall pay rent monthly.".utf8), filename: "lease.txt", type: .plainText),
            IntentFile(data: Data([0x25, 0x50, 0x44, 0x46, 0x00]), filename: "broken.pdf", type: .pdf),
        ]
        intent.task = "Summarize the obligations"
        intent.model = ModelEntity(id: "OpenAI::gpt-5.5", providerRawValue: "OpenAI", modelID: "gpt-5.5", displayName: "GPT-5.5")
        _ = try await intent.perform()

        let messages = ProviderStub.last?.json?["messages"] as? [[String: Any]]
        let prompt = try XCTUnwrap(messages?.last?["content"] as? String)
        XCTAssertTrue(prompt.hasPrefix("Summarize the obligations\n"))
        XCTAssertTrue(prompt.contains("The tenant shall pay rent monthly."))
        XCTAssertTrue(prompt.contains("could not be read and are not included: broken.pdf"))
    }

    func testAnalyzeDocumentsRefusesWithNothingReadable() async {
        let intent = AnalyzeDocuments()
        intent.task = "Summarize"
        intent.files = []
        do {
            _ = try await intent.perform()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AriIntentError, .message("Attach at least one document to analyze."))
        }
        intent.files = [IntentFile(data: Data([0x00, 0xFF]), filename: "scan.pdf", type: .pdf)]
        do {
            _ = try await intent.perform()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AriIntentError)?.errorDescription,
                           "Couldn't extract text from: scan.pdf. Ari can analyze PDFs and text-based files.")
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testVoicePickerListsAndFindsSystemVoices() async throws {
        let query = SpeechVoiceEntityQuery()
        let all = try await query.suggestedEntities()
        XCTAssertEqual(all.count, AVSpeechSynthesisVoice.speechVoices().count)
        guard let first = all.first else { return }
        let byID = try await query.entities(for: [first.id])
        XCTAssertEqual(byID.map(\.id), [first.id])
        let byLanguage = try await query.entities(matching: first.language)
        XCTAssertTrue(byLanguage.contains { $0.id == first.id })
        XCTAssertEqual(SpeechVoiceEntity(from: AVSpeechSynthesisVoice(identifier: first.id)!).name, first.name)
    }
}
