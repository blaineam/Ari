//
//  AttachmentLANSync.swift
//  Ari
//
//  Attachment BYTES over the local network.
//
//  WHY THIS EXISTS
//  `conversationPayload` made the conversation itself arrive in milliseconds
//  and left its pictures behind. A message references its media by NAME —
//  `imageFilename`, `userImageFilenames`, `attachedDocumentFilenames`,
//  `videoFilename` — and those names resolve against directories in the iCloud
//  container, so the peer rendered the answer instantly and then drew an empty
//  frame where the image goes until iCloud Drive got round to the file. Fast
//  text next to a missing picture is not "synced". This carries the bytes.
//
//  THE PROTOCOL: manifest → request → chunk → verify
//  1. `attachmentManifest` — after publishing a conversation, the sender lists
//     the files that conversation references: an opaque id, the directory, the
//     filename, the byte size and a SHA-256.
//  2. `attachmentRequest` — the receiver replies with the ids it is MISSING.
//     Pull, not push, for three reasons: the sender has no idea what the peer
//     already holds and would otherwise re-ship a conversation's whole image
//     history on every save; the receiver answers "do I have it?" with one
//     `stat`; and the receiver is the side that should meter the link, because
//     it is the side that pays for a stalled transfer in memory.
//  3. `attachmentChunk` — the sender streams the file in `chunkBytes` slices,
//     ONE FRAME IN FLIGHT AT A TIME (see BACKPRESSURE).
//  4. The receiver reassembles, hashes, and only then writes — to a temp file
//     in the destination directory, renamed into place. A partial transfer can
//     never be observed as a complete attachment.
//
//  A chunk carries only `{fileID, index, count, data}`. What a fileID MEANS
//  was settled by the manifest, so the bulk frames name no file and no
//  directory — which is also what lets a private conversation's manifest be
//  encrypted without having to encrypt anything else.
//
//  RESUMABILITY
//  Restart, not byte-level resume. A dropped connection abandons the partial
//  buffer; the next manifest (or the next publish after the peer reconnects)
//  offers the file again and the receiver asks again from chunk 0. With a 16MB
//  ceiling that costs a second or two, where byte-level resume would need
//  durable partial state on disk and a resume handshake — a lot of machinery
//  for an accelerator whose fallback is already running in parallel. What must
//  hold is that nothing is ever corrupted, and hash-verify-then-atomic-install
//  guarantees that no matter where a transfer dies.
//
//  IDEMPOTENCE
//  Receiving a file twice is a no-op: the second manifest finds it on disk and
//  never asks, and an install that finds identical bytes already in place
//  reports `.alreadyPresent` and writes nothing. Duplicate and out-of-order
//  chunks are keyed by index, so they overwrite harmlessly.
//
//  RELATIONSHIP TO iCLOUD
//  Unchanged, and it matters more here than anywhere else in this subsystem:
//  these files are IN the iCloud container. Every byte this moves is a byte
//  iCloud is already moving on its own schedule; nothing exists only because
//  of a LAN transfer. A file over the ceiling, a peer that never connects, a
//  transfer that dies halfway — every one of those leaves the attachment
//  arriving exactly as it does today.
//
//  PRIVACY
//  Private-conversation attachments are ALREADY AES-GCM ciphertext on disk:
//  `ImageEncryptionHelper` encrypts through `EncryptionManager` before writing
//  anything into a `Private…` directory. So the bytes go on the wire VERBATIM
//  and the LAN carries exactly the ciphertext the file carries, under the same
//  iCloud-Keychain passphrase — the same treatment `conversationPayload` gets,
//  reached without a second crypto layer. The manifest, which is the only part
//  that names a private file, is encrypted with that same envelope. Two
//  consequences worth stating. A receiver whose private section is locked
//  cannot read a manifest, so it falls back to the file exactly as it does for
//  payloads — but one that CAN read the manifest does not need the passphrase
//  to finish the job, because the hash is over the ciphertext, so a private
//  attachment lands on a device whose private section is locked. And a file
//  bound for a `Private…` directory that is not even shaped like a sealed box
//  is refused on arrival, so nothing gets written where the app will later
//  hand it to a decryptor.
//
//  BACKPRESSURE
//  All of this runs on one serial utility queue and never touches the main
//  thread except for a single coalesced republish once a file has landed.
//  Chunks are completion-gated: the next frame is scheduled only after the
//  transport reports the previous one processed, plus a few milliseconds, so a
//  16MB video puts at most one chunk frame in the send queue instead of 128 of
//  them. That is what keeps a big transfer from starving interactive dispatch
//  traffic on the shared connection — see `chunkBytes` for the arithmetic.
//

import Foundation
import UniformTypeIdentifiers
import CryptoKit
import os

// MARK: - Where attachment bytes live

/// One of the fixed directories under the iCloud container that attachment
/// bytes live in.
///
/// A closed set on purpose: this is the allowlist that makes a peer-supplied
/// destination safe to write to. A manifest naming anything else is refused
/// rather than resolved.
enum AttachmentDirectory: String, CaseIterable, Codable, Sendable {
    case generatedImages = "GeneratedImages"
    case privateGeneratedImages = "PrivateGeneratedImages"
    case userImages = "UserImages"
    case privateUserImages = "PrivateUserImages"
    case attachedDocuments = "AttachedDocuments"
    case privateAttachedDocuments = "PrivateAttachedDocuments"
    case generatedVideos = "GeneratedVideos"
    case privateGeneratedVideos = "PrivateGeneratedVideos"

    /// True for the encrypted tree. Everything written here is a sealed box.
    var isPrivate: Bool {
        switch self {
        case .privateGeneratedImages, .privateUserImages,
             .privateAttachedDocuments, .privateGeneratedVideos:
            return true
        case .generatedImages, .userImages, .attachedDocuments, .generatedVideos:
            return false
        }
    }

    static func generatedImages(isPrivate: Bool) -> AttachmentDirectory {
        isPrivate ? .privateGeneratedImages : .generatedImages
    }

    static func userImages(isPrivate: Bool) -> AttachmentDirectory {
        isPrivate ? .privateUserImages : .userImages
    }

    static func attachedDocuments(isPrivate: Bool) -> AttachmentDirectory {
        isPrivate ? .privateAttachedDocuments : .attachedDocuments
    }

    static func generatedVideos(isPrivate: Bool) -> AttachmentDirectory {
        isPrivate ? .privateGeneratedVideos : .generatedVideos
    }
}

/// A file a conversation message points at: which directory, which name.
struct AttachmentRef: Hashable, Sendable {
    var directory: AttachmentDirectory
    var filename: String

    /// Stable identity for bookkeeping. Not on the wire.
    var key: String { "\(directory.rawValue)/\(filename)" }
}

