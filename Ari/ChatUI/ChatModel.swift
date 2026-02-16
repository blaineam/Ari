//
//  ChatModel.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//

import Foundation

// MARK: - Conversation

struct Conversation: Identifiable, Hashable, Codable {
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
    var selectedModel: String = "gemma-3-4b-it-Q4_K_M.gguf"  // Model for this conversation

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

    // Remote dispatch queue - prompts waiting to be processed
    var dispatchQueue: [QueuedPrompt] = []

    // Device assignment for queue processing
    var assignedDeviceID: String? = nil  // nil = any device can process
    var currentlyProcessingDeviceID: String? = nil  // Device currently working on queue

    // Remember last device selection for this conversation
    var lastSelectedDeviceID: String? = nil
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

// V6 format (before remote dispatch fields were added) - for migration
struct ConversationV6: Codable {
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
    var lastViewedMediaIndex: Int?
}

@MainActor
class ChatModel: ObservableObject {
    static let shared = ChatModel()

    @Published var conversations: [Conversation] = []
    @Published var privateConversations: [Conversation] = []

    // Track deleted conversation IDs to prevent resurrection during merge
    private var deletedConversationIDs: Set<UUID> = []
    private var deletedPrivateConversationIDs: Set<UUID> = []
    @Published var current: Conversation? {
        didSet {
            // print("🐛 [ChatModel.current didSet] New lastViewedMediaIndex = \(current?.lastViewedMediaIndex?.description ?? "nil"), Old = \(oldValue?.lastViewedMediaIndex?.description ?? "nil")")
            if let newID = current?.id, let oldID = oldValue?.id, newID != oldID {
                print("🔄 CHATMODEL: Current conversation changed from \(oldID) to \(newID)")
                print("🔄 CHATMODEL: New conversation has \(current?.messages.count ?? 0) messages")
                // Save last active conversation ONLY if not currently locking
                if let current = current, !isLockingPrivateSection {
                    UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                    UserDefaults.standard.set(current.isPrivate, forKey: "lastActiveConversationWasPrivate")
                    print("💾 [CHATMODEL] Saved conversation to UserDefaults: \(current.id), isPrivate: \(current.isPrivate)")
                } else if isLockingPrivateSection {
                    print("🚫 [CHATMODEL] NOT saving to UserDefaults (currently locking private section)")
                }
            } else if current?.id != oldValue?.id {
                print("🔄 CHATMODEL: Current conversation set to \(current?.id.uuidString ?? "nil")")
                print("🔄 CHATMODEL: Conversation has \(current?.messages.count ?? 0) messages")
                // Save last active conversation ONLY if not currently locking
                if let current = current, !isLockingPrivateSection {
                    UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                    UserDefaults.standard.set(current.isPrivate, forKey: "lastActiveConversationWasPrivate")
                    print("💾 [CHATMODEL] Saved conversation to UserDefaults: \(current.id), isPrivate: \(current.isPrivate)")
                } else if isLockingPrivateSection {
                    print("🚫 [CHATMODEL] NOT saving to UserDefaults (currently locking private section)")
                }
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
    private var saveDebounceTask: Task<Void, Never>?
    private var pendingSaveArgs: (removal: Bool, addition: Bool, update: Bool)?

    // MARK: - Prompt Queue Progress Tracking
    // These track progress for template and repeat prompt executions
    // Stored here (not in ChatView @State) so they persist across view recreations during model reloads
    @Published var templateExecutionProgress: [UUID: (current: Int, total: Int)] = [:]
    @Published var pausedTemplateExecutions: Set<UUID> = []
    @Published var templateExecutionTasks: [UUID: Task<Void, Never>] = [:]

    @Published var repeatExecutionProgress: [UUID: (current: Int, total: Int)] = [:]
    @Published var pausedRepeatExecutions: Set<UUID> = []
    @Published var repeatExecutionTasks: [UUID: Task<Void, Never>] = [:]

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

    private init() {
        // Try to load existing conversations with migration support
        self.conversations = loadConversationsWithMigration()

        // Load private conversations (will be decrypted on demand)
        self.privateConversations = loadPrivateConversations()

        if self.conversations.isEmpty && self.privateConversations.isEmpty {
            add(Conversation())
        } else {
            current = self.conversations.first
        }

        // Listen for iCloud URL resolution - reload conversations if we loaded from local storage
        // before iCloud was ready (race condition fix)
        iCloudResolvedObserver = NotificationCenter.default.addObserver(
            forName: iCloudManager.iCloudURLResolvedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadFromiCloudIfNeeded()
            }
        }
    }

    /// Reloads conversations from iCloud after URL resolution (fixes race condition)
    private func reloadFromiCloudIfNeeded() {
        print("☁️ iCloud URL resolved - checking if reload needed...")

        // Reload regular conversations
        let reloadedConversations = loadConversationsWithMigration()
        if reloadedConversations.count > self.conversations.count {
            print("☁️ Found \(reloadedConversations.count) conversations in iCloud (had \(self.conversations.count))")
            self.conversations = reloadedConversations
            if current == nil || !conversations.contains(where: { $0.id == current?.id }) {
                current = conversations.first
            }
        }

        // Reload private conversations - this is critical as they may have been missed
        let reloadedPrivate = loadPrivateConversations()
        if reloadedPrivate.count > self.privateConversations.count {
            print("🔒 Found \(reloadedPrivate.count) private conversations in iCloud (had \(self.privateConversations.count))")
            self.privateConversations = reloadedPrivate
        } else if self.privateConversations.isEmpty && !reloadedPrivate.isEmpty {
            print("🔒 Recovered \(reloadedPrivate.count) private conversations from iCloud!")
            self.privateConversations = reloadedPrivate
        }
    }

    /// Resilient conversation loader that decodes conversations one-by-one
    /// Skips corrupted conversations instead of failing the entire load
    private func loadConversationsResilient(from url: URL) -> [Conversation]? {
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
    private func loadConversationsWithMigration() -> [Conversation] {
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
                    // Try V6 format (before remote dispatch fields were added)
                    if let v6Conversations = try? JSONDecoder().decode([ConversationV6].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V6 format - found \(v6Conversations.count) conversations")
                        let migratedConversations = v6Conversations.map { v6 -> Conversation in
                            var conv = Conversation()
                            conv.id = v6.id
                            conv.title = v6.title
                            conv.messages = v6.messages
                            conv.history = v6.history
                            conv.selectedProvider = v6.selectedProvider
                            conv.selectedModel = v6.selectedModel
                            conv.lastUsedProvider = v6.lastUsedProvider
                            conv.lastUsedModel = v6.lastUsedModel
                            conv.isPrivate = v6.isPrivate
                            conv.lastModified = v6.lastModified
                            conv.lastAccessed = v6.lastAccessed
                            conv.hasUnreadMessages = v6.hasUnreadMessages
                            conv.draftPrompt = v6.draftPrompt
                            conv.lastViewedMediaIndex = v6.lastViewedMediaIndex
                            // New dispatch fields use default values: [], nil, nil, nil
                            return conv
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V5 format (before lastViewedMediaIndex was added)
                    if let v5Conversations = try? JSONDecoder().decode([ConversationV5].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V5 format - found \(v5Conversations.count) conversations")
                        let migratedConversations = v5Conversations.map { v5 -> Conversation in
                            var conv = Conversation()
                            conv.id = v5.id
                            conv.title = v5.title
                            conv.messages = v5.messages
                            conv.history = v5.history
                            conv.selectedProvider = v5.selectedProvider
                            conv.selectedModel = v5.selectedModel
                            conv.lastUsedProvider = v5.lastUsedProvider
                            conv.lastUsedModel = v5.lastUsedModel
                            conv.isPrivate = v5.isPrivate
                            conv.lastModified = v5.lastModified
                            conv.lastAccessed = v5.lastAccessed
                            conv.hasUnreadMessages = v5.hasUnreadMessages
                            conv.draftPrompt = v5.draftPrompt
                            conv.lastViewedMediaIndex = nil  // New field defaults to nil
                            return conv
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V4 format (before per-conversation model settings)
                    if let v4Conversations = try? JSONDecoder().decode([ConversationV4].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V4 format - found \(v4Conversations.count) conversations")
                        let migratedConversations = v4Conversations.map { v4 -> Conversation in
                            var conv = Conversation()
                            conv.id = v4.id
                            conv.title = v4.title
                            conv.messages = v4.messages
                            conv.history = v4.history
                            conv.selectedProvider = v4.lastUsedProvider ?? .openai
                            conv.selectedModel = v4.lastUsedModel ?? "gpt-4o"
                            conv.lastUsedProvider = v4.lastUsedProvider
                            conv.lastUsedModel = v4.lastUsedModel
                            conv.isPrivate = v4.isPrivate
                            conv.lastModified = v4.lastModified
                            conv.lastAccessed = v4.lastAccessed
                            conv.hasUnreadMessages = v4.hasUnreadMessages
                            return conv
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V3 format (before hasUnreadMessages field)
                    if let v3Conversations = try? JSONDecoder().decode([ConversationV3].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V3 format - found \(v3Conversations.count) conversations")
                        let migratedConversations = v3Conversations.map { v3 -> Conversation in
                            var conv = Conversation()
                            conv.id = v3.id
                            conv.title = v3.title
                            conv.messages = v3.messages
                            conv.history = v3.history
                            conv.selectedProvider = v3.lastUsedProvider ?? .openai
                            conv.selectedModel = v3.lastUsedModel ?? "gpt-4o"
                            conv.lastUsedProvider = v3.lastUsedProvider
                            conv.lastUsedModel = v3.lastUsedModel
                            conv.isPrivate = v3.isPrivate
                            conv.lastModified = v3.lastModified
                            conv.lastAccessed = v3.lastAccessed
                            conv.hasUnreadMessages = false
                            return conv
                        }
                        print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                        Storage.store(migratedConversations, to: .cloud, as: "conversations.json")
                        return migratedConversations.sorted { $0.lastAccessed > $1.lastAccessed }
                    }

                    // Try V1 format (before isPrivate field was added)
                    if let v1Conversations = try? JSONDecoder().decode([ConversationV1].self, from: data) {
                        print("✅ MIGRATION: Successfully decoded with V1 format - found \(v1Conversations.count) conversations")
                        let migratedConversations = v1Conversations.map { v1 -> Conversation in
                            var conv = Conversation()
                            conv.id = v1.id
                            conv.title = v1.title
                            conv.messages = v1.messages
                            conv.history = v1.history
                            conv.selectedProvider = v1.lastUsedProvider ?? .openai
                            conv.selectedModel = v1.lastUsedModel ?? "gpt-4o"
                            conv.lastUsedProvider = v1.lastUsedProvider
                            conv.lastUsedModel = v1.lastUsedModel
                            conv.isPrivate = false
                            return conv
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
    private func hasMoreContent(_ convo1: Conversation, _ convo2: Conversation) -> Bool {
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

        // If same content length, compare number of images
        let convo1ImageCount = convo1.messages.reduce(0) { count, msg in
            count + (msg.imageFilename != nil ? 1 : 0) + (msg.userImageFilenames?.count ?? 0)
        }
        let convo2ImageCount = convo2.messages.reduce(0) { count, msg in
            count + (msg.imageFilename != nil ? 1 : 0) + (msg.userImageFilenames?.count ?? 0)
        }

        if convo1ImageCount != convo2ImageCount {
            return convo1ImageCount > convo2ImageCount
        }

        // If everything is equal, keep convo1 (arbitrary but consistent)
        return true
    }
    
public func load() {
    var allConversations: [Conversation] = []
    
    // Load from main file
    if let mainConvos = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) {
        allConversations.append(contentsOf: mainConvos)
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
                // print("Loaded \(convos.count) conversations from versioned file: \(fileURL.lastPathComponent)")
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
                // print("📝 MERGE: Replacing conversation \(convo.id) (had \(existing.messages.count) messages, now has \(convo.messages.count) messages)")
                uniqueConversations[convo.id] = convo
            } else {
                print("📝 MERGE: Keeping existing conversation \(convo.id) with \(existing.messages.count) messages (incoming had \(convo.messages.count))")
            }
        } else {
            uniqueConversations[convo.id] = convo
        }
    }
    
    self.conversations = Array(uniqueConversations.values)
        .sorted { $0.lastAccessed > $1.lastAccessed }  // Sort by most recently accessed

    // print("Merged \(allConversations.count) conversations into \(self.conversations.count) unique ones")
    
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
                // print("Deleted versioned file: \(fileURL.lastPathComponent)")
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
        save()
    }
    
    public func remove(_ conversation: Conversation) {
        // Clean up any associated images before removing conversation
        cleanupConversationImages(conversation)

        // Handle private conversations separately
        if conversation.isPrivate {
            removePrivateConversation(conversation)
            return
        }

        // Track deleted ID to prevent resurrection during merge
        deletedConversationIDs.insert(conversation.id)

        if let cid = current?.id, cid == conversation.id {
           if conversations.count > 1 {
               current = conversations.first(where: { $0.id != conversation.id })
           } else {
               add(Conversation())
               return // add() will save for us
           }
        }
        self.conversations.removeAll { $0.id == conversation.id }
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

        print("🐛 [ChatModel.update] Called with lastViewedMediaIndex = \(inputConvo.lastViewedMediaIndex?.description ?? "nil")")

        // Use a mutable copy of the input conversation
        var convo = inputConvo

        // Update timestamp to track modification
        convo.lastModified = Date()

        // Update private conversation
        if convo.isPrivate {
            if let index = self.privateConversations.firstIndex(where: { $0.id == convo.id }) {
                print("🐛 [ChatModel.update] Before update array: privateConversations[\(index)].lastViewedMediaIndex = \(self.privateConversations[index].lastViewedMediaIndex?.description ?? "nil")")
                self.privateConversations[index] = convo
                print("🐛 [ChatModel.update] After update array: privateConversations[\(index)].lastViewedMediaIndex = \(self.privateConversations[index].lastViewedMediaIndex?.description ?? "nil")")
                privateConversationsNeedSave = true
                if let currentId = current?.id, currentId == convo.id {
                    print("🐛 [ChatModel.update] Setting current (private), lastViewedMediaIndex = \(convo.lastViewedMediaIndex?.description ?? "nil")")
                    current = convo
                }
            }
        } else {
            // Update regular conversation
            if let index = self.conversations.firstIndex(where: { $0.id == convo.id}) {
                print("🐛 [ChatModel.update] Before update array: conversations[\(index)].lastViewedMediaIndex = \(self.conversations[index].lastViewedMediaIndex?.description ?? "nil")")
                self.conversations[index] = convo
                print("🐛 [ChatModel.update] After update array: conversations[\(index)].lastViewedMediaIndex = \(self.conversations[index].lastViewedMediaIndex?.description ?? "nil")")
                if let currentId = current?.id, currentId == convo.id {
                    print("🐛 [ChatModel.update] Setting current (regular), lastViewedMediaIndex = \(convo.lastViewedMediaIndex?.description ?? "nil")")
                    current = convo
                }
            }
        }
        save()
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
                save()
            }
        }
    }
    
    public func save(_ removal: Bool = false, _ addition: Bool = false, _ update: Bool = false) {
        // Debounce saves to avoid running during Combine observation chains
        // This prevents memory corruption when @Published arrays are accessed during callbacks
        pendingSaveArgs = (removal, addition, update)

        // Cancel any pending save task
        saveDebounceTask?.cancel()

        // Schedule the actual save to run after current run loop iteration completes
        saveDebounceTask = Task { @MainActor [weak self] in
            // Debounce saves aggressively to reduce I/O churn
            // Only save after user stops making changes for 3 seconds
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds

            guard !Task.isCancelled else { return }
            self?.performSave()
        }
    }

    private func performSave() {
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
        let diskConversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) ?? []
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

        // Then merge in-memory conversations, preferring newer versions
        for memConvo in memoryConversations {
            if let diskConvo = mergedConversations[memConvo.id] {
                // Conversation exists in both - use timestamp and content to decide
                if memConvo.lastModified > diskConvo.lastModified {
                    // print("💾 SAVE: In-memory version of \(memConvo.id) is newer (\(memConvo.lastModified) > \(diskConvo.lastModified))")
                    mergedConversations[memConvo.id] = memConvo
                } else if memConvo.lastModified < diskConvo.lastModified {
                    // print("💾 SAVE: Disk version of \(diskConvo.id) is newer (\(diskConvo.lastModified) > \(memConvo.lastModified))")
                    // Keep disk version
                } else {
                    // Same timestamp - prefer the one with more content
                    if hasMoreContent(memConvo, diskConvo) {
                        // print("💾 SAVE: Same timestamp, in-memory has more content for \(memConvo.id)")
                        mergedConversations[memConvo.id] = memConvo
                    } else {
                        // print("💾 SAVE: Same timestamp, disk has more content for \(diskConvo.id)")
                    }
                }
            } else {
                // New conversation only in memory
                // print("💾 SAVE: New conversation from memory: \(memConvo.id)")
                mergedConversations[memConvo.id] = memConvo
            }
        }

        // Create the sorted array as a local copy first
        var sortedConversations = Array(mergedConversations.values).sorted { $0.lastAccessed > $1.lastAccessed }
        // print("💾 SAVE: After merge, have \(sortedConversations.count) total conversations (sorted by lastAccessed)")

        // Update current conversation from merged array if it exists
        if let currentID = current?.id {
            if let mergedCurrent = sortedConversations.first(where: { $0.id == currentID }) {
                // print("🐛 [ChatModel.save] Refreshing current from merged array, lastViewedMediaIndex: \(current?.lastViewedMediaIndex?.description ?? "nil") -> \(mergedCurrent.lastViewedMediaIndex?.description ?? "nil")")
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

    /// Track if we've created a backup this session
    private static var backupCreatedThisSession = false

    /// Creates a backup of conversations.json before overwriting (once per session)
    private func createBackupBeforeSaving() {
        // Only backup once per session to avoid excessive I/O
        guard !ChatModel.backupCreatedThisSession else { return }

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
                // print("💾 Created backup: conversations.json.backup")
                ChatModel.backupCreatedThisSession = true
            } catch {
                print("⚠️ Failed to create backup: \(error)")
            }
        }
    }

    // MARK: - Private Conversations Management

    private func loadPrivateConversations() -> [Conversation] {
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
                    try encryptedData.write(to: privateConversationsURL)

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

    private func savePrivateConversations() {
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
            FileManager.default.createFile(atPath: privateConversationsURL.path, contents: nil, attributes: nil)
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

    private func savePrivateConversationsWithMerge() {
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
                // print("🐛 [ChatModel.savePrivate] Refreshing current from merged array, lastViewedMediaIndex: \(current?.lastViewedMediaIndex?.description ?? "nil") -> \(mergedCurrent.lastViewedMediaIndex?.description ?? "nil")")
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
            FileManager.default.createFile(atPath: privateConversationsURL.path, contents: nil, attributes: nil)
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

    public func addPrivateConversation() {
        var newConversation = Conversation()
        newConversation.isPrivate = true
        privateConversations.insert(newConversation, at: 0)
        current = newConversation
        privateConversationsNeedSave = true
        save()
    }

    public func removePrivateConversation(_ conversation: Conversation) {
        cleanupConversationImages(conversation)

        // Track deleted ID to prevent resurrection during merge
        deletedPrivateConversationIDs.insert(conversation.id)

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
        save()
    }

    public func selectPrivateConversation(_ conversation: Conversation) {
        if let index = self.privateConversations.firstIndex(where: { $0.id == conversation.id }) {
            var updatedConvo = self.privateConversations[index]
            updatedConvo.lastAccessed = Date()
            self.privateConversations[index] = updatedConvo
            self.current = updatedConvo
            self.privateConversations.move(updatedConvo, to: 0)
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
