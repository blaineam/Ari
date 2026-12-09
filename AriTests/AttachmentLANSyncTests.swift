//
//  AttachmentLANSyncTests.swift
//  AriTests
//
//  The rules that decide which attachment bytes go on the local network, and
//  what a device is allowed to do with the ones that arrive.
//
//  `conversationPayload` made a conversation arrive in milliseconds and left
//  its pictures on iCloud's schedule, so a peer rendered the answer and drew a
//  placeholder next to it. Carrying the bytes fixes that and introduces the
//  one failure this path must never have: a partial or corrupted transfer
//  observed as a finished attachment. Everything below is either "we asked for
//  the right thing" or "we refused to write the wrong thing".
//

import XCTest
import CryptoKit
@testable import Ari

// MARK: - What a conversation points at

final class AttachmentReferenceTests: XCTestCase {

    private func message(_ configure: (inout Message) -> Void) -> Message {
        var message = Message(content: "m", isCurrentUser: false)
        configure(&message)
        return message
    }

    /// Every media field a message can carry maps to the directory that field's
    /// files actually live in. This mapping is spelled out at a dozen call
    /// sites in ChatView; getting one wrong here would write a peer's image
    /// into the wrong tree.
    func testEveryMediaFieldMapsToItsDirectory() {
        let message = message {
            $0.imageFilename = "generated_1.png"
            $0.userImageFilename = "user_image_a.jpg"
            $0.userImageFilenames = ["user_image_b.jpg", "user_image_c.jpg"]
            $0.attachedDocumentFilenames = ["doc.txt"]
            $0.videoFilename = "sora.mp4"
            $0.videoThumbnailFilename = "sora_thumb.jpg"
        }

        let refs = AttachmentReferences.referenced(in: [message], isPrivate: false)

        XCTAssertEqual(
            Set(refs),
            [
                AttachmentRef(directory: .generatedImages, filename: "generated_1.png"),
                AttachmentRef(directory: .userImages, filename: "user_image_a.jpg"),
                AttachmentRef(directory: .userImages, filename: "user_image_b.jpg"),
                AttachmentRef(directory: .userImages, filename: "user_image_c.jpg"),
                AttachmentRef(directory: .attachedDocuments, filename: "doc.txt"),
                AttachmentRef(directory: .generatedVideos, filename: "sora.mp4"),
                AttachmentRef(directory: .generatedVideos, filename: "sora_thumb.jpg")
            ]
        )
    }

    /// A private conversation's media lives in the parallel encrypted tree.
    func testPrivateConversationResolvesToThePrivateTree() {
        let message = message {
            $0.imageFilename = "generated_1.png"
            $0.userImageFilenames = ["user_image_b.jpg"]
            $0.attachedDocumentFilenames = ["doc.txt"]
            $0.videoFilename = "sora.mp4"
        }

        let directories = Set(
            AttachmentReferences.referenced(in: [message], isPrivate: true).map(\.directory)
        )
        XCTAssertEqual(
            directories,
            [.privateGeneratedImages, .privateUserImages, .privateAttachedDocuments, .privateGeneratedVideos]
        )
        XCTAssertTrue(directories.allSatisfy(\.isPrivate))
    }

    /// Newest first, because the manifest is capped and the file someone is
    /// staring at a placeholder for is the one that just arrived.
    func testNewestMessagesAreOfferedFirstAndDuplicatesCollapse() {
        let old = message { $0.imageFilename = "old.png" }
        let shared = message { $0.imageFilename = "shared.png" }
        let newest = message {
            $0.imageFilename = "shared.png"
            $0.userImageFilename = "new.jpg"
        }

        let refs = AttachmentReferences.referenced(in: [old, shared, newest], isPrivate: false)

        XCTAssertEqual(
            refs.map(\.filename), ["shared.png", "new.jpg", "old.png"],
            "the newest message's files come first, and a repeated filename appears once"
        )
    }

    /// Screenshot-mode assets live in the asset catalog, not on disk, and their
    /// "filename" is a URL. Nothing to send.
    func testScreenshotAssetsAreNotAttachments() {
        let message = message { $0.imageFilename = "\(ariScreenshotAssetScheme)://demo-image" }
        XCTAssertTrue(AttachmentReferences.referenced(in: [message], isPrivate: false).isEmpty)
    }

