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
import os
#if os(iOS)
import WatchConnectivity
import UIKit
#endif

/// Unified-log channel for the watch relay request/response path so on-device
/// failures (image generation, conversation persistence) are debuggable from
/// Console.app without a debugger. subsystem com.blaineam.Ari, category relay.
enum WatchRelayLog {
    static let logger = Logger(subsystem: "com.blaineam.Ari", category: "watchRelay")
}

// MARK: - Mockable seams

/// Inference seam. The live implementation routes through
/// IntentModelRouter; tests inject a stub so no model ever loads.
@MainActor
protocol WatchInferenceBackend {
    /// Responds to a prompt. `requestedModelEntityID` is the model the
    /// watch picked ("<provider>::<modelID>"), or nil for the app's
    /// current selection. Returns the response text plus the model that
    /// actually produced it.
    func respond(to prompt: String, history: [Chat], requestedModelEntityID: String?) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String)
}

/// Image-generation seam (build 557). The live implementation routes
/// through IntentImagePipeline — the SAME provider fallback chain the
/// Generate Image shortcut uses; tests inject a stub so no network runs.
@MainActor
protocol WatchImageGenerationBackend {
    /// Generates an image for a prompt. Returns the (watch-sized) image
    /// bytes plus the provider that produced them.
    func generateImage(prompt: String) async throws
        -> (imageData: Data, providerRawValue: String, displayName: String)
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

    /// Appends an image-generation exchange — the prompt plus the generated
    /// image itself, so the iPhone conversation shows the same image the
    /// watch received (not just a "generated an image" note). `imageData` is
    /// the (downscaled) JPEG/PNG handed to the watch. Returns the
    /// conversation ID the exchange landed in (nil when not possible).
    func appendImageExchange(
        question: String,
        imageData: Data,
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
    let handler: @MainActor (String, [Chat], String?) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String)

    func respond(to prompt: String, history: [Chat], requestedModelEntityID: String?) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String) {
        try await handler(prompt, history, requestedModelEntityID)
    }
}

/// Closure-driven WatchImageGenerationBackend — same rationale as above.
@MainActor
struct AnyWatchImageGenerationBackend: WatchImageGenerationBackend {
    let handler: @MainActor (String) async throws
        -> (imageData: Data, providerRawValue: String, displayName: String)

    func generateImage(prompt: String) async throws
        -> (imageData: Data, providerRawValue: String, displayName: String) {
        try await handler(prompt)
    }
}

/// Closure-driven WatchConversationWriting — same rationale as above.
@MainActor
struct AnyWatchConversationWriter: WatchConversationWriting {
    let appendHandler: @MainActor (String, String, String, String) -> UUID?
    /// Optional image-exchange handler. Defaults to recording a text note via
    /// `appendHandler` so existing tests that only inject `appendHandler`
    /// keep working unchanged.
    var appendImageHandler: (@MainActor (String, Data, String, String) -> UUID?)?
    let historyHandler: @MainActor () -> [Chat]

    func appendExchange(
        question: String,
        response: String,
        providerRawValue: String,
        modelID: String
    ) -> UUID? {
        appendHandler(question, response, providerRawValue, modelID)
    }

    func appendImageExchange(
        question: String,
        imageData: Data,
        providerRawValue: String,
        modelID: String
    ) -> UUID? {
        if let appendImageHandler {
            return appendImageHandler(question, imageData, providerRawValue, modelID)
        }
        // Fallback for callers that didn't supply an image handler: record the
        // exchange as a text note so the conversation id is still returned.
        return appendHandler(question, "Generated an image with \(modelID).", providerRawValue, modelID)
    }

    func recentHistory() -> [Chat] {
        historyHandler()
    }
}

// MARK: - Background Metal guard (USER QA build 558 — ari.crash.background-relay)

