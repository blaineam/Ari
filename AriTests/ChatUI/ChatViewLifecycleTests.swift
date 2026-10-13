//
//  ChatViewLifecycleTests.swift
//  AriTests
//
//  What the chat screen does when its surroundings change, driven through the
//  hosted screen:
//
//  - leaving the app locks the private section and closes private chats, and
//    coming back re-blurs anything the user had revealed;
//  - switching conversations re-blurs revealed content, restores the draft
//    that conversation held, and keeps the draft of the one left behind.
//

import XCTest
import Combine
import SwiftUI
import UIKit
import MediaStream
@testable import Ari

@MainActor
final class ChatViewLifecycleTests: XCTestCase {

    private final class PhaseBox: ObservableObject {
        @Published var phase: ScenePhase = .active
    }

    private struct PhaseHarness: View {
        @ObservedObject var box: PhaseBox
        let bot: Bot
        var body: some View {
            ChatView(bot).environment(\.scenePhase, box.phase)
        }
    }

    private var chatModel: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedUnlocked = false
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var originalGuard: SensitiveMediaGuard!
    private var suite: String!
    private var host: ChatUIHost?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatLifecycle-\(UUID().uuidString)", isDirectory: true)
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
        savedUnlocked = chatModel.isPrivateSectionUnlocked
        originalGuard = SensitiveMediaGuard.shared
        suite = "ChatViewLifecycleTests-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        host = nil
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.onExecutePrompt = savedExecute
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        processor.queueContainerOverride = nil
        SensitiveMediaGuard.shared = originalGuard
        UserDefaults().removePersistentDomain(forName: suite)
        chatModel.saveDebounceTask?.cancel()
        chatModel.conversations = savedConversations
        chatModel.privateConversations = savedPrivate
        chatModel.current = savedCurrent
        chatModel.isPrivateSectionUnlocked = savedUnlocked
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func bot() -> Bot { Bot(nil, false, nil, false, forceCloudModel: true) }

    private func hostPhased(_ box: PhaseBox) async throws {
        host = try XCTUnwrap(ChatUIHost(PhaseHarness(box: box, bot: bot())))
        await host?.settle(turns: 8)
        DispatchQueueProcessor.shared.stopMonitoring()
    }

    /// A guard that treats every payload as sensitive, for a verified adult.
    private func installAdultGuard() -> SensitiveMediaGuard {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(AriAgeStatus.adultVerified.rawValue, forKey: SensitiveMediaGuard.ageStatusDefaultsKey)
        let guardian = SensitiveMediaGuard(
            analyzer: MockSensitiveAnalyzer(isAnalysisActive: true, verdicts: ["nsfw": true]),
            ageVerifier: StaticAgeVerifier(outcome: .verifiedAdult, isAvailable: true),
            defaults: defaults)
        SensitiveMediaGuard.shared = guardian
        return guardian
    }

    // MARK: Backgrounding

    func testLeavingTheAppLocksPrivateChatsAndMovesToARegularOne() async throws {
        let regular = Conversation(title: "regular")
        let secret = Conversation(title: "secret", isPrivate: true)
        chatModel.conversations = [regular]
        chatModel.privateConversations = [secret]
        chatModel.isPrivateSectionUnlocked = true
        chatModel.current = secret

        let box = PhaseBox()
        try await hostPhased(box)
        XCTAssertEqual(chatModel.current?.id, secret.id)

        box.phase = .background
        await host?.settle(turns: 8)

        XCTAssertFalse(chatModel.isPrivateSectionUnlocked, "backgrounding locks the private section")
        XCTAssertEqual(chatModel.current?.id, regular.id, "a private chat must not stay on screen behind the app switcher")
        XCTAssertFalse(chatModel.current?.isPrivate ?? true)
    }

