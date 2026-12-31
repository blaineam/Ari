//
//  ChatModel.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//

import Foundation
import CheckpointKit
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// ari.nav.conversation-jumping — diagnostic logger for every `current =`
/// assignment so the open→wait→jump sequence can be traced on device/sim.
/// `#function` is captured at each call site to identify the clobbering path.
let chatNavLog = Logger(subsystem: "com.blaineam.Ari", category: "nav")

/// Self-healing per-file conversation index — logs when a truncated/missing
/// index.json is rebuilt from the per-file conversation files on disk.
let convoIndexLog = Logger(subsystem: "com.blaineam.Ari", category: "convo-index")

/// Every conversation-file removal is logged here at `notice` (persisted) with
/// the reason, so a disappearance can be traced after the fact rather than
/// guessed at. On 2026-08-02 roughly 220 conversation files were removed and no
/// code path in this file could account for it.
let convoStoreLog = Logger(subsystem: "com.blaineam.Ari", category: "convo-store")

/// Refuses to delete an implausible number of conversations in one pass.
///
/// A single save cycle deleting dozens of conversations is never something the
/// user did by hand — it means the in-memory model was empty or wrong (an
/// undecryptable store, a failed load, a half-synced device). Bailing out and
/// shouting is always recoverable; deleting is not.
enum ConversationDeletionGuard {
    /// Deleting more than this in one save cycle is treated as a bug.
    static let maxPerCycle = 5

    static func permits(_ count: Int, context: String) -> Bool {
        guard count > maxPerCycle else { return true }
        convoStoreLog.error(
            "BLOCKED bulk deletion of \(count, privacy: .public) conversations (\(context, privacy: .public)) — refusing; this is almost certainly a load failure, not a user action"
        )
        return false
    }
}

struct Conversation: Identifiable, Hashable, Codable, Sendable {
    static func == (lhs: Conversation, rhs: Conversation) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var id: UUID = UUID()
    var title: String = "New Chat"
    var messages: [Message] = [defaultMessage]
    var history: [Chat] = []

    // Store model configuration for this conversation (ISOLATED STATE)
    // These settings are SPECIFIC to this conversation and won't affect others
    var selectedProvider: ModelProvider = .local  // Provider for this conversation
    var selectedModel: String = "gemma-4-e2b-it-4bit"  // Model for this conversation

    // Legacy fields for migration (DEPRECATED - use above fields instead)
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?

    // Privacy flag for encrypted conversations
    var isPrivate: Bool = false

    // Timestamp for multi-device sync conflict resolution
    var lastModified: Date = Date()

    // Timestamp for most-recently-accessed sorting
    var lastAccessed: Date = Date()

    // Track unread AI responses
    var hasUnreadMessages: Bool = false

    // Draft prompt for this conversation (unsent text)
    var draftPrompt: String? = nil

    // Media gallery state - remember last viewed slide
    var lastViewedMediaIndex: Int? = nil

    // Remote dispatch state (persisted)
    var lastSelectedDeviceID: String? = nil

    // Sticky remote dispatch state — persisted so any device can show the
    // remote-control banner for this conversation. The banner is hidden on
    // the TARGET device (the one actually executing prompts) via a runtime
    // check against DeviceIdentification.deviceID.
    var remoteDispatchIsSticky: Bool = false
    var remoteDispatchTargetDeviceID: String? = nil
    var remoteDispatchWorkspacePath: String? = nil

    // Code session state (macOS) — per-conversation workspace(s)
    var codeSessionWorkspacePaths: [String] = []
    var codeSessionIsActive: Bool = false

    /// The picture model this conversation makes pictures with (a local
    /// model id, or a remote tag for a model on another device); nil uses
    /// the default from On-Device Pictures.
    var pictureModelID: String? = nil
    /// This conversation's own picture settings, over the model's.
    var pictureOverrides: PictureOverrides? = nil
    /// When the picture model or settings above were last chosen, on any
    /// device. The two fields are reconciled on this rather than on
    /// `lastModified`: a snapshot taken before the choice — a sync file from a
    /// dispatch, a generation that captured the conversation when it started
    /// — is often newer by `lastModified` (it appended a message) and would
    /// otherwise put the old choice straight back.
    var pictureChoiceModified: Date? = nil
    /// Set when a picture model was chosen under Select Model: this is then a
    /// PICTURE conversation, and every send makes a picture with this model
    /// (a local id, or a remote tag for a model on another device) — no
    /// language model involved. Nil for a text conversation. Kept apart from
    /// `pictureModelID`, which is only what a text conversation draws with.
    /// Reconciled with the other picture fields on `pictureChoiceModified`.
    var picturesOnlyModelID: String? = nil

    /// Pinned conversations are listed right below the open one, ahead of the
    /// rest. Pinning and archiving are mutually exclusive.
    var isPinned: Bool = false
    /// Archived conversations leave the main list for a collapsed section at
    /// the bottom of it. Nothing is deleted.
    var isArchived: Bool = false
    /// When `isPinned` / `isArchived` were last changed, on any device. They
    /// are reconciled on this rather than on `lastModified`, for the reason
    /// `pictureChoiceModified` exists: a stale snapshot (a generation that
    /// captured the conversation when it started) is newer by `lastModified`
    /// and would otherwise put the old state straight back.
    var organizationModified: Date? = nil

    // Explicit memberwise initializer (needed because custom init(from:) suppresses the default one)
    init(
        id: UUID = UUID(),
        title: String = "New Chat",
        messages: [Message] = [defaultMessage],
        history: [Chat] = [],
        selectedProvider: ModelProvider = .local,
        selectedModel: String = "gemma-4-e2b-it-4bit",
        lastUsedProvider: ModelProvider? = nil,
        lastUsedModel: String? = nil,
        isPrivate: Bool = false,
        lastModified: Date = Date(),
        lastAccessed: Date = Date(),
        hasUnreadMessages: Bool = false,
        draftPrompt: String? = nil,
        lastViewedMediaIndex: Int? = nil,
        lastSelectedDeviceID: String? = nil,
        remoteDispatchIsSticky: Bool = false,
        remoteDispatchTargetDeviceID: String? = nil,
        remoteDispatchWorkspacePath: String? = nil,
        codeSessionWorkspacePaths: [String] = [],
        codeSessionIsActive: Bool = false,
        pictureModelID: String? = nil,
        pictureOverrides: PictureOverrides? = nil
    ) {
        self.id = id
        self.title = title
        self.messages = messages
        self.history = history
        self.selectedProvider = selectedProvider
        self.selectedModel = selectedModel
        self.lastUsedProvider = lastUsedProvider
        self.lastUsedModel = lastUsedModel
        self.isPrivate = isPrivate
        self.lastModified = lastModified
        self.lastAccessed = lastAccessed
        self.hasUnreadMessages = hasUnreadMessages
        self.draftPrompt = draftPrompt
        self.lastViewedMediaIndex = lastViewedMediaIndex
        self.lastSelectedDeviceID = lastSelectedDeviceID
        self.remoteDispatchIsSticky = remoteDispatchIsSticky
        self.remoteDispatchTargetDeviceID = remoteDispatchTargetDeviceID
        self.remoteDispatchWorkspacePath = remoteDispatchWorkspacePath
        self.codeSessionWorkspacePaths = codeSessionWorkspacePaths
        self.codeSessionIsActive = codeSessionIsActive
        self.pictureModelID = pictureModelID
        self.pictureOverrides = pictureOverrides
    }

    // MARK: - CodingKeys
    enum CodingKeys: String, CodingKey {
        case id, title, messages, history
        case selectedProvider, selectedModel
        case lastUsedProvider, lastUsedModel
        case isPrivate, lastModified, lastAccessed
        case hasUnreadMessages, draftPrompt, lastViewedMediaIndex
        case lastSelectedDeviceID
        case codeSessionWorkspacePaths, codeSessionIsActive
        case remoteDispatchIsSticky, remoteDispatchTargetDeviceID, remoteDispatchWorkspacePath
        case pictureModelID, pictureOverrides, pictureChoiceModified
        case picturesOnlyModelID
        case isPinned, isArchived, organizationModified
    }

    // Custom decoder to handle missing keys from older conversation files
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "New Chat"
        messages = try container.decodeIfPresent([Message].self, forKey: .messages) ?? [defaultMessage]
        // MIGRATION: strip the macOS Code Session tool-definitions prompt
        // out of any user-role history entries that came in from iCloud sync.
        // Before 5.2.2, that 4–10 KB synthetic prompt was baked into the
        // persisted history every time a user submitted while Code Mode was
        // active on Mac, then re-fed to the local model on iPhone resume —
        // which crashed gemma's MLX processor. Going forward, writes are
        // sanitized at the source (Bot.swift / LLM.swift); this load-time
        // pass cleans conversations that were poisoned by older builds.
        let rawHistory = try container.decodeIfPresent([Chat].self, forKey: .history) ?? []
        history = rawHistory.map { chat in
            guard chat.role == .user else { return chat }
            let cleaned = LLM.sanitizeHistoryContent(chat.content)
            if cleaned == chat.content { return chat }
            var copy = chat
            copy.content = cleaned
            return copy
        }
        selectedProvider = try container.decodeIfPresent(ModelProvider.self, forKey: .selectedProvider) ?? .local
        selectedModel = try container.decodeIfPresent(String.self, forKey: .selectedModel) ?? "gemma-4-e2b-it-4bit"
        lastUsedProvider = try container.decodeIfPresent(ModelProvider.self, forKey: .lastUsedProvider)
        lastUsedModel = try container.decodeIfPresent(String.self, forKey: .lastUsedModel)
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        lastModified = try container.decodeIfPresent(Date.self, forKey: .lastModified) ?? Date()
        lastAccessed = try container.decodeIfPresent(Date.self, forKey: .lastAccessed) ?? Date()
        hasUnreadMessages = try container.decodeIfPresent(Bool.self, forKey: .hasUnreadMessages) ?? false
        draftPrompt = try container.decodeIfPresent(String.self, forKey: .draftPrompt)
        lastViewedMediaIndex = try container.decodeIfPresent(Int.self, forKey: .lastViewedMediaIndex)
        lastSelectedDeviceID = try container.decodeIfPresent(String.self, forKey: .lastSelectedDeviceID)
        codeSessionWorkspacePaths = try container.decodeIfPresent([String].self, forKey: .codeSessionWorkspacePaths) ?? []
        codeSessionIsActive = try container.decodeIfPresent(Bool.self, forKey: .codeSessionIsActive) ?? false
        remoteDispatchIsSticky = try container.decodeIfPresent(Bool.self, forKey: .remoteDispatchIsSticky) ?? false
        remoteDispatchTargetDeviceID = try container.decodeIfPresent(String.self, forKey: .remoteDispatchTargetDeviceID)
        remoteDispatchWorkspacePath = try container.decodeIfPresent(String.self, forKey: .remoteDispatchWorkspacePath)
        pictureModelID = try container.decodeIfPresent(String.self, forKey: .pictureModelID)
        pictureOverrides = try? container.decodeIfPresent(PictureOverrides.self, forKey: .pictureOverrides)
        pictureChoiceModified = try? container.decodeIfPresent(Date.self, forKey: .pictureChoiceModified)
        picturesOnlyModelID = try? container.decodeIfPresent(String.self, forKey: .picturesOnlyModelID)
        isPinned = (try? container.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? false
        isArchived = (try? container.decodeIfPresent(Bool.self, forKey: .isArchived)) ?? false
        organizationModified = try? container.decodeIfPresent(Date.self, forKey: .organizationModified)
    }
}

// MARK: - Picture choice

extension Conversation {
    /// The picture model and settings this conversation was given, with when.
    struct PictureChoice: Equatable, Sendable {
        var modelID: String?
        var overrides: PictureOverrides?
        var modified: Date
        var picturesOnlyModelID: String? = nil
    }

    var pictureChoice: PictureChoice? {
        pictureChoiceModified.map {
            PictureChoice(modelID: pictureModelID, overrides: pictureOverrides, modified: $0,
                          picturesOnlyModelID: picturesOnlyModelID)
        }
    }

    /// A picture conversation: every send makes a picture.
    var makesPictures: Bool { picturesOnlyModelID != nil }

    /// The picture model this conversation's pictures are made with: the
    /// picture conversation's model, else the one chosen for drawing, else
    /// nil (the default from On-Device Pictures).
    var effectivePictureModelID: String? { picturesOnlyModelID ?? pictureModelID }

    /// Takes `other`'s picture model and settings when they were chosen more
    /// recently than this copy's. Never-chosen (nil date) loses to any choice.
    mutating func adoptPictureChoice(from other: PictureChoice?) {
        guard let other else { return }
        if let mine = pictureChoiceModified, mine >= other.modified { return }
        pictureModelID = other.modelID
        pictureOverrides = other.overrides
        picturesOnlyModelID = other.picturesOnlyModelID
        pictureChoiceModified = other.modified
    }
}

// MARK: - Pinning and archiving

extension Conversation {
    /// Whether a conversation is pinned or archived, with when it was set.
    struct Organization: Equatable, Sendable {
        var isPinned: Bool
        var isArchived: Bool
        var modified: Date
    }

    var organization: Organization? {
        organizationModified.map { Organization(isPinned: isPinned, isArchived: isArchived, modified: $0) }
    }

    /// Takes `other`'s pin/archive state when it was set more recently than
    /// this copy's. Never-set (nil date) loses to any choice.
    mutating func adoptOrganization(from other: Organization?) {
        guard let other else { return }
        if let mine = organizationModified, mine >= other.modified { return }
        isPinned = other.isPinned
        isArchived = other.isArchived
        organizationModified = other.modified
    }

    /// Pinning an archived conversation brings it back.
    mutating func setPinned(_ pinned: Bool, at date: Date = Date()) {
        isPinned = pinned
        if pinned { isArchived = false }
        organizationModified = date
    }

    /// Archiving a pinned conversation unpins it.
    mutating func setArchived(_ archived: Bool, at date: Date = Date()) {
        isArchived = archived
        if archived { isPinned = false }
        organizationModified = date
    }
}

/// How a list of conversations is laid out in the drawer: the OPEN one first,
/// then the pinned ones, then everything else, then the archived ones (which
/// the view keeps collapsed).
///
/// The open conversation is always first, whatever its own state — you are
/// looking at it, so it is never hidden in a collapsed section — and is not
/// repeated below. Pinned ones keep the order they were pinned in (most
/// recent first) so opening one doesn't make it jump; the rest stay in the
/// order they came in (most recently used first).
struct ConversationListLayout {
    var current: Conversation?
    var pinned: [Conversation]
    var others: [Conversation]
    var archived: [Conversation]

    init(_ conversations: [Conversation], currentID: UUID?) {
        current = currentID.flatMap { id in conversations.first { $0.id == id } }
        let rest = conversations.filter { $0.id != currentID }
        pinned = rest.filter { $0.isPinned && !$0.isArchived }
            .enumerated()
            .sorted { lhs, rhs in
                let l = lhs.element.organizationModified ?? .distantPast
                let r = rhs.element.organizationModified ?? .distantPast
                return l != r ? l > r : lhs.offset < rhs.offset
            }
            .map(\.element)
        others = rest.filter { !$0.isPinned && !$0.isArchived }
        archived = rest.filter { $0.isArchived }
    }
}

// V1 format (before isPrivate field was added) - for migration
struct ConversationV1: Codable {
    var id: UUID
    var title: String
    var messages: [Message]
    var history: [Chat]
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?
}

// V2 format (before lastAccessed field was added) - for migration
struct ConversationV2: Codable {
    var id: UUID
    var title: String
    var messages: [Message]
    var history: [Chat]
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?
    var isPrivate: Bool
    var lastModified: Date
}

// V3 format (before hasUnreadMessages field was added) - for migration
struct ConversationV3: Codable {
    var id: UUID
    var title: String
    var messages: [Message]
    var history: [Chat]
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?
    var isPrivate: Bool
    var lastModified: Date
    var lastAccessed: Date
}

// V4 format (before per-conversation model settings were added) - for migration
struct ConversationV4: Codable {
    var id: UUID
    var title: String
    var messages: [Message]
    var history: [Chat]
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?
    var isPrivate: Bool
    var lastModified: Date
    var lastAccessed: Date
    var hasUnreadMessages: Bool
}

// V5 format (before lastViewedMediaIndex was added) - for migration
struct ConversationV5: Codable {
    var id: UUID
    var title: String
    var messages: [Message]
    var history: [Chat]
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?
    var isPrivate: Bool
    var lastModified: Date
    var lastAccessed: Date
    var hasUnreadMessages: Bool
    var draftPrompt: String?
    var selectedProvider: ModelProvider
    var selectedModel: String
}

@MainActor
class ChatModel: ObservableObject {
    static let shared = ChatModel()

    @Published var conversations: [Conversation] = []
    @Published var privateConversations: [Conversation] = []

    // Track deleted conversation IDs to prevent resurrection during merge
    private var deletedConversationIDs: Set<UUID> = []
    private var deletedPrivateConversationIDs: Set<UUID> = []
    /// Counts why the model republished, summarised once a second.
    ///
    /// Every assignment to `current` or to the conversations arrays rebuilds
    /// ChatView and everything hosted in it, including the media gallery. Three
    /// separate causes have been found and fixed by reasoning about the source,
    /// and the thrashing persisted each time — so this records WHICH writer is
    /// firing and how often, rather than inferring it.
    nonisolated(unsafe) private static var publishCounts: [String: Int] = [:]
    nonisolated(unsafe) private static var lastPublishReport = Date.distantPast
    private static let publishLock = NSLock()

