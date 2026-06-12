//
//  PhoneWatchRelay.swift
//  Ari
//
//  iPhone side of the Apple Watch remote: receives prompts from the
//  watch over WCSession, routes them through IntentModelRouter (the SAME
//  single inference path App Intents use — model = current app
//  selection), appends the exchange to the dedicated "Apple Watch"
//  conversation, and streams the reply back as sequence-numbered chunks.
//
//  PRIVACY (enforced here, not on the watch):
//  - The watch can never read or target a conversation. It only ever
//    receives the answer to its own question. The exchange is written to
//    one dedicated REGULAR conversation (WatchConversationPolicy) — never
//    a private one, and IntentConversationWriter re-checks
//    AppIntentPrivacyPolicy.canTarget before writing.
//  - Fortress Mode active → the watch gets a refusal, no inference runs.
//  - Watch transcripts reach Spotlight only through ChatModel.update →
//    ConversationSpotlightIndexer.shouldIndex (the existing gate).
//
//  WatchRelayRouter and WatchConversationStore are platform-neutral and
//  fully mockable; only PhoneWatchSessionManager touches WCSession.
//

import Foundation
#if os(iOS)
import WatchConnectivity
#endif

// MARK: - Mockable seams

/// Inference seam. The live implementation routes through
/// IntentModelRouter; tests inject a stub so no model ever loads.
@MainActor
protocol WatchInferenceBackend {
    /// Responds to a prompt with the app's currently selected model.
    /// Returns the response text plus the model that produced it.
    func respond(to prompt: String, history: [Chat]) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String)
}

/// Conversation-persistence seam. The live implementation writes to the
/// dedicated "Apple Watch" conversation via ChatModel.
@MainActor
protocol WatchConversationWriting {
    /// Appends a question/answer exchange. Returns the conversation ID the
    /// exchange landed in (nil when persistence was not possible).
    func appendExchange(
        question: String,
        response: String,
        providerRawValue: String,
        modelID: String
    ) -> UUID?

    /// History (capped) to use as context for the next watch question.
    func recentHistory() -> [Chat]
}

// MARK: - Closure adapters (test seam)

/// Closure-driven WatchInferenceBackend. Declared in the app module so
/// test targets (built with different concurrency defaults) can mock the
/// backend without cross-module async-witness mismatches.
@MainActor
struct AnyWatchInferenceBackend: WatchInferenceBackend {
    let handler: @MainActor (String, [Chat]) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String)

    func respond(to prompt: String, history: [Chat]) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String) {
        try await handler(prompt, history)
    }
}

/// Closure-driven WatchConversationWriting — same rationale as above.
@MainActor
struct AnyWatchConversationWriter: WatchConversationWriting {
    let appendHandler: @MainActor (String, String, String, String) -> UUID?
    let historyHandler: @MainActor () -> [Chat]

    func appendExchange(
        question: String,
        response: String,
        providerRawValue: String,
        modelID: String
    ) -> UUID? {
        appendHandler(question, response, providerRawValue, modelID)
    }

    func recentHistory() -> [Chat] {
        historyHandler()
    }
}

// MARK: - Live inference backend

@MainActor
struct LiveWatchInferenceBackend: WatchInferenceBackend {
    func respond(to prompt: String, history: [Chat]) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String) {
        // nil → IntentModelRouter falls back to the app's current model
        // selection, exactly like an intent with no Model parameter.
        // MAIN-THREAD AUDIT: resolve() only reads app state (cheap, main).
        // IntentModelRouter.respond pushes the heavy local-MLX path (model
        // load + token generation) onto a DETACHED background task — see
        // IntentModelRouter.respondWithLocalModel — so awaiting it from
        // the main actor can never block the UI thread on inference.
        let resolved = IntentModelRouter.resolve(nil)
        let text = try await IntentModelRouter.respond(to: prompt, model: resolved, history: history)
        return (text, resolved.provider.rawValue, resolved.modelID, resolved.displayName)
    }
}

// MARK: - Live conversation store

/// Finds (or creates) the dedicated regular "Apple Watch" conversation and
/// appends watch exchanges to it through ChatModel, which handles
/// persistence, sync, and Spotlight re-indexing via the existing gate.
@MainActor
final class WatchConversationStore: WatchConversationWriting {
    static let storedIDDefaultsKey = "WatchRelayConversationID"

    /// Max history entries sent as context — keeps wrist exchanges fast.
    static let historyCap = 12

