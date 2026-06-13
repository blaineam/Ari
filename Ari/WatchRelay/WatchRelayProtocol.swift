//
//  WatchRelayProtocol.swift
//  Ari
//
//  Wire protocol shared by the iPhone app and the Apple Watch remote.
//  The watch runs NO model — it sends prompts to the paired iPhone over
//  WCSession and renders the streamed reply. Everything in this file is
//  pure Swift (Foundation only, no WatchConnectivity import) so the
//  framing, chunking, reassembly, and queue-drain logic is unit testable
//  on any platform.
//
//  Framing (WCSession messages are property-list dictionaries):
//
//  Watch → iPhone question (sendMessage when reachable, transferUserInfo
//  when not). `md` (optional) pins the request to a specific model from
//  the phone's enabled catalog; omitted → the phone's current selection.
//  `im` (optional, true) asks for an IMAGE instead of a text answer — the
//  prompt is then an image-generation prompt routed through the phone's
//  image pipeline (same provider fallback as the Generate Image shortcut):
//      { t: "ask", id: <uuid>, p: <prompt>, md: <model entity id>,
//        im: <Bool wants image> }
//
//  Watch → iPhone model-list request (sendMessage only — the catalog is
//  only useful while the phone is reachable; the reply rides the
//  sendMessage reply handler):
//      { t: "models" }
//  iPhone → watch reply:
//      { t: "modelList", ms: [{ id: <entity id>, n: <display name> }],
//        def: <default entity id> }
//
//  iPhone → watch reply: a series of sequence-numbered chunks. When the
//  phone was reached via sendMessage the chunks arrive as live messages;
//  for queued questions they arrive as queued userInfo transfers. Either
//  way the watch coalesces them with WatchChunkAssembler:
//      { t: "chunk", id: <uuid>, seq: <Int>, x: <text>,
//        f: <Bool final>, e: <Bool error>,
//        c: <conversation uuid, final only>, m: <model name, final only> }
//
//  iPhone → watch IMAGE reply: the image rides a WCSession FILE transfer
//  (chunk dictionaries are plist messages capped ~65 KB — far too small),
//  which is inherently queued so delivery survives the watch dropping out
//  of range mid-generation. The metadata dictionary correlates it:
//      file: downscaled JPEG;  metadata:
//      { t: "imageFile", id: <uuid>, m: <model name>, c: <conversation uuid> }
//  Image FAILURES travel the normal error-chunk path above.
//

import Foundation

// MARK: - Message keys / types

enum WatchRelayKey {
    static let type = "t"
    static let requestID = "id"
    static let prompt = "p"
    static let sequence = "seq"
    static let text = "x"
    static let isFinal = "f"
    static let isError = "e"
    static let conversationID = "c"
    static let modelName = "m"
    static let modelEntityID = "md"
    static let models = "ms"
    static let defaultModelID = "def"
    static let modelInfoID = "id"
    static let modelInfoName = "n"
    static let wantsImage = "im"
    /// Model-list reply: the phone has at least one configured image
    /// provider, so watch image requests can actually succeed.
    static let canGenerateImages = "img"
}

enum WatchRelayMessageType {
    static let ask = "ask"
    static let ack = "ack"
    static let chunk = "chunk"
    static let modelListRequest = "models"
    static let modelList = "modelList"
    static let imageFile = "imageFile"
}

/// Handoff activity used by "Continue on iPhone".
enum WatchRelayActivity {
    static let continueOnPhone = "com.blaineam.Ari.watch.continueOnPhone"
    static let conversationIDKey = "conversationID"
}

// MARK: - Ack frame (phone → watch immediate receipt)

/// The immediate receipt the phone returns through the watch's sendMessage
/// reply handler BEFORE any model work begins (ACK-BEFORE-WORK). The watch
/// uses it to confirm delivery and to arm its reply timeout; the streamed
/// chunks follow as separate messages.
enum WatchRelayAckFrame {
    /// Build the ack for an incoming ask message. Tolerates malformed
    /// messages (echoes whatever request ID is present, or "") so the
    /// reply handler is ALWAYS satisfied — WCSession reply handlers must
    /// fire exactly once, error or not.
    static func frame(for message: [String: Any]) -> [String: Any] {
        [
            WatchRelayKey.type: WatchRelayMessageType.ack,
            WatchRelayKey.requestID: message[WatchRelayKey.requestID] as? String ?? ""
        ]
    }

