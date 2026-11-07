//
//  ConversationPayloadSync.swift
//  Ari
//
//  Conversation CONTENT over the local network.
//
//  WHY THIS EXISTS
//  `conversationSync` was a bare poke: the executing device wrote
//  `ConversationSync/sync_<convID>.json` into the iCloud container and then
//  broadcast the conversation's UUID over CloudKit and LAN, meaning "your copy
//  is stale, re-read the file". The poke arrived in milliseconds; the FILE it
//  pointed at arrived whenever iCloud Drive felt like it — seconds to minutes.
//  So the other device knew instantly that something had changed and still had
//  nothing to show. This carries the conversation itself alongside the poke, so
//  a peer on the same Wi-Fi can render it immediately.
//
//  WHAT IS AND ISN'T ON THE WIRE
//  - Messages, title, model selection and the conversation's own timestamps:
//    yes, as a snapshot, trimmed to a trailing window when the whole thing
//    won't fit the byte budget.
//  - Attachment BYTES: not in THIS frame, but they do follow. A payload still
//    carries only filenames; `AttachmentLANSync` is handed the conversation
//    straight after and offers the files those names point at over the same
//    link, so the peer gets the picture as well as the words. Generation
//    progress has its own path (`ImageProgressSync`).
//  - Drafts: never. `draftPrompt` is unsent typing and belongs to the device
//    it was typed on. It still syncs through the iCloud store as before.
//  - `history`: only in a full snapshot. A trimmed one leaves it out and the
//    receiver keeps its own.
//
//  RELATIONSHIP TO iCLOUD
//  Unchanged: iCloud is still the system of record. This never replaces the
//  file write — the publisher writes to disk first and broadcasts second, and
//  the receiver persists what it applied, so content that arrived over LAN is
//  in this device's own store and on its way to iCloud before anything else
//  happens. A device that was asleep, on cellular or on another network
//  converges exactly as it did before, off the file. The poke still ships with
//  every payload, so a peer that can't apply one — older build, locked private
//  section, oversized conversation — still knows to re-read.
//
//  ORDERING
//  `Conversation.lastModified` is the version. It is already the app's
//  cross-device conflict key, it is monotonic per device, and a snapshot that
//  is older than what this device holds can never overwrite it — the same
//  newer-wins rule `QueuedPrompt.newerPause` applies to pause toggles, for the
//  same reason: a stale copy that keeps undoing a newer edit is the bug class
//  this subsystem has already been bitten by. Ties keep the local copy.
//
//  PRIVACY
//  A private conversation is encrypted with the passphrase from
//  `PassphraseManager` (iCloud Keychain, synchronizable) before it is put on
//  the wire — the same envelope `writeConversationSyncFile` puts on
//  `sync_<id>.encrypted` and the same one `AssistantStreamSync` puts on
//  `AssistantDeltaPayload.text`. The peer already holds that key or it holds
//  nothing. A payload that CLAIMS to be private but arrived unencrypted is
//  dropped rather than applied.
//

import Foundation
import os

// MARK: - Wire payload

/// One conversation snapshot addressed to the owner's other devices.
///
/// Every field is decoded leniently. A payload written by a build that predates
/// a field must decode with that field defaulted, never throw — a decode
/// failure here is silent (the receiver just drops it) and would look exactly
/// like "LAN sync stopped working" with nothing in the log to say why.
struct ConversationPayload: Codable, Equatable {
    var conversationID: UUID
    var sourceDeviceID: String
    /// The snapshot's `Conversation.lastModified`. Duplicated into the envelope
    /// so staleness can be judged before spending an AES pass on `body`.
    var updatedAt: Date
    var isPrivate: Bool
    /// True when `body` is ciphertext. Always true when `isPrivate` is.
    var isEncrypted: Bool
    /// True when `body` carries only a trailing window of the messages and no
    /// `history`, because the whole conversation didn't fit the byte budget.
    var isPartial: Bool
    /// How many messages the source conversation actually has, so a partial
    /// payload can be logged honestly ("12 of 340").
    var totalMessageCount: Int
    /// JSON-encoded `Conversation`, or its AES-GCM ciphertext when encrypted.
    var body: Data

