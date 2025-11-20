//
//  ChatModel.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//

import Foundation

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

    // Store last used model for this conversation
    var lastUsedProvider: ModelProvider?
    var lastUsedModel: String?

    // Privacy flag for encrypted conversations
    var isPrivate: Bool = false

    // Timestamp for multi-device sync conflict resolution
    var lastModified: Date = Date()

    // Timestamp for most-recently-accessed sorting
    var lastAccessed: Date = Date()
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

class ChatModel: ObservableObject {
    static let shared = ChatModel()

    @Published var conversations: [Conversation] = []
    @Published var privateConversations: [Conversation] = []
    @Published var current: Conversation? {
        didSet {
            if let newID = current?.id, let oldID = oldValue?.id, newID != oldID {
                print("🔄 CHATMODEL: Current conversation changed from \(oldID) to \(newID)")
                print("🔄 CHATMODEL: New conversation has \(current?.messages.count ?? 0) messages")
            } else if current?.id != oldValue?.id {
                print("🔄 CHATMODEL: Current conversation set to \(current?.id.uuidString ?? "nil")")
                print("🔄 CHATMODEL: Conversation has \(current?.messages.count ?? 0) messages")
            }
        }
    }
    @Published var isPrivateSectionUnlocked: Bool = false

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

            // Try to load existing conversations with current format
            if let conversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) {
                print("🔍 MIGRATION: Successfully decoded conversations.json with \(conversations.count) conversations")
                if !conversations.isEmpty {
                    print("✅ Loaded \(conversations.count) conversations from conversations.json")
                    return conversations
                } else {
                    print("⚠️ conversations.json exists but is empty - will attempt migration")
                }
            } else {
                print("⚠️ conversations.json exists but failed to decode with current format")

                // Try to decode with old format (before isPrivate field was added)
                if let data = try? Data(contentsOf: conversationsURL),
                   let oldConversations = try? JSONDecoder().decode([ConversationV1].self, from: data) {
                    print("✅ MIGRATION: Successfully decoded with old format (V1) - found \(oldConversations.count) conversations")

                    // Convert old format to new format
                    let migratedConversations = oldConversations.map { oldConvo -> Conversation in
                        return Conversation(
                            id: oldConvo.id,
                            title: oldConvo.title,
                            messages: oldConvo.messages,
                            history: oldConvo.history,
                            lastUsedProvider: oldConvo.lastUsedProvider,
                            lastUsedModel: oldConvo.lastUsedModel,
                            isPrivate: false  // Old conversations were not private
                        )
                    }

                    // Save in new format
                    print("💾 MIGRATION: Saving \(migratedConversations.count) conversations in new format")
                    Storage.store(migratedConversations, to: .cloud, as: "conversations.json")

                    return migratedConversations
                } else {
                    print("❌ MIGRATION: Failed to decode with old format too - will attempt backup/versioned file migration")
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

        return migratedConversations
    }
    
    deinit {
        save()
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
        print("💾 CHATMODEL: add() called - new conversation ID: \(conversation.id)")
        print("💾 CHATMODEL: Current conversation ID before add: \(current?.id.uuidString ?? "nil")")
        print("💾 CHATMODEL: Current conversation has \(current?.messages.count ?? 0) messages")

        // Check if current conversation has any user messages
        let hasUserMessages = current?.messages.contains { $0.isCurrentUser } ?? false
        print("💾 CHATMODEL: Current conversation has user messages: \(hasUserMessages)")

        // Allow new conversation creation - this method is typically called by user actions
        // The race condition protection is now handled at the message processing level

        // Only merge empty conversations if the current conversation is also empty
        // This prevents switching to an empty conversation while actively using another one
        let currentIsEmpty = current?.messages.count == 1 &&
                            current?.messages.first?.content == defaultMessage.content &&
                            current?.history.isEmpty == true
        print("💾 CHATMODEL: Current conversation is empty: \(currentIsEmpty)")

        // Handle private conversations separately
        if conversation.isPrivate {
            if currentIsEmpty,
               let existingEmpty = self.privateConversations.first(where: { convo in
                convo.messages.count == 1 && convo.messages.first?.content == defaultMessage.content && convo.history.isEmpty
            }) {
                print("💾 CHATMODEL: Using existing empty private conversation: \(existingEmpty.id)")
                self.current = existingEmpty
            } else {
                print("💾 CHATMODEL: Creating new private conversation: \(conversation.id)")
                self.privateConversations.insert(conversation, at: 0)
                self.current = conversation
            }
        } else {
            if currentIsEmpty,
               let existingEmpty = self.conversations.first(where: { convo in
                // Consider a conversation empty if it only has the default message
                convo.messages.count == 1 && convo.messages.first?.content == defaultMessage.content && convo.history.isEmpty
            }) {
                // Use the existing empty conversation instead of creating new
                print("💾 CHATMODEL: Using existing empty conversation: \(existingEmpty.id)")
                self.current = existingEmpty
            } else {
                // No empty conversation exists, or current conversation has content - create new one
                print("💾 CHATMODEL: Creating new conversation: \(conversation.id)")
                self.conversations.insert(conversation, at: 0)
                self.current = conversation
            }
        }

        print("💾 CHATMODEL: After add - current conversation ID: \(current?.id.uuidString ?? "nil")")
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
        guard var convo = conversation else { return }

        // Update timestamp to track modification
        convo.lastModified = Date()

        // Update private conversation
        if convo.isPrivate {
            if let index = self.privateConversations.firstIndex(where: { $0.id == convo.id }) {
                self.privateConversations[index] = convo
                if let currentId = current?.id, currentId == convo.id {
                    current = convo
                }
            }
        } else {
            // Update regular conversation
            if let index = self.conversations.firstIndex(where: { $0.id == convo.id}) {
                self.conversations[index] = convo
                if let currentId = current?.id, currentId == convo.id {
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
        print("💾 SAVE: Starting save operation...")

        // CRITICAL: Load latest from disk first to avoid overwriting changes from other devices
        let diskConversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) ?? []
        print("💾 SAVE: Loaded \(diskConversations.count) conversations from disk")
        print("💾 SAVE: Current in-memory has \(conversations.count) conversations")

        // Merge disk and in-memory conversations
        var mergedConversations: [UUID: Conversation] = [:]

        // First, add all disk conversations
        for diskConvo in diskConversations {
            mergedConversations[diskConvo.id] = diskConvo
        }

        // Then merge in-memory conversations, preferring newer versions
        for memConvo in self.conversations {
            if let diskConvo = mergedConversations[memConvo.id] {
                // Conversation exists in both - use timestamp and content to decide
                if memConvo.lastModified > diskConvo.lastModified {
                    print("💾 SAVE: In-memory version of \(memConvo.id) is newer (\(memConvo.lastModified) > \(diskConvo.lastModified))")
                    mergedConversations[memConvo.id] = memConvo
                } else if memConvo.lastModified < diskConvo.lastModified {
                    print("💾 SAVE: Disk version of \(diskConvo.id) is newer (\(diskConvo.lastModified) > \(memConvo.lastModified))")
                    // Keep disk version
                } else {
                    // Same timestamp - prefer the one with more content
                    if hasMoreContent(memConvo, diskConvo) {
                        print("💾 SAVE: Same timestamp, in-memory has more content for \(memConvo.id)")
                        mergedConversations[memConvo.id] = memConvo
                    } else {
                        print("💾 SAVE: Same timestamp, disk has more content for \(diskConvo.id)")
                    }
                }
            } else {
                // New conversation only in memory
                print("💾 SAVE: New conversation from memory: \(memConvo.id)")
                mergedConversations[memConvo.id] = memConvo
            }
        }

        // Update in-memory conversations with merged result
        self.conversations = Array(mergedConversations.values)
        print("💾 SAVE: After merge, have \(self.conversations.count) total conversations")

        // Clean up duplicate empty conversations before saving
        var seenEmptyConversation = false
        self.conversations = self.conversations.filter { convo in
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

        // Create backup before saving (for migration safety)
        createBackupBeforeSaving()

        print("💾 CHATMODEL: Storing \(conversations.count) conversations to conversations.json...")
        Storage.store(conversations, to: .cloud, as: "conversations.json")
        print("💾 CHATMODEL: Storage.store() completed")

        // Save private conversations encrypted (with same merge logic)
        savePrivateConversationsWithMerge()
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
            let conversations = try JSONDecoder().decode([Conversation].self, from: decryptedData)
            print("Loaded \(conversations.count) private conversations")
            return conversations
        } catch {
            print("Error loading private conversations: \(error)")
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
        print("💾 SAVE PRIVATE: Starting save operation for private conversations...")
        let cloudURL = Storage.getCloudURL()
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        // Load existing private conversations from disk
        var diskPrivateConversations: [Conversation] = []
        if FileManager.default.fileExists(atPath: privateConversationsURL.path) {
            do {
                let encryptedData = try Data(contentsOf: privateConversationsURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)
                diskPrivateConversations = try JSONDecoder().decode([Conversation].self, from: decryptedData)
                print("💾 SAVE PRIVATE: Loaded \(diskPrivateConversations.count) private conversations from disk")
            } catch {
                print("💾 SAVE PRIVATE: Error loading private conversations: \(error)")
            }
        }

        // Merge disk and in-memory private conversations
        var mergedPrivateConversations: [UUID: Conversation] = [:]

        // First, add all disk conversations
        for diskConvo in diskPrivateConversations {
            mergedPrivateConversations[diskConvo.id] = diskConvo
        }

        // Then merge in-memory conversations, preferring newer versions
        for memConvo in self.privateConversations {
            if let diskConvo = mergedPrivateConversations[memConvo.id] {
                // Conversation exists in both - use timestamp and content to decide
                if memConvo.lastModified > diskConvo.lastModified {
                    print("💾 SAVE PRIVATE: In-memory version of \(memConvo.id) is newer")
                    mergedPrivateConversations[memConvo.id] = memConvo
                } else if memConvo.lastModified < diskConvo.lastModified {
                    print("💾 SAVE PRIVATE: Disk version of \(diskConvo.id) is newer")
                    // Keep disk version
                } else {
                    // Same timestamp - prefer the one with more content
                    if hasMoreContent(memConvo, diskConvo) {
                        mergedPrivateConversations[memConvo.id] = memConvo
                    }
                }
            } else {
                // New conversation only in memory
                print("💾 SAVE PRIVATE: New private conversation from memory: \(memConvo.id)")
                mergedPrivateConversations[memConvo.id] = memConvo
            }
        }

        // Update in-memory private conversations with merged result
        self.privateConversations = Array(mergedPrivateConversations.values)
        print("💾 SAVE PRIVATE: After merge, have \(self.privateConversations.count) total private conversations")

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

    public func addPrivateConversation() {
        var newConversation = Conversation()
        newConversation.isPrivate = true
        privateConversations.insert(newConversation, at: 0)
        current = newConversation
        save()
    }

    public func removePrivateConversation(_ conversation: Conversation) {
        cleanupConversationImages(conversation)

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
        save()
    }

    public func selectPrivateConversation(_ conversation: Conversation) {
        if let index = self.privateConversations.firstIndex(where: { $0.id == conversation.id }) {
            var updatedConvo = self.privateConversations[index]
            updatedConvo.lastAccessed = Date()
            self.privateConversations[index] = updatedConvo
            self.current = updatedConvo
            self.privateConversations.move(updatedConvo, to: 0)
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
            self.current = conversations.first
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