    /// Parse the acked request ID out of a sendMessage reply (watch side).
    static func requestID(fromReply reply: [String: Any]) -> UUID? {
        guard reply[WatchRelayKey.type] as? String == WatchRelayMessageType.ack,
              let idString = reply[WatchRelayKey.requestID] as? String else {
            return nil
        }
        return UUID(uuidString: idString)
    }
}

// MARK: - Request

struct WatchRelayRequest: Equatable {
    let id: UUID
    let prompt: String
    /// Model entity id ("<provider>::<modelID>") the user picked on the
    /// watch, or nil for the phone's current selection. Optional on the
    /// wire — pre-557 watches simply omit it.
    let modelEntityID: String?
    /// True → the prompt is an IMAGE-generation prompt; the phone answers
    /// with a file transfer (or an error chunk) instead of a text answer.
    /// Optional on the wire — pre-557 watches simply omit it. The picked
    /// chat model (`md`) is intentionally ignored for image requests; the
    /// phone resolves its image-provider fallback chain instead.
    let wantsImage: Bool

    init(id: UUID = UUID(), prompt: String, modelEntityID: String? = nil, wantsImage: Bool = false) {
        self.id = id
        self.prompt = prompt
        self.modelEntityID = modelEntityID
        self.wantsImage = wantsImage
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = [
            WatchRelayKey.type: WatchRelayMessageType.ask,
            WatchRelayKey.requestID: id.uuidString,
            WatchRelayKey.prompt: prompt
        ]
        if let modelEntityID {
            dict[WatchRelayKey.modelEntityID] = modelEntityID
        }
        if wantsImage {
            dict[WatchRelayKey.wantsImage] = true
        }
        return dict
    }

    init?(dictionary: [String: Any]) {
        guard dictionary[WatchRelayKey.type] as? String == WatchRelayMessageType.ask,
              let idString = dictionary[WatchRelayKey.requestID] as? String,
              let id = UUID(uuidString: idString),
              let prompt = dictionary[WatchRelayKey.prompt] as? String,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        self.id = id
        self.prompt = prompt
        self.modelEntityID = dictionary[WatchRelayKey.modelEntityID] as? String
        self.wantsImage = dictionary[WatchRelayKey.wantsImage] as? Bool ?? false
    }
}

// MARK: - Image-file metadata (phone → watch, rides WCSession transferFile)

/// Builds/parses the metadata dictionary that correlates a transferred
/// image file back to the watch request that asked for it. Pure plist
/// values only — WCSession metadata requires property-list types.
enum WatchImageFileMetadata {
    static func dictionary(
        requestID: UUID,
        modelName: String?,
        conversationID: UUID?
    ) -> [String: Any] {
        var dict: [String: Any] = [
            WatchRelayKey.type: WatchRelayMessageType.imageFile,
            WatchRelayKey.requestID: requestID.uuidString
        ]
        if let modelName {
            dict[WatchRelayKey.modelName] = modelName
        }
        if let conversationID {
            dict[WatchRelayKey.conversationID] = conversationID.uuidString
        }
        return dict
    }

    static func parse(
        _ metadata: [String: Any]?
    ) -> (requestID: UUID, modelName: String?, conversationID: UUID?)? {
        guard let metadata,
              metadata[WatchRelayKey.type] as? String == WatchRelayMessageType.imageFile,
              let idString = metadata[WatchRelayKey.requestID] as? String,
              let id = UUID(uuidString: idString) else {
            return nil
        }
        let conversationID = (metadata[WatchRelayKey.conversationID] as? String)
            .flatMap(UUID.init(uuidString:))
        return (id, metadata[WatchRelayKey.modelName] as? String, conversationID)
    }
}

// MARK: - Model list (per-request model picker)

/// One chat model the phone offers the watch picker. `id` is the
/// ModelEntity id scheme ("<provider rawValue>::<model id>") so the phone
/// can match it back against its live catalog.
struct WatchRelayModelInfo: Equatable, Identifiable {
    let id: String
    let displayName: String
}

