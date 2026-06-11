//
//  ConversationSpotlight.swift
//  Ari
//
//  Core Spotlight indexing for conversations, with a single engine-level
//  privacy gate.
//
//  USER POLICY (do not weaken):
//  1. Regular conversations ARE indexed (title + transcript text, capped).
//  2. Private conversations are NEVER indexed — transcript, title, and any
//     media/attachments. Marking a conversation private purges its indexed
//     items immediately; deleting a conversation purges its items.
//  3. `shouldIndex(_:)` below is THE choke point. Every indexing path goes
//     through it — UI code never makes its own decision.
//  4. Fortress Mode interplay: Fortress Mode is Ari's maximal-privacy /
//     MDM-enforceable data-compliance stance (see FortressMode.swift). While
//     it is active, ALL conversation indexing is suspended and existing
//     items are purged: the OS-wide Spotlight index lives outside the app's
//     encrypted container and biometric gate, so a strict-compliance posture
//     must not leave transcripts in it. When Fortress Mode is disabled the
//     index is rebuilt from current non-private conversations.
//
//  Note: only the conversation title, message text, and (for REGULAR
//  conversations, when "Index image contents" is on) Vision-derived text/
//  labels from images are ever submitted to Core Spotlight. Raw media files
//  are never indexed. Visual analysis flows through the same shouldIndex
//  gate AND only reads the plaintext media directories, so private/Fortress
//  media is structurally unreachable (see VisualMediaIndexing.swift).
//

import Foundation
import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Searchable index abstraction (mockable for unit tests)

/// Thin protocol over `CSSearchableIndex` so unit tests never touch the real
/// on-device Spotlight index.
protocol ConversationSearchableIndex: Sendable {
    func indexItems(_ items: [CSSearchableItem]) async throws
    func deleteItems(withIdentifiers identifiers: [String]) async throws
    /// Delete every item in the conversation domain.
    func deleteAllConversationItems() async throws
}

/// Production adapter backed by the default `CSSearchableIndex`.
final class CoreSpotlightConversationIndex: ConversationSearchableIndex {
    func indexItems(_ items: [CSSearchableItem]) async throws {
        try await CSSearchableIndex.default().indexSearchableItems(items)
    }

    func deleteItems(withIdentifiers identifiers: [String]) async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers)
    }

    func deleteAllConversationItems() async throws {
        try await CSSearchableIndex.default()
            .deleteSearchableItems(withDomainIdentifiers: [ConversationSpotlightIndexer.domainIdentifier])
    }
}

/// Inert index used when running under XCTest so that app singletons
/// (ChatModel.shared etc.) exercised by unrelated tests can never touch the
/// real on-device Spotlight index. Spotlight-specific tests inject their own
/// mock and swap `ConversationSpotlightIndexer.shared`.
final class NoOpConversationIndex: ConversationSearchableIndex {
    func indexItems(_ items: [CSSearchableItem]) async throws {}
    func deleteItems(withIdentifiers identifiers: [String]) async throws {}
    func deleteAllConversationItems() async throws {}
}

// MARK: - Indexer

@MainActor
final class ConversationSpotlightIndexer {

    /// Swappable for unit tests (mock-backed instance). Production code only
    /// ever reads it.
    static var shared = ConversationSpotlightIndexer.makeDefault()

    private static func makeDefault() -> ConversationSpotlightIndexer {
        // HERMETIC TEST GUARD: unit tests must never write to the real
        // Spotlight index, even indirectly through ChatModel.shared.
        if NSClassFromString("XCTestCase") != nil {
            return ConversationSpotlightIndexer(
                index: NoOpConversationIndex(),
                isFortressModeEnabled: { FortressMode.shared.isEnabled }
            )
        }
        return ConversationSpotlightIndexer(
            index: CoreSpotlightConversationIndex(),
            isFortressModeEnabled: { FortressMode.shared.isEnabled }
        )
    }
    // Note: makeDefault's VisualMediaIndex comes from VisualMediaIndex
    // .makeDefault(), which is itself inert under XCTest.

    /// Domain for all conversation items — lets us purge everything in one call.
    static let domainIdentifier = "com.ari.conversations"

    /// Prefix for per-conversation unique identifiers.
    static let uniqueIdentifierPrefix = "ari-conversation-"