    private var storedID: UUID? {
        get {
            UserDefaults.standard.string(forKey: Self.storedIDDefaultsKey)
                .flatMap(UUID.init(uuidString:))
        }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: Self.storedIDDefaultsKey)
        }
    }

    /// Resolve the target conversation, creating it when needed.
    private func targetConversationID() -> UUID? {
        let snapshots = ChatModel.shared.conversations.map {
            (id: $0.id, title: $0.title, isPrivate: $0.isPrivate)
        }
        switch WatchConversationPolicy.choose(storedID: storedID, conversations: snapshots) {
        case .use(let id):
            storedID = id
            return id
        case .createNew:
            var conversation = Conversation()
            conversation.title = WatchConversationPolicy.title
            // Explicitly regular — the watch never touches private content.
            conversation.isPrivate = false
            ChatModel.shared.add(conversation)
            // add() may select an existing empty conversation instead of
            // inserting; whatever became current is the one we own. Rename
            // it so future watch questions find it by title too.
            if var created = ChatModel.shared.current, !created.isPrivate {
                created.title = WatchConversationPolicy.title
                ChatModel.shared.update(created)
                storedID = created.id
                return created.id
            }
            storedID = conversation.id
            return ChatModel.shared.conversations.first(where: { $0.id == conversation.id })?.id
        }
    }

    func appendExchange(
        question: String,
        response: String,
        providerRawValue: String,
        modelID: String
    ) -> UUID? {
        guard let conversationID = targetConversationID() else { return nil }
        let model = IntentModelRouter.ResolvedModel(
            provider: ModelProvider(rawValue: providerRawValue) ?? .local,
            modelID: modelID,
            displayName: modelID
        )
        // Reuses the intent writer — same canTarget defense-in-depth gate.
        IntentConversationWriter.append(
            question: question,
            response: response,
            model: model,
            to: conversationID
        )
        return conversationID
    }

    func recentHistory() -> [Chat] {
        let snapshots = ChatModel.shared.conversations.map {
            (id: $0.id, title: $0.title, isPrivate: $0.isPrivate)
        }
        guard case .use(let id) = WatchConversationPolicy.choose(storedID: storedID, conversations: snapshots),
              let conversation = ChatModel.shared.conversations.first(where: { $0.id == id }),
              !conversation.isPrivate else {
            return []
        }
        return Array(conversation.history.suffix(Self.historyCap))
    }
}

// MARK: - Router (pure request → chunks logic)

/// Turns one incoming watch request into the ordered chunk dictionaries to
/// send back. No WCSession types — fully unit testable.
@MainActor
final class WatchRelayRouter {
    private let backend: WatchInferenceBackend
    private let writer: WatchConversationWriting
    private let isFortressModeEnabled: () -> Bool
    private let maxChunkLength: Int

    init(
        backend: WatchInferenceBackend,
        writer: WatchConversationWriting,
        isFortressModeEnabled: @escaping () -> Bool = { FortressMode.shared.isEnabled },
        maxChunkLength: Int = WatchRelayChunker.defaultChunkLength
    ) {
        self.backend = backend
        self.writer = writer
        self.isFortressModeEnabled = isFortressModeEnabled
        self.maxChunkLength = maxChunkLength
    }

    static let fortressRefusal = "Fortress Mode is enabled on your iPhone, so Ari can't answer from the watch right now. You can change this in Ari's settings on iPhone."
    static let malformedMessage = "Ari couldn't read that request from the watch. Please try again."

    /// ACK-BEFORE-WORK orchestration for a live (sendMessage) question.
    /// Called synchronously on the WCSession delegate queue:
    ///   1. `ack` fires IMMEDIATELY — before any actor hop, history read,
    ///      persistence, or model work — so the watch's sendMessage reply
    ///      handler is satisfied no matter how long inference takes.
    ///   2. The request is then routed on the main actor and the reply
    ///      chunks stream through `send` as separate messages.
    /// Regression-tested in WatchRelayTests (recording mock backend
    /// asserts the ack strictly precedes inference start).
    nonisolated func handleLive(
        messageDictionary: [String: Any],
        ack: ([String: Any]) -> Void,
        send: @escaping (WatchRelayChunk) -> Void
    ) {
        ack(WatchRelayAckFrame.frame(for: messageDictionary))
        Task { @MainActor in
            let chunks = await self.handle(messageDictionary: messageDictionary)
            for chunk in chunks {
                send(chunk)
            }
        }
    }

    /// Process a raw WCSession message and return the reply chunks in
    /// send order.
    func handle(messageDictionary: [String: Any]) async -> [WatchRelayChunk] {
        guard let request = WatchRelayRequest(dictionary: messageDictionary) else {
            // No usable request ID → reply against a fresh ID so the watch
            // at least surfaces the error if it can correlate, else drops it.
            let id = (messageDictionary[WatchRelayKey.requestID] as? String)
                .flatMap(UUID.init(uuidString:)) ?? UUID()
            return WatchRelayChunker.chunks(
                requestID: id,
                responseText: Self.malformedMessage,
                isError: true,
                maxChunkLength: maxChunkLength
            )
        }
        return await handle(request: request)
    }