    /// A filename arrives from a peer and gets appended to a directory URL.
    /// These are the shapes that must never survive that.
    func testFilenamesThatCouldEscapeTheDirectoryAreRefused() {
        for hostile in ["../../secrets.json", "sub/dir.png", "back\\slash.png", "..", ".", "",
                        ".ari-incoming-abc.part", "with\u{0}null.png"] {
            XCTAssertFalse(
                AttachmentReferences.isTransferable(hostile),
                "\(hostile.debugDescription) must not be treated as a plain filename"
            )
        }
        for benign in ["generated_1759000000.png", "user_image_9E1C-4.jpg", "A B C.pdf", "résumé.txt"] {
            XCTAssertTrue(AttachmentReferences.isTransferable(benign), benign)
        }
    }

    /// A leading dot is refused specifically so a manifest can never name the
    /// temp file the installer writes.
    func testAManifestCannotNameTheInstallersOwnTempFile() {
        XCTAssertFalse(AttachmentReferences.isTransferable(".ari-incoming-\(UUID().uuidString).part"))
    }
}

// MARK: - Deciding what to ask for

final class AttachmentManifestDiffTests: XCTestCase {

    private func entry(
        _ filename: String,
        directory: AttachmentDirectory = .generatedImages,
        size: Int = 1024
    ) -> AttachmentManifestEntry {
        AttachmentManifestEntry(
            fileID: UUID(),
            directory: directory.rawValue,
            filename: filename,
            size: size,
            sha256: String(repeating: "a", count: 64)
        )
    }

    /// The point of the manifest: ask only for what is missing, so a
    /// conversation's whole image history is not re-shipped on every save.
    func testOnlyMissingFilesAreRequested() {
        let have = entry("have.png", size: 500)
        let missing = entry("missing.png", size: 900)

        let result = AttachmentManifestDiff.missing(from: [have, missing]) { candidate in
            candidate.filename == "have.png" ? 500 : nil
        }

        XCTAssertEqual(result.map(\.filename), ["missing.png"])
    }

    /// A local file of the same name but a different size is NOT asked for (round 8): a LAN peer never replaces an
    /// existing attachment, so a forged manifest cannot overwrite a real file; iCloud carries a half-delivered copy.
    func testALocalFileOfTheWrongSizeIsNotRequested() {
        let truncatedLocally = entry("photo.jpg", size: 4096)

        let result = AttachmentManifestDiff.missing(from: [truncatedLocally]) { _ in 100 }

        XCTAssertTrue(result.isEmpty)
    }

    /// Re-receiving a manifest for files already here asks for nothing at all.
    /// This is the outer half of idempotence — the transfer never even starts.
    func testASecondManifestForFilesAlreadyHereAsksForNothing() {
        let entries = [entry("a.png", size: 10), entry("b.png", size: 20)]
        let sizes = ["a.png": 10, "b.png": 20]

        XCTAssertTrue(
            AttachmentManifestDiff.missing(from: entries) { sizes[$0.filename] }.isEmpty
        )
    }

    /// A manifest entry naming a directory outside the allowlist is not
    /// requested and never resolved to a path.
    func testEntriesWithAnUnknownDirectoryOrHostileFilenameAreDropped() {
        var unknownDirectory = entry("x.png")
        unknownDirectory.directory = "../../../Library"
        let hostileName = entry("../../escape.png")
        let zeroBytes = entry("zero.png", size: 0)

        let result = AttachmentManifestDiff.missing(from: [unknownDirectory, hostileName, zeroBytes]) { _ in nil }

        XCTAssertTrue(result.isEmpty, "none of these may become a request, and none may become a path")
    }
}

// MARK: - Slicing and putting back together

final class AttachmentChunkingTests: XCTestCase {

    private func blob(_ byteCount: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<byteCount).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    private func chunked(_ data: Data, chunkSize: Int) -> [Int: Data] {
        let count = AttachmentChunking.chunkCount(forByteCount: data.count, chunkSize: chunkSize)
        var parts: [Int: Data] = [:]
        for index in 0..<count {
            parts[index] = AttachmentChunking.slice(data, index: index, chunkSize: chunkSize)
        }
        return parts
    }