    /// Cap on indexed transcript size. Spotlight does not need (or want) a
    /// 2 MB transcript; the most recent text is the most useful for search.
    static let maxTextContentLength = 32_000

    /// One-shot migration flag: first launch on a build with Spotlight support
    /// rebuilds the index from current non-private conversations only.
    static let launchRebuildDefaultsKey = "SpotlightConversationIndexRebuild_v1"

    private let index: ConversationSearchableIndex
    private let isFortressModeEnabled: @MainActor () -> Bool
    private let debounceNanoseconds: UInt64
    private let defaults: UserDefaults

    /// Visual media analysis cache + scheduler (OCR text / scene labels for
    /// REGULAR conversations' images). Always driven through the shouldIndex
    /// gate below; inert under XCTest unless a test injects its own.
    let visualIndex: VisualMediaIndex

    // Debounced-update state: conversations waiting to be (re)indexed.
    private var pendingConversations: [UUID: Conversation] = [:]
    private var debounceTask: Task<Void, Never>?

    /// Most recent fire-and-forget purge / rebuild task. Tests await these so
    /// nothing ever needs to sleep or poll.
    private(set) var inFlightPurgeTask: Task<Void, Never>?
    private(set) var inFlightRebuildTask: Task<Void, Never>?

    /// Designated initializer — injectable for unit tests.
    init(index: ConversationSearchableIndex,
         isFortressModeEnabled: @escaping @MainActor () -> Bool,
         debounceNanoseconds: UInt64 = 1_000_000_000,
         defaults: UserDefaults = .standard,
         visualIndex: VisualMediaIndex? = nil) {
        self.index = index
        self.isFortressModeEnabled = isFortressModeEnabled
        self.debounceNanoseconds = debounceNanoseconds
        self.defaults = defaults
        self.visualIndex = visualIndex ?? VisualMediaIndex.makeDefault()
        // New visual analysis results → rebuild that conversation's item so
        // Spotlight picks up the OCR text / labels. scheduleIndex re-applies
        // the privacy gate; the second flush finds everything cached, so this
        // cannot loop.
        self.visualIndex.onConversationAnalyzed = { [weak self] conversation in
            self?.scheduleIndex(conversation)
        }
    }

    // MARK: The gate

    /// ENGINE-LEVEL PRIVACY GATE. Every indexing path in the app funnels
    /// through this single check — never index a conversation without it.
    ///
    /// - Private conversations: never indexed (user policy).
    /// - Fortress Mode active: indexing suspended entirely (see header).
    /// - Screenshot automation: demo data must never pollute a real index.
    func shouldIndex(_ conversation: Conversation) -> Bool {
        if conversation.isPrivate { return false }
        if isFortressModeEnabled() { return false }
        if AriScreenshotMode.isActive { return false }
        return true
    }

    // MARK: Identifiers

    static func uniqueIdentifier(for conversationID: UUID) -> String {
        uniqueIdentifierPrefix + conversationID.uuidString
    }