/// Walking a conversation's messages for the files they reference.
///
/// Pure, so the mapping from "this message field" to "that directory" can be
/// tested without a filesystem — and it is worth testing, because the mapping
/// is duplicated across a dozen call sites in `ChatView` and getting one wrong
/// here would mean writing a peer's image into the wrong tree.
enum AttachmentReferences {

    /// Every attachment the given messages point at, NEWEST FIRST and
    /// de-duplicated.
    ///
    /// Newest first because the manifest is capped: the file someone is
    /// actually staring at a placeholder for is the one that just arrived.
    static func referenced(in messages: [Message], isPrivate: Bool) -> [AttachmentRef] {
        var seen = Set<AttachmentRef>()
        var result: [AttachmentRef] = []

        func add(_ filename: String?, _ directory: AttachmentDirectory) {
            guard let filename, isTransferable(filename) else { return }
            let ref = AttachmentRef(directory: directory, filename: filename)
            guard seen.insert(ref).inserted else { return }
            result.append(ref)
        }

        for message in messages.reversed() {
            add(message.imageFilename, .generatedImages(isPrivate: isPrivate))
            add(message.userImageFilename, .userImages(isPrivate: isPrivate))
            for filename in message.userImageFilenames ?? [] {
                add(filename, .userImages(isPrivate: isPrivate))
            }
            for filename in message.attachedDocumentFilenames ?? [] {
                add(filename, .attachedDocuments(isPrivate: isPrivate))
            }
            add(message.videoFilename, .generatedVideos(isPrivate: isPrivate))
            add(message.videoThumbnailFilename, .generatedVideos(isPrivate: isPrivate))
        }
        return result
    }

    /// Whether a filename names a real file in one of those directories that
    /// we are willing to send or to write.
    ///
    /// The path checks are not theoretical tidiness. A filename arrives from a
    /// peer and is appended to a directory URL; `..`, a separator or a leading
    /// dot would let a manifest choose where the bytes land, or collide with
    /// the temp files this file itself writes. Screenshot-mode assets
    /// (`screenshot-asset://…`) fail the separator check on their own and are
    /// excluded for a different reason — they live in the asset catalog, not
    /// on disk.
    static func isTransferable(_ filename: String) -> Bool {
        guard !filename.isEmpty, filename.count <= 255 else { return false }
        guard !filename.hasPrefix(".") else { return false }
        guard !filename.contains("/"), !filename.contains("\\") else { return false }
        guard !filename.contains("..") else { return false }
        guard filename.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return true
    }

    /// Extensions Launch Services RUNS rather than shows (`x.terminal` carries a CommandString, `.command`,
    /// `.fileloc`, `.inetloc`, `.dmg`, `.pkg`, `.app`). Never installed from a peer into any attachment folder.
    private static let launchRunsExtensions: Set<String> = [
        "app", "command", "terminal", "tool", "pkg", "mpkg", "dmg", "iso", "scpt", "scptd", "applescript", "workflow",
        "action", "webloc", "inetloc", "fileloc", "url", "appex", "prefpane", "saver", "plugin", "kext", "xpc",
        "mobileconfig", "configprofile", "shortcut", "wflow", "service", "lpx", "xip", "exe", "msi", "bat", "cmd", "vbs",
    ]
    /// Further extensions a media folder never holds (scripts, pages, property lists).
    private static let scriptExtensions: Set<String> = [
        "sh", "zsh", "bash", "csh", "ksh", "fish", "py", "rb", "pl", "js", "jar", "ps1", "html", "htm", "svg", "xhtml",
        "webarchive", "plist", "dylib", "so", "bundle", "framework",
    ]

    static func hasProgramExtension(_ filename: String, strict: Bool = true) -> Bool {
        // Every dot-separated part counts: `x.terminal.png` is a PNG, but `x.png.terminal` is not.
        let parts = filename.lowercased().split(separator: ".").dropFirst().map(String.init)
        return parts.contains { launchRunsExtensions.contains($0) || (strict && scriptExtensions.contains($0)) }
    }

    /// Whether a file may be handed to the system opener for a preview: an image, movie or audio file by its
    /// real type, never a document that carries its own commands.
    static func isMediaFileForSystemOpen(_ url: URL) -> Bool {
        guard !hasProgramExtension(url.lastPathComponent),
              let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio)
    }
}

// MARK: - Wire format

/// "Conversation X references these files." Broadcast right after the
/// conversation payload it belongs to.
///
/// Every field decodes leniently, for the same reason `ConversationPayload`'s
/// do: a decode failure here is silent — the receiver drops the frame — and
/// would look exactly like "attachments stopped syncing" with nothing in the
/// log to say why.
struct AttachmentManifest: Codable, Equatable {
    var conversationID: UUID
    var sourceDeviceID: String
    var isPrivate: Bool
    /// True when `body` is ciphertext. Always true when `isPrivate` is.
    var isEncrypted: Bool
    /// JSON-encoded `[AttachmentManifestEntry]`, or its AES-GCM ciphertext.
    var body: Data

    enum CodingKeys: String, CodingKey {
        case conversationID, sourceDeviceID, isPrivate, isEncrypted, body
    }

    init(conversationID: UUID, sourceDeviceID: String, isPrivate: Bool, isEncrypted: Bool, body: Data) {
        self.conversationID = conversationID
        self.sourceDeviceID = sourceDeviceID
        self.isPrivate = isPrivate
        self.isEncrypted = isEncrypted
        self.body = body
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try container.decode(UUID.self, forKey: .conversationID)
        sourceDeviceID = try container.decodeIfPresent(String.self, forKey: .sourceDeviceID) ?? ""
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        isEncrypted = try container.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
        body = try container.decodeIfPresent(Data.self, forKey: .body) ?? Data()
    }
}

/// One offered file. `directory` is carried as its raw string and validated
/// against `AttachmentDirectory` on receipt — an unknown value is refused, not
/// guessed at.
struct AttachmentManifestEntry: Codable, Equatable, Sendable {
    var fileID: UUID
    var directory: String
    var filename: String
    var size: Int
    var sha256: String

    enum CodingKeys: String, CodingKey {
        case fileID, directory, filename, size, sha256
    }

    init(fileID: UUID, directory: String, filename: String, size: Int, sha256: String) {
        self.fileID = fileID
        self.directory = directory
        self.filename = filename
        self.size = size
        self.sha256 = sha256
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileID = try container.decode(UUID.self, forKey: .fileID)
        directory = try container.decodeIfPresent(String.self, forKey: .directory) ?? ""
        filename = try container.decodeIfPresent(String.self, forKey: .filename) ?? ""
        size = try container.decodeIfPresent(Int.self, forKey: .size) ?? 0
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256) ?? ""
    }
}