    func testChunkCountCoversEveryByte() {
        XCTAssertEqual(AttachmentChunking.chunkCount(forByteCount: 0, chunkSize: 100), 0)
        XCTAssertEqual(AttachmentChunking.chunkCount(forByteCount: 1, chunkSize: 100), 1)
        XCTAssertEqual(AttachmentChunking.chunkCount(forByteCount: 100, chunkSize: 100), 1)
        XCTAssertEqual(AttachmentChunking.chunkCount(forByteCount: 101, chunkSize: 100), 2)
        XCTAssertEqual(
            AttachmentChunking.chunkCount(
                forByteCount: AttachmentLANSync.maxFileBytes, chunkSize: AttachmentLANSync.chunkBytes
            ),
            128,
            "a file at the ceiling is 128 chunks — the number the ceiling's justification rests on"
        )
    }

    /// A ragged final chunk is the interesting case: reassembly must produce
    /// the original bytes exactly, not a padded or truncated version.
    func testAFileWithARaggedLastChunkRoundTrips() throws {
        let original = blob(1000 * 7 + 13)
        let parts = chunked(original, chunkSize: 1000)

        XCTAssertEqual(parts.count, 8)
        XCTAssertEqual(parts[7]?.count, 13)

        let reassembled = try XCTUnwrap(AttachmentChunking.reassemble(parts, count: 8))
        XCTAssertEqual(reassembled, original)
        XCTAssertEqual(AttachmentDigest.hex(of: reassembled), AttachmentDigest.hex(of: original))
    }

    /// A slice must be a standalone `Data`, not a view onto the parent — a
    /// `Data` slice keeps the parent's indices, and one encoded into JSON
    /// base64s the WHOLE parent. That would put the entire file in every chunk.
    func testASliceCarriesOnlyItsOwnBytes() throws {
        let original = blob(4096)
        let slice = try XCTUnwrap(AttachmentChunking.slice(original, index: 2, chunkSize: 1024))

        XCTAssertEqual(slice.count, 1024)
        XCTAssertEqual(slice.startIndex, 0, "a slice that kept the parent's indices would re-encode the parent")
        let encoded = try JSONEncoder().encode(
            AttachmentChunk(fileID: UUID(), sourceDeviceID: "a", targetDeviceID: "b",
                            index: 2, count: 4, data: slice)
        )
        XCTAssertLessThan(encoded.count, 2048, "one chunk frame must not carry the whole file")
    }

    /// A dropped connection leaves gaps. Reassembly refuses rather than
    /// producing a shorter file that would then have to be caught by the hash.
    func testAMissingChunkNeverReassembles() {
        let original = blob(3000)
        var parts = chunked(original, chunkSize: 1000)
        parts[1] = nil

        XCTAssertNil(AttachmentChunking.reassemble(parts, count: 3))
    }

    /// Chunks arriving out of order, and the same chunk arriving twice, both
    /// converge — the receiver keys parts by index for exactly this reason.
    func testOutOfOrderAndDuplicateChunksConverge() throws {
        let original = blob(2500)
        let ordered = chunked(original, chunkSize: 1000)

        var parts: [Int: Data] = [:]
        for index in [2, 0, 2, 1, 0] {
            parts[index] = ordered[index]
        }

        XCTAssertEqual(AttachmentChunking.reassemble(parts, count: 3), original)
    }

    func testOutOfRangeSlicesAreNil() {
        let original = blob(100)
        XCTAssertNil(AttachmentChunking.slice(original, index: 1, chunkSize: 100))
        XCTAssertNil(AttachmentChunking.slice(original, index: -1, chunkSize: 100))
        XCTAssertNil(AttachmentChunking.slice(original, index: 0, chunkSize: 0))
    }
}

// MARK: - Writing an arriving file

final class AttachmentInstallerTests: XCTestCase {