    enum CodingKeys: String, CodingKey {
        case conversationID, sourceDeviceID, updatedAt
        case isPrivate, isEncrypted, isPartial, totalMessageCount, body
    }

    init(
        conversationID: UUID,
        sourceDeviceID: String,
        updatedAt: Date,
        isPrivate: Bool,
        isEncrypted: Bool,
        isPartial: Bool,
        totalMessageCount: Int,
        body: Data
    ) {
        self.conversationID = conversationID
        self.sourceDeviceID = sourceDeviceID
        self.updatedAt = updatedAt
        self.isPrivate = isPrivate
        self.isEncrypted = isEncrypted
        self.isPartial = isPartial
        self.totalMessageCount = totalMessageCount
        self.body = body
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try container.decode(UUID.self, forKey: .conversationID)
        sourceDeviceID = try container.decodeIfPresent(String.self, forKey: .sourceDeviceID) ?? ""
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        isEncrypted = try container.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
        isPartial = try container.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
        totalMessageCount = try container.decodeIfPresent(Int.self, forKey: .totalMessageCount) ?? 0
        body = try container.decodeIfPresent(Data.self, forKey: .body) ?? Data()
    }
}

// MARK: - Merge rules

/// The receiving half, as a pure function so it can be tested without a
/// transport, a keychain or a `ChatModel`.
enum ConversationPayloadMerge {

    enum Outcome: Equatable {
        /// Apply this conversation to the local store.
        case apply(Conversation)
        /// This device deleted the conversation; the peer hasn't heard yet.
        /// Deleting a conversation and having a peer's snapshot put it back is
        /// the worst failure this path can have, so tombstones win outright.
        case ignoredDeleted
        /// The snapshot is older than (or the same age as) what this device
        /// holds, and carries no message the local copy is missing.
        case ignoredStale
        /// A trailing-window payload for a conversation this device has never
        /// seen. It can't be created from a partial snapshot — the older
        /// messages and `history` aren't in it. The poke that ships alongside
        /// tells the receiver to read the file instead.
        case ignoredIncomplete
        /// Genuinely nothing new.
        case unchanged
    }

    /// Reconcile a peer's snapshot against the local copy.
    ///
    /// The rule, in order:
    ///
    /// 1. A conversation deleted on this device is never resurrected.
    /// 2. No local copy → take the snapshot whole (a partial one is refused).
    /// 3. Snapshot NEWER than local → its scalars and its version of every
    ///    message it carries win; messages only this device has are kept.
    /// 4. Snapshot OLDER or the same age → local scalars and local message
    ///    content stand, but messages this device has never seen are still
    ///    added. An offline device holds real messages under an old
    ///    `lastModified`; losing them to a timestamp comparison would be a
    ///    worse bug than the one newer-wins exists to prevent.
    ///
    /// Message merging is id-keyed throughout (`ConversationMerge`), so
    /// applying the same payload twice is a no-op and applying two payloads out
    /// of order converges on the same result.
    static func resolve(
        incoming: Conversation,
        isPartial: Bool,
        into local: Conversation?,
        isDeletedLocally: Bool
    ) -> Outcome {
        if isDeletedLocally { return .ignoredDeleted }

        guard let local else {
            return isPartial ? .ignoredIncomplete : .apply(incoming)
        }

        if incoming.lastModified > local.lastModified {
            var base = incoming
            if isPartial {
                // A trimmed snapshot deliberately carries no history; taking it
                // as authoritative would blank the local copy's.
                base.history = local.history
            }
            guard var merged = ConversationMerge.merged(incoming: base, into: local) else {
                return .unchanged
            }
            merged = preservingDeviceLocalState(merged, from: local)
            return .apply(merged)
        }

        // Older or the same age. Keep everything local and take only messages
        // this device has genuinely never seen.
        let localIDs = Set(local.messages.map(\.id))
        let unseen = incoming.messages.filter { !localIDs.contains($0.id) }

        // Pin and archive are reconciled on their own timestamp, so a snapshot
        // that is stale for messages can still carry the newer choice.
        var result = local
        result.adoptOrganization(from: incoming.organization)
        let organizationChanged = result.isPinned != local.isPinned
            || result.isArchived != local.isArchived
        guard !unseen.isEmpty || organizationChanged else { return .ignoredStale }

        result.messages.append(contentsOf: unseen)
        result.messages.sort { $0.timestamp < $1.timestamp }
        return .apply(preservingDeviceLocalState(result, from: local))
    }