    /// Extracts the conversation UUID from a Spotlight unique identifier
    /// (used by the `CSSearchableItemActionType` deep-link handler).
    static func conversationID(fromUniqueIdentifier identifier: String) -> UUID? {
        guard identifier.hasPrefix(uniqueIdentifierPrefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(uniqueIdentifierPrefix.count)))
    }

    // MARK: Indexing (debounced)

    /// Schedule a conversation for (re)indexing. Called on every conversation
    /// save; updates are coalesced so streaming responses / rapid edits result
    /// in a single index write. If the conversation fails the gate, any
    /// existing items for it are purged instead.
    func scheduleIndex(_ conversation: Conversation) {
        guard shouldIndex(conversation) else {
            // Not indexable (private / fortress) — make sure nothing stale stays behind.
            pendingConversations.removeValue(forKey: conversation.id)
            purge(conversationID: conversation.id)
            return
        }
        pendingConversations[conversation.id] = conversation
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.debounceNanoseconds)
            guard !Task.isCancelled else { return }
            await self.flushPendingIndexUpdates()
        }
    }

    /// Await the in-flight debounced flush, if any (deterministic test hook —
    /// no sleeps or polling needed).
    func awaitDebouncedFlush() async {
        await debounceTask?.value
    }

    /// Write all pending conversations to the index. Re-checks the gate at
    /// flush time in case privacy/fortress state changed during the debounce.
    func flushPendingIndexUpdates() async {
        let snapshot = pendingConversations
        pendingConversations.removeAll()
        let indexable = snapshot.values.filter { shouldIndex($0) }
        // Kick visual analysis for gate-passing conversations only (private/
        // fortress conversations can never reach this point). Completed
        // analyses re-schedule the conversation, merging the results below.
        for conversation in indexable {
            visualIndex.scheduleAnalysis(for: conversation)
        }
        let items = indexable.map { item(for: $0) }
        guard !items.isEmpty else { return }
        do {
            try await index.indexItems(items)
        } catch {
            print("⚠️ [Spotlight] Failed to index \(items.count) conversation(s): \(error)")
        }
    }

    // MARK: Purging

    /// Remove a single conversation's items from the index immediately
    /// (mark-as-private, delete). Fire-and-forget wrapper.
    func purge(conversationID: UUID) {
        pendingConversations.removeValue(forKey: conversationID)
        inFlightPurgeTask = Task { await purgeNow(conversationID: conversationID) }
    }

    /// Awaitable purge core (used directly by tests). Also drops the
    /// conversation's cached visual analyses (USER POLICY: marking private /
    /// deleting purges EVERYTHING derived from the conversation).
    func purgeNow(conversationID: UUID) async {
        pendingConversations.removeValue(forKey: conversationID)
        visualIndex.purge(conversationID: conversationID)
        do {
            try await index.deleteItems(withIdentifiers: [Self.uniqueIdentifier(for: conversationID)])
        } catch {
            print("⚠️ [Spotlight] Failed to purge conversation \(conversationID): \(error)")
        }
    }

    /// Remove ALL conversation items (Fortress Mode enabled, delete-all).
    func purgeAll() {
        inFlightPurgeTask = Task { await purgeAllNow() }
    }

    /// Awaitable purge-all core (used directly by tests).
    func purgeAllNow() async {
        debounceTask?.cancel()
        pendingConversations.removeAll()
        visualIndex.purgeAll()
        do {
            try await index.deleteAllConversationItems()
        } catch {
            print("⚠️ [Spotlight] Failed to purge conversation index: \(error)")
        }
    }

    // MARK: Rebuild / launch maintenance

    /// Drop the whole conversation domain and re-index from the given
    /// conversations (gate-filtered). Used by the one-shot migration pass and
    /// when Fortress Mode is turned off.
    func rebuildIndex(from conversations: [Conversation]) async {
        debounceTask?.cancel()
        pendingConversations.removeAll()
        do {
            try await index.deleteAllConversationItems()
        } catch {
            print("⚠️ [Spotlight] Rebuild: failed to clear index: \(error)")
        }
        let indexable = conversations.filter { shouldIndex($0) }
        for conversation in indexable {
            visualIndex.scheduleAnalysis(for: conversation)
        }
        let items = indexable.map { item(for: $0) }
        guard !items.isEmpty else { return }
        do {
            try await index.indexItems(items)
            print("✅ [Spotlight] Indexed \(items.count) conversation(s)")
        } catch {
            print("⚠️ [Spotlight] Rebuild: failed to index conversations: \(error)")
        }
    }

    /// Launch-time maintenance, called once conversations are loaded:
    /// - Fortress Mode active → purge everything, every launch (cheap; also
    ///   covers MDM flipping the admin lock between launches).
    /// - Otherwise, one-shot migration: first launch on a Spotlight-capable
    ///   build rebuilds the index from current non-private conversations.
    func performLaunchMaintenance(conversations: [Conversation]) {
        guard !AriScreenshotMode.isActive else { return }
        if isFortressModeEnabled() {
            purgeAll()
            return
        }
        guard !defaults.bool(forKey: Self.launchRebuildDefaultsKey) else { return }
        defaults.set(true, forKey: Self.launchRebuildDefaultsKey)
        inFlightRebuildTask = Task { await rebuildIndex(from: conversations) }
    }

    /// Fortress Mode toggle hook (see FortressMode.setEnabled).
    /// Enabled → suspend + purge. Disabled → rebuild from current state.
    func fortressModeDidChange(enabled: Bool) {
        if enabled {
            purgeAll()
        } else {
            let conversations = ChatModel.shared.conversations
            inFlightRebuildTask = Task { await rebuildIndex(from: conversations) }
        }
    }

    // MARK: Visual indexing preference ("Index image contents" toggle)

    var isVisualIndexingEnabled: Bool { visualIndex.isEnabled }

    /// Settings hook. Turning the toggle OFF purges every cached analysis and
    /// rebuilds the index so no visual-derived field remains in Spotlight;
    /// turning it ON rebuilds, which schedules fresh analysis.
    func setVisualIndexingEnabled(_ enabled: Bool) {
        guard enabled != visualIndex.isEnabled else { return }
        visualIndex.setEnabled(enabled)
        if !enabled {
            visualIndex.purgeAll()
        }
        let conversations = ChatModel.shared.conversations
        inFlightRebuildTask = Task { await rebuildIndex(from: conversations) }
    }

    // MARK: Item construction

    /// Instance-side item builder: merges any cached visual analyses (gated
    /// by the "Index image contents" preference inside `analyses(for:)`).
    private func item(for conversation: Conversation) -> CSSearchableItem {
        Self.searchableItem(for: conversation,
                            visualAnalyses: visualIndex.analyses(for: conversation))
    }

    /// Build the Spotlight item for a conversation: title + transcript text
    /// (no raw media), with the transcript capped to the most recent
    /// `maxTextContentLength` characters. When visual analyses are supplied
    /// (regular conversations only), OCR text is merged into `textContent`
    /// and scene/object labels into `keywords`.
    static func searchableItem(for conversation: Conversation,
                               visualAnalyses: [VisualMediaAnalysis] = []) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = conversation.title
        attributes.textContent = transcript(for: conversation)

        if !visualAnalyses.isEmpty {
            let visualText = visualAnalyses
                .map(\.recognizedText)
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !visualText.isEmpty {
                let existing = attributes.textContent ?? ""
                attributes.textContent = existing.isEmpty
                    ? visualText
                    : existing + "\n" + visualText
            }
            var seen = Set<String>()
            let keywords = visualAnalyses
                .flatMap(\.labels)
                .filter { seen.insert($0).inserted }
            if !keywords.isEmpty {
                attributes.keywords = keywords
            }
        }

        attributes.contentDescription = conversation.messages
            .last(where: { !$0.content.isEmpty })?
            .content
            .prefix(160)
            .description
        attributes.contentModificationDate = conversation.lastModified

        let item = CSSearchableItem(
            uniqueIdentifier: uniqueIdentifier(for: conversation.id),
            domainIdentifier: domainIdentifier,
            attributeSet: attributes
        )
        // Tie the item to the AppEntity so Siri/Shortcuts can resolve the
        // same conversation that Spotlight found (IndexedEntity).
        item.associateAppEntity(ConversationEntity(from: conversation), priority: 0)
        return item
    }

    /// Plain-text transcript of the conversation, newest messages preserved
    /// when the cap is exceeded (suffix, not prefix — recent text is what
    /// users search for).
    static func transcript(for conversation: Conversation) -> String {
        let joined = conversation.messages
            .map { $0.content }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard joined.count > maxTextContentLength else { return joined }
        return String(joined.suffix(maxTextContentLength))
    }
}

// MARK: - Deep-link plumbing

extension Notification.Name {
    /// Posted after a conversation was opened via Spotlight / the
    /// OpenConversation intent so ChatView can sync bot history + close the
    /// drawer (same work conversationRow does on tap).
    static let conversationOpenedExternally = Notification.Name("conversationOpenedExternally")
}

/// Listens for `.conversationOpenedExternally` and calls `onOpen`. Kept as a
/// separate ViewModifier so ChatView's (already enormous) body modifier chain
/// doesn't grow another inline closure — the type checker times out otherwise.
struct ExternalConversationOpenModifier: ViewModifier {
    let onOpen: () -> Void

    func body(content: Content) -> some View {
        content.onReceive(
            NotificationCenter.default.publisher(for: .conversationOpenedExternally)
        ) { _ in
            onOpen()
        }
    }
}