    private var base: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-attachment-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
        try super.tearDownWithError()
    }

    private func url(_ directory: AttachmentDirectory, _ filename: String) -> URL {
        base.appendingPathComponent(directory.rawValue, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
    }

    private func contents(of directory: AttachmentDirectory) -> [String] {
        let folder = base.appendingPathComponent(directory.rawValue, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted()
    }

    private func install(
        _ data: Data,
        as filename: String = "generated_1.png",
        into directory: AttachmentDirectory = .generatedImages,
        expecting sha: String? = nil
    ) -> AttachmentInstaller.Outcome {
        AttachmentInstaller.install(
            data,
            expectedSHA256: sha ?? AttachmentDigest.hex(of: data),
            base: base,
            directory: directory.rawValue,
            filename: filename
        )
    }

    // MARK: The happy path

    func testAVerifiedFileIsInstalled() throws {
        let bytes = Data("a real png, honestly".utf8)

        XCTAssertEqual(install(bytes), .installed)
        XCTAssertEqual(try Data(contentsOf: url(.generatedImages, "generated_1.png")), bytes)
        XCTAssertEqual(
            contents(of: .generatedImages), ["generated_1.png"],
            "no temp file may survive a successful install"
        )
    }

    // MARK: Rejection

    /// The failure this whole design exists to prevent. A truncated transfer —
    /// the connection died with one chunk still to come — must leave NOTHING
    /// on disk, so iCloud delivers the real file to a directory that never had
    /// a broken copy in it.
    func testATruncatedTransferIsRejectedAndWritesNothing() {
        let whole = Data(repeating: 0x41, count: 5000)
        let truncated = whole.prefix(3000)

        XCTAssertEqual(
            install(Data(truncated), expecting: AttachmentDigest.hex(of: whole)),
            .rejectedHash
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: url(.generatedImages, "generated_1.png").path))
        XCTAssertTrue(contents(of: .generatedImages).isEmpty, "not even a temp file is left behind")
    }

    /// A single flipped byte — same length, wrong content — is caught too. Size
    /// alone would have let this through.
    func testACorruptedTransferIsRejected() {
        var corrupted = Data(repeating: 0x41, count: 5000)
        let expected = AttachmentDigest.hex(of: corrupted)
        corrupted[2500] = 0x42

        XCTAssertEqual(install(corrupted, expecting: expected), .rejectedHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url(.generatedImages, "generated_1.png").path))
    }

    /// A rejected transfer must not damage a copy that is already there —
    /// iCloud's, say, delivered while the LAN transfer was in flight.
    func testARejectedTransferLeavesAnExistingFileUntouched() throws {
        let good = Data("the real file".utf8)
        XCTAssertEqual(install(good), .installed)

        let bad = Data("corrupted on the wire".utf8)
        XCTAssertEqual(install(bad, expecting: String(repeating: "f", count: 64)), .rejectedHash)

        XCTAssertEqual(try Data(contentsOf: url(.generatedImages, "generated_1.png")), good)
    }

    func testAnEmptyExpectedHashIsRejected() {
        XCTAssertEqual(install(Data("x".utf8), expecting: ""), .rejectedHash)
    }

    /// A peer chooses the destination. It does not get to choose one outside
    /// the allowlist.
    func testAnUnknownDirectoryIsRefused() {
        let bytes = Data("x".utf8)
        XCTAssertEqual(
            AttachmentInstaller.install(
                bytes, expectedSHA256: AttachmentDigest.hex(of: bytes),
                base: base, directory: "../../Library", filename: "plist"
            ),
            .rejectedPath
        )
    }

    func testAFilenameThatEscapesTheDirectoryIsRefused() {
        XCTAssertEqual(install(Data("x".utf8), as: "../escaped.png"), .rejectedPath)
        XCTAssertNil(
            AttachmentInstaller.destination(
                base: base, directory: AttachmentDirectory.userImages.rawValue, filename: "../../x"
            )
        )
    }

    /// Nothing that is not at least shaped like a sealed box goes into the
    /// private tree. Everything Ari writes there is `EncryptionManager` output.
    func testPlaintextIsRefusedForThePrivateTree() {
        XCTAssertEqual(
            install(Data("obviously not encrypted".utf8), into: .privateGeneratedImages),
            .rejectedPlaintextIntoPrivate
        )
        XCTAssertTrue(contents(of: .privateGeneratedImages).isEmpty)
    }

    /// …and a real sealed box goes in fine, WITHOUT this device needing the
    /// key. That is the property that lets a private attachment land while the
    /// private section is locked: the hash is over the ciphertext, which is
    /// exactly what iCloud syncs too.
    func testASealedBoxIsInstalledIntoThePrivateTreeWithoutTheKey() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try XCTUnwrap(AES.GCM.seal(Data("private picture".utf8), using: key).combined)

        XCTAssertEqual(install(sealed, as: "generated_2.png", into: .privateGeneratedImages), .installed)
        XCTAssertEqual(try Data(contentsOf: url(.privateGeneratedImages, "generated_2.png")), sealed)
    }

    // MARK: Idempotence

    /// Receiving the same file twice is a no-op. The second delivery reports
    /// that it was already here and writes nothing.
    func testInstallingTheSameFileTwiceIsANoOp() throws {
        let bytes = Data(repeating: 0x7A, count: 4096)

        XCTAssertEqual(install(bytes), .installed)
        let firstModified = try FileManager.default
            .attributesOfItem(atPath: url(.generatedImages, "generated_1.png").path)[.modificationDate] as? Date

        XCTAssertEqual(install(bytes), .alreadyPresent)

        let secondModified = try FileManager.default
            .attributesOfItem(atPath: url(.generatedImages, "generated_1.png").path)[.modificationDate] as? Date
        XCTAssertEqual(firstModified, secondModified, "the second delivery must not rewrite the file")
        XCTAssertEqual(try Data(contentsOf: url(.generatedImages, "generated_1.png")), bytes)
        XCTAssertEqual(contents(of: .generatedImages), ["generated_1.png"])
    }

    /// A verified file does NOT replace a same-named local file with different bytes (round 8): a forged manifest for
    /// a real file, with the hash of junk, used to overwrite it and iCloud copied the damage everywhere.
    func testAVerifiedFileNeverReplacesDifferentBytesUnderTheSameName() throws {
        let existing = Data("the real file".utf8)
        XCTAssertEqual(install(existing), .installed)

        let other = Data("different bytes, hash verified".utf8)
        XCTAssertEqual(install(other), .refusedOverwrite)

        XCTAssertEqual(try Data(contentsOf: url(.generatedImages, "generated_1.png")), existing)
        XCTAssertEqual(contents(of: .generatedImages), ["generated_1.png"], "no temp file left behind")
    }

    /// Ten deliveries of the same bytes leave exactly one file and no debris.
    func testRepeatedDeliveryLeavesNoDebris() {
        let bytes = Data(repeating: 0x11, count: 2048)
        for _ in 0..<10 { _ = install(bytes) }
        XCTAssertEqual(contents(of: .generatedImages), ["generated_1.png"])
    }
}