/// The iPhone CANNOT submit Metal work while backgrounded (no background-GPU
/// entitlement on iPhone — DTS-confirmed; iOS kills the process the moment a
/// command buffer is committed). A watch-relay request that lands while Ari
/// is in the background therefore must NOT touch the local MLX engine: the
/// FIRST reference to `LLM` even lazily initializes the MLX Metal allocator
/// (`Memory.cacheLimit` setter → `mlx::core::metal::Device::Device()`), which
/// aborts in the background (see the Jun-11 crash: GPUEnum-queue abort in
/// `LLM.memoryPressureObserver` init). Remote/API providers are fine in the
/// background; only Metal-backed (local-MLX) inference is gated.
enum MetalBackgroundGuard {
    /// True only for providers whose response runs on the local MLX/Metal
    /// engine. `.appleIntelligence` uses the system Foundation Models process
    /// (no in-app Metal) WHEN available, and only falls back to local MLX when
    /// it is not — so it is Metal-bound exactly when that fallback would fire.
    @MainActor
    static func requiresInAppMetal(_ provider: ModelProvider) -> Bool {
        switch provider {
        case .local:
            return true
        case .appleIntelligence:
            let foundation = ChatBackendSelector.foundationModelsBackend()
            return !(foundation?.availability.isAvailable ?? false)
        default:
            return false
        }
    }

    /// Throws when the resolved provider would run in-app Metal while the app
    /// is backgrounded. The watch sees a clear "open Ari" message instead of
    /// the process being killed mid-request.
    @MainActor
    static func assertForegroundIfMetal(_ provider: ModelProvider) throws {
        #if os(iOS)
        guard requiresInAppMetal(provider) else { return }
        let state = UIApplication.shared.applicationState
        guard state != .background else {
            NSLog("⌚️ [WatchRelay] BLOCKED local-Metal inference while backgrounded (provider=%@) — iPhone can't run Metal in the background",
                  provider.rawValue)
            throw AriIntentError.message(
                "Ari runs this model on your iPhone's GPU, which can't run while Ari is in the background. Open Ari on your iPhone and ask again — or switch the watch to a cloud model in the model picker."
            )
        }
        #endif
    }
}

// MARK: - Live inference backend

@MainActor
struct LiveWatchInferenceBackend: WatchInferenceBackend {
    func respond(to prompt: String, history: [Chat], requestedModelEntityID: String?) async throws
        -> (text: String, providerRawValue: String, modelID: String, displayName: String) {
        // The watch's requested model is honored only while it is still in
        // the enabled catalog (WatchModelChoicePolicy) — a model disabled
        // between listing and request falls back to the app's current
        // selection, exactly like an intent with no Model parameter
        // (entity nil → IntentModelRouter.resolve default).
        // MAIN-THREAD AUDIT: resolve() only reads app state (cheap, main).
        // IntentModelRouter.respond pushes the heavy local-MLX path (model
        // load + token generation) onto a DETACHED background task — see
        // IntentModelRouter.respondWithLocalModel — so awaiting it from
        // the main actor can never block the UI thread on inference.
        let catalog = ModelCatalog.entities(from: ModelCatalog.liveSource)
        let chosenID = WatchModelChoicePolicy.choose(
            requestedID: requestedModelEntityID,
            availableIDs: catalog.map(\.id)
        )
        let entity = chosenID.flatMap { id in catalog.first(where: { $0.id == id }) }
        let resolved = IntentModelRouter.resolve(entity)
        // ari.crash.background-relay: never let a watch request fire in-app
        // Metal while the iPhone is backgrounded (process kill). Done BEFORE
        // any LLM reference so the MLX allocator is never even constructed.
        try MetalBackgroundGuard.assertForegroundIfMetal(resolved.provider)
        let text = try await IntentModelRouter.respond(to: prompt, model: resolved, history: history)
        return (text, resolved.provider.rawValue, resolved.modelID, resolved.displayName)
    }
}

