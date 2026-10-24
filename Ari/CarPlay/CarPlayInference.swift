//
//  CarPlayInference.swift
//  Ari
//
//  Live model access for the CarPlay voice loop. It rides the same router the
//  Apple Watch relay and App Intents use (IntentModelRouter), so every
//  provider Ari supports — Apple Intelligence, on-device MLX, Ollama
//  (including over the tailnet), a custom OpenAI-compatible endpoint, and the
//  hosted APIs — already works, with the same Fortress Mode gates. There are
//  NO tools here: no file access, no commands, no Remote Dispatch. A driver
//  gets words, and only words.
//

#if os(iOS)
import Foundation
import UIKit

@MainActor
final class CarPlayLiveInference: CarPlayInferring {
    private let store = CarPlayConversationStore()

    /// Whether on-device MLX/Metal may run right now. Conservative: iOS kills
    /// the process on GPU work from a backgrounded app, and a locked iPhone —
    /// the normal state when driving with CarPlay — is the case we cannot
    /// prove safe, so Metal-bound models are only used while Ari is the active
    /// app on an unlocked phone.
    static func canRunMetal() -> Bool {
        let app = UIApplication.shared
        return app.applicationState == .active && app.isProtectedDataAvailable
    }

    func answer(_ utterance: String) async throws -> String {
        let source = ModelCatalog.liveSource
        let catalog = ModelCatalog.entities(from: source)
        let defaultID = ModelCatalog.defaultEntity(from: source)?.id
        let preferredID = UserDefaults.standard.string(forKey: CarPlayVoicePolicy.preferredModelDefaultsKey)

        guard let entity = CarPlayVoicePolicy.chooseModel(
            catalog: catalog,
            preferredID: preferredID,
            defaultID: defaultID,
            requiresMetal: { MetalBackgroundGuard.requiresInAppMetal($0) },
            canRunMetal: Self.canRunMetal()
        ) else {
            throw AriIntentError.message(CarPlayVoicePolicy.noModelMessage)
        }

        let resolved = IntentModelRouter.resolve(entity)
        // Second line of defense, shared with the watch relay: never let a
        // Metal-bound provider run while the app is backgrounded.
        try MetalBackgroundGuard.assertForegroundIfMetal(resolved.provider)

        let reply = try await IntentModelRouter.respond(
            to: CarPlayVoicePolicy.decorate(utterance),
            model: resolved,
            history: store.recentHistory(),
            maxTokens: CarPlayVoicePolicy.maxOutputTokens
        )
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AriIntentError.message("Ari didn't get an answer back. Try asking again.")
        }
        store.appendExchange(question: utterance, response: trimmed, model: resolved)
        return trimmed
    }
}

// MARK: - Conversation store

/// A dedicated regular "CarPlay" conversation, so voice exchanges show up in
/// the iPhone chat list (synced like any other) without landing in whatever
/// chat is open. Never private: like the watch and Shortcuts, the car stays
/// outside the biometric gate, so it can neither read nor write a private
/// conversation.
@MainActor
final class CarPlayConversationStore {
    static let title = "CarPlay"
    static let storedIDDefaultsKey = "CarPlayConversationID"

    private var storedID: UUID? {
        get {
            UserDefaults.standard.string(forKey: Self.storedIDDefaultsKey).flatMap(UUID.init(uuidString:))
        }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: Self.storedIDDefaultsKey)
        }
    }

    private func existingConversation() -> Conversation? {
        let regular = ChatModel.shared.conversations.filter { !$0.isPrivate }
        if let storedID, let match = regular.first(where: { $0.id == storedID }) {
            return match
        }
        return regular.first(where: { $0.title == Self.title })
    }

    func recentHistory() -> [Chat] {
        guard let conversation = existingConversation() else { return [] }
        return Array(conversation.history.suffix(CarPlayVoicePolicy.historyCap))
    }

    func appendExchange(question: String, response: String, model: IntentModelRouter.ResolvedModel) {
        let id: UUID
        if let existing = existingConversation() {
            id = existing.id
        } else {
            var conversation = Conversation()
            conversation.title = Self.title
            conversation.isPrivate = false
            ChatModel.shared.add(conversation)
            // add() may reuse an existing empty conversation; whatever became
            // current is the one to own and rename (same dance as the watch).
            guard var created = ChatModel.shared.current, !created.isPrivate else { return }
            created.title = Self.title
            ChatModel.shared.update(created)
            id = created.id
        }
        storedID = id
        IntentConversationWriter.append(question: question, response: response, model: model, to: id)
    }
}
#endif