// MARK: - The ceiling and the manifest the sender builds

final class AttachmentManifestBuildTests: XCTestCase {

    private var base: URL!
    private var fingerprints: [String: AttachmentLANSync.Fingerprint] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-manifest-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fingerprints = [:]
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
        try super.tearDownWithError()
    }

    @discardableResult
    private func write(_ filename: String, bytes: Int, into directory: AttachmentDirectory = .generatedImages) throws -> AttachmentRef {
        let folder = base.appendingPathComponent(directory.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: bytes).write(to: folder.appendingPathComponent(filename))
        return AttachmentRef(directory: directory, filename: filename)
    }

    private func build(_ refs: [AttachmentRef], alreadyOffered: Set<String> = [], limit: Int = AttachmentLANSync.maxManifestEntries) -> AttachmentLANSync.ManifestBuild {
        AttachmentLANSync.buildManifest(
            refs: refs, base: base, alreadyOffered: alreadyOffered, limit: limit, fingerprints: &fingerprints
        )
    }

    /// A file inside the ceiling is offered with its real size and a real hash.
    func testAFileInsideTheCeilingIsOfferedWithItsSizeAndHash() throws {
        let ref = try write("generated_1.png", bytes: 4096)

        let result = build([ref])

        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries.first?.size, 4096)
        XCTAssertEqual(result.entries.first?.directory, AttachmentDirectory.generatedImages.rawValue)
        XCTAssertEqual(result.offeredBytes, 4096)
        XCTAssertEqual(
            result.entries.first?.sha256,
            AttachmentDigest.hex(of: Data(repeating: 0x2A, count: 4096)),
            "the manifest hash must be the hash of the bytes that will be sent"
        )
    }

    /// The ceiling. A file over it is never offered, is recorded so the log can
    /// say so once, and is left to iCloud exactly as it is today.
    func testAFileOverTheCeilingIsLeftToICloud() throws {
        let small = try write("generated_1.png", bytes: 1024)
        let huge = try write("sora.mp4", bytes: AttachmentLANSync.maxFileBytes + 1, into: .generatedVideos)

        let result = build([huge, small])

        XCTAssertEqual(result.entries.map(\.filename), ["generated_1.png"])
        XCTAssertEqual(result.overCeiling.map { $0.ref }, [huge])
        XCTAssertEqual(result.overCeiling.first?.size, AttachmentLANSync.maxFileBytes + 1)
        XCTAssertTrue(
            result.handledKeys.contains(huge.key),
            "an over-ceiling file is settled, not retried on every publish"
        )
    }

    /// The boundary itself is inside. 16MB is the documented ceiling, not
    /// "just under 16MB".
    func testAFileExactlyAtTheCeilingIsStillOffered() throws {
        let atLimit = try write("edge.bin", bytes: AttachmentLANSync.maxFileBytes, into: .attachedDocuments)

        let result = build([atLimit])

        XCTAssertEqual(result.entries.count, 1)
        XCTAssertTrue(result.overCeiling.isEmpty)
    }

    /// A file that isn't on disk yet — a generation still running, or one
    /// iCloud hasn't brought down here either — is skipped WITHOUT being
    /// marked handled, so the next publish looks again.
    func testAFileNotYetOnDiskIsRetriedRatherThanSettled() {
        let notThere = AttachmentRef(directory: .generatedImages, filename: "not_yet.png")

        let result = build([notThere])

        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertFalse(result.handledKeys.contains(notThere.key))
    }

    /// Republishing a conversation costs nothing: what has already been offered
    /// is not offered again.
    func testAlreadyOfferedFilesAreNotReOffered() throws {
        let ref = try write("generated_1.png", bytes: 512)

        XCTAssertEqual(build([ref]).entries.count, 1)
        XCTAssertTrue(build([ref], alreadyOffered: [ref.key]).entries.isEmpty)
    }

    /// …and re-offering the same bytes reuses the id and the cached hash, so
    /// two manifests for one file name the same file.
    func testTheSameBytesKeepTheSameFileIDAndAreHashedOnce() throws {
        let ref = try write("generated_1.png", bytes: 512)

        let first = build([ref])
        let second = build([ref])

        XCTAssertEqual(first.entries.first?.fileID, second.entries.first?.fileID)
        XCTAssertEqual(fingerprints.count, 1, "the file is hashed once and remembered")
    }

    /// The per-manifest cap bounds both the frame size and the hashing one
    /// publish can trigger. The order is the caller's — `AttachmentReferences`
    /// hands them over newest first — and the cap takes the front of it, so
    /// the rest drain on later publishes.
    func testTheManifestIsCappedAndKeepsTheOrderItWasGiven() throws {
        var refs: [AttachmentRef] = []
        for index in 0..<6 {
            refs.append(try write("image_\(index).png", bytes: 128))
        }

        let result = build(refs, limit: 3)

        XCTAssertEqual(result.entries.map(\.filename), ["image_0.png", "image_1.png", "image_2.png"])
        XCTAssertEqual(result.handledKeys.count, 3, "the rest are left for the next publish")
    }
}