/// Framing for the watch's "which models can I pick?" exchange. The reply
/// travels through the sendMessage reply handler — no chunking needed, the
/// list is tiny relative to WCSession's payload limit.
enum WatchModelListMessage {
    static func request() -> [String: Any] {
        [WatchRelayKey.type: WatchRelayMessageType.modelListRequest]
    }

    static func isRequest(_ message: [String: Any]) -> Bool {
        message[WatchRelayKey.type] as? String == WatchRelayMessageType.modelListRequest
    }

    static func reply(
        models: [WatchRelayModelInfo],
        defaultModelID: String?,
        canGenerateImages: Bool = false
    ) -> [String: Any] {
        var dict: [String: Any] = [
            WatchRelayKey.type: WatchRelayMessageType.modelList,
            WatchRelayKey.models: models.map {
                [WatchRelayKey.modelInfoID: $0.id, WatchRelayKey.modelInfoName: $0.displayName]
            },
            WatchRelayKey.canGenerateImages: canGenerateImages
        ]
        if let defaultModelID {
            dict[WatchRelayKey.defaultModelID] = defaultModelID
        }
        return dict
    }

    static func parseReply(
        _ reply: [String: Any]
    ) -> (models: [WatchRelayModelInfo], defaultModelID: String?, canGenerateImages: Bool)? {
        guard reply[WatchRelayKey.type] as? String == WatchRelayMessageType.modelList,
              let rawModels = reply[WatchRelayKey.models] as? [[String: Any]] else {
            return nil
        }
        let models = rawModels.compactMap { raw -> WatchRelayModelInfo? in
            guard let id = raw[WatchRelayKey.modelInfoID] as? String, !id.isEmpty,
                  let name = raw[WatchRelayKey.modelInfoName] as? String else {
                return nil
            }
            return WatchRelayModelInfo(id: id, displayName: name)
        }
        // Missing key (pre-558 phone) → false: the watch then hides its
        // image button rather than offering one that can only fail.
        return (
            models,
            reply[WatchRelayKey.defaultModelID] as? String,
            reply[WatchRelayKey.canGenerateImages] as? Bool ?? false
        )
    }
}

/// Phone-side choice: honor the watch's requested model ONLY while it is
/// still in the enabled catalog; a model disabled between listing and
/// request falls back cleanly to the phone's current selection (nil).
/// Pure decision logic — unit tested without any catalog.
enum WatchModelChoicePolicy {
    static func choose(requestedID: String?, availableIDs: [String]) -> String? {
        guard let requestedID, availableIDs.contains(requestedID) else { return nil }
        return requestedID
    }
}

// MARK: - Response chunk

struct WatchRelayChunk: Equatable {
    let requestID: UUID
    let sequence: Int
    let text: String
    let isFinal: Bool
    let isError: Bool
    /// Regular conversation the exchange landed in (final chunk only).
    let conversationID: UUID?
    /// Display name of the model that answered (final chunk only).
    let modelName: String?

    init(
        requestID: UUID,
        sequence: Int,
        text: String,
        isFinal: Bool,
        isError: Bool = false,
        conversationID: UUID? = nil,
        modelName: String? = nil
    ) {
        self.requestID = requestID
        self.sequence = sequence
        self.text = text
        self.isFinal = isFinal
        self.isError = isError
        self.conversationID = conversationID
        self.modelName = modelName
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = [
            WatchRelayKey.type: WatchRelayMessageType.chunk,
            WatchRelayKey.requestID: requestID.uuidString,
            WatchRelayKey.sequence: sequence,
            WatchRelayKey.text: text,
            WatchRelayKey.isFinal: isFinal,
            WatchRelayKey.isError: isError
        ]
        if let conversationID {
            dict[WatchRelayKey.conversationID] = conversationID.uuidString
        }
        if let modelName {
            dict[WatchRelayKey.modelName] = modelName
        }
        return dict
    }