/// Live image generation for the watch: the SAME IntentImagePipeline the
/// Generate Image shortcut uses (Draw Things → Grok → OpenAI → Gemini
/// fallback, Fortress-filtered, no model parameter), downscaled to a
/// watch-appropriate JPEG before the Bluetooth file transfer.
@MainActor
struct LiveWatchImageGenerationBackend: WatchImageGenerationBackend {
    /// Largest watch screens are ~500 px across — 800 px keeps a little
    /// zoom headroom while turning a multi-MB generation into a transfer
    /// that survives the watch's slow Bluetooth pipe.
    static let watchMaxPixelDimension = 800

    func generateImage(prompt: String) async throws
        -> (imageData: Data, providerRawValue: String, displayName: String) {
        let raw = try await IntentImagePipeline.runRaw(prompt: prompt, inputImages: [], entity: nil)
        // Downscale + JPEG re-encode; if normalization can't read the
        // bytes (exotic provider output) fall back to the original data —
        // transferFile carries any size, just more slowly.
        let watchData = (try? IntentImageNormalizer.normalizeForUpload(
            raw.data,
            format: .jpeg,
            maxDimension: Self.watchMaxPixelDimension
        )) ?? raw.data
        return (watchData, raw.provider.rawValue, raw.displayName)
    }
}

// MARK: - Model list provider (phone side)

/// Builds the model-list reply for the watch picker from the live catalog:
/// the SAME enabled-chat-model list (Fortress-filtered) the Shortcuts
/// model picker offers, plus the app's current selection as the default.
@MainActor
enum WatchModelCatalogProvider {
    static func modelListReply() -> [String: Any] {
        let entities = ModelCatalog.entities(from: ModelCatalog.liveSource)
        let models = entities.map { WatchRelayModelInfo(id: $0.id, displayName: $0.displayName) }
        let defaultID = ModelCatalog.defaultEntity(from: ModelCatalog.liveSource)?.id
        return WatchModelListMessage.reply(
            models: models,
            defaultModelID: defaultID,
            canGenerateImages: canGenerateImages()
        )
    }

    /// True when the SAME provider resolution the watch image path uses
    /// (IntentImagePipeline fallback chain, Fortress-filtered) can resolve a
    /// configured provider — i.e. an image request from the watch can
    /// actually start. The watch hides its generate-image button otherwise
    /// (USER QA build 558: the button failed instantly on phones with no
    /// image provider configured).
    static func canGenerateImages() -> Bool {
        (try? IntentImagePipeline.resolveProvider(nil, editing: false)) != nil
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
        // Prefer the chat the user is looking at right now (when regular) so
        // watch prompts + replies appear where the iPhone shows them.
        let currentID = ChatModel.shared.current.flatMap { $0.isPrivate ? nil : $0.id }
        switch WatchConversationPolicy.choose(currentID: currentID, storedID: storedID, conversations: snapshots) {
        case .use(let id):
            // Only update the stored "Apple Watch" id when we landed on the
            // dedicated watch conversation — NOT when we piggybacked on the
            // user's current chat (that would hijack the next session's home).
            if snapshots.first(where: { $0.id == id })?.title == WatchConversationPolicy.title {
                storedID = id
            }
            WatchRelayLog.logger.info("relay targeting existing conversation \(id, privacy: .public)")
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
        guard let conversationID = targetConversationID() else {
            WatchRelayLog.logger.error("relay could not resolve a conversation to persist a text exchange")
            return nil
        }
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
        WatchRelayLog.logger.info("relay persisted text exchange to conversation \(conversationID, privacy: .public)")
        return conversationID
    }

    func appendImageExchange(
        question: String,
        imageData: Data,
        providerRawValue: String,
        modelID: String
    ) -> UUID? {
        guard let conversationID = targetConversationID() else {
            WatchRelayLog.logger.error("relay could not resolve a conversation to persist an image exchange")
            return nil
        }
        let model = IntentModelRouter.ResolvedModel(
            provider: ModelProvider(rawValue: providerRawValue) ?? .local,
            modelID: modelID,
            displayName: modelID
        )
        let saved = IntentConversationWriter.appendImage(
            question: question,
            imageData: imageData,
            model: model,
            to: conversationID
        )
        WatchRelayLog.logger.info("relay persisted image exchange to conversation \(conversationID, privacy: .public) (image saved=\(saved, privacy: .public))")
        return conversationID
    }

    func recentHistory() -> [Chat] {
        let snapshots = ChatModel.shared.conversations.map {
            (id: $0.id, title: $0.title, isPrivate: $0.isPrivate)
        }
        let currentID = ChatModel.shared.current.flatMap { $0.isPrivate ? nil : $0.id }
        guard case .use(let id) = WatchConversationPolicy.choose(currentID: currentID, storedID: storedID, conversations: snapshots),
              let conversation = ChatModel.shared.conversations.first(where: { $0.id == id }),
              !conversation.isPrivate else {
            return []
        }
        return Array(conversation.history.suffix(Self.historyCap))
    }
}

// MARK: - Router (pure request → reply logic)

/// What the phone sends back for one watch request: text/error answers as
/// ordered chunk frames, image answers as file-transfer payloads.
enum WatchRelayOutcome {
    case chunks([WatchRelayChunk])
    /// Generated image + the transferFile metadata correlating it back to
    /// its request (WatchImageFileMetadata framing).
    case imageFile(imageData: Data, metadata: [String: Any])
}

/// Turns one incoming watch request into the reply to send back. No
/// WCSession types — fully unit testable.
@MainActor
final class WatchRelayRouter {
    private let backend: WatchInferenceBackend
    private let imageBackend: WatchImageGenerationBackend
    private let writer: WatchConversationWriting
    private let isFortressModeEnabled: () -> Bool
    private let maxChunkLength: Int