// MARK: - Wire format

final class AttachmentWireFormatTests: XCTestCase {

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func manifest() -> AttachmentManifest {
        AttachmentManifest(
            conversationID: UUID(),
            sourceDeviceID: "mac-studio",
            isPrivate: true,
            isEncrypted: true,
            body: Data("ciphertext".utf8)
        )
    }

    private func entry() -> AttachmentManifestEntry {
        AttachmentManifestEntry(
            fileID: UUID(),
            directory: AttachmentDirectory.generatedImages.rawValue,
            filename: "generated_1.png",
            size: 1_837_202,
            sha256: String(repeating: "9", count: 64)
        )
    }

    private func chunk() -> AttachmentChunk {
        AttachmentChunk(
            fileID: UUID(), sourceDeviceID: "mac-studio", targetDeviceID: "iphone",
            index: 3, count: 15, data: Data(repeating: 0x5A, count: 64)
        )
    }

    func testEveryEnvelopeRoundTrips() throws {
        let manifestValue = manifest()
        XCTAssertEqual(
            try decoder().decode(AttachmentManifest.self, from: encoder().encode(manifestValue)),
            manifestValue
        )
        let entryValue = entry()
        XCTAssertEqual(
            try decoder().decode(AttachmentManifestEntry.self, from: encoder().encode(entryValue)),
            entryValue
        )
        let request = AttachmentRequest(
            conversationID: UUID(), requesterDeviceID: "iphone", targetDeviceID: "mac-studio",
            fileIDs: [UUID(), UUID()]
        )
        XCTAssertEqual(
            try decoder().decode(AttachmentRequest.self, from: encoder().encode(request)),
            request
        )
        let chunkValue = chunk()
        XCTAssertEqual(
            try decoder().decode(AttachmentChunk.self, from: encoder().encode(chunkValue)),
            chunkValue
        )
    }