    /// Same accounting, for view-body evaluations. Naming the publisher was
    /// not enough: the model went quiet and the gallery still flickered, so the
    /// remaining rebuilds come from a view-level invalidation instead.
    static func noteRebuild(_ view: String) {
        notePublish("rebuild:\(view)")
    }

    static func notePublish(_ reason: String) {
        publishLock.lock()
        publishCounts[reason, default: 0] += 1
        let now = Date()
        let shouldReport = now.timeIntervalSince(lastPublishReport) >= 1.0
        var snapshot: [String: Int] = [:]
        if shouldReport {
            lastPublishReport = now
            snapshot = publishCounts
            publishCounts.removeAll()
        }
        publishLock.unlock()

        if shouldReport, !snapshot.isEmpty {
            let total = snapshot.values.reduce(0, +)
            let detail = snapshot.sorted { $0.value > $1.value }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            DispatchDiagnosticLog.log("chatModel published \(total)x in the last second: \(detail)")
        }
    }

    @Published var current: Conversation? {
        didSet {
            ChatModel.notePublish("current")
            // Whoever assigned this may hold a copy from before the latest
            // picture choice. Assigning inside didSet doesn't re-enter it.
            if let id = current?.id, let choice = latestPictureChoices[id],
               (current?.pictureChoiceModified ?? .distantPast) < choice.modified {
                current?.adoptPictureChoice(from: choice)
            }
            if let id = current?.id, let organization = latestOrganization[id],
               (current?.organizationModified ?? .distantPast) < organization.modified {
                current?.adoptOrganization(from: organization)
            }
            // Only run the heavy path when conversation actually changes (not during streaming updates)
            guard current?.id != oldValue?.id else { return }
            let newIDString = current?.id.uuidString ?? "nil"
            if let newID = current?.id, let oldID = oldValue?.id {
                let oldIDString = oldID.uuidString
                let newIDStr = newID.uuidString
                print("🔄 CHATMODEL: Current conversation changed from \(oldID) to \(newID)")
                chatNavLog.notice("current CHANGED \(oldIDString, privacy: .public) -> \(newIDStr, privacy: .public)")
            } else {
                print("🔄 CHATMODEL: Current conversation set to \(newIDString)")
                chatNavLog.notice("current SET -> \(newIDString, privacy: .public)")
            }
            // Save last active conversation ONLY if not currently locking
            if let current = current, !isLockingPrivateSection {
                UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                UserDefaults.standard.set(current.isPrivate, forKey: "lastActiveConversationWasPrivate")
            }
        }
    }
    @Published var isPrivateSectionUnlocked: Bool = false

    // Flag to prevent UserDefaults overwrite during locking
    private var isLockingPrivateSection: Bool = false

    // Re-entrancy guard to prevent recursive save calls
    private var isSaving: Bool = false

    // Track if private conversations need saving (to avoid unnecessary access)
    private var privateConversationsNeedSave: Bool = false

    // Debounce timer to avoid saving during Combine observation chains
    var saveDebounceTask: Task<Void, Never>?
    private var pendingSaveArgs: (removal: Bool, addition: Bool, update: Bool)?

    // MARK: - Per-File Storage
    // Track which conversations have been modified and need saving
    private var dirtyConversationIDs: Set<UUID> = []
    // Whether we've migrated to per-file storage
    private var usingPerFileStorage: Bool = false

    /// Whether saves go to the per-file store.
    ///
    /// `usingPerFileStorage` is only set once loading finishes, and a save
    /// that ran before that — a synced dispatch, a message arriving at launch
    /// — took the legacy path and wrote `conversations.json` from a nearly
    /// empty in-memory list. A device that later could not see index.json
    /// then "migrated" from that file and wrote its handful of conversations
    /// over everyone's index. The disk decides now, not the load's progress.
    private func perFileStoreInUse() -> Bool {
        if usingPerFileStorage { return true }
        let directory = iCloudManager.shared.getDocumentsDirectory()
            .appendingPathComponent("conversations", isDirectory: true)
        if ConversationStoreRepair.hasPerFileStore(directory) {
            usingPerFileStorage = true
        } else if ConversationStoreRepair.mayHoldUnseenStore(
            inICloud: iCloudManager.shared.isInICloud(directory),
            listing: ConversationCloudListing.shared.names) {
            // It may be in iCloud and not here yet. Never the old single file
            // then; not remembered, since iCloud may still say there is none.
            return true
        }
        return usingPerFileStorage
    }
    // Background queue for per-file I/O to avoid blocking main thread
    let fileIOQueue = DispatchQueue(label: "com.ari.perFileIO", qos: .utility)

    // MARK: - Prompt Queue Progress Tracking
    // These track progress for template and repeat prompt executions
    // Stored here (not in ChatView @State) so they persist across view recreations during model reloads
    @Published var templateExecutionProgress: [UUID: (current: Int, total: Int)] = [:]
    @Published var pausedTemplateExecutions: Set<UUID> = []
    @Published var templateExecutionTasks: [UUID: Task<Void, Never>] = [:]

    @Published var repeatExecutionProgress: [UUID: (current: Int, total: Int)] = [:]
    @Published var pausedRepeatExecutions: Set<UUID> = []
    @Published var repeatExecutionTasks: [UUID: Task<Void, Never>] = [:]
    /// Conversations whose running repeat-style queue is a retry of failed or
    /// cancelled prompts, so the progress banner can say so (PromptRetry.swift).
    @Published var retryQueueConversations: Set<UUID> = []

    /// Returns true if any prompt queue (template or repeat) is actively running and not paused
    /// Used to prevent display sleep on iOS during active generation
    var isAnyQueueActivelyRunning: Bool {
        // Check for active template executions (running but not paused)
        let hasActiveTemplate = templateExecutionProgress.keys.contains { !pausedTemplateExecutions.contains($0) }
        if hasActiveTemplate {
            return true
        }

        // Check for active repeat executions (running but not paused)
        let hasActiveRepeat = repeatExecutionProgress.keys.contains { !pausedRepeatExecutions.contains($0) }
        return hasActiveRepeat
    }

    // MARK: - Local Model Usage Tracking
    // Track which conversations are actively using local models
    // This prevents premature model unloading when switching providers in other conversations
    @Published var conversationsUsingLocalModel: Set<UUID> = []

    nonisolated(unsafe) private var iCloudResolvedObserver: NSObjectProtocol?

    /// Tells this device about conversation files as iCloud learns of them.
    private var cloudWatcher: ConversationCloudWatcher?
    /// Loads running now; arrivals wait for them rather than race them.
    private var loadsInFlight = 0
    /// The last load found the shared folder empty before iCloud had said
    /// what is in it, so it has to be done again.
    private(set) var loadAwaitsICloud = false
    /// Conversation files that would not open, with their dates, under the
    /// key that failed. Touched on `fileIOQueue` only.
    nonisolated(unsafe) private var unreadableArrivals: (key: String, files: [String: Date]) = ("", [:])

    private init() {
        // Start with an empty new conversation immediately so the UI is responsive
        let placeholder = Conversation()
        self.conversations = [placeholder]
        self.current = placeholder

        #if DEBUG
        // ari.nav.conversation-jumping — QA hook. Seed a few REAL conversations
        // into the per-file store so the XCUITest can open a specific one, then
        // re-fire the iCloud-resolved reload AFTER a delay to reproduce the exact
        // async-clobber timing (load completes seconds after the user has opened
        // a conversation). The fix must keep the user on their selection.
        if ProcessInfo.processInfo.arguments.contains("-AriNavJumpTest") {
            seedNavJumpTestConversations()
        }
        #endif

        // Listen for iCloud URL resolution - reload conversations if we loaded from local storage
        // before iCloud was ready (race condition fix)
        iCloudResolvedObserver = NotificationCenter.default.addObserver(
            forName: iCloudManager.iCloudURLResolvedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.startWatchingICloud()
                self?.reloadFromiCloudIfNeeded()
            }
        }