/// "Send me these." Broadcast; only the device the manifest came from answers.
struct AttachmentRequest: Codable, Equatable {
    var conversationID: UUID
    var requesterDeviceID: String
    var targetDeviceID: String
    var fileIDs: [UUID]

    enum CodingKeys: String, CodingKey {
        case conversationID, requesterDeviceID, targetDeviceID, fileIDs
    }

    init(conversationID: UUID, requesterDeviceID: String, targetDeviceID: String, fileIDs: [UUID]) {
        self.conversationID = conversationID
        self.requesterDeviceID = requesterDeviceID
        self.targetDeviceID = targetDeviceID
        self.fileIDs = fileIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try container.decodeIfPresent(UUID.self, forKey: .conversationID) ?? UUID()
        requesterDeviceID = try container.decodeIfPresent(String.self, forKey: .requesterDeviceID) ?? ""
        targetDeviceID = try container.decodeIfPresent(String.self, forKey: .targetDeviceID) ?? ""
        fileIDs = try container.decodeIfPresent([UUID].self, forKey: .fileIDs) ?? []
    }
}

/// One slice. Deliberately anonymous: no name, no directory, no conversation.
struct AttachmentChunk: Codable, Equatable {
    var fileID: UUID
    var sourceDeviceID: String
    var targetDeviceID: String
    var index: Int
    var count: Int
    var data: Data

    enum CodingKeys: String, CodingKey {
        case fileID, sourceDeviceID, targetDeviceID, index, count, data
    }

    init(fileID: UUID, sourceDeviceID: String, targetDeviceID: String, index: Int, count: Int, data: Data) {
        self.fileID = fileID
        self.sourceDeviceID = sourceDeviceID
        self.targetDeviceID = targetDeviceID
        self.index = index
        self.count = count
        self.data = data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileID = try container.decode(UUID.self, forKey: .fileID)
        sourceDeviceID = try container.decodeIfPresent(String.self, forKey: .sourceDeviceID) ?? ""
        targetDeviceID = try container.decodeIfPresent(String.self, forKey: .targetDeviceID) ?? ""
        index = try container.decodeIfPresent(Int.self, forKey: .index) ?? 0
        count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 0
        data = try container.decodeIfPresent(Data.self, forKey: .data) ?? Data()
    }
}

// MARK: - Slicing and reassembly

/// Splitting a file into frames and putting it back together. Pure.
enum AttachmentChunking {

    /// How many chunks a file of `byteCount` bytes needs. Zero bytes is zero
    /// chunks — there is nothing to send and nothing to wait for.
    static func chunkCount(forByteCount byteCount: Int, chunkSize: Int) -> Int {
        guard byteCount > 0, chunkSize > 0 else { return 0 }
        return (byteCount + chunkSize - 1) / chunkSize
    }

    /// The `index`-th slice, or nil when the index is past the end.
    ///
    /// Returns a fresh `Data`, not a slice: a `Data` slice keeps the parent's
    /// indices, and one encoded straight into JSON base64s the WHOLE parent.
    static func slice(_ data: Data, index: Int, chunkSize: Int) -> Data? {
        guard index >= 0, chunkSize > 0 else { return nil }
        let start = index * chunkSize
        guard start < data.count else { return nil }
        let end = min(start + chunkSize, data.count)
        return Data(data[start..<end])
    }

    /// Put `count` indexed parts back in order, or nil when any is missing.
    static func reassemble(_ parts: [Int: Data], count: Int) -> Data? {
        guard count > 0, parts.count == count else { return nil }
        var result = Data()
        for index in 0..<count {
            guard let part = parts[index] else { return nil }
            result.append(part)
        }
        return result
    }
}

/// SHA-256, as lowercase hex.
enum AttachmentDigest {