    init?(dictionary: [String: Any]) {
        guard dictionary[WatchRelayKey.type] as? String == WatchRelayMessageType.chunk,
              let idString = dictionary[WatchRelayKey.requestID] as? String,
              let requestID = UUID(uuidString: idString),
              let sequence = dictionary[WatchRelayKey.sequence] as? Int,
              let text = dictionary[WatchRelayKey.text] as? String else {
            return nil
        }
        self.requestID = requestID
        self.sequence = sequence
        self.text = text
        self.isFinal = dictionary[WatchRelayKey.isFinal] as? Bool ?? false
        self.isError = dictionary[WatchRelayKey.isError] as? Bool ?? false
        if let convoString = dictionary[WatchRelayKey.conversationID] as? String {
            self.conversationID = UUID(uuidString: convoString)
        } else {
            self.conversationID = nil
        }
        self.modelName = dictionary[WatchRelayKey.modelName] as? String
    }
}

// MARK: - Chunker (phone side)

/// Splits a completed response into sequence-numbered chunks small enough
/// for WCSession's payload limit (~65 KB; we stay far below it so a chunk
/// always fits alongside its envelope).
enum WatchRelayChunker {
    static let defaultChunkLength = 2_000

    static func chunks(
        requestID: UUID,
        responseText: String,
        isError: Bool = false,
        conversationID: UUID? = nil,
        modelName: String? = nil,
        maxChunkLength: Int = defaultChunkLength
    ) -> [WatchRelayChunk] {
        let length = max(1, maxChunkLength)
        var pieces: [String] = []
        var remainder = Substring(responseText)
        while remainder.count > length {
            pieces.append(String(remainder.prefix(length)))
            remainder = remainder.dropFirst(length)
        }
        pieces.append(String(remainder)) // may be "" for an empty response

        return pieces.enumerated().map { index, piece in
            let isLast = index == pieces.count - 1
            return WatchRelayChunk(
                requestID: requestID,
                sequence: index,
                text: piece,
                isFinal: isLast,
                isError: isError,
                conversationID: isLast ? conversationID : nil,
                modelName: isLast ? modelName : nil
            )
        }
    }
}

// MARK: - Assembler (watch side)

/// Coalesces sequence-numbered chunks back into the full response. Chunks
/// may arrive out of order (live messages racing queued transfers) and may
/// be duplicated (retries); both are handled. One assembler tracks any
/// number of concurrent request IDs.
struct WatchChunkAssembler {
    struct AssembledResponse: Equatable {
        let requestID: UUID
        let text: String
        let isError: Bool
        let conversationID: UUID?
        let modelName: String?
    }

    private struct Partial {
        var chunks: [Int: WatchRelayChunk] = [:]
        var finalSequence: Int?
    }

    private var partials: [UUID: Partial] = [:]

    /// Text received so far for a request, in sequence order (for live
    /// progressive rendering before the final chunk lands).
    func partialText(for requestID: UUID) -> String {
        guard let partial = partials[requestID] else { return "" }
        return partial.chunks.keys.sorted().compactMap { partial.chunks[$0]?.text }.joined()
    }

    /// Ingest a chunk. Returns the fully assembled response once every
    /// sequence number up to the final chunk has arrived, else nil.
    mutating func ingest(_ chunk: WatchRelayChunk) -> AssembledResponse? {
        var partial = partials[chunk.requestID] ?? Partial()
        // Duplicates: first arrival wins.
        if partial.chunks[chunk.sequence] == nil {
            partial.chunks[chunk.sequence] = chunk
        }
        if chunk.isFinal {
            partial.finalSequence = chunk.sequence
        }
        partials[chunk.requestID] = partial

        guard let finalSequence = partial.finalSequence,
              partial.chunks.count == finalSequence + 1 else {
            return nil
        }
        // All sequences 0...final present?
        for sequence in 0...finalSequence where partial.chunks[sequence] == nil {
            return nil
        }

        let ordered = (0...finalSequence).compactMap { partial.chunks[$0] }
        let finalChunk = partial.chunks[finalSequence]
        partials.removeValue(forKey: chunk.requestID)
        return AssembledResponse(
            requestID: chunk.requestID,
            text: ordered.map(\.text).joined(),
            isError: finalChunk?.isError ?? false,
            conversationID: finalChunk?.conversationID,
            modelName: finalChunk?.modelName
        )
    }

    mutating func discard(requestID: UUID) {
        partials.removeValue(forKey: requestID)
    }
}

// MARK: - Pending-question queue (watch side)