    func testLeavingTheAppWithNothingPrivateOpenChangesNothing() async throws {
        let regular = Conversation(title: "regular")
        chatModel.conversations = [regular]
        chatModel.privateConversations = []
        chatModel.isPrivateSectionUnlocked = false
        chatModel.current = regular

        let box = PhaseBox()
        try await hostPhased(box)
        box.phase = .background
        await host?.settle(turns: 6)
        XCTAssertEqual(chatModel.current?.id, regular.id)
        XCTAssertFalse(chatModel.isPrivateSectionUnlocked)
    }

    func testComingBackFromTheBackgroundReBlursWhatWasRevealed() async throws {
        let guardian = installAdultGuard()
        let regular = Conversation(title: "regular")
        chatModel.conversations = [regular]
        chatModel.privateConversations = []
        chatModel.current = regular

        let box = PhaseBox()
        try await hostPhased(box)
        guardian.reveal("chatui-revealed-image")
        XCTAssertTrue(guardian.isRevealed("chatui-revealed-image"))

        box.phase = .inactive
        await host?.settle(turns: 6)
        XCTAssertTrue(guardian.isRevealed("chatui-revealed-image"), "a control-centre pull-down is not leaving the app")

        box.phase = .background
        await host?.settle(turns: 6)
        box.phase = .active
        await host?.settle(turns: 6)
        XCTAssertFalse(guardian.isRevealed("chatui-revealed-image"), "a reveal does not survive a round trip through the background")
    }

    // MARK: Switching conversations

    func testSwitchingConversationsReBlursRevealedContent() async throws {
        let guardian = installAdultGuard()
        let first = Conversation(title: "first")
        let second = Conversation(title: "second")
        chatModel.conversations = [first, second]
        chatModel.privateConversations = []
        chatModel.current = first

        try await hostPhased(PhaseBox())
        guardian.reveal("chatui-switch-image")
        guardian.revealAll()
        XCTAssertTrue(guardian.revealedAllInSession)

        chatModel.current = second
        await host?.settle(turns: 8)
        XCTAssertFalse(guardian.isRevealed("chatui-switch-image"))
        XCTAssertFalse(guardian.revealedAllInSession, "the bulk reveal is forgotten too")
    }

    func testEditingTheSameConversationDoesNotReBlur() async throws {
        let guardian = installAdultGuard()
        var convo = Conversation(title: "same")
        chatModel.conversations = [convo]
        chatModel.privateConversations = []
        chatModel.current = convo

        try await hostPhased(PhaseBox())
        guardian.reveal("chatui-stay-revealed")

        convo.messages.append(Message(content: "one more line", isCurrentUser: true))
        chatModel.current = convo
        await host?.settle(turns: 8)
        XCTAssertTrue(guardian.isRevealed("chatui-stay-revealed"), "only a real switch re-guards, not every appended message")
    }

    // MARK: Drafts

    func testASwitchRestoresTheNewConversationsDraftAndKeepsTheOldOne() async throws {
        var withDraft = Conversation(title: "has a draft", draftPrompt: "restored draft text")
        withDraft.messages = [defaultMessage]
        let other = Conversation(title: "other")
        chatModel.conversations = [other, withDraft]
        chatModel.privateConversations = []
        chatModel.current = other

        try await hostPhased(PhaseBox())

        chatModel.current = withDraft
        await host?.settle(turns: 10)
        let current = try XCTUnwrap(chatModel.current)
        XCTAssertEqual(current.draftPrompt, "restored draft text", "the draft is back in the box")
        XCTAssertEqual(current.title, "restored draft text", "a brand-new chat takes its title from what is being typed")

        // Leave it again: the draft is written to the conversation we left.
        chatModel.current = other
        await host?.settle(turns: 10)
        let left = try XCTUnwrap(chatModel.conversations.first { $0.id == withDraft.id })
        XCTAssertEqual(left.draftPrompt, "restored draft text", "the draft survives leaving the conversation")
        XCTAssertNil(chatModel.current?.draftPrompt, "the other conversation starts with an empty box")
    }
}
