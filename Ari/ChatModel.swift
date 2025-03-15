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
}

class ChatModel: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var current: Conversation?
    init() {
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
        self.conversations = Storage.retrieve("conversations.json", from: .cloud, as: [Conversation].self) ?? []
        if conversations.isEmpty {
            self.conversations.insert(Conversation(), at: 0)
            self.current = self.conversations.first
            save()
       }
    }
    
    public func add(_ conversation: Conversation) {
        load()
        self.conversations.insert(conversation, at: 0)
        self.current = conversation
        save()
    }
    
    public func remove(_ conversation: Conversation) {
        load()
        if let cid = current?.id, cid == conversation.id {
           if conversations.count > 1 {
               current = conversations.first(where: { $0.id != conversation.id })
           } else {
               add(Conversation())
           }
        }
        self.conversations.removeAll { $0.id == conversation.id }
        save()
    }
    
    public func update(_ conversation: Conversation?) {
        load()
        guard let convo = conversation else { return }
        if let index = self.conversations.firstIndex(where: { $0.id == convo.id}) {
            self.conversations[index] = convo
        }
//        print("Conversation Title: \(convo.title)")
//        print("Conversation History: \(convo.history.count)")
//        print("Conversation Messages: \(convo.messages.count)")
        save()
    }
    
    public func select(_ conversation: Conversation) {
        load()
        self.current = self.conversations.first(where: { $0.id == conversation.id})
//        print("Conversation Title: \(String(describing: self.current?.title))")
//        print("Conversation History: \(String(describing: self.current?.history.count))")
//        print("Conversation Messages: \(String(describing: self.current?.messages.count))")
        self.conversations.move(conversation, to: 0)
        save()
    }
    
    public func save(_ removal: Bool = false, _ addition: Bool = false, _ update: Bool = false) {
        Storage.store(conversations, to: .cloud, as: "conversations.json")
        load()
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