/// Tracks questions the watch has sent (live or queued while the iPhone
/// was unreachable) until their answers arrive. Pure state machine so the
/// drain logic is unit testable.
struct WatchPendingQuestionQueue {
    struct Pending: Equatable {
        let request: WatchRelayRequest
        let sentLive: Bool
    }

    private(set) var pending: [Pending] = []

    var isEmpty: Bool { pending.isEmpty }

    mutating func enqueue(_ request: WatchRelayRequest, sentLive: Bool) {
        guard !pending.contains(where: { $0.request.id == request.id }) else { return }
        pending.append(Pending(request: request, sentLive: sentLive))
    }

    /// An answer arrived: drop the matching question. Returns the resolved
    /// request, or nil for an unknown/already-drained ID (stale duplicate).
    @discardableResult
    mutating func resolve(requestID: UUID) -> WatchRelayRequest? {
        guard let index = pending.firstIndex(where: { $0.request.id == requestID }) else {
            return nil
        }
        return pending.remove(at: index).request
    }

    /// Questions that were queued (not sent live) — e.g. to surface a
    /// "waiting for iPhone" indicator per question.
    var queuedRequests: [WatchRelayRequest] {
        pending.filter { !$0.sentLive }.map(\.request)
    }
}

// MARK: - Wrist brevity instruction

/// The watch remote asks the model for concise answers. The suffix rides
/// on the prompt itself because the relay reuses IntentModelRouter, whose
/// cloud paths take no separate system-instruction parameter.
enum WatchPromptDecorator {
    static let brevitySuffix = "\n\n[You are being read on an Apple Watch screen. Keep the answer brief — a few sentences at most, no headings or long lists. The user can continue on iPhone for detail.]"

    static func decorate(_ prompt: String) -> String {
        prompt + brevitySuffix
    }
}

// MARK: - Conversation choice policy (phone side)

/// CONVERSATION TARGETING (USER QA build 560 — ari.watch.conversation-sync):
/// a watch exchange MUST land in a conversation the iPhone actually shows so
/// the user sees their wrist prompts and the replies in order. Preference
/// order:
///   1. The conversation currently open on the phone — but ONLY when it is a
///      regular (non-private) chat. The watch must NEVER read or write a
///      private conversation, so a private current chat is skipped.
///   2. The previously-used watch conversation (stored id), if still regular.
///   3. An existing regular "Apple Watch" conversation (matched by title).
///   4. A freshly created regular "Apple Watch" conversation.
/// Routing to the current chat is what makes watch prompts appear where the
/// user is looking; the dedicated "Apple Watch" fallback keeps a stable home
/// (and the "Continue on iPhone" handoff target) when the open chat is
/// private or when there is no suitable chat. Pure decision logic — the
/// caller persists/creates as told.
enum WatchConversationPolicy {
    static let title = "Apple Watch"

    enum Choice: Equatable {
        case use(UUID)
        case createNew
    }

    /// Pick the conversation for a watch exchange.
    /// - Parameters:
    ///   - currentID: the conversation currently open on the phone, if any.
    ///   - storedID: previously used watch-conversation ID, if any.
    ///   - conversations: snapshots of (id, title, isPrivate) for the
    ///     REGULAR conversation list. (Private conversations are intentionally
    ///     NOT included — they can never be a watch target.)
    static func choose(
        currentID: UUID? = nil,
        storedID: UUID?,
        conversations: [(id: UUID, title: String, isPrivate: Bool)]
    ) -> Choice {
        // 1. The chat the user is looking at right now — but only if it is
        //    regular. A private current chat is skipped (never targeted).
        if let currentID,
           let match = conversations.first(where: { $0.id == currentID }),
           !match.isPrivate {
            return .use(match.id)
        }
        // 2. The stored watch conversation must still exist and be regular.
        //    (A private conversation can never be targeted, even if an id
        //    somehow points at one — defense in depth.)
        if let storedID,
           let match = conversations.first(where: { $0.id == storedID }),
           !match.isPrivate {
            return .use(match.id)
        }
        // 3. Fall back to an existing non-private "Apple Watch" conversation.
        if let byTitle = conversations.first(where: { $0.title == title && !$0.isPrivate }) {
            return .use(byTitle.id)
        }
        return .createNew
    }
}