    init(
        backend: WatchInferenceBackend,
        writer: WatchConversationWriting,
        imageBackend: WatchImageGenerationBackend? = nil,
        isFortressModeEnabled: @escaping () -> Bool = { FortressMode.shared.isEnabled },
        maxChunkLength: Int = WatchRelayChunker.defaultChunkLength
    ) {
        self.backend = backend
        // Default resolved here (not as a default argument) — the live
        // backend's initializer is main-actor-isolated like this init.
        self.imageBackend = imageBackend ?? LiveWatchImageGenerationBackend()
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
    ///      chunks stream through `send` as separate messages — or, for an
    ///      image request, the generated bytes go through `sendFile` (the
    ///      session manager turns them into a WCSession file transfer).
    /// Regression-tested in WatchRelayTests (recording mock backend
    /// asserts the ack strictly precedes inference start).
    nonisolated func handleLive(
        messageDictionary: [String: Any],
        ack: ([String: Any]) -> Void,
        send: @escaping (WatchRelayChunk) -> Void,
        sendFile: @escaping (Data, [String: Any]) -> Void = { _, _ in }
    ) {
        ack(WatchRelayAckFrame.frame(for: messageDictionary))
        Task { @MainActor in
            switch await self.outcome(forMessage: messageDictionary) {
            case .chunks(let chunks):
                for chunk in chunks {
                    send(chunk)
                }
            case .imageFile(let imageData, let metadata):
                sendFile(imageData, metadata)
            }
        }
    }

    /// Process a raw WCSession message into the reply to send back.
    func outcome(forMessage messageDictionary: [String: Any]) async -> WatchRelayOutcome {
        guard let request = WatchRelayRequest(dictionary: messageDictionary) else {
            // No usable request ID → reply against a fresh ID so the watch
            // at least surfaces the error if it can correlate, else drops it.
            let id = (messageDictionary[WatchRelayKey.requestID] as? String)
                .flatMap(UUID.init(uuidString:)) ?? UUID()
            return .chunks(WatchRelayChunker.chunks(
                requestID: id,
                responseText: Self.malformedMessage,
                isError: true,
                maxChunkLength: maxChunkLength
            ))
        }
        return await outcome(for: request)
    }

    func outcome(for request: WatchRelayRequest) async -> WatchRelayOutcome {
        // Fortress Mode: clear refusal, no inference, nothing persisted.
        guard !isFortressModeEnabled() else {
            return .chunks(WatchRelayChunker.chunks(
                requestID: request.id,
                responseText: Self.fortressRefusal,
                isError: true,
                maxChunkLength: maxChunkLength
            ))
        }
        if request.wantsImage {
            return await imageOutcome(for: request)
        }
        return .chunks(await textChunks(for: request))
    }

    /// Text-question convenience (chunk replies only). Image requests must
    /// go through `outcome(for:)` — this wrapper is for call sites/tests
    /// that deal exclusively in text framing.
    func handle(messageDictionary: [String: Any]) async -> [WatchRelayChunk] {
        if case .chunks(let chunks) = await outcome(forMessage: messageDictionary) {
            return chunks
        }
        return []
    }

    /// Text-question convenience — see `handle(messageDictionary:)`.
    func handle(request: WatchRelayRequest) async -> [WatchRelayChunk] {
        if case .chunks(let chunks) = await outcome(for: request) {
            return chunks
        }
        return []
    }

    /// Image request → generated bytes + correlating transfer metadata, or
    /// the normal error-chunk path when generation fails. The generated image
    /// is ALSO saved into the targeted conversation (build 560) so the iPhone
    /// shows the same image the watch received — not just a text note.
    private func imageOutcome(for request: WatchRelayRequest) async -> WatchRelayOutcome {
        do {
            WatchRelayLog.logger.info("image request \(request.id, privacy: .public) — starting generation")
            let result = try await imageBackend.generateImage(prompt: request.prompt)
            WatchRelayLog.logger.info("image request \(request.id, privacy: .public) generated \(result.imageData.count, privacy: .public) bytes via \(result.displayName, privacy: .public)")
            // Persist the actual image (downscaled bytes) into the conversation
            // so it appears on the iPhone in the same chat, in order.
            let conversationID = writer.appendImageExchange(
                question: request.prompt,
                imageData: result.imageData,
                providerRawValue: result.providerRawValue,
                modelID: result.displayName
            )
            return .imageFile(
                imageData: result.imageData,
                metadata: WatchImageFileMetadata.dictionary(
                    requestID: request.id,
                    modelName: result.displayName,
                    conversationID: conversationID
                )
            )
        } catch {
            let text = (error as? AriIntentError)?.errorDescription
                ?? "Ari couldn't generate that image on your iPhone: \(error.localizedDescription)"
            NSLog("⌚️ [WatchRelay] image request %@ FAILED: %@", request.id.uuidString, text)
            return .chunks(WatchRelayChunker.chunks(
                requestID: request.id,
                responseText: text,
                isError: true,
                maxChunkLength: maxChunkLength
            ))
        }
    }

    private func textChunks(for request: WatchRelayRequest) async -> [WatchRelayChunk] {
        let history = writer.recentHistory()
        let decoratedPrompt = WatchPromptDecorator.decorate(request.prompt)

        do {
            let result = try await backend.respond(
                to: decoratedPrompt,
                history: history,
                requestedModelEntityID: request.modelEntityID
            )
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
        NSLog("⌚️ [WatchRelay] live message received (type=%@, image=%@, appState=%ld)",
              (message[WatchRelayKey.type] as? String) ?? "?",
              String(describing: message[WatchRelayKey.wantsImage] as? Bool ?? false),
              PhoneWatchSessionManager.applicationStateRawValue())
        // Model-list request: answered directly through the reply handler
        // (no ack/chunk protocol — the catalog read is cheap but main-actor,
        // so hop there; WCSession reply handlers may fire asynchronously).
        if WatchModelListMessage.isRequest(message) {
            Task { @MainActor in
                replyHandler(WatchModelCatalogProvider.modelListReply())
            }
            return
        }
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
            },
            sendFile: { [weak self] imageData, metadata in
                self?.sendImageFile(imageData, metadata: metadata, via: session)
            }
        )
    }