    /// State that belongs to the device it was made on and must survive any
    /// peer snapshot, however new.
    private static func preservingDeviceLocalState(
        _ result: Conversation,
        from local: Conversation
    ) -> Conversation {
        var result = result
        // Unsent typing. LAN payloads never carry a draft (the publisher strips
        // it), but a peer running an older build might, and losing what someone
        // is in the middle of writing is not an acceptable cost for fast sync.
        if let draft = local.draftPrompt, !draft.isEmpty {
            result.draftPrompt = draft
        }
        return result
    }
}

// MARK: - Publish / apply

@MainActor
final class ConversationPayloadSync {

    static let shared = ConversationPayloadSync()

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "conversation-payload")

    /// Frame budget for one conversation.
    ///
    /// `LANPeerTransport` refuses anything over 4 MB outright, but the point of
    /// this path is that it is CHEAP — a payload big enough to matter on Wi-Fi
    /// is a payload that should have gone through the file. Above this the
    /// snapshot is trimmed to a trailing window, and if even a one-message
    /// window doesn't fit, nothing is sent and the poke carries the day.
    static let maxPayloadBytes = 512 * 1024

    /// Trailing-window sizes tried, largest first, once a full snapshot is too
    /// big. Anything under ~20 messages is almost always the part a peer is
    /// actually waiting to see.
    private static let windowSizes = [64, 32, 16, 8, 4, 2, 1]

    /// Minimum gap between payloads for the same conversation. The LAN link
    /// could take far more, but every applied payload republishes the
    /// conversation on the receiver and rebuilds the chat view with it — the
    /// cost this subsystem has repeatedly paid for publishing too eagerly.
    /// Live assistant text has its own faster path (`AssistantStreamSync`).
    private let minimumInterval: TimeInterval = 1.0

    private var lastPublishedAt: [UUID: Date] = [:]
    /// Body fingerprint of the last payload sent per conversation, so a save
    /// that changed nothing a peer can see costs no traffic at all.
    private var lastPublishedFingerprint: [UUID: Int] = [:]

    /// The LAN link payloads go out on. The app's own transport; tests inject
    /// a loopback one.
    private let transport: LANPeerTransport

    private init() { transport = LANPeerTransport.shared }

    /// Test seam: publish over a transport that is not the app's.
    init(transport: LANPeerTransport) { self.transport = transport }

    // MARK: Sending

    /// Broadcast a conversation to any connected LAN peer.
    ///
    /// Call AFTER the conversation has been written to this device's own store:
    /// the LAN copy is an accelerator, and the durable write is what makes it
    /// safe for the peer to act on what it receives.
    ///
    /// `isFinal` bypasses the throttle — the last state of a dispatched run has
    /// to ship even if it lands inside the interval.
    func publish(_ conversation: Conversation, isFinal: Bool = false) {
        // Screenshot mode runs the real app on the owner's account against a
        // staged in-memory conversation. It must never reach another device.
        if AriScreenshotMode.isActive { return }
        guard transport.hasConnectedPeers else { return }

        // A conversation nobody has spoken in is a placeholder — `ChatModel`
        // makes one at launch and another whenever the last one is deleted.
        // Broadcasting those would litter every peer with empty chats.
        guard conversation.messages.contains(where: { $0.isCurrentUser }) else { return }

        // Offer this conversation's attachments BEFORE the payload's own
        // early-outs. A conversation too big to fit a frame, or one whose body
        // hasn't changed, still has pictures the peer may be staring at a
        // placeholder for — and attachments are keyed by directory and
        // filename, not by the conversation record, so they are useful whether
        // the conversation itself arrives over the LAN or over iCloud.
        // Throttled, deduplicated and moved off the main thread inside.
        AttachmentLANSync.shared.announce(conversation)

        let now = Date()
        if !isFinal, let last = lastPublishedAt[conversation.id],
           now.timeIntervalSince(last) < minimumInterval {
            return
        }

        guard let made = makePayload(for: conversation) else { return }
        let payload = made.payload

        let fingerprint = payload.body.hashValue
        if lastPublishedFingerprint[conversation.id] == fingerprint, !isFinal { return }
        lastPublishedFingerprint[conversation.id] = fingerprint
        lastPublishedAt[conversation.id] = now

        transport.broadcast(type: "conversationPayload", payload: made.frame)

        let carried = payload.isPartial
            ? "\(made.carriedMessageCount) of \(payload.totalMessageCount)"
            : "\(payload.totalMessageCount)"
        log.notice("SENT conv=\(conversation.id.uuidString.prefix(8), privacy: .public) bytes=\(made.frame.count, privacy: .public) partial=\(payload.isPartial, privacy: .public)")
        DispatchDiagnosticLog.log(
            "LAN conversation payload SENT conv=\(conversation.id.uuidString.prefix(8)) \(carried) messages, \(made.frame.count)B\(payload.isEncrypted ? ", encrypted" : "")"
        )
    }

    /// A payload and the frame it encodes to, so the caller doesn't re-encode
    /// what `payload(for:…)` already had to encode to check the size.
    private struct MadePayload {
        var payload: ConversationPayload
        var frame: Data
        var carriedMessageCount: Int
    }

    /// Encode a conversation into a payload that fits the budget, trimming to a
    /// trailing window if it has to. Returns nil when even a one-message window
    /// is too big — a single enormous message — in which case the poke alone
    /// ships and the file carries the content.
    private func makePayload(for conversation: Conversation) -> MadePayload? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        // Drafts are unsent typing and never leave the device this way; also
        // keeps a keystroke from counting as a change worth broadcasting.
        var source = conversation
        source.draftPrompt = nil

        if let made = payload(for: source, isPartial: false, total: conversation.messages.count, encoder: encoder) {
            return made
        }

        for window in Self.windowSizes where window < source.messages.count {
            var trimmed = source
            trimmed.messages = Array(source.messages.suffix(window))
            // A trimmed snapshot describes the tail only; history would double
            // its size for content the receiver can rebuild from its own copy.
            trimmed.history = []
            if let made = payload(for: trimmed, isPartial: true, total: conversation.messages.count, encoder: encoder) {
                return made
            }
        }

        log.notice("TOO-BIG conv=\(conversation.id.uuidString.prefix(8), privacy: .public) — poke only")
        DispatchDiagnosticLog.log(
            "LAN conversation payload SKIPPED conv=\(conversation.id.uuidString.prefix(8)) — over \(Self.maxPayloadBytes)B even trimmed; the sync file carries it"
        )
        return nil
    }

    private func payload(
        for conversation: Conversation,
        isPartial: Bool,
        total: Int,
        encoder: JSONEncoder
    ) -> MadePayload? {
        guard var body = try? encoder.encode(conversation) else { return nil }

        var isEncrypted = false
        if conversation.isPrivate {
            // The private section exists to keep this content protected; it
            // goes out under the same AES-GCM envelope as its file on disk,
            // keyed by the iCloud Keychain passphrase the peer already holds.
            guard let cipher = try? EncryptionManager.shared.encrypt(body) else {
                log.error("ENCRYPT-FAILED conv=\(conversation.id.uuidString.prefix(8), privacy: .public) — not sending")
                return nil
            }
            body = cipher
            isEncrypted = true
        }

        let payload = ConversationPayload(
            conversationID: conversation.id,
            sourceDeviceID: DeviceIdentification.deviceID,
            updatedAt: conversation.lastModified,
            isPrivate: conversation.isPrivate,
            isEncrypted: isEncrypted,
            isPartial: isPartial,
            totalMessageCount: total,
            body: body
        )

        // Size the FRAME, not the body — base64 of the body plus the envelope
        // is what actually goes on the wire.
        guard let frame = try? encoder.encode(payload), frame.count <= Self.maxPayloadBytes else {
            return nil
        }
        return MadePayload(payload: payload, frame: frame, carriedMessageCount: conversation.messages.count)
    }

    // MARK: Receiving

    /// Fingerprint of the last body applied per conversation, so the same
    /// snapshot arriving twice costs no decode and no merge. The merge is
    /// idempotent on its own; this just makes the common case free.
    private var lastAppliedFingerprint: [UUID: Int] = [:]

    /// Apply a payload pushed by a peer.
    func applyRemote(_ data: Data?) {
        guard let data else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(ConversationPayload.self, from: data) else {
            log.error("DECODE-FAILED (\(data.count, privacy: .public)B)")
            return
        }
        guard payload.sourceDeviceID != DeviceIdentification.deviceID else { return }

        let fingerprint = payload.body.hashValue
        if lastAppliedFingerprint[payload.conversationID] == fingerprint { return }

        var bodyData = payload.body
        if payload.isEncrypted {
            guard let plain = try? EncryptionManager.shared.decrypt(bodyData) else {
                // Locked private section, or a passphrase these two devices
                // don't share. The poke that arrived with this tells the
                // receiver to read the file; nothing is lost but latency.
                log.notice("DECRYPT-FAILED conv=\(payload.conversationID.uuidString.prefix(8), privacy: .public) — leaving it to the file")
                return
            }
            bodyData = plain
        }

        guard let incoming = try? decoder.decode(Conversation.self, from: bodyData) else {
            log.error("BODY-DECODE-FAILED conv=\(payload.conversationID.uuidString.prefix(8), privacy: .public)")
            return
        }

        // A private conversation always leaves its device encrypted. One that
        // says it's private and arrived in the clear is either a bug or
        // something worse; either way it is not applied.
        guard !(incoming.isPrivate && !payload.isEncrypted) else {
            log.error("REFUSED plaintext payload for a private conversation \(payload.conversationID.uuidString.prefix(8), privacy: .public)")
            return
        }

        apply(incoming, payload: payload, fingerprint: fingerprint)
    }

    private func apply(_ incoming: Conversation, payload: ConversationPayload, fingerprint: Int) {
        let chatModel = ChatModel.shared
        let conversationID = incoming.id

        // Route by WHERE IT ACTUALLY IS, not by what the flag claims — the same
        // lesson `ChatModel.remove` learned when a conversation carrying
        // isPrivate == true while living in the regular array became
        // undeletable.
        let regularIndex = chatModel.conversations.firstIndex(where: { $0.id == conversationID })
        let privateIndex = chatModel.privateConversations.firstIndex(where: { $0.id == conversationID })
        let local: Conversation? = regularIndex.map { chatModel.conversations[$0] }
            ?? privateIndex.map { chatModel.privateConversations[$0] }

        let outcome = ConversationPayloadMerge.resolve(
            incoming: incoming,
            isPartial: payload.isPartial,
            into: local,
            isDeletedLocally: chatModel.isTombstoned(conversationID)
        )

        lastAppliedFingerprint[conversationID] = fingerprint

        guard case .apply(let merged) = outcome else {
            log.debug("SKIPPED conv=\(conversationID.uuidString.prefix(8), privacy: .public) outcome=\(String(describing: outcome), privacy: .public)")
            return
        }

        let before = local?.messages.count ?? 0
        if let index = regularIndex {
            chatModel.conversations[index] = merged
        } else if let index = privateIndex {
            chatModel.privateConversations[index] = merged
        } else if merged.isPrivate {
            chatModel.privateConversations.insert(merged, at: 0)
        } else {
            chatModel.conversations.insert(merged, at: 0)
        }

        if chatModel.current?.id == conversationID {
            chatModel.current = merged
        }

        // Persist immediately. Content that only ever lived in a LAN frame
        // would be lost on quit and would never reach iCloud from this device.
        chatModel.markDirty(conversationID)
        chatModel.save()

        log.notice("APPLIED conv=\(conversationID.uuidString.prefix(8), privacy: .public) from=\(payload.sourceDeviceID.prefix(8), privacy: .public) \(before, privacy: .public)→\(merged.messages.count, privacy: .public)")
        DispatchDiagnosticLog.log(
            "LAN conversation payload APPLIED conv=\(conversationID.uuidString.prefix(8)) from=\(payload.sourceDeviceID.prefix(8)): \(before) → \(merged.messages.count) messages, straight off the wire"
        )
    }
}