        // Load conversations off the main thread to avoid blocking UI
        Task { @MainActor in
            await loadConversationsAsync()

            #if DEBUG
            // ari.nav.conversation-jumping — after the initial load settles,
            // simulate iCloud resolving LATE (the real-world clobber trigger) so
            // the test's open→wait→assert sequence exercises the guard. We fire a
            // couple of staggered reloads to mimic CloudKit churn.
            if ProcessInfo.processInfo.arguments.contains("-AriNavJumpTest") {
                // Negative-control: with -AriNavJumpForceClobber the late reloads
                // ALSO directly clobber `current` to a different conversation,
                // simulating the OLD bug so we can confirm the XCUITest actually
                // detects a jump (and isn't a false pass). The real guard in
                // loadConversationsAsync is bypassed here ON PURPOSE.
                let forceClobber = ProcessInfo.processInfo.arguments.contains("-AriNavJumpForceClobber")
                // The negative control has to open a conversation and read its
                // marker BEFORE the first clobber, or it proves nothing: a clobber
                // that lands during the open leaves the test asserting against a
                // conversation it never chose. 7.1.6's heavier launch pushed the
                // open past the old +3s, which is how it started failing on
                // "Should start on 'NavTest Conversation 3'. Got: … Conversation 4".
                // The forced run therefore waits long enough for a slow, loaded
                // machine to finish opening; the ordinary run keeps the tight
                // schedule, since its whole point is reloading WHILE the user reads.
                let delays = forceClobber ? [12.0, 16.0, 20.0] : [3.0, 7.0, 11.0]
                for delay in delays {
                    // Strong capture, matching the enclosing Task: Swift 6
                    // rejects an inner `weak self` inside a scope that already
                    // holds self strongly. Holding it is harmless here — this
                    // whole block is DEBUG-only, gated on -AriNavJumpTest, and
                    // the longest delay is 20 seconds.
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        chatNavLog.notice("NavJumpTest: firing simulated iCloud reload (clobber trigger) at +\(delay, privacy: .public)s")
                        self.reloadFromiCloudIfNeeded()
                        // Clobber to something OTHER than where we are. Always
                        // jumping to `conversations.last` meant that once one
                        // clobber had landed, every later one was a no-op, so a
                        // single early clobber could hide the jump from the test
                        // that exists to see it.
                        if forceClobber,
                           let other = self.conversations.first(where: { $0.id != self.current?.id })
                                    ?? self.conversations.last {
                            chatNavLog.notice("NavJumpTest: FORCE-CLOBBER current -> \(other.id, privacy: .public)")
                            self.current = other
                        }
                    }
                }
            }
            #endif
        }
    }

    #if DEBUG
    /// ari.nav.conversation-jumping — writes deterministic, recognizable
    /// conversations to the per-file store so the XCUITest has real data to open
    /// and assert against. Runs synchronously on the fileIOQueue's URL space but
    /// is invoked once at launch under `-AriNavJumpTest` only.
    private func seedNavJumpTestConversations() {
        let cloudURL = iCloudManager.shared.getDocumentsDirectory()
        let convosDir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
        try? FileManager.default.createDirectory(at: convosDir, withIntermediateDirectories: true)

        // HARD GUARD: this seeder used to wipe every file in the conversations
        // directory. The UI-test host is the real app with the real iCloud
        // container, so running the suite on a machine signed into the user's
        // iCloud account destroyed their conversations. It happened — ~220 of
        // them, 2026-08-02.
        //
        // Never delete anything outside a sandboxed test container. If the path
        // isn't obviously disposable, seed alongside whatever is there.
        let path = convosDir.path
        let isDisposable = path.contains("/Simulator/")
            || path.hasPrefix(NSTemporaryDirectory())
            || ProcessInfo.processInfo.environment["ARI_TEST_SANDBOX"] == "1"
        if isDisposable {
            if let existing = try? FileManager.default.contentsOfDirectory(at: convosDir, includingPropertiesForKeys: nil) {
                for url in existing { try? FileManager.default.removeItem(at: url) }
            }
        } else {
            convoStoreLog.error("NavJumpTest seeder REFUSED to clear \(path, privacy: .public) — not a disposable test container")
        }

        // ari.guards.gallery-bypass-via-menu: under -AriGalleryBypassTest, seed
        // real on-disk media into the conversations so the cog/••• menu's "View
        // Media Gallery" action and the media gallery itself are exercisable. The
        // UITest forces the sensitive cover (-AriForceSensitiveConvo) and asserts
        // the gallery-open action is GONE while covered, and that the gallery (if
        // reached) shows the block — not raw media.
        let seedMedia = ProcessInfo.processInfo.arguments.contains("-AriGalleryBypassTest")

        var seeded: [Conversation] = []
        for n in 1...4 {
            var convo = Conversation()
            convo.title = "NavTest Conversation \(n)"
            var botReply = Message(content: "Acknowledged: NavTest \(n).", isCurrentUser: false)
            if seedMedia {
                // Write a real PNG into the GeneratedImages dir AriMessageMediaItem
                // resolves (Storage.getURL(for: .cloud) == iCloud documents dir) so
                // the gallery has a non-empty item list and the menu item appears.
                let filename = "navtest_gallery_\(n).png"
                let genDir = cloudURL.appendingPathComponent("GeneratedImages", isDirectory: true)
                try? FileManager.default.createDirectory(at: genDir, withIntermediateDirectories: true)
                try? Self.solidPNGData().write(to: genDir.appendingPathComponent(filename))
                botReply.imageFilename = filename
            }
            convo.messages = [
                Message(content: "How can I help?", isCurrentUser: false),
                Message(content: "This is NavTest message number \(n).", isCurrentUser: true),
                botReply
            ]
            // GallerySlideshowControlsUITests: enough slides for a slideshow
            // to advance through.
            if n == 1, seedMedia, ProcessInfo.processInfo.arguments.contains("-AriGallerySlideshowTest") {
                for extra in 2...5 {
                    var reply = Message(content: "Slide \(extra).", isCurrentUser: false)
                    let name = "navtest_slide_\(extra).png"
                    try? Self.solidPNGData().write(to: cloudURL.appendingPathComponent("GeneratedImages/\(name)"))
                    reply.imageFilename = name
                    convo.messages.append(reply)
                }
            }
            // MessageDeleteUITests: a generated clip. The bytes need not play —
            // the bubble and its menu are what is under test.
            if n == 1, ProcessInfo.processInfo.arguments.contains("-AriVideoMessageTest") {
                let videoDir = cloudURL.appendingPathComponent("GeneratedVideos", isDirectory: true)
                try? FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
                try? Data("not a movie".utf8).write(to: videoDir.appendingPathComponent("navtest_video.mp4"))
                var clip = Message(content: "Here is your clip.", isCurrentUser: false)
                clip.videoFilename = "navtest_video.mp4"
                convo.messages.append(clip)
            }
            // PromptRetryUITests: one conversation holding each kind of unfinished
            // prompt, so the cog menu's retry can be driven for real.
            if n == 1, ProcessInfo.processInfo.arguments.contains("-AriPromptRetryTest") {
                let tmpError = "❌ Failed to generate image.\n\nYou don’t have permission to save the file “ari_drawthings_image.png” in the folder “tmp”."
                convo.messages += [
                    Message(content: "Retry prompt alpha", isCurrentUser: true),
                    Message(content: tmpError, isCurrentUser: false),
                    Message(content: "Retry prompt beta", isCurrentUser: true),
                    Message(content: tmpError, isCurrentUser: false),
                    Message(content: "Stopped prompt gamma", isCurrentUser: true),
                    Message(content: "❌ Failed to generate image.\n\nGeneration was cancelled.", isCurrentUser: false),
                    Message(content: "Finished prompt delta", isCurrentUser: true),
                    Message(content: "Acknowledged: delta.", isCurrentUser: false)
                ]
            }
            convo.lastAccessed = Date().addingTimeInterval(Double(-n))
            convo.lastModified = convo.lastAccessed
            seeded.append(convo)
            saveConversationFileSync(convo)
        }
        let entries = seeded.map { ConversationIndexEntry(from: $0) }
        saveIndexSync(entries, held: [], deleted: [])
        chatNavLog.notice("NavJumpTest: seeded \(seeded.count, privacy: .public) conversations to per-file store")
    }

    /// Tiny opaque PNG for seeded gallery media (ari.guards.gallery-bypass-via-menu).
    /// Real bytes so the gallery item decodes; the test's analyzer is the
    /// flag-everything debug analyzer, so actual pixel content is irrelevant.
    private static func solidPNGData() -> Data {
        let size = 16
        #if canImport(UIKit)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        return image.pngData() ?? Data()
        #elseif canImport(AppKit)
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: size, height: size).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return Data() }
        return png
        #else
        return Data()
        #endif
    }
    #endif

    /// Load conversations asynchronously, keeping the main thread free
    func loadConversationsAsync() async {
        // Screenshot automation: never read real/iCloud conversations — stage the
        // canned demo conversation for the requested scene.
        if AriScreenshotMode.isActive {
            let convo = AriDemoData.conversation(for: AriScreenshotMode.scene)
            await MainActor.run {
                self.conversations = [convo]
                self.current = convo
            }
            return
        }
        loadsInFlight += 1
        defer {
            loadsInFlight -= 1
            // iCloud may have answered while this ran.
            if ConversationCloudListing.shared.names != nil {
                Task { @MainActor in self.iCloudListingChanged() }
            }
        }
        // Do all file I/O on background queue
        let result: (regular: [Conversation], private_: [Conversation], isPerFile: Bool, isWaitingForICloud: Bool) = await withCheckedContinuation { continuation in
            fileIOQueue.async { [self] in
                // Check for per-file storage (index.json exists)
                let cloudURL = iCloudManager.shared.getDocumentsDirectory()
                let indexURL = cloudURL.appendingPathComponent("conversations", isDirectory: true)
                    .appendingPathComponent("index.json")

                // An index iCloud has not delivered yet still means a per-file
                // store. Deciding on fileExists alone sent such a device into
                // the legacy migration or the fresh-install path, and both of
                // them write an index over the real one.
                let convosDirectory = indexURL.deletingLastPathComponent()
                ConversationStoreRepair.requestDownloads(in: convosDirectory)
                // Short on purpose. Whatever misses this window is picked up
                // by adoptArrivedConversations(), so the list can show what is
                // here instead of staying blank for the slowest file.
                let indexArrived = ConversationStoreRepair.waitForDownload(indexURL, timeout: 5)
                if indexArrived || ConversationStoreRepair.hasPerFileStore(convosDirectory) {
                    // Per-file storage — load index + all files on background thread
                    let loaded = self.loadAllFromPerFileStorageSync(cloudURL: cloudURL)
                    continuation.resume(returning: (loaded.regular, loaded.private_, true, false))
                    return
                }

                // Nothing here, but iCloud has files for this folder, or has
                // not said yet. Neither path below may run: one would write
                // the old single file's conversations over the real ones, the
                // other would call this a fresh install. Look again once
                // iCloud answers.
                if ConversationStoreRepair.mayHoldUnseenStore(
                    inICloud: iCloudManager.shared.isInICloud(convosDirectory),
                    listing: ConversationCloudListing.shared.names) {
                    continuation.resume(returning: ([], [], true, true))
                    return
                }

                // Check for legacy files
                let legacyURL = cloudURL.appendingPathComponent("conversations.json")
                let legacyPrivateURL = cloudURL.appendingPathComponent("private_conversations.encrypted")
                let hasLegacy = FileManager.default.fileExists(atPath: legacyURL.path)
                let hasLegacyPrivate = FileManager.default.fileExists(atPath: legacyPrivateURL.path)

                if hasLegacy || hasLegacyPrivate {
                    // Need migration — do it on background thread
                    let convosDir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
                    if !FileManager.default.fileExists(atPath: convosDir.path) {
                        try? FileManager.default.createDirectory(at: convosDir, withIntermediateDirectories: true)
                    }

                    var allConversations: [Conversation] = []

                    if hasLegacy {
                        if let data = try? Data(contentsOf: legacyURL),
                           let convos = try? JSONDecoder().decode([Conversation].self, from: data) {
                            print("🔄 [PerFile] Migrating \(convos.count) regular conversations")
                            for convo in convos {
                                self.saveConversationFileSync(convo)
                                allConversations.append(convo)
                            }
                        }
                    }

                    if hasLegacyPrivate {
                        if let encryptedData = try? Data(contentsOf: legacyPrivateURL),
                           let decryptedData = try? EncryptionManager.shared.decrypt(encryptedData),
                           let convos = try? JSONDecoder().decode([Conversation].self, from: decryptedData) {
                            print("🔄 [PerFile] Migrating \(convos.count) private conversations")
                            for convo in convos {
                                self.saveConversationFileSync(convo)
                                allConversations.append(convo)
                            }
                        }
                    }

                    // Write index
                    let entries = allConversations.map { ConversationIndexEntry(from: $0) }
                    self.saveIndexSync(entries, held: [], deleted: [])

                    // Rename legacy files
                    if hasLegacy {
                        let backupURL = cloudURL.appendingPathComponent("conversations.json.migrated")
                        try? FileManager.default.moveItem(at: legacyURL, to: backupURL)
                    }
                    if hasLegacyPrivate {
                        let backupURL = cloudURL.appendingPathComponent("private_conversations.encrypted.migrated")
                        try? FileManager.default.moveItem(at: legacyPrivateURL, to: backupURL)
                    }

                    let backupURL = cloudURL.appendingPathComponent("conversations.json.backup")
                    if FileManager.default.fileExists(atPath: backupURL.path) {
                        try? FileManager.default.removeItem(at: backupURL)
                    }

                    let regular = allConversations.filter { !$0.isPrivate }.sorted { $0.lastAccessed > $1.lastAccessed }
                    let priv = allConversations.filter { $0.isPrivate }.sorted { $0.lastAccessed > $1.lastAccessed }
                    print("✅ [PerFile] Migration complete — \(allConversations.count) conversations")
                    continuation.resume(returning: (regular, priv, true, false))
                    return
                }

                // Fresh install — create directory and empty index
                let convosDir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
                if !FileManager.default.fileExists(atPath: convosDir.path) {
                    try? FileManager.default.createDirectory(at: convosDir, withIntermediateDirectories: true)
                }
                let entries: [ConversationIndexEntry] = []
                self.saveIndexSync(entries, held: [], deleted: [])
                continuation.resume(returning: ([], [], true, false))
            }
        }

        // Apply results on main thread
        usingPerFileStorage = result.isPerFile
        loadAwaitsICloud = result.isWaitingForICloud

        // Enter the reconcile block when disk produced anything OR when we hold
        // in-memory conversations that still need to survive the reload (regular
        // rescue, or a just-created private convo awaiting its debounced save).
        let haveInMemoryToPreserve = self.conversations.contains(where: { convo in
            !(convo.messages.count == 1 &&
              convo.messages.first?.content == defaultMessage.content &&
              convo.history.isEmpty)
        }) || self.privateConversations.contains(where: { convo in
            !(convo.messages.count == 1 &&
              convo.messages.first?.content == defaultMessage.content &&
              convo.history.isEmpty)
        })
        if !result.regular.isEmpty || !result.private_.isEmpty || haveInMemoryToPreserve {
            // COLD-LAUNCH RACE GUARD (ari.watch.conversation-sync): a watch
            // relay request can land during launch and append/create a real
            // conversation BEFORE this load finishes. Wholesale-replacing the
            // array would silently drop that conversation (and the wrist
            // prompt/reply in it). Preserve any in-memory conversation that
            // already has real content and isn't in the loaded set — it was
            // written after the index was read; its per-file save will
            // reconcile it on the next load.
            let loadedIDs = Set(result.regular.map(\.id))
            let rescued = self.conversations.filter { convo in
                !loadedIDs.contains(convo.id) &&
                !(convo.messages.count == 1 &&
                  convo.messages.first?.content == defaultMessage.content &&
                  convo.history.isEmpty)
            }
            if !rescued.isEmpty {
                print("🛟 [PerFile] Rescued \(rescued.count) in-memory conversation(s) written during launch (e.g. watch relay)")
                for convo in rescued { saveConversationFile(convo) }
            }
            self.conversations = rescued + result.regular

            // ari.private-convos.recover-and-create — PRIVATE-SIDE rescue, the
            // mirror of the regular rescue above. After FaceID unlock the user
            // can create a brand-new private conversation; its async per-file
            // save is debounced (~150ms) and may not have hit disk yet when a
            // late iCloud-resolved reload fires. Wholesale-replacing
            // privateConversations with the freshly-loaded set would CLOBBER
            // that just-created convo (it isn't in `result.private_` yet) and
            // kick the user back to the previous no-private state. Preserve any
            // in-memory private convo with real content that isn't in the loaded
            // set, and ensure it is flushed to per-file storage.
            let loadedPrivateIDs = Set(result.private_.map(\.id))
            let rescuedPrivate = self.privateConversations.filter { convo in
                !loadedPrivateIDs.contains(convo.id) &&
                !(convo.messages.count == 1 &&
                  convo.messages.first?.content == defaultMessage.content &&
                  convo.history.isEmpty)
            }
            if !rescuedPrivate.isEmpty {
                print("🛟 [PerFile] Rescued \(rescuedPrivate.count) in-memory PRIVATE conversation(s) written during reload (e.g. new private convo after FaceID)")
                for convo in rescuedPrivate {
                    saveConversationFile(convo)
                    dirtyConversationIDs.insert(convo.id)
                }
                privateConversationsNeedSave = true
            }
            self.privateConversations = rescuedPrivate + result.private_
            if !rescuedPrivate.isEmpty { save() }
            // ari.nav.conversation-jumping — PRESERVE the user's active selection.
            // This load can fire SECONDS after launch (iCloud URL resolution →
            // reloadFromiCloudIfNeeded re-runs the whole load). If the user has
            // already opened a conversation by then, we must NOT yank them to a
            // different one. Keep `current` whenever it still exists in the
            // freshly-loaded set — regular, private, OR a rescued in-memory
            // conversation (all three are now in self.conversations /
            // self.privateConversations). Only choose a `.first` fallback when
            // there is genuinely no current to keep (cold launch / current's id
            // truly vanished from disk). NEVER override a live selection with a
            // merged result or a placeholder from a background load.
            let currentStillExists: Bool = {
                guard let curr = current else { return false }
                return self.conversations.contains(where: { $0.id == curr.id })
                    || self.privateConversations.contains(where: { $0.id == curr.id })
            }()
            if currentStillExists {
                // current is still valid — leave the user exactly where they are.
                chatNavLog.notice("loadConversationsAsync: PRESERVED current \(self.current?.id.uuidString ?? "nil", privacy: .public)")
            } else if let first = result.regular.first {
                chatNavLog.notice("loadConversationsAsync: current nil/missing, falling back to first \(first.id, privacy: .public)")
                current = first
            }
            print("✅ Loaded \(result.regular.count) regular + \(result.private_.count) private conversations")
            // A conversation whose privacy flag disagrees with the array it
            // loaded into renders in the wrong section and resists deletion.
            reconcilePrivacyPlacement()
        } else if conversations.count <= 1 && conversations.first?.messages.count == 1 {
            // Still just the placeholder — that's our fresh install
            print("✅ Fresh install — starting with new conversation")
        }

        // Anything the index did not list, or that landed while it was read.
        if iCloudManager.shared.isInICloud(iCloudManager.shared.getDocumentsDirectory()
            .appendingPathComponent("conversations", isDirectory: true)) {
            await adoptArrivedConversations()
        }

        // Spotlight launch maintenance + resolve parked deep links
        didFinishLoadingConversations()
    }

    // MARK: - Conversations that arrive after the load

    /// Reads conversation files that are on this device and not in the list,
    /// and adds them. Adds only: a conversation already in the list is left as
    /// it is, `current` does not move, and nothing is written to the folder.
    /// Returns how many were added and how many are still in iCloud.
    @discardableResult
    func adoptArrivedConversations() async -> (added: Int, stillInCloud: Int) {
        if AriScreenshotMode.isActive || iCloudManager.shared.isStillResolving { return (0, 0) }
        let held = Set(conversations.map(\.id)).union(privateConversations.map(\.id))
        let deleted = deletedConversationIDs.union(deletedPrivateConversationIDs)
        let arrivals: ConversationStoreRepair.Arrivals = await withCheckedContinuation { continuation in
            fileIOQueue.async { [self] in
                let directory = iCloudManager.shared.getDocumentsDirectory()
                    .appendingPathComponent("conversations", isDirectory: true)
                ConversationStoreRepair.requestDownloads(in: directory)
                // Files no key here opens are tried again only when the file
                // or the key changes; each try costs a pass per past key.
                let key = PassphraseManager.shared.passphraseFingerprint()
                if key != unreadableArrivals.key { unreadableArrivals = (key, [:]) }
                func modified(_ name: String) -> Date {
                    let attributes = try? FileManager.default.attributesOfItem(
                        atPath: directory.appendingPathComponent(name).path)
                    return attributes?[.modificationDate] as? Date ?? .distantPast
                }
                let skipping = Set(unreadableArrivals.files.filter { modified($0.key) == $0.value }.map(\.key))
                let arrivals = ConversationStoreRepair.arrivedConversations(
                    in: directory, held: held, deleted: deleted, skipping: skipping,
                    listing: iCloudManager.shared.isInICloud(directory) ? ConversationCloudListing.shared.names : nil,
                    decrypt: { try EncryptionManager.shared.decrypt($0) })
                unreadableArrivals.files = Dictionary(
                    uniqueKeysWithValues: arrivals.unreadable.map { ($0, modified($0)) })
                continuation.resume(returning: arrivals)
            }
        }
        let added = addArrivedConversations(arrivals.found)
        if added > 0 { loadAwaitsICloud = false }
        if added > 0 || arrivals.stillInCloud > 0 {
            DispatchDiagnosticLog.log("conversations: \(added) arrived from iCloud, \(arrivals.stillInCloud) still there, \(arrivals.unreadable.count) unreadable here")
        }
        return (added, arrivals.stillInCloud)
    }

    /// Puts each new conversation where its last use places it, leaving the
    /// order of the ones already listed alone.
    private func addArrivedConversations(_ found: [Conversation]) -> Int {
        let held = Set(conversations.map(\.id)).union(privateConversations.map(\.id))
        let new = found.filter { !held.contains($0.id) && !isTombstoned($0.id) }
        guard !new.isEmpty else { return 0 }
        func inserting(_ arrivals: [Conversation], into list: [Conversation]) -> [Conversation] {
            var list = list
            for conversation in arrivals.sorted(by: { $0.lastAccessed > $1.lastAccessed }) {
                let place = list.firstIndex { $0.lastAccessed < conversation.lastAccessed } ?? list.endIndex
                list.insert(conversation, at: place)
            }
            return list
        }
        let regular = new.filter { !$0.isPrivate }
        let privates = new.filter(\.isPrivate)
        if !regular.isEmpty { conversations = inserting(regular, into: conversations) }
        if !privates.isEmpty { privateConversations = inserting(privates, into: privateConversations) }
        for conversation in new { ConversationSpotlightIndexer.shared.scheduleIndex(conversation) }
        return new.count
    }

    /// Looks for arrivals now and, while iCloud still owes files, a few more
    /// times. The watcher normally gets there first; this is the floor under
    /// it, for a return to the app and for an iCloud that says nothing.
    func lookForArrivedConversations(retryAfter delays: [TimeInterval] = [5, 20, 60]) {
        guard loadsInFlight == 0 else { return }   // the load looks when it ends
        Task { @MainActor in
            let result = await adoptArrivedConversations()
            guard result.stillInCloud > 0 || loadAwaitsICloud, let next = delays.first else { return }
            try? await Task.sleep(nanoseconds: UInt64(next * 1_000_000_000))
            lookForArrivedConversations(retryAfter: Array(delays.dropFirst()))
        }
    }

    /// iCloud answered, or its answer changed.
    func iCloudListingChanged() {
        guard loadsInFlight == 0 else { return }
        if loadAwaitsICloud, !ConversationStoreRepair.mayHoldUnseenStore(
            inICloud: true, listing: ConversationCloudListing.shared.names) {
            // The launch read stopped short in case iCloud had conversations.
            // It has none, so the old single file or a fresh start is right.
            loadAwaitsICloud = false
            Task { @MainActor in await loadConversationsAsync() }
            return
        }
        let held = Set(conversations.map(\.id)).union(privateConversations.map(\.id))
        let hasNews = (ConversationCloudListing.shared.names ?? []).contains { name in
            guard let id = ConversationStoreRepair.primaryID(name, ext: "json")
                    ?? ConversationStoreRepair.primaryID(name, ext: "encrypted") else { return false }
            return !held.contains(id) && !isTombstoned(id)
        }
        if hasNews { lookForArrivedConversations(retryAfter: []) }
    }

    private func startWatchingICloud() {
        guard cloudWatcher == nil, !AriScreenshotMode.isActive,
              iCloudManager.shared.getICloudContainerURL() != nil else { return }
        let watcher = ConversationCloudWatcher()
        watcher.onChange = { [weak self] in self?.iCloudListingChanged() }
        cloudWatcher = watcher
        watcher.start()
    }

    /// Load all conversations from per-file storage (background-safe, does NOT touch @Published)
    nonisolated private func loadAllFromPerFileStorageSync(cloudURL: URL) -> (regular: [Conversation], private_: [Conversation]) {
        let convosDir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
        let indexURL = convosDir.appendingPathComponent("index.json")

        // Read whatever index is currently on disk. A missing, truncated, or
        // otherwise unparseable index decodes to an empty list here — the
        // self-heal below covers all of those cases uniformly.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var index: [ConversationIndexEntry] = {
            guard FileManager.default.fileExists(atPath: indexURL.path),
                  let data = try? Data(contentsOf: indexURL),
                  let decoded = try? decoder.decode([ConversationIndexEntry].self, from: data)
            else { return [] }
            return decoded
        }()

        // Bring the index to its current form at the first load.
        if index.contains(where: \.showsPrivateText) {
            index = index.map(\.redacted)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if ConversationStoreRepair.mayWriteIndex(at: indexURL), let out = try? encoder.encode(index) {
                try? out.write(to: indexURL, options: .atomic)
            }
        }

        // SELF-HEAL (regular store only): if the conversations directory holds
        // MORE per-file regular conversations than index.json lists — or the
        // index is missing/empty while regular files exist — rebuild the index
        // from the files actually on disk and persist it. This recovers from a
        // truncated index.json that strands intact per-file conversations.
        // Encrypted (private) files are NEVER scanned/rebuilt here. Deleted
        // conversations stay deleted: a deleted conversation removes its file,
        // so a from-disk scan can never resurrect it.
        if let healed = Self.rebuildRegularIndexIfNeeded(conversationsDir: convosDir,
                                                          existingIndex: index) {
            index = healed
        }

        var regular: [Conversation] = []
        var private_: [Conversation] = []

        // iOS keeps iCloud files it has not downloaded as ".<name>.icloud"
        // placeholders, so fileExists is false for them (macOS materializes
        // them eagerly). Give the ones still in flight a budget to arrive in
        // rather than dropping every conversation that has not landed yet.
        //
        // That budget is spent on the whole set AT ONCE, before a single file
        // is read. It used to be spent per entry while walking the index in
        // order, and the index carries regular conversations first with
        // private ones appended at the end — so the regular files ahead of
        // them used up all 30 seconds, and every private entry was reached
        // with the deadline already past, got `timeout: 0`, failed
        // `fileExists`, and was dropped. A phone listed the one private
        // conversation it happened to have materialized already (the open
        // one) where the Mac listed thirteen. iCloud downloads in parallel,
        // so one shared window that everything races in starves nobody.
        ConversationStoreRepair.requestDownloads(in: convosDir)
        ConversationStoreRepair.waitForDownloads(
            index.map { conversationFileURLSync(id: $0.id, isPrivate: $0.isPrivate) },
            timeout: 8)

        for entry in index {
            let fileURL = conversationFileURLSync(id: entry.id, isPrivate: entry.isPrivate)
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let fileData = try? Data(contentsOf: fileURL) else {
                print("⚠️ [PerFile] Conversation \(entry.id) in index but file missing/corrupt")
                continue
            }

            let fileDecoder = JSONDecoder()
            fileDecoder.dateDecodingStrategy = .iso8601

            do {
                let convo: Conversation
                if entry.isPrivate {
                    let (decrypted, usedLegacyKey) = try EncryptionManager.shared.decryptReportingLegacy(fileData)
                    convo = try fileDecoder.decode(Conversation.self, from: decrypted)
                    // UPGRADE-ON-READ: this file was written under an older
                    // passphrase, so opening it cost a full AES-GCM pass per
                    // historical key. Rewrite it with the current key now and
                    // every later launch takes the first-try fast path. Purely
                    // an optimization — a failed rewrite leaves the original
                    // intact and the conversation still loaded above.
                    if usedLegacyKey {
                        if let reEncrypted = try? EncryptionManager.shared.encrypt(decrypted) {
                            try? reEncrypted.write(to: fileURL, options: .atomic)
                        }
                    }
                } else {
                    convo = try fileDecoder.decode(Conversation.self, from: fileData)
                }
                if entry.isPrivate {
                    private_.append(convo)
                } else {
                    regular.append(convo)
                }
            } catch {
                print("⚠️ [PerFile] Failed to decode conversation \(entry.id): \(error)")
            }
        }

        // PRIVATE RECOVERY (ari.private-convos.recover-and-create): if the
        // per-file store loaded ZERO private conversations but a monolithic
        // private store (active `private_conversations.encrypted`, or its
        // `.migrated`/`.zip` backup) still holds them, import those convos into
        // per-file storage now. This recovers private conversations that were
        // stranded when an earlier per-file migration renamed the monolith to
        // `.migrated` WITHOUT actually writing the private convos into per-file
        // storage (the index ended up with 0 private entries). DATA-SAFE: the
        // `.migrated`/`.zip` backups are NEVER deleted; we only read them and
        // write fresh per-file `<UUID>.encrypted` files + private index entries.
        // Private conversations the index no longer lists. See
        // ConversationStoreRepair: one device's partial list rewrote the index
        // for everyone, and nothing here ever looked past it.
        // Keys for private files nothing opens, from wherever an older
        // version left them — before the files are read below.
        ConversationStoreRepair.recoverKeys(
            for: convosDir, decrypt: { try EncryptionManager.shared.decrypt($0) })
        let unindexed = ConversationStoreRepair.unindexedPrivateConversations(
            in: convosDir, index: index,
            decrypt: { try EncryptionManager.shared.decrypt($0) })
        if !unindexed.isEmpty {
            private_.append(contentsOf: unindexed)
            index += unindexed.map { ConversationIndexEntry(from: $0) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if ConversationStoreRepair.mayWriteIndex(at: indexURL),
               let out = try? encoder.encode(index) {
                try? out.write(to: indexURL, options: .atomic)
            }
        }

        // iCloud's conflict copies, folded back in so the messages only the
        // losing copy had are not simply gone.
        let merged = ConversationStoreRepair.mergeConflictCopies(
            in: convosDir, into: regular + private_,
            archive: cloudURL.appendingPathComponent("ConflictArchive", isDirectory: true),
            decrypt: { try EncryptionManager.shared.decrypt($0) },
            encrypt: { try EncryptionManager.shared.encrypt($0) })
        for conversation in merged {
            if let i = regular.firstIndex(where: { $0.id == conversation.id }) {
                regular[i] = conversation
            } else if let i = private_.firstIndex(where: { $0.id == conversation.id }) {
                private_[i] = conversation
            }
        }

        if private_.isEmpty {
            if let recovered = Self.recoverStrandedPrivateConversations(cloudURL: cloudURL,
                                                                        convosDir: convosDir,
                                                                        currentIndex: index) {
                private_ = recovered
            }
        }

        return (regular.sorted { $0.lastAccessed > $1.lastAccessed },
                private_.sorted { $0.lastAccessed > $1.lastAccessed })
    }

    /// Recover private conversations stranded in a monolithic encrypted store.
    ///
    /// Called from `loadAllFromPerFileStorageSync` ONLY when the per-file index
    /// produced zero private conversations. Looks for a monolithic private store
    /// in priority order:
    ///   1. `private_conversations.encrypted`        (active monolith, if present)
    ///   2. `private_conversations.encrypted.migrated` (renamed by an earlier migration)
    ///   3. `private_conversations.encrypted.zip`      (older zipped backup)
    /// Decrypts + decodes the conversations, writes each as a per-file
    /// `<UUID>.encrypted` conversation, and persists the index with the recovered
    /// private entries appended. Returns the recovered conversations, or nil if
    /// nothing was found/decodable.
    ///
    /// DATA-SAFE: the source backups (`.migrated`, `.zip`) are NEVER deleted or
    /// renamed here — they remain on disk as the durable recovery source.
    nonisolated static func recoverStrandedPrivateConversations(
        cloudURL: URL,
        convosDir: URL,
        currentIndex: [ConversationIndexEntry]
    ) -> [Conversation]? {
        let fm = FileManager.default

        // Resolve the bytes of the best available monolithic private store.
        func decryptedConversations() -> [Conversation]? {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            // Helper: decrypt an encrypted blob, decode current then V2 format.
            func decode(encrypted: Data) -> [Conversation]? {
                guard let decrypted = try? EncryptionManager.shared.decrypt(encrypted) else { return nil }
                if let convos = try? JSONDecoder().decode([Conversation].self, from: decrypted) {
                    return convos
                }
                // Legacy V2 (pre-lastAccessed) fallback.
                if let old = try? JSONDecoder().decode([ConversationV2].self, from: decrypted) {
                    return old.map { o in
                        Conversation(
                            id: o.id, title: o.title, messages: o.messages, history: o.history,
                            lastUsedProvider: o.lastUsedProvider, lastUsedModel: o.lastUsedModel,
                            isPrivate: o.isPrivate, lastModified: o.lastModified, lastAccessed: o.lastModified
                        )
                    }
                }
                return nil
            }

            // 1 + 2: active monolith, then .migrated (both are raw encrypted blobs).
            for name in ["private_conversations.encrypted", "private_conversations.encrypted.migrated"] {
                let url = cloudURL.appendingPathComponent(name)
                if fm.fileExists(atPath: url.path),
                   let data = try? Data(contentsOf: url),
                   let convos = decode(encrypted: data), !convos.isEmpty {
                    convoIndexLog.notice("Private recovery: decoded \(convos.count, privacy: .public) convos from \(name, privacy: .public)")
                    return convos
                }
            }

            // 3: zipped backup — unzip the single entry, then decrypt it.
            let zipURL = cloudURL.appendingPathComponent("private_conversations.encrypted.zip")
            if fm.fileExists(atPath: zipURL.path),
               let encrypted = unzipSingleEntry(at: zipURL),
               let convos = decode(encrypted: encrypted), !convos.isEmpty {
                convoIndexLog.notice("Private recovery: decoded \(convos.count, privacy: .public) convos from .zip backup")
                return convos
            }

            return nil
        }

        guard let recovered = decryptedConversations(), !recovered.isEmpty else { return nil }

        // Drop placeholder/empty convos; force isPrivate (defensive).
        let nonEmpty: [Conversation] = recovered.compactMap { convo in
            let isPlaceholder = convo.messages.count == 1
                && convo.messages.first?.content == defaultMessage.content
                && convo.history.isEmpty
            if isPlaceholder { return nil }
            var c = convo
            c.isPrivate = true
            return c
        }
        guard !nonEmpty.isEmpty else { return nil }

        // Write each recovered private convo as a per-file encrypted conversation.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var written: [Conversation] = []
        for convo in nonEmpty {
            let url = convosDir.appendingPathComponent("\(convo.id.uuidString).encrypted")
            // Don't clobber a per-file private convo that already exists on disk
            // (idempotent re-runs); just count it as present.
            if fm.fileExists(atPath: url.path) {
                written.append(convo)
                continue
            }
            // Nor one that is in iCloud and not here yet: this backup is
            // older, and writing it would put it over every device's copy.
            guard ConversationStoreRepair.mayCreate(
                url, inICloud: iCloudManager.shared.isInICloud(url),
                listing: ConversationCloudListing.shared.names) else { continue }
            guard let json = try? encoder.encode(convo),
                  let encrypted = try? EncryptionManager.shared.encrypt(json) else {
                convoIndexLog.warning("Private recovery: failed to encrypt convo \(convo.id.uuidString, privacy: .public)")
                continue
            }
            do {
                try encrypted.write(to: url, options: [.atomic, .completeFileProtection])
                written.append(convo)
            } catch {
                convoIndexLog.warning("Private recovery: failed to write convo \(convo.id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        guard !written.isEmpty else { return nil }

        // Persist the index: keep all existing entries, append the recovered
        // private entries (de-duped by id).
        let existingIDs = Set(currentIndex.map(\.id))
        let newPrivateEntries = written
            .filter { !existingIDs.contains($0.id) }
            .map { ConversationIndexEntry(from: $0) }
        let newIndex = currentIndex + newPrivateEntries
        let indexURL = convosDir.appendingPathComponent("index.json")
        if ConversationStoreRepair.mayWriteIndex(at: indexURL),
           let out = try? encoder.encode(newIndex) {
            try? out.write(to: indexURL, options: .atomic)
        }

        convoIndexLog.notice("Private recovery: imported \(written.count, privacy: .public) stranded private conversation(s) into per-file storage.")
        return written
    }

    /// Minimal single-entry unzip (no external deps) using libcompression via
    /// Foundation's `NSData`? — we instead shell out to the system unzip into a
    /// temp dir, since the only `.zip` we read is a one-off recovery backup.
    nonisolated private static func unzipSingleEntry(at zipURL: URL) -> Data? {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("ari-priv-unzip-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }
        #if os(iOS) || os(watchOS)
        // Process/unzip is unavailable in the app sandbox on device; on those
        // platforms the `.migrated` blob (priority 2) is the live source, and
        // the `.zip` path is exercised only by the hermetic macOS unit tests.
        return nil
        #else
        // Stream the entry to a pipe instead of extracting to disk: the zip sits in the iCloud
        // container (a peer controls it), so a zip bomb must hit a byte cap rather than fill
        // the disk, and a symlink entry is just a short string, never followed.
        let maxBytes = 512 * 1024 * 1024
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-p", "-q", zipURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        var out = Data()
        var overflow = false
        while true {
            guard let chunk = try? pipe.fileHandleForReading.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            out.append(chunk)
            if out.count > maxBytes { overflow = true; proc.terminate(); break }
        }
        proc.waitUntilExit()
        guard !overflow, proc.terminationStatus == 0, !out.isEmpty else { return nil }
        return out
        #endif
    }

    /// Self-healing index rebuild for the REGULAR per-file store.
    ///
    /// Scans `conversationsDir` for `<UUID>.json` conversation files (the
    /// regular store only — `.encrypted` private files are never touched) and
    /// compares the count against the regular entries already in
    /// `existingIndex`. If the directory holds MORE regular conversation files
    /// than the index lists (the truncated-index case), or the index lists none
    /// while regular files exist (the missing/empty-index case), the index is
    /// rebuilt from the files actually on disk and persisted, and the new full
    /// index (rebuilt regular entries + the existing private entries, untouched)
    /// is returned.
    ///
    /// Returns `nil` when no heal is needed (the on-disk file count matches or
    /// is fewer than the indexed regular entries — e.g. after a normal load or
    /// a user deletion, where the deleted conversation's file is already gone).
    /// Because every rebuilt entry is derived from a file that exists on disk,
    /// a user-deleted conversation (whose file was removed) can never reappear.
    nonisolated static func rebuildRegularIndexIfNeeded(
        conversationsDir: URL,
        existingIndex: [ConversationIndexEntry]
    ) -> [ConversationIndexEntry]? {
        let fm = FileManager.default

        // Enumerate the regular per-file conversations actually on disk:
        // exactly "<UUID>.json" (NOT ".encrypted", NOT "index.json").
        guard let names = try? fm.contentsOfDirectory(atPath: conversationsDir.path) else {
            return nil
        }
        let regularFileIDs: [UUID] = names.compactMap { name in
            guard name.hasSuffix(".json"), name != "index.json" else { return nil }
            let base = String(name.dropLast(".json".count))
            return UUID(uuidString: base)
        }

        let indexedRegularIDs = Set(existingIndex.filter { !$0.isPrivate }.map(\.id))

        // Heal only when the directory has strictly more regular conversation
        // files than the index accounts for. (Equal or fewer → index is fine,
        // or a deletion already pruned the index; nothing to recover.)
        guard regularFileIDs.count > indexedRegularIDs.count else { return nil }

        let fileDecoder = JSONDecoder()
        fileDecoder.dateDecodingStrategy = .iso8601

        var rebuiltRegular: [ConversationIndexEntry] = []
        for id in regularFileIDs {
            let fileURL = conversationsDir.appendingPathComponent("\(id.uuidString).json")
            guard let data = try? Data(contentsOf: fileURL),
                  let convo = try? fileDecoder.decode(Conversation.self, from: data) else {
                convoIndexLog.warning("Skipping unreadable regular conversation file during index rebuild: \(id.uuidString, privacy: .public)")
                continue
            }
            // Defensive: a private conversation should never be stored as a
            // plaintext .json, but if one somehow decodes, do not index it here.
            if convo.isPrivate { continue }
            rebuiltRegular.append(ConversationIndexEntry(from: convo))
        }

        // Nothing actually recovered (all candidate files were unreadable) — bail.
        guard rebuiltRegular.count > indexedRegularIDs.count else { return nil }

        // Preserve the existing private (encrypted) index entries verbatim.
        let privateEntries = existingIndex.filter { $0.isPrivate }
        let newIndex = rebuiltRegular + privateEntries

        let recovered = rebuiltRegular.count - indexedRegularIDs.count
        convoIndexLog.notice("Self-healed conversation index: rebuilt \(rebuiltRegular.count, privacy: .public) regular entries from disk (\(recovered, privacy: .public) recovered; index had \(indexedRegularIDs.count, privacy: .public)).")

        // Persist the rebuilt index.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let indexURL = conversationsDir.appendingPathComponent("index.json")
        if ConversationStoreRepair.mayWriteIndex(at: indexURL),
           let out = try? encoder.encode(newIndex) {
            try? out.write(to: indexURL, options: .atomic)
        }

        return newIndex
    }

    /// Reloads conversations from iCloud after URL resolution (fixes race condition)
    private func reloadFromiCloudIfNeeded() {
        if AriScreenshotMode.isActive { return }   // never pull real iCloud data in screenshot mode
        print("☁️ iCloud URL resolved - checking if reload needed...")

        // Re-run full async load which will now pick up the iCloud directory
        Task { @MainActor in
            await loadConversationsAsync()
        }
    }

    /// Resilient conversation loader that decodes conversations one-by-one
    /// Skips corrupted conversations instead of failing the entire load
    func loadConversationsResilient(from url: URL) -> [Conversation]? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }

        // First try to decode the entire array (fast path)
        if let conversations = try? JSONDecoder().decode([Conversation].self, from: data) {
            return conversations
        }

        print("⚠️ Batch decode failed, trying individual conversation decoding...")

        // If batch decode fails, try to decode as JSONArray and decode each conversation individually
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let jsonArray = jsonObject as? [[String: Any]] else {
            print("❌ Could not parse JSON as array")
            return nil
        }

        var validConversations: [Conversation] = []
        let decoder = JSONDecoder()

        for (index, conversationDict) in jsonArray.enumerated() {
            do {
                let conversationData = try JSONSerialization.data(withJSONObject: conversationDict)
                let conversation = try decoder.decode(Conversation.self, from: conversationData)
                validConversations.append(conversation)
            } catch {
                print("⚠️ Skipping corrupted conversation at index \(index): \(error.localizedDescription)")
                // Extract title if possible for logging
                if let title = conversationDict["title"] as? String {
                    print("   Corrupted conversation title: \"\(title)\"")
                }
            }
        }

        print("✅ Recovered \(validConversations.count) of \(jsonArray.count) conversations")
        return validConversations.isEmpty ? nil : validConversations
    }

    /// Loads conversations with automatic migration from old formats
    func loadConversationsWithMigration() -> [Conversation] {
        let cloudURL = Storage.getCloudURL()
        let conversationsURL = cloudURL.appendingPathComponent("conversations.json")

        print("🔍 MIGRATION: Starting migration check...")
        print("🔍 MIGRATION: iCloud directory: \(cloudURL.path)")

        // Check if conversations.json already exists and has data
        if FileManager.default.fileExists(atPath: conversationsURL.path) {
            print("🔍 MIGRATION: conversations.json exists at: \(conversationsURL.path)")

            // Try to load existing conversations with resilient decoding
            if let conversations = loadConversationsResilient(from: conversationsURL) {
                print("🔍 MIGRATION: Successfully decoded conversations.json with \(conversations.count) conversations")
                if !conversations.isEmpty {
                    print("✅ Loaded \(conversations.count) conversations from conversations.json")
                    // Sort by lastAccessed (most recent first)
                    return conversations.sorted { $0.lastAccessed > $1.lastAccessed }
                } else {
                    print("⚠️ conversations.json exists but is empty - will attempt migration")
                }
            } else {
                print("⚠️ conversations.json exists but failed to decode with current format")

                if let data = try? Data(contentsOf: conversationsURL) {
                    // Try V5 format (before lastViewedMediaIndex was added)
                    if let v5Conversations = try? JSONDecoder().decode([ConversationV5].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V5 format - found \(v5Conversations.count) conversations")
                        let migratedConversations = v5Conversations.map { v5 -> Conversation in
                            return Conversation(
                                id: v5.id,
                                title: v5.title,
                                messages: v5.messages,
                                history: v5.history,
                                selectedProvider: v5.selectedProvider,
                                selectedModel: v5.selectedModel,
                                lastUsedProvider: v5.lastUsedProvider,
                                lastUsedModel: v5.lastUsedModel,
                                isPrivate: v5.isPrivate,
                                lastModified: v5.lastModified,
                                lastAccessed: v5.lastAccessed,
                                hasUnreadMessages: v5.hasUnreadMessages,
                                draftPrompt: v5.draftPrompt,
                                lastViewedMediaIndex: nil  // New field defaults to nil
                            )
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V4 format (before per-conversation model settings)
                    if let v4Conversations = try? JSONDecoder().decode([ConversationV4].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V4 format - found \(v4Conversations.count) conversations")
                        let migratedConversations = v4Conversations.map { v4 -> Conversation in
                            return Conversation(
                                id: v4.id,
                                title: v4.title,
                                messages: v4.messages,
                                history: v4.history,
                                selectedProvider: v4.lastUsedProvider ?? .openai,
                                selectedModel: v4.lastUsedModel ?? "gpt-5.5",
                                lastUsedProvider: v4.lastUsedProvider,
                                lastUsedModel: v4.lastUsedModel,
                                isPrivate: v4.isPrivate,
                                lastModified: v4.lastModified,
                                lastAccessed: v4.lastAccessed,
                                hasUnreadMessages: v4.hasUnreadMessages
                            )
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V3 format (before hasUnreadMessages field)
                    if let v3Conversations = try? JSONDecoder().decode([ConversationV3].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V3 format - found \(v3Conversations.count) conversations")
                        let migratedConversations = v3Conversations.map { v3 -> Conversation in
                            return Conversation(
                                id: v3.id,
                                title: v3.title,
                                messages: v3.messages,
                                history: v3.history,
                                selectedProvider: v3.lastUsedProvider ?? .openai,
                                selectedModel: v3.lastUsedModel ?? "gpt-5.5",
                                lastUsedProvider: v3.lastUsedProvider,
                                lastUsedModel: v3.lastUsedModel,
                                isPrivate: v3.isPrivate,
                                lastModified: v3.lastModified,
                                lastAccessed: v3.lastAccessed,
                                hasUnreadMessages: false
                            )
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V1 format (before isPrivate field was added)
                    if let v1Conversations = try? JSONDecoder().decode([ConversationV1].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V1 format - found \(v1Conversations.count) conversations")
                        let migratedConversations = v1Conversations.map { v1 -> Conversation in
                            return Conversation(
                                id: v1.id,
                                title: v1.title,
                                messages: v1.messages,
                                history: v1.history,
                                selectedProvider: v1.lastUsedProvider ?? .openai,
                                selectedModel: v1.lastUsedModel ?? "gpt-5.5",
                                lastUsedProvider: v1.lastUsedProvider,
                                lastUsedModel: v1.lastUsedModel,
                                isPrivate: false
                            )
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    print("❌ MIGRATION: Failed to decode with any known format - will attempt backup/versioned file migration")
                }
            }
        } else {
            print("🔍 MIGRATION: conversations.json does not exist")
        }

        // No valid conversations.json found or it's empty - attempt migration from backup or versioned files
        print("⚠️ No conversations.json found or empty - attempting migration...")

        // List ALL files in iCloud directory for debugging
        do {
            let allFiles = try FileManager.default.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
            print("🔍 MIGRATION: Found \(allFiles.count) total files in iCloud directory:")
            for fileURL in allFiles {
                print("   - \(fileURL.lastPathComponent)")
            }
        } catch {
            print("❌ MIGRATION: Error listing iCloud directory: \(error)")
        }

        var allConversations: [Conversation] = []

        // Try to load from backup if it exists
        let backupURL = cloudURL.appendingPathComponent("conversations.json.backup")
        print("🔍 MIGRATION: Checking for backup at: \(backupURL.path)")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            print("🔍 MIGRATION: Backup file exists, attempting to load...")
            if let data = try? Data(contentsOf: backupURL) {
                print("🔍 MIGRATION: Read \(data.count) bytes from backup")
                if let backupConversations = try? JSONDecoder().decode([Conversation].self, from: data) {
                    print("📦 Found backup with \(backupConversations.count) conversations")
                    allConversations.append(contentsOf: backupConversations)
                } else {
                    print("❌ MIGRATION: Failed to decode backup file")
                }
            } else {
                print("❌ MIGRATION: Failed to read backup file data")
            }
        } else {
            print("🔍 MIGRATION: No backup file found")
        }

        // Try to load from versioned files (conversations 2.json, conversations 3.json, etc.)
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [])

            let versionedFiles = contents.filter { url in
                let name = url.lastPathComponent
                let isVersioned = (name.hasPrefix("conversations ") || name.hasPrefix("conversations-")) && name.hasSuffix(".json")
                if isVersioned {
                    print("🔍 MIGRATION: Found versioned file: \(name)")
                }
                return isVersioned
            }

            print("📁 Found \(versionedFiles.count) versioned conversation files")

            for fileURL in versionedFiles {
                print("🔍 MIGRATION: Attempting to load: \(fileURL.lastPathComponent)")
                if let data = try? Data(contentsOf: fileURL) {
                    print("🔍 MIGRATION: Read \(data.count) bytes from \(fileURL.lastPathComponent)")
                    if let convos = try? JSONDecoder().decode([Conversation].self, from: data) {
                        print("📄 Loaded \(convos.count) conversations from \(fileURL.lastPathComponent)")
                        allConversations.append(contentsOf: convos)
                    } else {
                        print("❌ MIGRATION: Failed to decode \(fileURL.lastPathComponent)")
                    }
                } else {
                    print("❌ MIGRATION: Failed to read data from \(fileURL.lastPathComponent)")
                }
            }
        } catch {
            print("❌ Error scanning for versioned files: \(error)")
        }

        print("🔍 MIGRATION: Total conversations collected: \(allConversations.count)")

        // Deduplicate conversations by ID, keeping the one with most content
        var uniqueConversations: [UUID: Conversation] = [:]
        for convo in allConversations {
            if let existing = uniqueConversations[convo.id] {
                // Always prefer the version with more content (messages, text, images)
                if hasMoreContent(convo, existing) {
                    print("🔍 MIGRATION: Replacing conversation \(convo.id) (had \(existing.messages.count) messages, now has \(convo.messages.count) messages)")
                    uniqueConversations[convo.id] = convo
                } else {
                    print("🔍 MIGRATION: Keeping existing conversation \(convo.id) with \(existing.messages.count) messages (incoming had \(convo.messages.count))")
                }
            } else {
                uniqueConversations[convo.id] = convo
            }
        }

        let migratedConversations = Array(uniqueConversations.values)
        print("🔍 MIGRATION: After deduplication: \(migratedConversations.count) unique conversations")

        if !migratedConversations.isEmpty {
            print("✅ Migration successful! Recovered \(migratedConversations.count) unique conversations")
            // Save migrated conversations to conversations.json
            Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
            print("💾 MIGRATION: Saved migrated conversations to conversations.json")
        } else {
            print("⚠️ No conversations found to migrate")
        }

        // Sort conversations by lastAccessed (most recent first)
        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
    }
    
    nonisolated deinit {
        // Note: Can't call @MainActor save() from deinit
        // Saving is handled during normal app lifecycle (update, select, etc.)

        // Clean up iCloud observer
        if let observer = iCloudResolvedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Compares two conversations and returns true if `convo1` has more content than `convo2`
    /// This is used during merge to always prefer the version with more data (append-only safety)
    func hasMoreContent(_ convo1: Conversation, _ convo2: Conversation) -> Bool {
        // First, compare message count - more messages always wins
        if convo1.messages.count != convo2.messages.count {
            return convo1.messages.count > convo2.messages.count
        }

        // If same message count, compare total content length
        let convo1ContentLength = convo1.messages.reduce(0) { $0 + $1.content.count }
        let convo2ContentLength = convo2.messages.reduce(0) { $0 + $1.content.count }

        if convo1ContentLength != convo2ContentLength {
            return convo1ContentLength > convo2ContentLength
        }

        // If same content length, compare number of images (local files + remote URLs)
        let convo1ImageCount = convo1.messages.reduce(0) { count, msg in
            count + (msg.imageFilename != nil ? 1 : 0) + (msg.remoteImageURL != nil ? 1 : 0) + (msg.userImageFilenames?.count ?? 0) + (msg.videoFilename != nil ? 1 : 0)
        }
        let convo2ImageCount = convo2.messages.reduce(0) { count, msg in
            count + (msg.imageFilename != nil ? 1 : 0) + (msg.remoteImageURL != nil ? 1 : 0) + (msg.userImageFilenames?.count ?? 0) + (msg.videoFilename != nil ? 1 : 0)
        }

        if convo1ImageCount != convo2ImageCount {
            return convo1ImageCount > convo2ImageCount
        }

        // If everything is equal, DON'T replace — keep the existing version (convo2)
        // This prevents stale iCloud versioned files from overwriting the main file's data
        return false
    }

    // MARK: - Per-File Conversation Storage

    /// Directory URL for per-conversation files
    private func conversationsDirectoryURL() -> URL {
        Storage.getCloudURL().appendingPathComponent("conversations", isDirectory: true)
    }

    /// File URL for a single conversation
    private func conversationFileURL(id: UUID, isPrivate: Bool) -> URL {
        let dir = conversationsDirectoryURL()
        return dir.appendingPathComponent("\(id.uuidString).\(isPrivate ? "encrypted" : "json")")
    }

    /// Index file URL
    private func indexFileURL() -> URL {
        conversationsDirectoryURL().appendingPathComponent("index.json")
    }

    /// Ensure conversations directory exists
    private func ensureConversationsDirectory() {
        let dir = conversationsDirectoryURL()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Save a single conversation to its own file
    private func saveConversationFile(_ conversation: Conversation) {
        let url = conversationFileURL(id: conversation.id, isPrivate: conversation.isPrivate)
        ensureConversationsDirectory()

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(conversation)

            if conversation.isPrivate {
                // Encrypt before writing
                let encrypted = try EncryptionManager.shared.encrypt(data)
                try encrypted.write(to: url, options: [.atomic, .completeFileProtection])
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            print("❌ [PerFile] Failed to save conversation \(conversation.id): \(error)")
        }
    }

    /// Load a single conversation from its file
    private func loadConversationFile(id: UUID, isPrivate: Bool) -> Conversation? {
        let url = conversationFileURL(id: id, isPrivate: isPrivate)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            if isPrivate {
                let decrypted = try EncryptionManager.shared.decrypt(data)
                return try decoder.decode(Conversation.self, from: decrypted)
            } else {
                return try decoder.decode(Conversation.self, from: data)
            }
        } catch {
            print("⚠️ [PerFile] Failed to load conversation \(id): \(error)")
            return nil
        }
    }

    /// Delete a conversation's file
    private func deleteConversationFile(id: UUID, isPrivate: Bool) {
        let url = conversationFileURL(id: id, isPrivate: isPrivate)
        let existed = FileManager.default.fileExists(atPath: url.path)
        convoStoreLog.notice(
            "DELETE-FILE \(id.uuidString.prefix(8), privacy: .public) private=\(isPrivate, privacy: .public) existed=\(existed, privacy: .public) reason=explicit-remove"
        )
        try? FileManager.default.removeItem(at: url)
    }

    /// Lightweight index entry for sidebar listing
    struct ConversationIndexEntry: Codable {
        var id: UUID
        var title: String
        var lastAccessed: Date
        var lastModified: Date
        var isPrivate: Bool
        var messageCount: Int
        var hasUnreadMessages: Bool
        var selectedProvider: ModelProvider
        var selectedModel: String
        var draftPrompt: String?
        var codeSessionIsActive: Bool
        /// Optional so an index written before pinning existed still decodes.
        var isPinned: Bool?
        var isArchived: Bool?
        /// When they were set, so a device can tell whether the index knows
        /// of a choice newer than its own copy.
        var organizationModified: Date?

        /// The pin/archive choice this entry records, if one was ever made.
        ///
        /// Builds 747 to 753 wrote the choice without its time. For a pinned or
        /// archived entry like that, `lastModified` stands in: setting the
        /// choice bumps it, so it is the nearest thing the entry records.
        var organization: Conversation.Organization? {
            let set = (isPinned ?? false) || (isArchived ?? false)
            guard let modified = organizationModified ?? (set ? lastModified : nil) else { return nil }
            return Conversation.Organization(
                isPinned: isPinned ?? false, isArchived: isArchived ?? false, modified: modified)
        }

        /// What a private conversation is called here. This file is plain JSON in the person's iCloud, so
        /// nothing they wrote may be in it; the real title and draft are in the encrypted file, which is
        /// where every load reads them.
        static let privateTitle = "Private conversation"

        /// True for an entry that still has to be brought to the current form.
        var showsPrivateText: Bool { isPrivate && (title != Self.privateTitle || draftPrompt != nil) }

        /// This entry with nothing private in it. Every index that is read or written goes through here.
        var redacted: ConversationIndexEntry {
            guard showsPrivateText else { return self }
            var entry = self
            entry.title = Self.privateTitle
            entry.draftPrompt = nil
            return entry
        }

        init(from conversation: Conversation) {
            self.id = conversation.id
            self.title = conversation.isPrivate ? Self.privateTitle : conversation.title
            self.lastAccessed = conversation.lastAccessed
            self.lastModified = conversation.lastModified
            self.isPrivate = conversation.isPrivate
            self.messageCount = conversation.messages.count
            self.hasUnreadMessages = conversation.hasUnreadMessages
            self.selectedProvider = conversation.selectedProvider
            self.selectedModel = conversation.selectedModel
            self.draftPrompt = conversation.isPrivate ? nil : conversation.draftPrompt
            self.codeSessionIsActive = conversation.codeSessionIsActive
            self.isPinned = conversation.isPinned
            self.isArchived = conversation.isArchived
            self.organizationModified = conversation.organizationModified
        }
    }

    /// Save the conversation index
    private func saveIndex(from conversations: [Conversation]) {
        let url = indexFileURL()
        let entries = ConversationStoreRepair.preservingIndex(
            conversations.map { ConversationIndexEntry(from: $0) },
            existing: ConversationStoreRepair.readIndex(at: url),
            directory: url.deletingLastPathComponent(),
            held: Set(self.conversations.map(\.id)).union(privateConversations.map(\.id)),
            deleted: deletedConversationIDs.union(deletedPrivateConversationIDs))
        guard ConversationStoreRepair.mayWriteIndex(at: url, isEmpty: entries.isEmpty) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Load the conversation index
    private func loadIndex() -> [ConversationIndexEntry]? {
        let url = indexFileURL()
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([ConversationIndexEntry].self, from: data)
    }

    /// Load all conversations from per-file storage
    private func loadAllFromPerFileStorage() -> (regular: [Conversation], private_: [Conversation]) {
        guard let index = loadIndex() else { return ([], []) }

        var regular: [Conversation] = []
        var private_: [Conversation] = []

        for entry in index {
            if let convo = loadConversationFile(id: entry.id, isPrivate: entry.isPrivate) {
                if entry.isPrivate {
                    private_.append(convo)
                } else {
                    regular.append(convo)
                }
            } else {
                print("⚠️ [PerFile] Conversation \(entry.id) in index but file missing/corrupt")
            }
        }

        return (regular.sorted { $0.lastAccessed > $1.lastAccessed },
                private_.sorted { $0.lastAccessed > $1.lastAccessed })
    }

    /// Migrate from legacy single-file storage to per-file storage
    private func migrateToPerFileStorageIfNeeded() {
        let indexURL = indexFileURL()

        // Already migrated?
        if FileManager.default.fileExists(atPath: indexURL.path) {
            print("✅ [PerFile] Already using per-file storage")
            usingPerFileStorage = true
            return
        }

        let cloudURL = Storage.getCloudURL()
        let legacyURL = cloudURL.appendingPathComponent("conversations.json")
        let legacyPrivateURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        let hasLegacy = FileManager.default.fileExists(atPath: legacyURL.path)
        let hasLegacyPrivate = FileManager.default.fileExists(atPath: legacyPrivateURL.path)

        guard hasLegacy || hasLegacyPrivate else {
            // Fresh install — just create directory and empty index
            ensureConversationsDirectory()
            saveIndex(from: [])
            usingPerFileStorage = true
            print("✅ [PerFile] Fresh install — initialized per-file storage")
            return
        }

        print("🔄 [PerFile] Migrating from legacy single-file to per-file storage...")
        ensureConversationsDirectory()

        var allConversations: [Conversation] = []

        // Migrate regular conversations
        if hasLegacy {
            if let data = try? Data(contentsOf: legacyURL),
               let convos = try? JSONDecoder().decode([Conversation].self, from: data) {
                print("🔄 [PerFile] Migrating \(convos.count) regular conversations")
                for convo in convos {
                    saveConversationFile(convo)
                    allConversations.append(convo)
                }
            }
        }

        // Migrate private conversations
        if hasLegacyPrivate {
            do {
                let encryptedData = try Data(contentsOf: legacyPrivateURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)
                if let convos = try? JSONDecoder().decode([Conversation].self, from: decryptedData) {
                    print("🔄 [PerFile] Migrating \(convos.count) private conversations")
                    for convo in convos {
                        saveConversationFile(convo)
                        allConversations.append(convo)
                    }
                }
            } catch {
                print("⚠️ [PerFile] Failed to decrypt legacy private conversations: \(error)")
            }
        }

        // Write index
        saveIndex(from: allConversations)

        // Rename legacy files as backup (don't delete yet)
        if hasLegacy {
            let backupURL = cloudURL.appendingPathComponent("conversations.json.migrated")
            try? FileManager.default.moveItem(at: legacyURL, to: backupURL)
            print("📦 [PerFile] Renamed conversations.json → conversations.json.migrated")
        }
        if hasLegacyPrivate {
            let backupURL = cloudURL.appendingPathComponent("private_conversations.encrypted.migrated")
            try? FileManager.default.moveItem(at: legacyPrivateURL, to: backupURL)
            print("📦 [PerFile] Renamed private_conversations.encrypted → .migrated")
        }

        // Also rename backup file
        let backupURL = cloudURL.appendingPathComponent("conversations.json.backup")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            try? FileManager.default.removeItem(at: backupURL)
        }

        usingPerFileStorage = true
        print("✅ [PerFile] Migration complete — \(allConversations.count) conversations migrated to per-file storage")
    }

    /// Mark a conversation as needing to be saved
    func markDirty(_ conversationID: UUID) {
        dirtyConversationIDs.insert(conversationID)
    }

    /// Whether this device has deleted a conversation.
    ///
    /// The cloud merge paths already consult these sets so a stale copy on disk
    /// can't put a deleted conversation back; `ConversationPayloadSync` needs
    /// the same answer for a snapshot arriving over the LAN, which can land
    /// milliseconds after a delete and well before the peer has heard about it.
    func isTombstoned(_ conversationID: UUID) -> Bool {
        deletedConversationIDs.contains(conversationID)
            || deletedPrivateConversationIDs.contains(conversationID)
    }

    /// Per-file save: only write conversations that actually changed.
    /// Snapshots in-memory state on the main thread, dispatches I/O to background.
    func performPerFileSave() {
        guard !isSaving else {
            print("⚠️ [PerFile] Skipping re-entrant save")
            return
        }
        isSaving = true

        guard !dirtyConversationIDs.isEmpty || privateConversationsNeedSave else {
            isSaving = false
            return
        }

        let dirtyIDs = dirtyConversationIDs
        dirtyConversationIDs.removeAll()

        // Clear blanket flag — individual dirty IDs handle per-file saves
        if privateConversationsNeedSave {
            privateConversationsNeedSave = false
        }

        // --- Snapshot in-memory state on main thread ---
        var conversationsToSave: [Conversation] = []
        var deletionsToProcess: [(id: UUID, isPrivate: Bool)] = []
        var indexNeedsUpdate = false

        for dirtyID in dirtyIDs {
            if var convo = conversations.first(where: { $0.id == dirtyID }) {
                convo.adoptPictureChoice(from: latestPictureChoices[dirtyID])
                convo.adoptOrganization(from: latestOrganization[dirtyID])
                conversationsToSave.append(convo)
                indexNeedsUpdate = true
            } else if var convo = privateConversations.first(where: { $0.id == dirtyID }) {
                convo.adoptPictureChoice(from: latestPictureChoices[dirtyID])
                convo.adoptOrganization(from: latestOrganization[dirtyID])
                conversationsToSave.append(convo)
                indexNeedsUpdate = true
            } else if deletedConversationIDs.contains(dirtyID) {
                deletionsToProcess.append((id: dirtyID, isPrivate: false))
                indexNeedsUpdate = true
            } else if deletedPrivateConversationIDs.contains(dirtyID) {
                deletionsToProcess.append((id: dirtyID, isPrivate: true))
                indexNeedsUpdate = true
            }
        }

        // Spotlight: keep the OS index in sync with every save. This is the
        // engine-level choke point — scheduleIndex() applies the shouldIndex()
        // privacy gate (private/fortress → purge instead of index) and
        // debounces rapid updates (streaming tokens, drafts).
        for convo in conversationsToSave {
            ConversationSpotlightIndexer.shared.scheduleIndex(convo)
        }
        for deletion in deletionsToProcess {
            ConversationSpotlightIndexer.shared.purge(conversationID: deletion.id)
        }

        // Snapshot index data if needed
        var indexEntries: [ConversationIndexEntry]?
        if indexNeedsUpdate {
            let allConversations = conversations + privateConversations.filter { convo in
                !(convo.messages.count == 1 &&
                  convo.messages.first?.content == defaultMessage.content &&
                  convo.history.isEmpty)
            }
            indexEntries = allConversations.map { ConversationIndexEntry(from: $0) }
        }
        let heldIDs = Set(conversations.map(\.id)).union(privateConversations.map(\.id))
        let deletedIDs = deletedConversationIDs.union(deletedPrivateConversationIDs)

        // --- Dispatch all I/O to background queue ---
        fileIOQueue.async { [weak self] in
            guard let self = self else { return }

            for convo in conversationsToSave {
                self.saveConversationFileSync(convo)
            }

            // Circuit breaker: a save cycle that wants to delete many
            // conversations at once is reporting a broken in-memory model, not
            // a user's intent.
            if ConversationDeletionGuard.permits(deletionsToProcess.count, context: "save cycle") {
                for deletion in deletionsToProcess {
                    let url = self.conversationFileURLSync(id: deletion.id, isPrivate: deletion.isPrivate)
                    convoStoreLog.notice(
                        "DELETE-FILE \(deletion.id.uuidString.prefix(8), privacy: .public) private=\(deletion.isPrivate, privacy: .public) reason=save-cycle"
                    )
                    try? FileManager.default.removeItem(at: url)
                }
            }

            if let entries = indexEntries {
                self.saveIndexSync(entries, held: heldIDs, deleted: deletedIDs)
            }

            DispatchQueue.main.async {
                self.isSaving = false
                // Same choke point, for the owner's OTHER devices. Anything
                // worth writing to disk is worth handing straight to a peer on
                // the same Wi-Fi, which takes milliseconds instead of waiting
                // for iCloud Drive to propagate the file. Deliberately AFTER
                // the durable write: the LAN copy is an accelerator, never the
                // thing that holds the only copy. No-op when no peer is
                // connected; throttled per conversation inside `publish`.
                for convo in conversationsToSave {
                    ConversationPayloadSync.shared.publish(convo)
                }
            }
        }
    }

    // MARK: - Background-safe I/O helpers (called from fileIOQueue, NOT main thread)

    /// File URL for a conversation (safe to call from any thread)
    nonisolated private func conversationFileURLSync(id: UUID, isPrivate: Bool) -> URL {
        let cloudURL = iCloudManager.shared.getDocumentsDirectory()
        let dir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
        return dir.appendingPathComponent("\(id.uuidString).\(isPrivate ? "encrypted" : "json")")
    }

    /// Save a conversation to disk (background-safe)
    nonisolated private func saveConversationFileSync(_ conversation: Conversation) {
        let url = conversationFileURLSync(id: conversation.id, isPrivate: conversation.isPrivate)
        // A load that is waiting for iCloud leaves the folder uncreated.
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(conversation)
            if conversation.isPrivate {
                let encrypted = try EncryptionManager.shared.encrypt(data)
                try encrypted.write(to: url, options: [.atomic, .completeFileProtection])
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            print("❌ [PerFile] Failed to save conversation \(conversation.id): \(error)")
        }
    }

    /// Save index entries to disk (background-safe)
    nonisolated private func saveIndexSync(_ entries: [ConversationIndexEntry],
                                           held: Set<UUID>,
                                           deleted: Set<UUID>) {
        let cloudURL = iCloudManager.shared.getDocumentsDirectory()
        let url = cloudURL.appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("index.json")
        // Never just this device's list: see ConversationStoreRepair.
        let entries = ConversationStoreRepair.preservingIndex(
            entries,
            existing: ConversationStoreRepair.readIndex(at: url),
            directory: url.deletingLastPathComponent(),
            held: held, deleted: deleted)
        guard ConversationStoreRepair.mayWriteIndex(at: url, isEmpty: entries.isEmpty) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }

public func load() {
    var allConversations: [Conversation] = []

    // Load from main file
    if let mainConvos = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) {
        allConversations.append(contentsOf: mainConvos)
    } else if !self.conversations.isEmpty {
        // File read failed but we have in-memory conversations — keep them to avoid data loss
        print("⚠️ LOAD: conversations.json read failed (iCloud sync?), keeping \(self.conversations.count) in-memory conversations")
        allConversations.append(contentsOf: self.conversations)
    }

    // Load from versioned files
    let cloudURL = Storage.getCloudURL()
    do {
        let contents = try FileManager.default.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [])

        let versionedFiles = contents.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("conversations ") && name.hasSuffix(".json")  // Note the space before number
        }

        for fileURL in versionedFiles {
            if let data = try? Data(contentsOf: fileURL),
               let convos = try? JSONDecoder().decode([Conversation].self, from: data) {
                allConversations.append(contentsOf: convos)
                print("Loaded \(convos.count) conversations from versioned file: \(fileURL.lastPathComponent)")
            }
        }
    } catch {
        print("Error loading versioned files: \(error)")
    }

    // Merge unique conversations by ID, keeping the one with most content
    var uniqueConversations: [UUID: Conversation] = [:]
    for convo in allConversations {
        if let existing = uniqueConversations[convo.id] {
            // Always prefer the version with more content (messages, text, images)
            if hasMoreContent(convo, existing) {
                print("📝 MERGE: Replacing conversation \(convo.id) (had \(existing.messages.count) messages, now has \(convo.messages.count) messages)")
                var merged = convo
                // Preserve device-local UI state from the version being replaced
                if existing.remoteDispatchIsSticky {
                    merged.remoteDispatchIsSticky = existing.remoteDispatchIsSticky
                    merged.remoteDispatchTargetDeviceID = existing.remoteDispatchTargetDeviceID
                    merged.remoteDispatchWorkspacePath = existing.remoteDispatchWorkspacePath
                }
                if existing.lastSelectedDeviceID != nil && merged.lastSelectedDeviceID == nil {
                    merged.lastSelectedDeviceID = existing.lastSelectedDeviceID
                }
                uniqueConversations[convo.id] = merged
            } else {
                print("📝 MERGE: Keeping existing conversation \(convo.id) with \(existing.messages.count) messages (incoming had \(convo.messages.count))")
            }
        } else {
            uniqueConversations[convo.id] = convo
        }
    }
    
    self.conversations = Array(uniqueConversations.values)
        .sorted { $0.lastAccessed > $1.lastAccessed }  // Sort by most recently accessed
    
    print("Merged \(allConversations.count) conversations into \(self.conversations.count) unique ones")
    
    // Save merged to main file
    save()
    
// Clean up versioned files with retry logic
let contents = try? FileManager.default.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: nil, options: [])
if let contents = contents {
    let versionedFiles = contents.filter { url in
        let name = url.lastPathComponent
        return name.hasPrefix("conversations ") && name.hasSuffix(".json")
    }
    
    for fileURL in versionedFiles {
        var attempts = 0
        var deleted = false
        while attempts < 3 && !deleted {
            do {
                try FileManager.default.removeItem(at: fileURL)
                print("Deleted versioned file: \(fileURL.lastPathComponent)")
                deleted = true
            } catch {
                attempts += 1
                if attempts < 3 {
                    print("Retry \(attempts) deleting \(fileURL.lastPathComponent): \(error)")
                    Thread.sleep(forTimeInterval: 1.0) // 1 second delay
                } else {
                    print("Failed to delete versioned file after 3 attempts: \(fileURL.lastPathComponent) - \(error)")
                }
            }
        }
    }
} else {
    print("Could not list iCloud directory for cleanup")
}
    
    if self.conversations.isEmpty {
        self.conversations.insert(Conversation(), at: 0)
        self.current = self.conversations.first
        save()
    } else if current == nil {
        current = self.conversations.first
    }
}
    
    private func loadFromLatestVersion() -> [Conversation]? {
        // Check for iCloud versioned files like "conversations 2.json", "conversations 3.json", etc.
        let cloudURL = Storage.getCloudURL()
        
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
            
            let conversationFiles = contents.filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("conversations") && name.hasSuffix(".json")
            }
            
            // Sort by modification date to get the latest
            let sortedFiles = try conversationFiles.sorted { url1, url2 in
                let date1 = try url1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date.distantPast
                let date2 = try url2.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date.distantPast
                return date1 > date2
            }
            
            // Try to load from the most recent file
            for fileURL in sortedFiles {
                if let data = try? Data(contentsOf: fileURL),
                   let conversations = try? JSONDecoder().decode([Conversation].self, from: data) {
                    print("Loaded conversations from: \(fileURL.lastPathComponent)")
                    return conversations
                }
            }
        } catch {
            print("Error checking for versioned conversation files: \(error)")
        }
        
        return nil
    }
    
    public func add(_ conversation: Conversation) {
        // print("💾 CHATMODEL: add() called - new conversation ID: \(conversation.id)")
        // print("💾 CHATMODEL: Current conversation ID before add: \(current?.id.uuidString ?? "nil")")
        // print("💾 CHATMODEL: Current conversation has \(current?.messages.count ?? 0) messages")
        // print("💾 CHATMODEL: Current conversation has user messages: \(hasUserMessages)")

        // Allow new conversation creation - this method is typically called by user actions
        // The race condition protection is now handled at the message processing level

        // Only merge empty conversations if the current conversation is also empty
        // This prevents switching to an empty conversation while actively using another one
        let currentIsEmpty = current?.messages.count == 1 &&
                            current?.messages.first?.content == defaultMessage.content &&
                            current?.history.isEmpty == true
        // print("💾 CHATMODEL: Current conversation is empty: \(currentIsEmpty)")

        // Handle private conversations separately
        if conversation.isPrivate {
            if currentIsEmpty,
               let existingEmpty = self.privateConversations.first(where: { convo in
                convo.messages.count == 1 && convo.messages.first?.content == defaultMessage.content && convo.history.isEmpty
            }) {
                // print("💾 CHATMODEL: Using existing empty private conversation: \(existingEmpty.id)")
                self.current = existingEmpty
            } else {
                // print("💾 CHATMODEL: Creating new private conversation: \(conversation.id)")
                self.privateConversations.insert(conversation, at: 0)
                self.current = conversation
                privateConversationsNeedSave = true
            }
        } else {
            if currentIsEmpty,
               let existingEmpty = self.conversations.first(where: { convo in
                // Consider a conversation empty if it only has the default message
                convo.messages.count == 1 && convo.messages.first?.content == defaultMessage.content && convo.history.isEmpty
            }) {
                // Use the existing empty conversation instead of creating new
                // print("💾 CHATMODEL: Using existing empty conversation: \(existingEmpty.id)")
                self.current = existingEmpty
            } else {
                // No empty conversation exists, or current conversation has content - create new one
                // print("💾 CHATMODEL: Creating new conversation: \(conversation.id)")
                self.conversations.insert(conversation, at: 0)
                self.current = conversation
            }
        }

        // print("💾 CHATMODEL: After add - current conversation ID: \(current?.id.uuidString ?? "nil")")
        dirtyConversationIDs.insert(conversation.id)
        save()
    }

    public func remove(_ conversation: Conversation) {
        // Clean up any associated images before removing conversation
        cleanupConversationImages(conversation)

        // Route by WHERE IT ACTUALLY IS, not by what its flag claims.
        //
        // These can disagree: a conversation carrying isPrivate == true while
        // stored in the regular array renders on the normal tab, and this
        // dispatched to the private removal path, which searched
        // privateConversations, found nothing, and returned — so deleting it
        // was a silent no-op and it could not be got rid of at all.
        let isInPrivateArray = privateConversations.contains { $0.id == conversation.id }
        let isInRegularArray = conversations.contains { $0.id == conversation.id }

        if isInPrivateArray {
            removePrivateConversation(conversation)
            return
        }

        if !isInRegularArray && conversation.isPrivate {
            // Not in either array but flagged private — fall back to the
            // private path so its file and indexes are still cleaned up.
            removePrivateConversation(conversation)
            return
        }

        // Track deleted ID to prevent resurrection during merge
        deletedConversationIDs.insert(conversation.id)

        // USER POLICY: deleting a conversation purges its Spotlight items immediately
        ConversationSpotlightIndexer.shared.purge(conversationID: conversation.id)

        // Delete per-file immediately
        if perFileStoreInUse() {
            deleteConversationFile(id: conversation.id, isPrivate: conversation.isPrivate)
        }

        let wasCurrent = current?.id == conversation.id
        self.conversations.removeAll { $0.id == conversation.id }
        dirtyConversationIDs.insert(conversation.id) // Triggers index update

        if conversations.isEmpty {
            // The model always keeps at least one conversation. The deleted one
            // is already out of the array, so add() can't reuse it as an
            // "existing empty" conversation.
            add(Conversation())
            return // add() will save for us
        }

        if wasCurrent {
            current = conversations.first
        }
        save()
    }
    
    private func cleanupConversationImages(_ conversation: Conversation) {
        // Clean up images for all messages in the conversation
        for message in conversation.messages {
            ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: conversation.isPrivate)
        }
    }
    
    public func update(_ conversation: Conversation?) {
        guard let inputConvo = conversation else { return }
        ChatModel.notePublish("update")

        // Use a mutable copy of the input conversation
        var convo = inputConvo
        // A snapshot taken before the picture model was last chosen must not
        // put the old choice back.
        convo.adoptPictureChoice(from: latestPictureChoices[convo.id])
        // …and the same for pin/archive: a snapshot captured before the user
        // pinned this must not unpin it.
        convo.adoptOrganization(from: latestOrganization[convo.id])

        // Update timestamp to track modification
        convo.lastModified = Date()

        // Find the stored copy by id, whichever list it lives in. Routing on
        // `isPrivate` alone silently dropped the write when the flag and the
        // list disagreed (a conversation moved between them, or a stale
        // snapshot), and a dropped write is how a cleared draft came back:
        // `current` kept the old draft and every later change re-fed it into
        // the input box.
        if let index = self.privateConversations.firstIndex(where: { $0.id == convo.id }) {
            self.privateConversations[index] = convo
            privateConversationsNeedSave = true
        } else if let index = self.conversations.firstIndex(where: { $0.id == convo.id }) {
            self.conversations[index] = convo
        } else {
            print("\u{26A0}\u{FE0F} update: conversation \(convo.id) is in neither list (isPrivate=\(convo.isPrivate)) — updating `current` only")
        }
        // `current` mirrors the store regardless of which list held the copy.
        if let currentId = current?.id, currentId == convo.id {
            current = convo
        }
        dirtyConversationIDs.insert(convo.id)
        save()
    }

    // MARK: Pinning and archiving

    /// The newest pin/archive change made on this device, per conversation —
    /// what `update` and `current` reconcile against (see `latestPictureChoices`).
    private(set) var latestOrganization: [UUID: Conversation.Organization] = [:]

    func setPinned(_ pinned: Bool, for conversationID: UUID) {
        changeOrganization(of: conversationID) { $0.setPinned(pinned) }
    }

    func setArchived(_ archived: Bool, for conversationID: UUID) {
        changeOrganization(of: conversationID) { $0.setArchived(archived) }
    }

    private func changeOrganization(of conversationID: UUID, _ change: (inout Conversation) -> Void) {
        // The STORED copy, so nothing else about the conversation goes back to
        // an older snapshot.
        guard var convo = privateConversations.first(where: { $0.id == conversationID })
                ?? conversations.first(where: { $0.id == conversationID })
                ?? (current?.id == conversationID ? current : nil)
        else { return }
        change(&convo)
        if let organization = convo.organization { latestOrganization[conversationID] = organization }
        update(convo)
    }

    /// Takes pin/archive choices made on another device into the running app.
    ///
    /// A device only reads the conversation files at launch (and when iCloud
    /// first resolves), so a choice made elsewhere while this one was open
    /// never arrived: the file was updated, the copy in memory was not. The
    /// index is small and records every choice with its time, which is enough
    /// to reconcile without opening a single conversation.
    ///
    /// iCloud may not have delivered the newest index yet when this is called,
    /// so it asks for it and looks again a little later.
    func adoptOrganizationFromIndex(retryAfter delays: [TimeInterval] = [6, 25]) {
        if AriScreenshotMode.isActive { return }
        fileIOQueue.async { [weak self] in
            guard let self else { return }
            let directory = iCloudManager.shared.getDocumentsDirectory()
                .appendingPathComponent("conversations", isDirectory: true)
            ConversationStoreRepair.requestDownloads(in: directory)
            let entries = ConversationStoreRepair.readIndex(
                at: directory.appendingPathComponent("index.json"))
            var found: [UUID: Conversation.Organization] = [:]
            for entry in entries {
                if let organization = entry.organization { found[entry.id] = organization }
            }
            DispatchQueue.main.async {
                self.applyRemoteOrganization(found)
                if let next = delays.first {
                    DispatchQueue.main.asyncAfter(deadline: .now() + next) {
                        self.adoptOrganizationFromIndex(retryAfter: Array(delays.dropFirst()))
                    }
                }
            }
        }
    }

    /// Adopts whichever recorded choices are newer than this device's copies.
    /// Returns how many conversations changed. Nothing is saved: the choice
    /// is already in the shared store, and rewriting a file for it would only
    /// bump `lastModified` on every device.
    @discardableResult
    func applyRemoteOrganization(_ found: [UUID: Conversation.Organization]) -> Int {
        guard !found.isEmpty else { return 0 }
        var changed = 0

        func adopt(into list: inout [Conversation]) {
            for index in list.indices {
                let id = list[index].id
                guard let organization = found[id],
                      (list[index].organizationModified ?? .distantPast) < organization.modified else { continue }
                list[index].adoptOrganization(from: organization)
                // Remembered like a local choice, so a stale snapshot taken
                // before this arrived cannot undo it.
                latestOrganization[id] = organization
                changed += 1
            }
        }
        var regular = conversations
        adopt(into: &regular)
        var privates = privateConversations
        adopt(into: &privates)
        guard changed > 0 else { return 0 }

        conversations = regular
        privateConversations = privates
        if let id = current?.id, let organization = found[id] {
            current?.adoptOrganization(from: organization)
        }
        return changed
    }

    // MARK: Picture model per conversation

    /// The newest picture choice made on this device, per conversation. Many
    /// paths write a whole conversation they captured earlier (a generation
    /// in flight, a dispatch result); `update` and `current` reconcile against
    /// this so none of them can undo a choice made since.
    private(set) var latestPictureChoices: [UUID: Conversation.PictureChoice] = [:]

    /// Makes `modelID` the conversation's picture model (nil: the default).
    func setPictureModel(_ modelID: String?, for conversationID: UUID, at date: Date = Date()) {
        changePictureChoice(of: conversationID, at: date) { $0.pictureModelID = modelID }
    }

    /// Makes the conversation a picture conversation with `modelID` (every
    /// send makes a picture), or a text conversation again with nil.
    func setPicturesOnlyModel(_ modelID: String?, for conversationID: UUID, at date: Date = Date()) {
        changePictureChoice(of: conversationID, at: date) { $0.picturesOnlyModelID = modelID }
    }

    /// Sets the conversation's own picture settings (nil: the model's own).
    func setPictureOverrides(_ overrides: PictureOverrides?, for conversationID: UUID, at date: Date = Date()) {
        changePictureChoice(of: conversationID, at: date) { $0.pictureOverrides = overrides }
    }

    private func changePictureChoice(of conversationID: UUID, at date: Date, _ change: (inout Conversation) -> Void) {
        // The STORED copy, so nothing else about the conversation goes back
        // to an older snapshot. `current` only for a conversation not stored yet.
        guard var convo = privateConversations.first(where: { $0.id == conversationID })
                ?? conversations.first(where: { $0.id == conversationID })
                ?? (current?.id == conversationID ? current : nil)
        else { return }
        change(&convo)
        convo.pictureChoiceModified = date
        if let choice = convo.pictureChoice { latestPictureChoices[conversationID] = choice }
        update(convo)
    }

    public func select(_ conversation: Conversation) {
        if conversation.isPrivate {
            selectPrivateConversation(conversation)
        } else {
            if let index = self.conversations.firstIndex(where: { $0.id == conversation.id }) {
                var updatedConvo = self.conversations[index]
                updatedConvo.lastAccessed = Date()
                self.conversations[index] = updatedConvo
                self.current = updatedConvo
                self.conversations.move(updatedConvo, to: 0)
                dirtyConversationIDs.insert(conversation.id)
                save()
            }
        }
    }
    
    public func save(_ removal: Bool = false, _ addition: Bool = false, _ update: Bool = false) {
        // Screenshot mode stages a canned conversation in memory; it must never
        // reach the real store — the Mac capture rig runs the REAL app on the
        // owner's account (loadConversationsAsync is gated the same way).
        if AriScreenshotMode.isActive { return }
        // Debounce saves to avoid running during Combine observation chains
        // This prevents memory corruption when @Published arrays are accessed during callbacks
        pendingSaveArgs = (removal, addition, update)

        // Cancel any pending save task
        saveDebounceTask?.cancel()

        // Schedule the actual save to run after current run loop iteration completes
        saveDebounceTask = Task { @MainActor [weak self] in
            // Debounce: coalesce rapid updates (e.g. streaming tokens, draft typing)
            try? await Task.sleep(nanoseconds: 150_000_000) // 150ms

            guard !Task.isCancelled else { return }
            // Not before iCloud has resolved: until then the documents
            // directory is the local one, and a save there is a conversation
            // no other device will ever see.
            while iCloudManager.shared.isStillResolving {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
            }
            if self?.perFileStoreInUse() == true {
                self?.performPerFileSave()
            } else {
                self?.performSave()
            }
        }
    }

    func performSave() {
        // Re-entrancy guard to prevent recursive save calls from @Published triggers
        guard !isSaving else {
            print("⚠️ SAVE: Skipping re-entrant save call")
            return
        }
        isSaving = true
        defer { isSaving = false }

        // print("💾 SAVE: Starting save operation...")

        // Take a snapshot of conversations - direct access, no encoding
        let memoryConversations = Array(self.conversations)

        // Load latest from disk to avoid overwriting changes from other devices
        // CRITICAL: If disk read fails (iCloud sync in progress, partial write), skip the save
        // to avoid wiping out conversation data with stale in-memory state
        let diskConversationsOptional = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self)
        let diskConversations: [Conversation]
        if let loaded = diskConversationsOptional {
            diskConversations = loaded
        } else {
            // File read/decode failed — do NOT merge with empty disk state
            // Just save in-memory conversations directly (they're the most recent source of truth on this device)
            print("⚠️ SAVE: Disk read failed (iCloud sync?), saving in-memory only to avoid data loss")
            createBackupBeforeSaving()
            Storage.store(memoryConversations, to: .cloud, as: "conversations.json")
            return
        }
        // print("💾 SAVE: Loaded \(diskConversations.count) conversations from disk")
        // print("💾 SAVE: Current in-memory has \(memoryConversations.count) conversations")

        // Merge disk and in-memory conversations
        var mergedConversations: [UUID: Conversation] = [:]

        // First, add all disk conversations (excluding deleted ones)
        for diskConvo in diskConversations {
            // Skip conversations that were deleted in this session
            if deletedConversationIDs.contains(diskConvo.id) {
                continue
            }
            mergedConversations[diskConvo.id] = diskConvo
        }

        // Then merge in-memory conversations
        // IMPORTANT: Content comparison is primary — never let a stale iCloud disk version
        // overwrite in-memory data that has more messages/images (prevents image vanishing)
        for memConvo in memoryConversations {
            if let diskConvo = mergedConversations[memConvo.id] {
                // Always prefer the version with more content (data should never shrink)
                // This protects against iCloud replacing local files with stale versions
                if !hasMoreContent(diskConvo, memConvo) {
                    // In-memory has equal or more content — keep it (this device's latest state)
                    mergedConversations[memConvo.id] = memConvo
                } else {
                    // Disk has strictly more content (e.g., response from remote device) — keep disk
                    // but preserve device-local UI state (sticky dispatch) from in-memory version
                    var merged = diskConvo
                    if memConvo.remoteDispatchIsSticky {
                        merged.remoteDispatchIsSticky = memConvo.remoteDispatchIsSticky
                        merged.remoteDispatchTargetDeviceID = memConvo.remoteDispatchTargetDeviceID
                        merged.remoteDispatchWorkspacePath = memConvo.remoteDispatchWorkspacePath
                    }
                    if memConvo.lastSelectedDeviceID != nil && merged.lastSelectedDeviceID == nil {
                        merged.lastSelectedDeviceID = memConvo.lastSelectedDeviceID
                    }
                    mergedConversations[memConvo.id] = merged
                }
            } else {
                // New conversation only in memory
                mergedConversations[memConvo.id] = memConvo
            }
        }

        // Create the sorted array as a local copy first
        var sortedConversations = Array(mergedConversations.values).sorted { $0.lastAccessed > $1.lastAccessed }
        // print("💾 SAVE: After merge, have \(sortedConversations.count) total conversations (sorted by lastAccessed)")

        // Update current conversation from merged array if it exists
        if let currentID = current?.id {
            if let mergedCurrent = sortedConversations.first(where: { $0.id == currentID }) {
                print("🐛 [ChatModel.save] Refreshing current from merged array, lastViewedMediaIndex: \(current?.lastViewedMediaIndex?.description ?? "nil") -> \(mergedCurrent.lastViewedMediaIndex?.description ?? "nil")")
                current = mergedCurrent
            }
        }

        // Clean up duplicate empty conversations before saving - use local copy
        var seenEmptyConversation = false
        sortedConversations = sortedConversations.filter { convo in
            let isEmpty = convo.messages.count == 1 &&
                         convo.messages.first?.content == defaultMessage.content &&
                         convo.history.isEmpty

            if isEmpty {
                if seenEmptyConversation {
                    // Skip duplicate empty conversations
                    return false
                } else {
                    seenEmptyConversation = true
                    return true
                }
            }
            return true
        }

        // Update in-memory conversations AFTER all processing is done
        self.conversations = sortedConversations

        // Create backup before saving (for migration safety)
        createBackupBeforeSaving()

        // print("💾 CHATMODEL: Storing \(sortedConversations.count) conversations to conversations.json...")
        Storage.store(sortedConversations, to: .cloud, as: "conversations.json")
        // print("💾 CHATMODEL: Storage.store() completed")

        // Only save private conversations if they were actually modified
        // This avoids touching privateConversations array when not needed, preventing COW corruption
        if privateConversationsNeedSave {
            privateConversationsNeedSave = false
            savePrivateConversationsWithMerge()
        }
    }

    /// Creates a backup of conversations.json before overwriting
    private func createBackupBeforeSaving() {
        let cloudURL = Storage.getCloudURL()
        let conversationsURL = cloudURL.appendingPathComponent("conversations.json")
        let backupURL = cloudURL.appendingPathComponent("conversations.json.backup")

        // Only create backup if conversations.json exists
        if FileManager.default.fileExists(atPath: conversationsURL.path) {
            do {
                // Remove old backup if it exists
                if FileManager.default.fileExists(atPath: backupURL.path) {
                    try FileManager.default.removeItem(at: backupURL)
                }
                // Copy current file to backup
                try FileManager.default.copyItem(at: conversationsURL, to: backupURL)
                print("💾 Created backup: conversations.json.backup")
            } catch {
                print("⚠️ Failed to create backup: \(error)")
            }
        }
    }

    // MARK: - Private Conversations Management

    func loadPrivateConversations() -> [Conversation] {
        let cloudURL = Storage.getCloudURL()
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        guard FileManager.default.fileExists(atPath: privateConversationsURL.path) else {
            print("No private conversations file found")
            return []
        }

        do {
            let encryptedData = try Data(contentsOf: privateConversationsURL)
            let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

            // Try to decode with current format first
            do {
                let conversations = try JSONDecoder().decode([Conversation].self, from: decryptedData)
                print("✅ Loaded \(conversations.count) private conversations with current format")
                // Sort by lastAccessed (most recent first)
                return conversations.sorted { $0.lastAccessed > $1.lastAccessed }
            } catch {
                print("⚠️ Failed to decode with current format, trying V2 migration: \(error)")

                // Try to decode with V2 format (before lastAccessed was added)
                do {
                    let oldConversations = try JSONDecoder().decode([ConversationV2].self, from: decryptedData)
                    print("✅ Successfully decoded with V2 format - found \(oldConversations.count) conversations")

                    // Convert V2 format to current format
                    let migratedConversations = oldConversations.map { oldConvo -> Conversation in
                        return Conversation(
                            id: oldConvo.id,
                            title: oldConvo.title,
                            messages: oldConvo.messages,
                            history: oldConvo.history,
                            lastUsedProvider: oldConvo.lastUsedProvider,
                            lastUsedModel: oldConvo.lastUsedModel,
                            isPrivate: oldConvo.isPrivate,
                            lastModified: oldConvo.lastModified,
                            lastAccessed: oldConvo.lastModified  // Use lastModified as initial lastAccessed
                        )
                    }

                    // Save in new format
                    print("💾 Saving \(migratedConversations.count) private conversations in new format")
                    let jsonData = try JSONEncoder().encode(migratedConversations)
                    let encryptedData = try EncryptionManager.shared.encrypt(jsonData)
                    try encryptedData.write(to: privateConversationsURL, options: [.atomic, .completeFileProtection])

                    // Sort by lastAccessed (most recent first)
                    return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                } catch {
                    print("❌ Failed to decode with V2 format too: \(error)")
                    return []
                }
            }
        } catch {
            print("Error loading/decrypting private conversations: \(error)")
            return []
        }
    }

    func savePrivateConversations() {
        let cloudURL = Storage.getCloudURL()
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        // Filter out empty private conversations
        let nonEmptyPrivateConversations = privateConversations.filter { convo in
            !(convo.messages.count == 1 &&
              convo.messages.first?.content == defaultMessage.content &&
              convo.history.isEmpty)
        }

        guard !nonEmptyPrivateConversations.isEmpty else {
            // If no private conversations, remove the file
            try? FileManager.default.removeItem(at: privateConversationsURL)
            return
        }

        do {
            let jsonData = try JSONEncoder().encode(nonEmptyPrivateConversations)
            let encryptedData = try EncryptionManager.shared.encrypt(jsonData)

            // Write with FileHandle to ensure proper synchronization
            FileManager.default.createFile(atPath: privateConversationsURL.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let fileHandle = try FileHandle(forWritingTo: privateConversationsURL)
            defer {
                try? fileHandle.close()
            }
            try fileHandle.write(contentsOf: encryptedData)
            try fileHandle.synchronize() // Force flush to disk

            print("💾 Saved \(nonEmptyPrivateConversations.count) private conversations (encrypted)")
        } catch {
            print("Error saving private conversations: \(error)")
        }
    }

    func savePrivateConversationsWithMerge() {
        // print("💾 SAVE PRIVATE: Starting save operation for private conversations...")
        let cloudURL = Storage.getCloudURL()
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        // Take a snapshot of private conversations - direct access, no encoding
        let memoryConversations = Array(self.privateConversations)

        // Load existing private conversations from disk
        var diskPrivateConversations: [Conversation] = []
        if FileManager.default.fileExists(atPath: privateConversationsURL.path) {
            do {
                let encryptedData = try Data(contentsOf: privateConversationsURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)
                diskPrivateConversations = try JSONDecoder().decode([Conversation].self, from: decryptedData)
                // print("💾 SAVE PRIVATE: Loaded \(diskPrivateConversations.count) private conversations from disk")
            } catch {
                print("💾 SAVE PRIVATE: Error loading private conversations: \(error)")
            }
        }

        // Merge disk and in-memory private conversations
        var mergedPrivateConversations: [UUID: Conversation] = [:]

        // First, add all disk conversations (excluding deleted ones)
        for diskConvo in diskPrivateConversations {
            // Skip conversations that were deleted in this session
            if deletedPrivateConversationIDs.contains(diskConvo.id) {
                continue
            }
            mergedPrivateConversations[diskConvo.id] = diskConvo
        }

        // Then merge in-memory conversations, preferring newer versions
        for memConvo in memoryConversations {
            if let diskConvo = mergedPrivateConversations[memConvo.id] {
                // Conversation exists in both - use timestamp and content to decide
                if memConvo.lastModified > diskConvo.lastModified {
                    // print("💾 SAVE PRIVATE: In-memory version of \(memConvo.id) is newer")
                    mergedPrivateConversations[memConvo.id] = memConvo
                } else if memConvo.lastModified < diskConvo.lastModified {
                    // print("💾 SAVE PRIVATE: Disk version of \(diskConvo.id) is newer")
                    // Keep disk version
                } else {
                    // Same timestamp - prefer the one with more content
                    if hasMoreContent(memConvo, diskConvo) {
                        mergedPrivateConversations[memConvo.id] = memConvo
                    }
                }
            } else {
                // New conversation only in memory
                // print("💾 SAVE PRIVATE: New private conversation from memory: \(memConvo.id)")
                mergedPrivateConversations[memConvo.id] = memConvo
            }
        }

        // Create the sorted array as a local copy first
        let sortedPrivateConversations = Array(mergedPrivateConversations.values).sorted { $0.lastAccessed > $1.lastAccessed }
        // print("💾 SAVE PRIVATE: After merge, have \(sortedPrivateConversations.count) total private conversations")

        // Filter out empty private conversations BEFORE updating @Published properties
        // This ensures we don't hold references that could be invalidated by @Published triggers
        let filteredConversations = sortedPrivateConversations.filter { convo in
            !(convo.messages.count == 1 &&
              convo.messages.first?.content == defaultMessage.content &&
              convo.history.isEmpty)
        }

        // Encode to JSON BEFORE updating any @Published properties
        // This ensures the encoding captures a stable snapshot
        var jsonData: Data?
        if !filteredConversations.isEmpty {
            do {
                jsonData = try JSONEncoder().encode(filteredConversations)
            } catch {
                print("Error encoding private conversations: \(error)")
            }
        }

        // NOW update @Published properties - after encoding is complete
        self.privateConversations = sortedPrivateConversations

        // Update current conversation from merged array if it's a private conversation
        if let currentID = current?.id, current?.isPrivate == true {
            if let mergedCurrent = sortedPrivateConversations.first(where: { $0.id == currentID }) {
                print("🐛 [ChatModel.savePrivate] Refreshing current from merged array, lastViewedMediaIndex: \(current?.lastViewedMediaIndex?.description ?? "nil") -> \(mergedCurrent.lastViewedMediaIndex?.description ?? "nil")")
                current = mergedCurrent
            }
        }

        // Write to disk
        guard let dataToWrite = jsonData else {
            // If no data (empty or error), remove the file
            try? FileManager.default.removeItem(at: privateConversationsURL)
            return
        }

        do {
            let encryptedData = try EncryptionManager.shared.encrypt(dataToWrite)

            // Write with FileHandle to ensure proper synchronization
            FileManager.default.createFile(atPath: privateConversationsURL.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let fileHandle = try FileHandle(forWritingTo: privateConversationsURL)
            defer {
                try? fileHandle.close()
            }
            try fileHandle.write(contentsOf: encryptedData)
            try fileHandle.synchronize() // Force flush to disk

            print("💾 Saved \(filteredConversations.count) private conversations (encrypted)")
        } catch {
            print("Error saving private conversations: \(error)")
        }
    }

    /// Toggle a conversation's Private flag, moving it between the regular and
    /// private (encrypted) stores. USER POLICY: marking a conversation private
    /// purges all of its Spotlight items IMMEDIATELY; making it public again
    /// re-indexes it. Media files (images/videos/documents) are migrated
    /// between the plaintext and encrypted storage directories.
    public func setPrivacy(_ conversation: Conversation, isPrivate newValue: Bool) {
        guard conversation.isPrivate != newValue else { return }

        var convo = conversation
        let wasPrivate = convo.isPrivate

        // Migrate media/attachments between plaintext and encrypted stores
        for message in convo.messages {
            ImageEncryptionHelper.shared.migrateMessageMedia(message: message, toPrivate: newValue)
        }

        // Delete the old per-file representation (extension/encryption differ)
        if perFileStoreInUse() {
            deleteConversationFile(id: convo.id, isPrivate: wasPrivate)
        }

        convo.isPrivate = newValue
        convo.lastModified = Date()

        if newValue {
            // Regular → Private
            conversations.removeAll { $0.id == convo.id }
            privateConversations.insert(convo, at: 0)

            // USER POLICY: purge ALL indexed items for this conversation NOW —
            // not on the next debounced save.
            ConversationSpotlightIndexer.shared.purge(conversationID: convo.id)
        } else {
            // Private → Regular
            privateConversations.removeAll { $0.id == convo.id }
            conversations.insert(convo, at: 0)

            // Now indexable again (still passes through the shouldIndex gate)
            ConversationSpotlightIndexer.shared.scheduleIndex(convo)
        }

        if current?.id == convo.id {
            current = convo
        }

        privateConversationsNeedSave = true
        dirtyConversationIDs.insert(convo.id)
        save()
    }

    /// Open a conversation by ID (Spotlight result tap / OpenConversation
    /// intent). Only regular conversations are reachable this way — private
    /// conversations are never indexed and stay behind the biometric gate.
    /// If conversations haven't finished loading yet (cold launch), the
    /// request is parked and resolved by loadConversationsAsync().
    public func openConversation(withID id: UUID) {
        if let convo = conversations.first(where: { $0.id == id }) {
            pendingExternalOpenID = nil
            select(convo)
            NotificationCenter.default.post(name: .conversationOpenedExternally, object: nil)
        } else {
            pendingExternalOpenID = id
        }
    }

    /// Deep-link target waiting for conversations to finish loading.
    private var pendingExternalOpenID: UUID?

    /// Called once conversations are loaded: resolve a parked deep link and
    /// run Spotlight launch maintenance (one-shot rebuild / fortress purge).
    private func didFinishLoadingConversations() {
        ConversationSpotlightIndexer.shared.performLaunchMaintenance(conversations: conversations)
        if let pending = pendingExternalOpenID {
            pendingExternalOpenID = nil
            openConversation(withID: pending)
        }
    }

    /// Append a message to whichever array actually holds this conversation.
    ///
    /// Callers used to pick the array from `conversation.isPrivate` and give up
    /// silently when the lookup missed. A conversation can be marked private
    /// while still sitting in `conversations` — the placement bug this class
    /// also has to repair — and in that case the append was a no-op with no
    /// error, which is how the template message that starts a batch went
    /// missing from the conversation log while every other message survived.
    /// Search both arrays and write where the conversation really is.
    @discardableResult
    public func appendMessage(_ message: Message, toConversationID id: UUID) -> Bool {
        if let index = privateConversations.firstIndex(where: { $0.id == id }) {
            privateConversations[index].messages.append(message)
            update(privateConversations[index])
            return true
        }
        if let index = conversations.firstIndex(where: { $0.id == id }) {
            conversations[index].messages.append(message)
            update(conversations[index])
            return true
        }
        return false
    }

    /// Take out the messages a retried prompt replaces, whichever list holds the
    /// conversation. Returns the messages removed.
    @discardableResult
    func removeMessages(replacedBy item: PromptRetry.Item, fromConversationID id: UUID) -> [Message] {
        guard var conversation = privateConversations.first(where: { $0.id == id })
                ?? conversations.first(where: { $0.id == id }) else { return [] }
        let kept = PromptRetry.messages(conversation.messages, removing: item)
        guard kept.count != conversation.messages.count else { return [] }
        let keptIDs = Set(kept.map(\.id))
        let removed = conversation.messages.filter { !keptIDs.contains($0.id) }
        conversation.messages = kept
        update(conversation)
        return removed
    }

    /// Move any conversation whose `isPrivate` flag disagrees with the array
    /// holding it into the array that matches the flag.
    ///
    /// The two can drift, and when they do the conversation renders in the
    /// wrong section of the drawer and every operation that routes on the flag
    /// looks for it in the wrong place. Cheap, and idempotent.
    @discardableResult
    public func reconcilePrivacyPlacement() -> Int {
        var moved = 0

        let strandedPrivate = conversations.filter { $0.isPrivate }
        if !strandedPrivate.isEmpty {
            conversations.removeAll { $0.isPrivate }
            for conversation in strandedPrivate where !privateConversations.contains(where: { $0.id == conversation.id }) {
                privateConversations.insert(conversation, at: 0)
                dirtyConversationIDs.insert(conversation.id)
                moved += 1
            }
            privateConversationsNeedSave = true
        }

        let strandedRegular = privateConversations.filter { !$0.isPrivate }
        if !strandedRegular.isEmpty {
            privateConversations.removeAll { !$0.isPrivate }
            for conversation in strandedRegular where !conversations.contains(where: { $0.id == conversation.id }) {
                conversations.insert(conversation, at: 0)
                dirtyConversationIDs.insert(conversation.id)
                moved += 1
            }
        }

        if moved > 0 {
            print("🔀 [ChatModel] moved \(moved) conversation(s) into the section matching their privacy flag")
            save()
        }
        return moved
    }

    /// Stop whatever is still FEEDING a conversation's queue: its template and
    /// repeat loops.
    ///
    /// Cancelling a queued prompt only removes one item. A template or repeat
    /// loop submits the next prompt whenever the previous one finishes — and a
    /// cancellation counts as finishing — so pressing Stop cancelled one item
    /// and the producer immediately queued another. Observed as
    /// "stop: cancelling 1 prompt(s)" repeating every few seconds while the
    /// banner never went away. Stopping the queue has to stop the producer too.
    @discardableResult
    public func stopLocalExecution(for conversationID: UUID) -> Bool {
        var stoppedSomething = false

        if let templateTask = templateExecutionTasks[conversationID] {
            templateTask.cancel()
            templateExecutionTasks.removeValue(forKey: conversationID)
            stoppedSomething = true
        }
        if let repeatTask = repeatExecutionTasks[conversationID] {
            repeatTask.cancel()
            repeatExecutionTasks.removeValue(forKey: conversationID)
            stoppedSomething = true
        }
        if templateExecutionProgress.removeValue(forKey: conversationID) != nil { stoppedSomething = true }
        if repeatExecutionProgress.removeValue(forKey: conversationID) != nil { stoppedSomething = true }
        pausedTemplateExecutions.remove(conversationID)
        pausedRepeatExecutions.remove(conversationID)

        // A cancelled generation emits no `.finished`, so its last latent would
        // otherwise linger as the "live" preview forever.
        DrawThingsProgressStore.shared.clear(for: conversationID)
        ImageProgressSync.shared.clear(conversationID: conversationID)

        return stoppedSomething
    }

    public func addPrivateConversation() {
        var newConversation = Conversation()
        newConversation.isPrivate = true
        privateConversations.insert(newConversation, at: 0)

        // Creating one requires authenticating first, so the section must be
        // unlocked to show it. Without this the new conversation was created
        // correctly but could not be displayed — the private view renders a
        // "Locked" placeholder while the section is locked — so the user was
        // left looking at a regular conversation and it appeared that the
        // button had simply made a plain one.
        isPrivateSectionUnlocked = true

        current = newConversation
        privateConversationsNeedSave = true
        dirtyConversationIDs.insert(newConversation.id)
        save()
    }

    public func removePrivateConversation(_ conversation: Conversation) {
        cleanupConversationImages(conversation)

        // Track deleted ID to prevent resurrection during merge
        deletedPrivateConversationIDs.insert(conversation.id)

        // Private conversations are never indexed, but purge defensively so a
        // deleted conversation can never leave anything behind in Spotlight.
        ConversationSpotlightIndexer.shared.purge(conversationID: conversation.id)

        // Delete per-file immediately
        if perFileStoreInUse() {
            deleteConversationFile(id: conversation.id, isPrivate: true)
        }

        if let cid = current?.id, cid == conversation.id {
            if !privateConversations.isEmpty && privateConversations.count > 1 {
                current = privateConversations.first(where: { $0.id != conversation.id })
            } else if !conversations.isEmpty {
                current = conversations.first
            } else {
                add(Conversation())
                return
            }
        }

        privateConversations.removeAll { $0.id == conversation.id }
        privateConversationsNeedSave = true
        dirtyConversationIDs.insert(conversation.id) // Triggers index update
        save()
    }

    public func selectPrivateConversation(_ conversation: Conversation) {
        if let index = self.privateConversations.firstIndex(where: { $0.id == conversation.id }) {
            var updatedConvo = self.privateConversations[index]
            updatedConvo.lastAccessed = Date()
            self.privateConversations[index] = updatedConvo
            self.current = updatedConvo
            self.privateConversations.move(updatedConvo, to: 0)
            dirtyConversationIDs.insert(conversation.id)
            privateConversationsNeedSave = true
            save()
        }
    }

    public func unlockPrivateSection() async -> Bool {
        let authenticated = await BiometricAuthManager.shared.authenticate(reason: "Access private conversations")

        // Ensure UI update happens on main thread
        await MainActor.run {
            if authenticated {
                isPrivateSectionUnlocked = true
            }
        }

        return authenticated
    }

    public func lockPrivateSection() {
        isPrivateSectionUnlocked = false
        // If currently viewing a private conversation, switch to regular conversation
        if let current = current, current.isPrivate {
            // Set flag to prevent didSet from overwriting UserDefaults
            isLockingPrivateSection = true
            print("🔒 [CHATMODEL] Setting isLockingPrivateSection = true before changing current")

            self.current = conversations.first

            // Reset flag after changing current
            isLockingPrivateSection = false
            print("🔒 [CHATMODEL] Reset isLockingPrivateSection = false after changing current")
        }
    }
}

extension Array where Element: Equatable
{
    mutating func move(_ element: Element, to newIndex: Index) {
        if let oldIndex: Int = self.firstIndex(of: element) { self.move(from: oldIndex, to: newIndex) }
    }
}

extension Array
{
    mutating func move(from oldIndex: Index, to newIndex: Index) {
        // Don't work for free and use swap when indices are next to each other - this
        // won't rebuild array and will be super efficient.
        if oldIndex == newIndex { return }
        if abs(newIndex - oldIndex) == 1 { return self.swapAt(oldIndex, newIndex) }
        self.insert(self.remove(at: oldIndex), at: newIndex)
    }
}