    /// A frame written by a build that predates a field must decode with that
    /// field defaulted, never throw. A decode failure here is silent — the
    /// receiver drops the frame — and would present as "attachments stopped
    /// syncing" with nothing in the log to say why.
    ///
    /// Round-tripped through the real encoder and stripped, rather than
    /// hand-written, so the fixture can't drift away from the actual format.
    func testAManifestFromAnOlderBuildDecodes() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder().encode(manifest())) as? [String: Any]
        )
        for key in ["isPrivate", "isEncrypted", "sourceDeviceID", "body"] {
            XCTAssertNotNil(object.removeValue(forKey: key), "the fixture must have carried \(key)")
        }

        let decoded = try decoder().decode(
            AttachmentManifest.self, from: try JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertFalse(decoded.isPrivate)
        XCTAssertFalse(decoded.isEncrypted)
        XCTAssertEqual(decoded.sourceDeviceID, "")
        XCTAssertTrue(decoded.body.isEmpty)
    }

    func testAManifestEntryFromAnOlderBuildDecodes() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder().encode(entry())) as? [String: Any]
        )
        for key in ["size", "sha256", "directory", "filename"] {
            XCTAssertNotNil(object.removeValue(forKey: key), "the fixture must have carried \(key)")
        }

        let decoded = try decoder().decode(
            AttachmentManifestEntry.self, from: try JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertEqual(decoded.size, 0)
        XCTAssertEqual(decoded.sha256, "")
        // …and an entry that decoded with nothing useful in it asks for nothing,
        // rather than resolving to a path.
        XCTAssertTrue(AttachmentManifestDiff.missing(from: [decoded]) { _ in nil }.isEmpty)
    }

    func testAChunkAndARequestFromAnOlderBuildDecode() throws {
        var chunkObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder().encode(chunk())) as? [String: Any]
        )
        for key in ["count", "index", "targetDeviceID", "sourceDeviceID", "data"] {
            XCTAssertNotNil(chunkObject.removeValue(forKey: key), "the fixture must have carried \(key)")
        }
        let decodedChunk = try decoder().decode(
            AttachmentChunk.self, from: try JSONSerialization.data(withJSONObject: chunkObject)
        )
        XCTAssertEqual(decodedChunk.count, 0)
        XCTAssertEqual(decodedChunk.index, 0)
        XCTAssertTrue(decodedChunk.data.isEmpty)

        var requestObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: try encoder().encode(
                    AttachmentRequest(conversationID: UUID(), requesterDeviceID: "a",
                                      targetDeviceID: "b", fileIDs: [UUID()])
                )
            ) as? [String: Any]
        )
        for key in ["fileIDs", "targetDeviceID", "conversationID"] {
            XCTAssertNotNil(requestObject.removeValue(forKey: key), "the fixture must have carried \(key)")
        }
        let decodedRequest = try decoder().decode(
            AttachmentRequest.self, from: try JSONSerialization.data(withJSONObject: requestObject)
        )
        XCTAssertTrue(decodedRequest.fileIDs.isEmpty)
        XCTAssertEqual(decodedRequest.targetDeviceID, "", "an empty target matches no device, so nothing is sent")
    }

    /// The size arithmetic the chunk constant rests on: 128KB of payload,
    /// base64'd into the chunk JSON and base64'd AGAIN into the transport
    /// envelope, must stay well inside the transport's 4MB frame limit.
    func testAFullChunkFrameStaysInsideTheTransportsFrameLimit() throws {
        let full = AttachmentChunk(
            fileID: UUID(), sourceDeviceID: UUID().uuidString, targetDeviceID: UUID().uuidString,
            index: 0, count: 128, data: Data(repeating: 0xEE, count: AttachmentLANSync.chunkBytes)
        )
        let inner = try encoder().encode(full)
        // The transport wraps the frame in JSON with the payload base64'd again.
        let onTheWire = inner.base64EncodedString().count + 256

        XCTAssertLessThan(onTheWire, 4_000_000, "a chunk must never approach the transport's hard frame limit")
        XCTAssertLessThan(onTheWire, 600_000, "…and should stay small enough that dispatch traffic waits milliseconds")
    }
}