// MARK: - Pin and archive snapshots

/// Pin and archive choices, carried straight between a person's devices.
///
/// WHY THIS IS NOT LEFT TO THE CONVERSATION FILES
/// A choice lives in the conversation's own file in iCloud Drive, and Drive
/// uploads in one queue. On 2026-11-07 that queue held 5 GB of private
/// pictures, and the Mac's conversation files — every pin and archive made
/// since November 5 among them — sat behind it for two days, so the phone
/// never saw one. A choice is a few dozen bytes. It should not wait behind a
/// picture library, so it travels as its own small message: over the LAN when
/// a peer is connected, and as a CloudKit signal otherwise.
///
/// Receivers reconcile on each choice's own timestamp (`adoptOrganization`),
/// so a snapshot may arrive twice, late, out of order, or alongside the file
/// itself, and the newest choice still wins.
///
/// Private conversations' entries are encrypted with the same key their files
/// use, and are left out entirely when no key is available. A conversation id
/// is not a secret, but which private ones are pinned is nobody's business.
struct OrganizationSnapshot: Codable, Equatable {

    struct Entry: Codable, Equatable {
        var id: UUID
        var pinned: Bool
        var archived: Bool
        /// Seconds since 1970. A number rather than a formatted date, so no
        /// precision is lost on the way: a truncated time would read as older
        /// than the original it came from.
        var modified: Double