    /// Queued question (sent while the phone was unreachable). Answer with
    /// queued transfers so delivery survives the watch being out of range.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard userInfo[WatchRelayKey.type] as? String == WatchRelayMessageType.ask else { return }
        guard let router else { return }
        Task { @MainActor in
            switch await router.outcome(forMessage: userInfo) {
            case .chunks(let chunks):
                for chunk in chunks {
                    self.send(chunk: chunk, via: session, preferLive: false)
                }
            case .imageFile(let imageData, let metadata):
                self.sendImageFile(imageData, metadata: metadata, via: session)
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

    /// Generated image → WCSession FILE transfer (queued by the system, so
    /// delivery survives the watch dropping out of range mid-generation).
    /// The temp file is removed in the didFinish delegate callback.
    private func sendImageFile(_ imageData: Data, metadata: [String: Any], via session: WCSession) {
        let parsed = WatchImageFileMetadata.parse(metadata)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-relay-image-\(UUID().uuidString)")
            .appendingPathExtension(imageData.starts(with: [0xFF, 0xD8]) ? "jpg" : "png")
        do {
            try imageData.write(to: url, options: .atomic)
            let transfer = session.transferFile(url, metadata: metadata)
            // Remember which request this transfer answers so a delivery
            // FAILURE (didFinish error) can be surfaced to the watch instead
            // of leaving it on an infinite timeout. Accessed from both the
            // main actor (here) and the WCSession delegate queue (didFinish),
            // so guard it with a lock.
            if let requestID = parsed?.requestID {
                imageTransferLock.lock()
                imageTransferRequestIDs[transfer.file.fileURL] = requestID
                imageTransferLock.unlock()
            }
            WatchRelayLog.logger.info("staged image file transfer for request \(parsed?.requestID.uuidString ?? "?", privacy: .public) (\(imageData.count, privacy: .public) bytes, outstanding=\(session.outstandingFileTransfers.count, privacy: .public))")
        } catch {
            // Couldn't stage the transfer — answer with an error chunk so
            // the watch isn't left waiting on a file that never comes.
            WatchRelayLog.logger.error("failed to stage image file transfer: \(error.localizedDescription, privacy: .public)")
            guard let parsed else { return }
            let chunks = WatchRelayChunker.chunks(
                requestID: parsed.requestID,
                responseText: "Ari generated the image but couldn't hand it off to the watch. Please try again.",
                isError: true
            )
            for chunk in chunks {
                send(chunk: chunk, via: session, preferLive: true)
            }
        }
    }

    /// Maps a staged image-transfer file URL back to the watch request it
    /// answers, so didFinish can report a delivery failure as an error chunk.
    /// Guarded by `imageTransferLock` (touched on main + delegate queues).
    private nonisolated(unsafe) var imageTransferRequestIDs: [URL: UUID] = [:]
    private let imageTransferLock = NSLock()

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let url = fileTransfer.file.fileURL
        imageTransferLock.lock()
        let requestID = imageTransferRequestIDs.removeValue(forKey: url)
        imageTransferLock.unlock()
        if let error {
            WatchRelayLog.logger.error("image file transfer FAILED for request \(requestID?.uuidString ?? "?", privacy: .public): \(error.localizedDescription, privacy: .public)")
            // Tell the watch the image couldn't be delivered so it stops
            // spinning and offers Retry, rather than silently timing out.
            if let requestID {
                let chunks = WatchRelayChunker.chunks(
                    requestID: requestID,
                    responseText: "Ari generated the image but it didn't reach your watch. Please try again.",
                    isError: true
                )
                for chunk in chunks {
                    send(chunk: chunk, via: session, preferLive: true)
                }
            }
        } else {
            WatchRelayLog.logger.info("image file transfer delivered for request \(requestID?.uuidString ?? "?", privacy: .public)")
        }
        // Outgoing image delivered (or failed) — drop the staged temp copy.
        try? FileManager.default.removeItem(at: url)
    }

    /// UIApplication.shared.applicationState as a loggable value, safe to
    /// call from the WCSession delegate queue (-1 when it can't be read
    /// synchronously off-main).
    static func applicationStateRawValue() -> Int {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { UIApplication.shared.applicationState.rawValue }
        }
        return -1
    }
}

#endif