    static func hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Streamed, so hashing a 16MB video never holds 16MB.
    static func hexOfFile(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try? handle.read(upToCount: 256 * 1024), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Putting a received file on disk

/// The ONE place a file that arrived over the LAN is written.
///
/// Everything here takes an explicit `base` directory rather than reaching for
/// `iCloudManager`, so the whole install path — path safety, hash rejection,
/// atomicity, idempotence — is testable against a temp directory.
enum AttachmentInstaller {

    enum Outcome: Equatable {
        /// Written, hash verified.
        case installed
        /// Byte-identical content was already there. Nothing was written.
        case alreadyPresent
        /// A DIFFERENT file already has this name. A LAN peer never replaces an existing attachment (a forged manifest
        /// naming a real file, with the hash of 40 junk bytes, used to overwrite it, private ones included, and iCloud
        /// then copied the damage to every device). The mismatch is left to iCloud.
        case refusedOverwrite
        /// The bytes did not hash to what the manifest promised. NOTHING is
        /// written — a truncated or corrupted transfer leaves no trace, and
        /// iCloud delivers the file as it always would have.
        case rejectedHash
        /// The manifest named a directory outside the allowlist, or a filename
        /// that is not a plain filename.
        case rejectedPath
        /// A file bound for the private tree that is not even shaped like a
        /// sealed box.
        case rejectedPlaintextIntoPrivate
        case failed(String)
    }

    /// Resolve a peer-supplied directory + filename, or nil if either is not
    /// something we are willing to write to.
    static func destination(base: URL, directory: String, filename: String) -> URL? {
        guard let known = AttachmentDirectory(rawValue: directory) else { return nil }
        guard AttachmentReferences.isTransferable(filename) else { return nil }
        // Image and video folders hold media only; documents may be scripts and pages (the user's own files) but
        // never something Launch Services runs.
        let documents = known == .attachedDocuments || known == .privateAttachedDocuments
        guard !AttachmentReferences.hasProgramExtension(filename, strict: !documents) else { return nil }
        return base
            .appendingPathComponent(known.rawValue, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
    }

    /// Verify, then install atomically.
    ///
    /// Order matters and is the whole point: hash BEFORE anything touches the
    /// destination directory, then write a temp file beside the destination
    /// and rename it in. A rename within a directory is atomic, so no reader
    /// can ever observe a half-written attachment, and a crash mid-write
    /// leaves a temp file rather than a truncated image.
    static func install(
        _ data: Data,
        expectedSHA256: String,
        base: URL,
        directory: String,
        filename: String
    ) -> Outcome {
        guard let known = AttachmentDirectory(rawValue: directory),
              let destination = destination(base: base, directory: directory, filename: filename) else {
            return .rejectedPath
        }

        guard !expectedSHA256.isEmpty,
              AttachmentDigest.hex(of: data).caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            return .rejectedHash
        }

        // A structural gate on the private tree, and described as exactly
        // that: everything Ari writes into a `Private…` directory goes through
        // `EncryptionManager.encrypt`, so it is an AES-GCM combined box, and
        // `SealedBox(combined:)` parses one without the key. It cannot prove
        // the bytes will DECRYPT — only the passphrase can do that, and the
        // point of hashing rather than decrypting is that a private attachment
        // still lands while this device's private section is locked. What it
        // does do is refuse anything that is not even the right shape.
        if known.isPrivate, (try? AES.GCM.SealedBox(combined: data)) == nil {
            return .rejectedPlaintextIntoPrivate
        }

        let fileManager = FileManager.default
        // Already here, byte for byte: the second delivery of the same file
        // costs one hash and no I/O.
        if let existing = try? Data(contentsOf: destination),
           existing.count == data.count,
           AttachmentDigest.hex(of: existing).caseInsensitiveCompare(expectedSHA256) == .orderedSame {
            return .alreadyPresent
        }

        let folder = destination.deletingLastPathComponent()
        // A leading dot keeps the temp out of the directory listings the media
        // gallery and the migration sweeps walk, and `isTransferable` refuses
        // dot-leading names, so no manifest can ever name one.
        let temporary = folder.appendingPathComponent(".ari-incoming-\(UUID().uuidString).part", isDirectory: false)

        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            // The protection class `ImageEncryptionHelper` puts on everything
            // it writes into these directories — asked for only on iOS, where
            // it means something. On macOS there is no passcode-derived
            // protection class to apply, and asking anyway does not degrade
            // quietly: depending on where the file lands the write fails
            // outright with "You don't have permission to save the file",
            // which is a spectacularly misleading way to be told an option is
            // unsupported, and is exactly how this line first failed.
            #if os(iOS)
            let writeOptions: Data.WritingOptions = [.completeFileProtection]
            #else
            let writeOptions: Data.WritingOptions = []
            #endif
            try data.write(to: temporary, options: writeOptions)
            // Re-checked after the write: a file may have appeared meanwhile. moveItem refuses an existing destination.
            guard !fileManager.fileExists(atPath: destination.path) else {
                try? fileManager.removeItem(at: temporary)
                return .refusedOverwrite
            }
            try fileManager.moveItem(at: temporary, to: destination)
            return .installed
        } catch {
            try? fileManager.removeItem(at: temporary)
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Manifest diffing

/// Deciding what to ask for. Pure, with the filesystem behind a closure.
enum AttachmentManifestDiff {

    /// Entries the receiver does not already hold.
    ///
    /// "Hold" is decided by existence and byte size, not by hashing the local
    /// file. Hashing every local candidate on every manifest would mean
    /// re-reading a conversation's whole media set each time a message lands,
    /// and these filenames are UUID- or timestamp-stamped and written once, so
    /// same-name-same-size-different-content does not happen. The hash is
    /// still carried and still checked — it is what verifies the TRANSFER,
    /// which is the thing that can actually be truncated or corrupted.
    static func missing(
        from entries: [AttachmentManifestEntry],
        localSize: (AttachmentManifestEntry) -> Int?
    ) -> [AttachmentManifestEntry] {
        entries.filter { entry in
            guard AttachmentDirectory(rawValue: entry.directory) != nil,
                  AttachmentReferences.isTransferable(entry.filename),
                  entry.size > 0 else {
                return false
            }
            // Any local file of that name counts as held, whatever its size: a LAN peer never replaces an existing
            // attachment, so a size mismatch (half-delivered iCloud copy, or a forged manifest) is not asked for.
            return localSize(entry) == nil
        }
    }
}

// MARK: - Transport half

/// Sender and receiver for attachment bytes over `LANPeerTransport`.
///
/// Not `@MainActor`: everything runs on one serial utility queue. Bulk data
/// has no business on the main thread, and the only main-actor hop in here is
/// one coalesced republish after a file has landed, so the bubble that is
/// showing a placeholder re-reads it.
final class AttachmentLANSync: @unchecked Sendable {

    static let shared = AttachmentLANSync()

    // MARK: Tunables

    /// Above this a file is left to iCloud.
    ///
    /// 16MB covers everything a person sits and waits for: a 1024² generated
    /// PNG is 1.5–3MB, an iPhone photo 2–5MB, an attached document a few
    /// hundred KB — all of them well inside it, with headroom for a burst of
    /// several in one message. At the ceiling a transfer is 128 chunks and
    /// finishes in a second or two on ordinary Wi-Fi, so the link is never
    /// occupied for long and the receiver never buffers more than
    /// `maxFilesInFlight × 16MB` (32MB) at once — a number an iPhone can hold
    /// without flinching. What falls outside is essentially one thing:
    /// generated video, which runs to tens of megabytes and which nobody
    /// watches appear in real time. For those, iCloud's own background
    /// transfer is genuinely the better tool — it resumes, it survives a quit,
    /// and it does not hold a chat responsive-or-not hostage to a 60MB
    /// upload — and the file arrives exactly the way it does today.
    static let maxFileBytes = 16 * 1024 * 1024

    /// Raw bytes per chunk.
    ///
    /// The transport refuses a frame over 4MB, and the envelope inflates what
    /// it carries twice: the chunk's `data` is base64'd into the chunk JSON,
    /// and the whole chunk JSON is base64'd again into `LANMessage`. 128KB of
    /// payload is therefore ≈235KB on the wire — comfortably inside the limit,
    /// and small enough that an interactive dispatch frame queued behind one
    /// waits about 20ms on a normal Wi-Fi link. That number is the reason this
    /// shares the existing connection instead of opening a second one: a
    /// second connection would need its own Bonjour service, its own TLS
    /// handshake and its own place in the restart/lifecycle logic — real
    /// surface, for an accelerator — to buy back 20ms that completion-gated
    /// chunking already bounds.
    static let chunkBytes = 128 * 1024

    /// Files being pulled at once. Two, so a slow file does not block a fast
    /// one, and not more, because each one costs its full size in memory
    /// until it verifies.
    static let maxFilesInFlight = 2

    /// Files offered per manifest. Bounds the hashing a publish can trigger
    /// and keeps the manifest frame small; a conversation with a long media
    /// history drains at this rate across successive publishes, and iCloud is
    /// carrying the backlog in parallel regardless.
    static let maxManifestEntries = 32

    /// A transfer that has heard nothing for this long is abandoned; its
    /// buffer is freed and the file is left to iCloud until it is offered
    /// again.
    private static let transferTimeout: TimeInterval = 60

    /// Do not re-ask for the same file more often than this. A peer that
    /// cannot produce a file it offered must not be asked once per publish.
    private static let rerequestInterval: TimeInterval = 30

    /// Minimum gap between walking one conversation for its attachments.
    private static let announceInterval: TimeInterval = 1.0

    /// Breathing room between chunks, on top of waiting for the transport to
    /// report the previous one processed. Cheap insurance that a long transfer
    /// leaves gaps for heartbeats, stream deltas and queue signals.
    private static let interChunkPauseMilliseconds = 3

    /// At most one republish per conversation per second. Assigning
    /// `ChatModel.current` rebuilds ChatView and everything hosted in it —
    /// `ChatModel.notePublish` exists because that cost has bitten this app
    /// three separate times.
    private static let republishInterval: TimeInterval = 1.0

    // MARK: State (queue-confined)

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "attachment-lan")
    private let queue = DispatchQueue(label: "com.ari.attachment-lan", qos: .utility)

    /// What this device has offered, per conversation, so republishing a
    /// conversation costs no re-hashing and no repeated frames.
    private var announced: [UUID: Set<String>] = [:]
    /// ref.key → what we measured, so a file is hashed once per launch.
    struct Fingerprint: Equatable {
        var fileID: UUID
        var size: Int
        var modified: Date
        var sha256: String
    }
    private var fingerprints: [String: Fingerprint] = [:]
    /// fileID → what we offered under it, so a request can be answered.
    private var offered: [UUID: AttachmentManifestEntry] = [:]
    /// Last time each conversation was walked for references, so streaming —
    /// which republishes several times a second — doesn't re-walk a
    /// 340-message conversation on the main thread every time.
    private var lastAnnouncedAt: [UUID: Date] = [:]

    /// Files asked for and not yet sent, oldest first.
    private var sendQueue: [(fileID: UUID, requester: String)] = []
    private var isSending = false

    /// fileID → what a peer offered us under it.
    private var incoming: [UUID: (entry: AttachmentManifestEntry, source: String, conversationID: UUID)] = [:]
    /// Known missing, not yet requested.
    private var pending: [UUID] = []
    /// Requested and not yet complete.
    private var inFlight: [UUID: Date] = [:]
    private var requestedAt: [UUID: Date] = [:]
    /// fileID → parts received so far.
    private var transfers: [UUID: (parts: [Int: Data], count: Int, lastChunkAt: Date)] = [:]
    private var lastRepublish: [UUID: Date] = [:]

    // MARK: Environment

    /// Who this device is, where attachments live, whether anyone is
    /// listening, and how a frame leaves. The app uses the singleton's
    /// defaults; tests wire two instances to each other directly so the
    /// manifest → request → chunk → install exchange runs in one process
    /// against temp directories, with no network and no iCloud container.
    private let localDeviceID: () -> String
    private let baseDirectory: () -> URL
    private let hasPeers: () -> Bool
    typealias Send = (_ type: String, _ payload: Data, _ completion: (() -> Void)?) -> Void
    private let send: Send

    private init() {
        localDeviceID = { DeviceIdentification.deviceID }
        baseDirectory = { iCloudManager.shared.getDocumentsDirectory() }
        hasPeers = { LANPeerTransport.shared.hasConnectedPeers }
        send = { type, payload, completion in
            LANPeerTransport.shared.broadcast(type: type, payload: payload, completion: completion)
        }
    }

    /// Test seam: an instance with its own identity, attachment root and
    /// outbound path. Never used by the app.
    init(deviceID: String, base: URL, hasPeers: @escaping () -> Bool = { true }, send: @escaping Send) {
        localDeviceID = { deviceID }
        baseDirectory = { base }
        self.hasPeers = hasPeers
        self.send = send
    }

    /// Test seam: wait until everything already queued on this instance's
    /// queue has run.
    func waitForQueuedWork() {
        queue.sync {}
    }

    // MARK: Sending — announce

    /// Offer a conversation's attachments to any connected peer.
    ///
    /// Called from `ConversationPayloadSync.publish` AFTER the durable write,
    /// and deliberately also when the payload itself was too big to send: an
    /// image is useful to the peer whether the conversation reached it over
    /// the LAN or is still coming over iCloud, because attachments are keyed
    /// by directory and filename, not by the conversation record.
    @MainActor
    func announce(_ conversation: Conversation) {
        if AriScreenshotMode.isActive { return }
        guard hasPeers() else { return }

        let conversationID = conversation.id
        let isPrivate = conversation.isPrivate
        let messages = conversation.messages
        queue.async { [self] in
            // Throttled here rather than at the caller: a dispatched run
            // republishes several times a second and the walk below is O(all
            // messages). A new attachment waiting an extra second is nothing;
            // the file it belongs to takes longer than that to move.
            let now = Date()
            if let last = lastAnnouncedAt[conversationID],
               now.timeIntervalSince(last) < Self.announceInterval {
                return
            }
            lastAnnouncedAt[conversationID] = now

            let refs = AttachmentReferences.referenced(in: messages, isPrivate: isPrivate)
            guard !refs.isEmpty else { return }
            announceOnQueue(conversationID: conversationID, isPrivate: isPrivate, refs: refs)
        }
    }

    /// A peer just connected. It holds none of what has already been offered,
    /// and the bookkeeping that makes republishing free is exactly what would
    /// leave it with nothing — so forget what has been offered and let the
    /// next publish offer it all again.
    ///
    /// Driven by the transport rather than by watching a peer COUNT, because a
    /// peer that drops and comes back leaves the count where it started: 1 → 0
    /// → 1, with no publish in between to notice the dip.
    func peerConnected() {
        queue.async { [self] in
            announced.removeAll()
            lastAnnouncedAt.removeAll()
        }
    }

    private func announceOnQueue(
        conversationID: UUID,
        isPrivate: Bool,
        refs: [AttachmentRef]
    ) {
        sweep()

        let base = baseDirectory()
        let alreadyOffered = announced[conversationID] ?? []
        let build = Self.buildManifest(
            refs: refs, base: base, alreadyOffered: alreadyOffered, fingerprints: &fingerprints
        )

        for skipped in build.overCeiling {
            log.notice("TOO-BIG \(skipped.ref.key, privacy: .public) \(skipped.size, privacy: .public)B")
            DispatchDiagnosticLog.log(
                "LAN attachment SKIPPED \(skipped.ref.key) \(Self.human(skipped.size)) — over the \(Self.human(Self.maxFileBytes)) LAN ceiling; iCloud carries it"
            )
        }

        announced[conversationID] = alreadyOffered.union(build.handledKeys)
        let entries = build.entries
        for entry in entries { offered[entry.fileID] = entry }
        guard !entries.isEmpty else { return }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var body = try? encoder.encode(entries) else { return }

        var isEncrypted = false
        if isPrivate {
            // The manifest is the only part of this path that names a private
            // file. It goes out under the same envelope the conversation
            // payload uses, keyed by the passphrase the peer already holds.
            guard let cipher = try? EncryptionManager.shared.encrypt(body) else {
                log.error("ENCRYPT-FAILED conv=\(conversationID.uuidString.prefix(8), privacy: .public)")
                DispatchDiagnosticLog.log(
                    "LAN attachment SKIPPED conv=\(conversationID.uuidString.prefix(8)) — could not encrypt the manifest; iCloud carries them"
                )
                return
            }
            body = cipher
            isEncrypted = true
        }

        let manifest = AttachmentManifest(
            conversationID: conversationID,
            sourceDeviceID: localDeviceID(),
            isPrivate: isPrivate,
            isEncrypted: isEncrypted,
            body: body
        )
        guard let frame = try? encoder.encode(manifest) else { return }
        send("attachmentManifest", frame, nil)

        log.notice("MANIFEST conv=\(conversationID.uuidString.prefix(8), privacy: .public) files=\(entries.count, privacy: .public)")
        DispatchDiagnosticLog.log(
            "LAN attachment MANIFEST SENT conv=\(conversationID.uuidString.prefix(8)) \(entries.count) file(s), \(Self.human(build.offeredBytes)) offered\(isEncrypted ? ", manifest encrypted" : "")"
        )
    }

    /// What one manifest turned out to be.
    struct ManifestBuild {
        var entries: [AttachmentManifestEntry] = []
        var offeredBytes = 0
        /// Refs that have now been dealt with — offered, or permanently
        /// declined — and must not be looked at again for this conversation.
        /// A ref that simply isn't on disk yet is deliberately NOT in here, so
        /// the next publish looks again once iCloud or a generation delivers it.
        var handledKeys: Set<String> = []
        /// Left to iCloud for being over the ceiling, with the size that put
        /// them there, so the caller can say so once.
        var overCeiling: [(ref: AttachmentRef, size: Int)] = []
    }

    /// Measure and hash the files a conversation references, and turn the ones
    /// worth moving into manifest entries.
    ///
    /// Static, with the directory injected, so the rules that decide what goes
    /// on the wire — the ceiling, the per-manifest cap, the "not on disk yet"
    /// case, the hash cache — can be exercised against real files in a temp
    /// directory without a transport or an iCloud container.
    static func buildManifest(
        refs: [AttachmentRef],
        base: URL,
        alreadyOffered: Set<String>,
        limit: Int = maxManifestEntries,
        ceiling: Int = maxFileBytes,
        fingerprints: inout [String: Fingerprint]
    ) -> ManifestBuild {
        var build = ManifestBuild()

        for ref in refs where !alreadyOffered.contains(ref.key) {
            if build.entries.count >= limit { break }

            let url = base.appendingPathComponent(ref.directory.rawValue, isDirectory: true)
                .appendingPathComponent(ref.filename, isDirectory: false)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int, size > 0 else {
                // Not on disk yet — a generation still in flight, or a file
                // iCloud has not brought down here either. Left unhandled so
                // the next publish looks again.
                continue
            }

            if size > ceiling {
                build.handledKeys.insert(ref.key)
                build.overCeiling.append((ref, size))
                continue
            }

            let modified = (attributes[.modificationDate] as? Date) ?? .distantPast
            let fingerprint: Fingerprint
            if let cached = fingerprints[ref.key], cached.size == size, cached.modified == modified {
                fingerprint = cached
            } else {
                guard let sha = AttachmentDigest.hexOfFile(at: url) else { continue }
                // The id is minted with the fingerprint and survives
                // re-announcement, so two manifests for the same bytes name
                // the same file.
                fingerprint = Fingerprint(fileID: UUID(), size: size, modified: modified, sha256: sha)
                fingerprints[ref.key] = fingerprint
            }

            // No plaintext check on this side, deliberately: the bytes about
            // to go on the wire are the file's OWN bytes, and every writer of
            // a `Private…` directory in this app encrypts before it writes. If
            // that ever stopped being true the bug would be that private media
            // is sitting unencrypted in the iCloud container, not that the LAN
            // moved it. The receiver still checks the shape.
            build.entries.append(
                AttachmentManifestEntry(
                    fileID: fingerprint.fileID,
                    directory: ref.directory.rawValue,
                    filename: ref.filename,
                    size: size,
                    sha256: fingerprint.sha256
                )
            )
            build.offeredBytes += size
            build.handledKeys.insert(ref.key)
        }
        return build
    }

    // MARK: Receiving — dispatch

    /// Entry point from `LANPeerTransport`. Runs on the transport's queue and
    /// hands straight over to ours; nothing here reaches the main thread.
    func handle(type: String, payload: Data?) {
        guard let payload else { return }
        queue.async { [self] in
            switch type {
            case "attachmentManifest": receiveManifest(payload)
            case "attachmentRequest": receiveRequest(payload)
            case "attachmentChunk": receiveChunk(payload)
            default: break
            }
        }
    }

    // MARK: Receiving — manifest

    private func receiveManifest(_ data: Data) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(AttachmentManifest.self, from: data) else {
            log.error("MANIFEST-DECODE-FAILED (\(data.count, privacy: .public)B)")
            return
        }
        guard manifest.sourceDeviceID != localDeviceID() else { return }

        var body = manifest.body
        if manifest.isEncrypted {
            guard let plain = try? EncryptionManager.shared.decrypt(body) else {
                // Locked private section, or a passphrase these two devices do
                // not share. Exactly the payload path's behaviour: nothing is
                // lost but latency, because the files are in iCloud too.
                DispatchDiagnosticLog.log(
                    "LAN attachment MANIFEST SKIPPED conv=\(manifest.conversationID.uuidString.prefix(8)) — could not decrypt (locked private section); iCloud carries them"
                )
                return
            }
            body = plain
        }

        // A private conversation's manifest always leaves its device
        // encrypted. One that claims to be private and arrived in the clear is
        // not acted on.
        guard !(manifest.isPrivate && !manifest.isEncrypted) else {
            log.error("REFUSED plaintext manifest for a private conversation")
            DispatchDiagnosticLog.log(
                "LAN attachment MANIFEST REFUSED conv=\(manifest.conversationID.uuidString.prefix(8)) — claims private but arrived unencrypted"
            )
            return
        }

        guard let decoded = try? decoder.decode([AttachmentManifestEntry].self, from: body) else {
            log.error("MANIFEST-BODY-DECODE-FAILED")
            return
        }
        // The sender's caps are not the receiver's: a peer can list any number of entries
        // and claim any size (`Int.max` makes every chunk "within the promise" and grows the
        // buffer without bound on a phone). Enforce the ceilings here too.
        let entries = Array(decoded.filter { $0.size > 0 && $0.size <= Self.maxFileBytes }
            .prefix(Self.maxManifestEntries * 4))

        let base = baseDirectory()
        let missing = AttachmentManifestDiff.missing(from: entries) { entry in
            guard let url = AttachmentInstaller.destination(
                base: base, directory: entry.directory, filename: entry.filename
            ) else { return nil }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return nil
            }
            return attributes[.size] as? Int
        }

        DispatchDiagnosticLog.log(
            "LAN attachment MANIFEST APPLIED conv=\(manifest.conversationID.uuidString.prefix(8)) from=\(manifest.sourceDeviceID.prefix(8)): \(missing.count) of \(entries.count) file(s) missing here"
        )
        guard !missing.isEmpty else { return }

        // A transfer already running for this file is left strictly alone —
        // re-registering it would discard the parts already buffered.
        for entry in missing where transfers[entry.fileID] == nil {
            // At most 256 files tracked at once; anything more waits for a later manifest.
            guard incoming.count < 256 || incoming[entry.fileID] != nil else { break }
            incoming[entry.fileID] = (entry, manifest.sourceDeviceID, manifest.conversationID)
            if !pending.contains(entry.fileID), inFlight[entry.fileID] == nil {
                pending.append(entry.fileID)
            }
        }
        requestMore()
    }

    /// Ask for as many missing files as the in-flight budget allows, one
    /// request frame per device that owes us something.
    private func requestMore() {
        sweep()
        guard inFlight.count < Self.maxFilesInFlight, !pending.isEmpty else { return }

        let now = Date()
        var budget = Self.maxFilesInFlight - inFlight.count
        var byTarget: [String: (conversationID: UUID, fileIDs: [UUID])] = [:]
        var stillPending: [UUID] = []

        for fileID in pending {
            // A file whose manifest entry we no longer hold is dropped; every
            // other reason to skip keeps it queued for the next round.
            guard let record = incoming[fileID] else { continue }
            guard budget > 0 else {
                stillPending.append(fileID)
                continue
            }
            if let asked = requestedAt[fileID], now.timeIntervalSince(asked) < Self.rerequestInterval {
                stillPending.append(fileID)
                continue
            }
            var group = byTarget[record.source] ?? (conversationID: record.conversationID, fileIDs: [])
            group.fileIDs.append(fileID)
            byTarget[record.source] = group
            requestedAt[fileID] = now
            inFlight[fileID] = now
            budget -= 1
        }
        pending = stillPending

        guard !byTarget.isEmpty else { return }
        let encoder = JSONEncoder()
        var askedCount = 0
        for (target, group) in byTarget {
            let request = AttachmentRequest(
                conversationID: group.conversationID,
                requesterDeviceID: localDeviceID(),
                targetDeviceID: target,
                fileIDs: group.fileIDs
            )
            guard let frame = try? encoder.encode(request) else { continue }
            send("attachmentRequest", frame, nil)
            askedCount += group.fileIDs.count
        }
        guard askedCount > 0 else { return }
        DispatchDiagnosticLog.log("LAN attachment REQUESTED \(askedCount) file(s), \(pending.count) still queued")

        // Nothing else wakes this up if the peer simply never answers.
        queue.asyncAfter(deadline: .now() + Self.transferTimeout) { [weak self] in
            self?.sweep()
            self?.requestMore()
        }
    }

    // MARK: Sending — chunks

    private func receiveRequest(_ data: Data) {
        guard let request = try? JSONDecoder().decode(AttachmentRequest.self, from: data) else { return }
        guard request.targetDeviceID == localDeviceID() else { return }
        guard request.requesterDeviceID != localDeviceID() else { return }

        for fileID in request.fileIDs where offered[fileID] != nil {
            guard !sendQueue.contains(where: { $0.fileID == fileID && $0.requester == request.requesterDeviceID })
            else { continue }
            sendQueue.append((fileID, request.requesterDeviceID))
        }
        pumpSendQueue()
    }

    /// One file, and inside it one chunk, at a time.
    private func pumpSendQueue() {
        guard !isSending else { return }
        let base = baseDirectory()

        while !sendQueue.isEmpty {
            let next = sendQueue.removeFirst()
            guard let entry = offered[next.fileID] else { continue }

            guard let url = AttachmentInstaller.destination(
                base: base, directory: entry.directory, filename: entry.filename
            ), let handle = try? FileHandle(forReadingFrom: url) else {
                DispatchDiagnosticLog.log(
                    "LAN attachment SKIPPED \(entry.directory)/\(entry.filename) — gone from disk since it was offered; iCloud carries it"
                )
                continue
            }

            let count = AttachmentChunking.chunkCount(forByteCount: entry.size, chunkSize: Self.chunkBytes)
            guard count > 0 else {
                try? handle.close()
                continue
            }

            isSending = true
            sendChunk(
                index: 0, count: count, entry: entry,
                requester: next.requester, handle: handle, startedAt: Date()
            )
            return
        }
    }

    private func sendChunk(
        index: Int,
        count: Int,
        entry: AttachmentManifestEntry,
        requester: String,
        handle: FileHandle,
        startedAt: Date
    ) {
        guard index < count else {
            try? handle.close()
            let elapsed = Date().timeIntervalSince(startedAt)
            log.notice("SENT \(entry.filename, privacy: .public) chunks=\(count, privacy: .public)")
            DispatchDiagnosticLog.log(
                "LAN attachment SENT \(entry.directory)/\(entry.filename) id=\(entry.fileID.uuidString.prefix(8)) \(Self.human(entry.size)) in \(count) chunk(s) to \(requester.prefix(8)) in \(String(format: "%.1f", elapsed))s"
            )
            isSending = false
            pumpSendQueue()
            return
        }

        guard let slice = try? handle.read(upToCount: Self.chunkBytes), !slice.isEmpty else {
            try? handle.close()
            DispatchDiagnosticLog.log(
                "LAN attachment SKIPPED \(entry.directory)/\(entry.filename) — read failed at chunk \(index + 1)/\(count); iCloud carries it"
            )
            isSending = false
            pumpSendQueue()
            return
        }

        let chunk = AttachmentChunk(
            fileID: entry.fileID,
            sourceDeviceID: localDeviceID(),
            targetDeviceID: requester,
            index: index,
            count: count,
            data: slice
        )
        guard let frame = try? JSONEncoder().encode(chunk) else {
            try? handle.close()
            isSending = false
            pumpSendQueue()
            return
        }

        // The next frame is built only once the transport says this one is
        // through, so a 16MB video puts one chunk in the send queue rather
        // than 128 of them — which is what keeps dispatch traffic moving on
        // the shared connection.
        send("attachmentChunk", frame) { [weak self] in
            guard let self else {
                try? handle.close()
                return
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(Self.interChunkPauseMilliseconds)) {
                self.sendChunk(
                    index: index + 1, count: count, entry: entry,
                    requester: requester, handle: handle, startedAt: startedAt
                )
            }
        }
    }

    // MARK: Receiving — chunks

    private func receiveChunk(_ data: Data) {
        guard let chunk = try? JSONDecoder().decode(AttachmentChunk.self, from: data) else { return }
        guard chunk.targetDeviceID == localDeviceID() else { return }
        guard let record = incoming[chunk.fileID] else { return }  // never asked for it
        // Only files actually requested (queued or in flight), and never more than the LAN ceiling.
        guard inFlight[chunk.fileID] != nil || transfers[chunk.fileID] != nil,
              record.entry.size <= Self.maxFileBytes else { return }
        // Only the device that offered the file may send its chunks (any peer could inject or overwrite parts of another's
        // transfer), and never more slices than the LAN ceiling can need.
        guard chunk.sourceDeviceID == record.source,
              chunk.count <= AttachmentChunking.chunkCount(forByteCount: Self.maxFileBytes, chunkSize: 1_024) else { return }
        guard chunk.count > 0, chunk.count <= 100_000,
              chunk.index >= 0, chunk.index < chunk.count,
              !chunk.data.isEmpty else { return }

        var transfer = transfers[chunk.fileID] ?? (parts: [:], count: chunk.count, lastChunkAt: Date())
        // A sender that restarted mid-file with a different chunk size starts
        // the buffer over rather than mixing two slicings.
        if transfer.count != chunk.count {
            transfer = (parts: [:], count: chunk.count, lastChunkAt: Date())
        }
        transfer.parts[chunk.index] = chunk.data
        transfer.lastChunkAt = Date()

        let received = transfer.parts.values.reduce(0) { $0 + $1.count }
        guard received <= record.entry.size else {
            // More bytes than were promised: not a transfer we can finish.
            transfers[chunk.fileID] = nil
            finish(fileID: chunk.fileID)
            DispatchDiagnosticLog.log(
                "LAN attachment SKIPPED \(record.entry.directory)/\(record.entry.filename) — overran the promised \(Self.human(record.entry.size)); iCloud carries it"
            )
            return
        }
        transfers[chunk.fileID] = transfer

        guard let assembled = AttachmentChunking.reassemble(transfer.parts, count: transfer.count) else {
            return  // still filling in
        }
        transfers[chunk.fileID] = nil
        install(assembled, for: chunk.fileID, record: record)
    }

    private func install(
        _ data: Data,
        for fileID: UUID,
        record: (entry: AttachmentManifestEntry, source: String, conversationID: UUID)
    ) {
        let base = baseDirectory()
        let outcome = AttachmentInstaller.install(
            data,
            expectedSHA256: record.entry.sha256,
            base: base,
            directory: record.entry.directory,
            filename: record.entry.filename
        )
        finish(fileID: fileID)

        let label = "\(record.entry.directory)/\(record.entry.filename) id=\(fileID.uuidString.prefix(8)) \(Self.human(data.count))"
        switch outcome {
        case .installed:
            log.notice("RECEIVED \(record.entry.filename, privacy: .public) \(data.count, privacy: .public)B")
            DispatchDiagnosticLog.log(
                "LAN attachment RECEIVED \(label) from=\(record.source.prefix(8)) — hash verified, installed"
            )
            republish(record.conversationID)
        case .alreadyPresent:
            DispatchDiagnosticLog.log("LAN attachment RECEIVED \(label) — already here byte for byte, nothing written")
        case .refusedOverwrite:
            DispatchDiagnosticLog.log("LAN attachment SKIPPED \(label) — a different file already has this name; not replaced, iCloud decides")
        case .rejectedHash:
            log.error("HASH-MISMATCH \(record.entry.filename, privacy: .public)")
            DispatchDiagnosticLog.log(
                "LAN attachment SKIPPED \(label) — hash mismatch (truncated or corrupted); discarded, iCloud carries it"
            )
        case .rejectedPath:
            DispatchDiagnosticLog.log("LAN attachment SKIPPED \(label) — manifest named a directory or filename we will not write")
        case .rejectedPlaintextIntoPrivate:
            DispatchDiagnosticLog.log("LAN attachment SKIPPED \(label) — not a sealed box, refusing to write it into the private tree")
        case .failed(let reason):
            DispatchDiagnosticLog.log("LAN attachment SKIPPED \(label) — write failed: \(reason); iCloud carries it")
        }
    }

    /// Clear a file out of the in-flight bookkeeping and pull the next one.
    private func finish(fileID: UUID) {
        inFlight[fileID] = nil
        transfers[fileID] = nil
        // Never evicted before: 256 distinct files stopped LAN sync until the app restarted.
        incoming[fileID] = nil
        requestedAt[fileID] = nil
        pending.removeAll { $0 == fileID }
        requestMore()
    }

    /// Free anything that has gone quiet. Called on every manifest and on a
    /// timer armed with each request, so a peer that vanishes mid-file cannot
    /// leave a buffer behind.
    private func sweep() {
        let now = Date()
        for (fileID, transfer) in transfers
        where now.timeIntervalSince(transfer.lastChunkAt) > Self.transferTimeout {
            transfers[fileID] = nil
            inFlight[fileID] = nil
            if let record = incoming[fileID] {
                DispatchDiagnosticLog.log(
                    "LAN attachment SKIPPED \(record.entry.directory)/\(record.entry.filename) — transfer went quiet, buffer dropped; iCloud carries it"
                )
            }
        }
        for (fileID, asked) in inFlight
        where now.timeIntervalSince(asked) > Self.transferTimeout && transfers[fileID] == nil {
            inFlight[fileID] = nil
        }
    }

    /// Nudge the UI so a bubble showing a placeholder re-reads the file that
    /// just landed. Coalesced hard: `ChatModel` republication rebuilds
    /// ChatView and everything hosted in it.
    private func republish(_ conversationID: UUID) {
        let now = Date()
        if let last = lastRepublish[conversationID], now.timeIntervalSince(last) < Self.republishInterval {
            return
        }
        lastRepublish[conversationID] = now
        Task { @MainActor in
            let model = ChatModel.shared
            guard let current = model.current, current.id == conversationID else { return }
            model.current = current
        }
    }

    // MARK: Formatting

    static func human(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.1fMB", Double(bytes) / (1024 * 1024))
        }
        if bytes >= 1024 {
            return "\(bytes / 1024)KB"
        }
        return "\(bytes)B"
    }
}