        init(id: UUID, organization: Conversation.Organization) {
            self.id = id
            pinned = organization.isPinned
            archived = organization.isArchived
            modified = organization.modified.timeIntervalSince1970
        }

        var organization: Conversation.Organization {
            Conversation.Organization(
                isPinned: pinned, isArchived: archived,
                modified: Date(timeIntervalSince1970: modified))
        }
    }

    var sourceDeviceID: String
    /// Regular conversations, in the clear.
    var entries: [Entry]
    /// JSON `[Entry]` for private conversations, encrypted.
    var privateBlob: Data?

    /// Entries per message, sized so a message stays far under
    /// `CloudKitSignalService.maxPayloadSize` (about 100 bytes an entry).
    static let entriesPerMessage = 300

    /// Every recorded choice, split into messages of bounded size. A
    /// conversation nobody ever pinned or archived carries no entry. An
    /// entry for one that was un-pinned does, because that has to travel too.
    static func messages(
        regular: [Conversation],
        privates: [Conversation],
        sourceDeviceID: String,
        encrypt: (Data) throws -> Data,
        entriesPerMessage: Int = OrganizationSnapshot.entriesPerMessage
    ) -> [OrganizationSnapshot] {
        func entries(_ list: [Conversation]) -> [Entry] {
            list.compactMap { c in c.organization.map { Entry(id: c.id, organization: $0) } }
                .sorted { $0.id.uuidString < $1.id.uuidString }
        }
        func slices(_ all: [Entry]) -> [[Entry]] {
            stride(from: 0, to: all.count, by: max(1, entriesPerMessage)).map {
                Array(all[$0..<min($0 + max(1, entriesPerMessage), all.count)])
            }
        }

        var out: [OrganizationSnapshot] = slices(entries(regular)).map {
            OrganizationSnapshot(sourceDeviceID: sourceDeviceID, entries: $0, privateBlob: nil)
        }
        let encoder = JSONEncoder()
        for slice in slices(entries(privates)) {
            guard let json = try? encoder.encode(slice), let blob = try? encrypt(json) else { continue }
            out.append(OrganizationSnapshot(sourceDeviceID: sourceDeviceID, entries: [], privateBlob: blob))
        }
        return out
    }