    func handle(request: WatchRelayRequest) async -> [WatchRelayChunk] {
        // Fortress Mode: clear refusal, no inference, nothing persisted.
        guard !isFortressModeEnabled() else {
            return WatchRelayChunker.chunks(
                requestID: request.id,
                responseText: Self.fortressRefusal,
                isError: true,
                maxChunkLength: maxChunkLength
            )
        }

        let history = writer.recentHistory()
        let decoratedPrompt = WatchPromptDecorator.decorate(request.prompt)

        do {
            let result = try await backend.respond(to: decoratedPrompt, history: history)
            // Persist the exchange with the UNdecorated question — the
            // brevity suffix is wire plumbing, not user content.
            let conversationID = writer.appendExchange(
                question: request.prompt,
                response: result.text,
                providerRawValue: result.providerRawValue,
                modelID: result.modelID
            )
            return WatchRelayChunker.chunks(
                requestID: request.id,
                responseText: result.text,
                conversationID: conversationID,
                modelName: result.displayName,
                maxChunkLength: maxChunkLength
            )
        } catch {
            let text = (error as? AriIntentError)?.errorDescription
                ?? "Ari hit an error answering from your iPhone: \(error.localizedDescription)"
            return WatchRelayChunker.chunks(
                requestID: request.id,
                responseText: text,
                isError: true,
                maxChunkLength: maxChunkLength
            )
        }
    }
}

#if os(iOS)

// MARK: - WCSession service (iOS only)

/// Phone-side WCSessionDelegate. Live questions arrive via
/// didReceiveMessage (the reply handler immediately acks, then chunks
/// stream back as separate messages); questions queued while the phone was
/// unreachable arrive via didReceiveUserInfo and are answered with queued
/// userInfo transfers.
final class PhoneWatchSessionManager: NSObject, WCSessionDelegate {
    static let shared = PhoneWatchSessionManager()

    private override init() {
        super.init()
    }

    /// Created once on the main actor in activate() (early in AriApp.init,
    /// before any WCSession callback can arrive) and read-only afterwards,
    /// so the WCSession delegate queue can reach it without a main-actor
    /// hop — the ack must never wait behind a busy launch-time main thread.
    private nonisolated(unsafe) var router: WatchRelayRouter?

    @MainActor
    func activate() {
        guard WCSession.isSupported() else { return }
        if router == nil {
            router = WatchRelayRouter(
                backend: LiveWatchInferenceBackend(),
                writer: WatchConversationStore()
            )
        }
        let session = WCSession.default
        session.delegate = self
        // Cold launch: activating here (AriApp.init) also drains any
        // transferUserInfo questions the watch queued while the app was
        // dead — they arrive through didReceiveUserInfo after activation.
        session.activate()
    }

    // MARK: WCSessionDelegate

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            print("⌚️ WatchRelay activation error: \(error.localizedDescription)")
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        // Re-activate after a watch switch.
        session.activate()
    }

    /// Live question (phone reachable). This delegate method is only
    /// invoked when the watch sent the message WITH a reply handler —
    /// the router acks through it immediately (ACK-BEFORE-WORK, on this
    /// delegate queue, before any main-actor hop), then streams the reply
    /// chunks back as separate messages.
    func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let router else {
            // Relay not registered (cannot happen after AriApp.init) —
            // still satisfy the reply handler so the watch isn't left
            // hanging; its timeout/retry state covers the rest.
            replyHandler(WatchRelayAckFrame.frame(for: message))
            return
        }
        router.handleLive(
            messageDictionary: message,
            ack: replyHandler,
            send: { [weak self] chunk in
                self?.send(chunk: chunk, via: session, preferLive: true)
            }
        )
    }

    /// Queued question (sent while the phone was unreachable). Answer with
    /// queued transfers so delivery survives the watch being out of range.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard userInfo[WatchRelayKey.type] as? String == WatchRelayMessageType.ask else { return }
        guard let router else { return }
        Task { @MainActor in
            let chunks = await router.handle(messageDictionary: userInfo)
            for chunk in chunks {
                self.send(chunk: chunk, via: session, preferLive: false)
            }
        }
    }

    private func send(chunk: WatchRelayChunk, via session: WCSession, preferLive: Bool) {
        let payload = chunk.dictionary
        if preferLive && session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                // Live delivery failed (watch went out of range mid-stream)
                // — fall back to a queued transfer so the answer survives.
                session.transferUserInfo(payload)
            }
        } else {
            session.transferUserInfo(payload)
        }
    }
}

#endif
