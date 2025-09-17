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
}

class ChatModel: ObservableObject {
    static let shared = ChatModel()

    @Published var conversations: [Conversation] = []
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

    private init() {
        self.conversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) ?? []
        if self.conversations.isEmpty {
            add(Conversation())
        } else {
            current = self.conversations.first
        }
    }
    
    deinit {
        save()
    }
    
    public func load() {
        // First try to load from the main file
        var loadedConversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self)
        
        // If that fails or is empty, check for iCloud versioned files
        if loadedConversations == nil || loadedConversations?.isEmpty == true {
            loadedConversations = loadFromLatestVersion()
        }
        
        self.conversations = loadedConversations ?? []
        
        if conversations.isEmpty {
            self.conversations.insert(Conversation(), at: 0)
            self.current = self.conversations.first
            save()
        } else if current == nil {
            // Set current to first conversation if not set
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

        print("💾 CHATMODEL: After add - current conversation ID: \(current?.id.uuidString ?? "nil")")
        save()
    }
    
    public func remove(_ conversation: Conversation) {
        // Clean up any associated images before removing conversation
        cleanupConversationImages(conversation)
        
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
            // Clean up AI-generated images
            if let imageURL = message.imageURL,
               imageURL.isFileURL,
               FileManager.default.fileExists(atPath: imageURL.path) {
                do {
                    try FileManager.default.removeItem(at: imageURL)
                    print("Deleted AI-generated image: \(imageURL.lastPathComponent)")
                } catch {
                    print("Error deleting AI-generated image: \(error)")
                }
            }
            
            // Clean up user-provided images
            if let userImageURL = message.userImageURL,
               userImageURL.isFileURL,
               FileManager.default.fileExists(atPath: userImageURL.path) {
                do {
                    try FileManager.default.removeItem(at: userImageURL)
                    print("Deleted user image: \(userImageURL.lastPathComponent)")
                } catch {
                    print("Error deleting user image: \(error)")
                }
            }
        }
    }
    
    public func update(_ conversation: Conversation?) {
        guard let convo = conversation else {
            print("💾 CHATMODEL: update() called with nil conversation!")
            return
        }
        if let index = self.conversations.firstIndex(where: { $0.id == convo.id}) {
            print("💾 CHATMODEL: Updating conversation at index \(index), messages: \(convo.messages.count)")
            print("💾 CHATMODEL: Conversation being updated ID: \(convo.id)")
            print("💾 CHATMODEL: Current conversation ID: \(current?.id.uuidString ?? "nil")")
            self.conversations[index] = convo
            // Also update current if it's the same conversation
            if let currentId = current?.id, currentId == convo.id {
                current = convo
                print("💾 CHATMODEL: Updated current conversation - now has \(convo.messages.count) messages")
            } else {
                print("💾 CHATMODEL: WARNING - Updated conversation is not the current one!")
                print("💾 CHATMODEL: Current has \(current?.messages.count ?? 0) messages")
            }
        } else {
            print("💾 CHATMODEL: WARNING - Could not find conversation to update!")
        }
        print("💾 CHATMODEL: Calling save() from update()")
        save()
    }
    
    public func select(_ conversation: Conversation) {
        self.current = self.conversations.first(where: { $0.id == conversation.id})
//        print("Conversation Title: \(String(describing: self.current?.title))")
//        print("Conversation History: \(String(describing: self.current?.history.count))")
//        print("Conversation Messages: \(String(describing: self.current?.messages.count))")
        self.conversations.move(conversation, to: 0)
        save()
    }
    
    public func save(_ removal: Bool = false, _ addition: Bool = false, _ update: Bool = false) {
        print("💾 CHATMODEL: save() called - total conversations: \(conversations.count)")
        if let current = current {
            print("💾 CHATMODEL: Current conversation has \(current.messages.count) messages")
            print("💾 CHATMODEL: Current messages: \(current.messages.map { "\($0.isCurrentUser ? "USER" : "AI"): '\($0.content.prefix(15))...'" })")
        }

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

        print("💾 CHATMODEL: Storing to conversations.json...")
        Storage.store(conversations, to: .cloud, as: "conversations.json")
        print("💾 CHATMODEL: Storage.store() completed")

        // Don't call load() here as it overwrites current in-memory changes
        // Instead, let iCloud sync handle consistency in the background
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