    /// The choices this message carries, keyed by conversation.
    func organizations(decrypt: (Data) throws -> Data) -> [UUID: Conversation.Organization] {
        var found: [UUID: Conversation.Organization] = [:]
        for entry in entries { found[entry.id] = entry.organization }
        if let privateBlob,
           let json = try? decrypt(privateBlob),
           let more = try? JSONDecoder().decode([Entry].self, from: json) {
            for entry in more { found[entry.id] = entry.organization }
        }
        return found
    }
}

/// Publishes this device's pin/archive choices and applies the ones its other
/// devices publish. See `OrganizationSnapshot`.
@MainActor
final class ConversationOrganizationSync {

    static let shared = ConversationOrganizationSync()

    /// Wire names, shared by the LAN frame and the CloudKit signal.
    static let snapshotType = "organization"
    static let requestType = "organizationRequest"

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "organization-sync")

    /// A device that opens Ari asks the others for their choices rather than
    /// waiting to be told: a signal is deleted an hour after it is sent, so
    /// anything published while this device was closed is already gone.
    private var lastRequestAt = Date.distantPast
    private var lastReplyAt = Date.distantPast
    private let requestInterval: TimeInterval = 20
    private let replyInterval: TimeInterval = 10

    private init() {}

    private func messages() -> [Data] {
        let model = ChatModel.shared
        let encoder = JSONEncoder()
        return OrganizationSnapshot.messages(
            regular: model.conversations,
            privates: model.privateConversations,
            sourceDeviceID: DeviceIdentification.deviceID,
            encrypt: { try EncryptionManager.shared.encrypt($0) }
        )
        .compactMap { try? encoder.encode($0) }
        .filter { $0.count <= CloudKitSignalService.maxPayloadSize }
    }

    /// Everything this device has recorded, to every other device, both ways.
    /// Called when a choice is made here.
    func publish() {
        if AriScreenshotMode.skipsLaunchServices { return }
        for data in messages() {
            LANPeerTransport.shared.broadcast(type: Self.snapshotType, payload: data)
            CloudKitSignalService.shared.sendSignal(type: Self.snapshotType, payloadJSON: data)
        }
    }

    /// A peer just connected over the LAN: hand it everything straight away,
    /// and ask for its own. The connection is the cheap path, so CloudKit is
    /// left out.
    func peerConnected() {
        if AriScreenshotMode.skipsLaunchServices { return }
        for data in messages() {
            LANPeerTransport.shared.broadcast(type: Self.snapshotType, payload: data)
        }
        LANPeerTransport.shared.broadcast(type: Self.requestType, payload: nil)
    }

    /// Ask the other devices for their choices. Called when Ari comes to the
    /// front, and once the signal services are up.
    func requestFromPeers() {
        if AriScreenshotMode.skipsLaunchServices { return }
        let now = Date()
        guard now.timeIntervalSince(lastRequestAt) >= requestInterval else { return }
        lastRequestAt = now
        LANPeerTransport.shared.broadcast(type: Self.requestType, payload: nil)
        CloudKitSignalService.shared.sendSignal(type: Self.requestType)
    }

    /// Another device asked. Answered at most once in a short window, so two
    /// devices opening together do not trade snapshots for ever.
    func respondToRequest() {
        let now = Date()
        guard now.timeIntervalSince(lastReplyAt) >= replyInterval else { return }
        lastReplyAt = now
        publish()
    }

    /// Apply a snapshot a peer published. Returns how many conversations on
    /// this device changed.
    @discardableResult
    func applyRemote(_ data: Data?) -> Int {
        guard let data,
              let snapshot = try? JSONDecoder().decode(OrganizationSnapshot.self, from: data),
              snapshot.sourceDeviceID != DeviceIdentification.deviceID else { return 0 }
        let found = snapshot.organizations(decrypt: { try EncryptionManager.shared.decrypt($0) })
        let changed = ChatModel.shared.applyRemoteOrganization(found)
        if changed > 0 {
            log.notice("APPLIED \(changed, privacy: .public) of \(found.count, privacy: .public) choices from=\(snapshot.sourceDeviceID.prefix(8), privacy: .public)")
            DispatchDiagnosticLog.log("organization snapshot APPLIED \(changed) of \(found.count) choices from=\(snapshot.sourceDeviceID.prefix(8))")
        }
        return changed
    }
}
