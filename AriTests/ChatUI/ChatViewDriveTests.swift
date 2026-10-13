//
//  ChatViewDriveTests.swift
//  AriTests
//
//  The chat screen driven the way a person drives it: text typed into the
//  composer, the send button pressed, a stubbed provider answering. This is
//  the direct-submission path (queryLLM -> executeQuery -> the bot -> the
//  reply streamed into the open conversation), which the dispatch tests do
//  not reach because a dispatched prompt is a "background" run.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class ChatViewDriveTests: XCTestCase {

    private static let defaultsKeys = [
        "UseSelectedModel", "SelectedCloudProvider", "SelectedOpenAIModel", "AutoSelectOpenAI",
        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "Ari.SessionMemory.enabled", "AppStoreRating_LastReviewRequestDate", "TTS",
        "StartInConversationMode",
    ]

    private var chatModel: ChatModel { ChatModel.shared }
    private var defaults: SavedDefaults!
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var savedKey: String?
    private var host: ChatUIHost?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        defaults = SavedDefaults(Self.defaultsKeys)
        UserDefaults.standard.set(Date(), forKey: "AppStoreRating_LastReviewRequestDate")
        UserDefaults.standard.set(false, forKey: "Ari.SessionMemory.enabled")
        UserDefaults.standard.set(true, forKey: "UseSelectedModel")
        UserDefaults.standard.set(ModelProvider.openai.rawValue, forKey: "SelectedCloudProvider")
        UserDefaults.standard.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        UserDefaults.standard.set(false, forKey: "AutoSelectOpenAI")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatDrive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root

        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.queueContainerOverride = root
        savedExecute = processor.onExecutePrompt
        savedCompleted = processor.onRemotePromptCompleted
        savedProcessing = processor.onRemotePromptProcessing
        savedConversations = chatModel.conversations
        savedPrivate = chatModel.privateConversations
        savedCurrent = chatModel.current
        savedKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey)
        KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
        ProviderStub.requiredBodyMarker = "zqdrive"
    }

    override func tearDown() async throws {
        host = nil
        ProviderStub.uninstall()
        if let savedKey { KeychainManager.shared.setString(savedKey, forKey: KeychainManager.openAIAPIKey) }
        else { KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey) }
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.onExecutePrompt = savedExecute
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        processor.queueContainerOverride = nil
        chatModel.saveDebounceTask?.cancel()
        chatModel.conversations = savedConversations
        chatModel.privateConversations = savedPrivate
        chatModel.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        defaults.restore()
        try await super.tearDown()
    }

    private func openAIStream(_ text: String) -> ProviderStub.Reply {
        .text("data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\ndata: [DONE]\n\n")
    }

    /// Types into the composer the way the keyboard does: one key at a time,
    /// letting SwiftUI see each change (a single big insertion reads as a paste).
    private func type(_ text: String) -> Bool {
        guard let host else { return false }
        let input: UIKeyInput
        if let view = host.subviews(ofType: UITextView.self).first(where: { $0.isEditable }) {
            _ = view.becomeFirstResponder()
            input = view
        } else if let field = host.subviews(ofType: UITextField.self).first {
            _ = field.becomeFirstResponder()
            input = field
        } else {
            return false
        }
        for character in text {
            input.insertText(String(character))
            pumpMainRunLoop()
        }
        return true
    }

    private func openConversation(_ model: String = "gpt-5.5") async throws -> Conversation {
        var convo = Conversation(title: "drive", selectedProvider: .openai, selectedModel: model)
        convo.messages = [defaultMessage]
        chatModel.conversations = [convo]
        chatModel.privateConversations = []
        chatModel.current = convo
        host = try XCTUnwrap(ChatUIHost(ChatView(Bot(nil, false, nil, false, forceCloudModel: true))))
        await host?.settle(turns: 10)
        DispatchQueueProcessor.shared.stopMonitoring()
        return convo
    }

    private func stored(_ convo: Conversation) -> Conversation? {
        chatModel.conversations.first { $0.id == convo.id }
    }

    private func pressSend() -> Bool {
        host?.accessibilityElement(identifier: "chat.send")?.accessibilityActivate() ?? false
    }

    func testTheComposerAndSendButtonAreOnScreen() async throws {
        _ = try await openConversation()
        let strings = host?.accessibilityStrings() ?? []
        XCTAssertTrue(strings.contains("#chat.input"), "\(strings)")
        XCTAssertTrue(strings.contains("#chat.send"), "\(strings)")
    }

    func testSendingToACloudModelAsksForPrivacyConsentThenAnswers() async throws {
        let convo = try await openConversation()
        XCTAssertTrue(type("what is two plus two zqdrive"), "the composer is a UIKit text input we can type into")
        await host?.settle(turns: 6)

        ProviderStub.enqueue(openAIStream("it is four"))
        XCTAssertTrue(pressSend(), "the send button responds to activation")

        // The first cloud send of a session asks before anything leaves the device.
        let asked = await spinUntil(timeout: 20) { self.host?.presentedAlert != nil }
        XCTAssertTrue(asked, "the privacy notice appears")
        XCTAssertEqual(host?.presentedAlert?.title, "Privacy Notice")
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "nothing is sent before the person agrees")
        XCTAssertTrue(host?.tapAlertAction(titled: "I Understand") ?? false)

        let answered = await spinUntil(timeout: 30) {
            self.stored(convo)?.messages.contains { !$0.isCurrentUser && $0.content == "it is four" } == true
        }
        XCTAssertTrue(answered, "the reply lands in the conversation")
        let messages = try XCTUnwrap(stored(convo)).messages
        XCTAssertTrue(messages.contains { $0.isCurrentUser && $0.content.contains("what is two plus two") })
        XCTAssertEqual(ProviderStub.recorded.first { $0.url.hasSuffix("/chat/completions") }?.json?["model"] as? String, "gpt-5.5")
    }

    func testDecliningThePrivacyNoticeSendsNothing() async throws {
        let convo = try await openConversation()
        XCTAssertTrue(type("keep this private zqdrive"))
        await host?.settle(turns: 6)
        XCTAssertTrue(pressSend())
        let asked = await spinUntil(timeout: 20) { self.host?.presentedAlert != nil }
        XCTAssertTrue(asked)
        XCTAssertTrue(host?.tapAlertAction(titled: "Cancel") ?? false)
        await host?.settle(turns: 10)
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
        XCTAssertEqual(stored(convo)?.messages.count, 1, "the conversation still holds only the greeting")
    }

    func testATemplatePromptAsksForConfirmationThenRunsEveryPermutation() async throws {
        let convo = try await openConversation()
        XCTAssertTrue(type("templated: say {alpha,beta} zqdrive"))
        await host?.settle(turns: 6)
        XCTAssertTrue(pressSend())

        // The first cloud send of a session asks for privacy consent before the template is expanded.
        let asked = await spinUntil(timeout: 20) { self.host?.presentedAlert != nil }
        XCTAssertTrue(asked, "the privacy notice appears")
        XCTAssertTrue(host?.tapAlertAction(titled: "I Understand") ?? false)

        let confirming = await spinUntil(timeout: 20) { self.host?.accessibilityElement(labelContaining: "Execute All") != nil }
        XCTAssertTrue(confirming, "the template confirmation lists what will run; saw \(host?.accessibilityStrings() ?? [])")
        XCTAssertTrue(host?.hasText("2 permutations") ?? false, "\(host?.accessibilityStrings() ?? [])")

        ProviderStub.enqueue(openAIStream("reply one"), openAIStream("reply two"))
        XCTAssertEqual(host?.accessibilityElement(labelContaining: "Execute All")?.accessibilityActivate(), true)

        let done = await spinUntil(timeout: 60) {
            let replies = self.stored(convo)?.messages.filter { !$0.isCurrentUser && $0.content.hasPrefix("reply") }.count ?? 0
            return replies == 2
        }
        XCTAssertTrue(done, "both permutations are answered")
        let messages = try XCTUnwrap(stored(convo)).messages
        let asked = messages.filter(\.isCurrentUser).map(\.content)
        XCTAssertTrue(asked.contains { $0.contains("say alpha zqdrive") }, "\(asked)")
        XCTAssertTrue(asked.contains { $0.contains("say beta zqdrive") }, "\(asked)")
        XCTAssertTrue(asked.contains("templated: say {alpha,beta} zqdrive"), "the template itself is recorded as the parent of its runs: \(asked)")
    }

    func testTheDrawerListsConversationsAndTappingOneOpensIt() async throws {
        var alpha = Conversation(title: "alpha chat", selectedProvider: .openai, selectedModel: "gpt-5.5")
        alpha.messages = [defaultMessage, Message(content: "first question", isCurrentUser: true)]
        var beta = Conversation(title: "beta chat", selectedProvider: .openai, selectedModel: "gpt-5.5")
        beta.messages = [defaultMessage, Message(content: "second question", isCurrentUser: true)]
        chatModel.conversations = [alpha, beta]
        chatModel.privateConversations = []
        chatModel.current = alpha
        host = try XCTUnwrap(ChatUIHost(ChatView(Bot(nil, false, nil, false, forceCloudModel: true))))
        await host?.settle(turns: 10)
        DispatchQueueProcessor.shared.stopMonitoring()

        let opener = host?.accessibilityElement(identifier: "chat.header.drawerButton")
        XCTAssertNotNil(opener, "the header has a drawer button; saw \(host?.accessibilityStrings() ?? [])")
        XCTAssertEqual(opener?.accessibilityActivate(), true)
        let open = await spinUntil(timeout: 20) { self.host?.accessibilityElement(identifier: "chat.drawer.title") != nil }
        XCTAssertTrue(open, "the drawer opens; saw \(host?.accessibilityStrings() ?? [])")

        let rows = (host?.accessibilityStrings() ?? []).filter { $0.hasPrefix("#chat.drawer.row.") }
        XCTAssertTrue(rows.contains("#chat.drawer.row.alpha chat"), "\(rows)")
        XCTAssertTrue(rows.contains("#chat.drawer.row.beta chat"), "\(rows)")

        XCTAssertEqual(host?.accessibilityElement(identifier: "chat.drawer.row.beta chat")?.accessibilityActivate(), true)
        let switched = await spinUntil(timeout: 20) { self.chatModel.current?.id == beta.id }
        XCTAssertTrue(switched, "tapping a row opens that conversation")
    }
}
