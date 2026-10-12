//
//  AttachmentLANExchangeTests.swift
//  AriTests
//
//  The whole attachment exchange — manifest → request → chunks → verified
//  install — between two `AttachmentLANSync` instances wired straight to each
//  other, each with its own device id and its own temp directory standing in
//  for the iCloud container. The pieces (manifest building, chunking, the
//  installer) have their own tests in AttachmentLANSyncTests; this is the
//  protocol that strings them together.
//
//  No network and no sleeps: frames are handed across synchronously, and the
//  test waits for a condition (a file landing, a queue draining).
//

import XCTest
import CryptoKit
@testable import Ari

/// Connects two attachment endpoints. Every frame is recorded, can be held or
/// rewritten, and is then handed to the other side.
final class AttachmentWire: @unchecked Sendable {
    struct Frame { let from: String; let type: String; let payload: Data }

    private let lock = NSLock()
    private var log: [Frame] = []
    weak var a: AttachmentLANSync?
    weak var b: AttachmentLANSync?
    let aID: String
    let bID: String
    /// Rewrites a frame in flight; return nil to drop it.
    var tamper: ((Frame) -> Data?)?

    init(aID: String, bID: String) {
        self.aID = aID
        self.bID = bID
    }

    func sender(for id: String) -> AttachmentLANSync.Send {
        { [weak self] type, payload, completion in
            guard let self else { completion?(); return }
            let frame = Frame(from: id, type: type, payload: payload)
            self.lock.lock(); self.log.append(frame); let tamper = self.tamper; self.lock.unlock()
            let delivered = tamper.map { $0(frame) } ?? payload
            if let delivered {
                let receiver = id == self.aID ? self.b : self.a
                receiver?.handle(type: type, payload: delivered)
            }
            completion?()
        }
    }

    var frames: [Frame] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    func frames(_ type: String, from id: String? = nil) -> [Frame] {
        frames.filter { $0.type == type && (id == nil || $0.from == id) }
    }
}

@MainActor
final class AttachmentLANExchangeTests: XCTestCase {

    private var baseA: URL!
    private var baseB: URL!
    private var wire: AttachmentWire!
    private var a: AttachmentLANSync!
    private var b: AttachmentLANSync!
    private var peersConnected = true

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-exchange-\(UUID().uuidString)", isDirectory: true)
        baseA = root.appendingPathComponent("A", isDirectory: true)
        baseB = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: baseA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseB, withIntermediateDirectories: true)

        let aID = "device-a-\(UUID().uuidString)"
        let bID = "device-b-\(UUID().uuidString)"
        wire = AttachmentWire(aID: aID, bID: bID)
        a = AttachmentLANSync(deviceID: aID, base: baseA, hasPeers: { [unowned self] in self.peersConnected },
                              send: wire.sender(for: aID))
        b = AttachmentLANSync(deviceID: bID, base: baseB, send: wire.sender(for: bID))
        wire.a = a
        wire.b = b
    }

    override func tearDown() async throws {
        if let baseA { try? FileManager.default.removeItem(at: baseA.deletingLastPathComponent()) }
        try await super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ Int(seed)) })
    }

    private func url(_ base: URL, _ directory: AttachmentDirectory, _ name: String) -> URL {
        base.appendingPathComponent(directory.rawValue, isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    private func put(_ data: Data, _ base: URL, _ directory: AttachmentDirectory, _ name: String) throws {
        let target = url(base, directory, name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target)
    }

    private func conversation(images: [String], isPrivate: Bool = false) -> Conversation {
        var messages = [Message(content: "make me pictures", isCurrentUser: true)]
        for name in images {
            var reply = Message(content: "here", isCurrentUser: false)
            reply.imageFilename = name
            messages.append(reply)
        }
        return Conversation(id: UUID(), title: "pictures", messages: messages, isPrivate: isPrivate)
    }

    private func requestedCounts() -> [Int] {
        wire.frames("attachmentRequest").compactMap {
            try? JSONDecoder().decode(AttachmentRequest.self, from: $0.payload).fileIDs.count
        }
    }

    // MARK: - The happy path

    func testAnOfferedFileArrivesVerifiedOnThePeer() throws {
        let picture = bytes(300 * 1024)   // three chunks, the last one ragged
        try put(picture, baseA, .generatedImages, "generated_1.png")

        a.announce(conversation(images: ["generated_1.png"]))

        let landed = url(baseB, .generatedImages, "generated_1.png")
        XCTAssertTrue(waitUntil { (try? Data(contentsOf: landed)) == picture }, "the file never arrived intact")
        XCTAssertEqual(wire.frames("attachmentManifest", from: wire.aID).count, 1)
        XCTAssertEqual(wire.frames("attachmentRequest", from: wire.bID).count, 1)
        XCTAssertEqual(wire.frames("attachmentChunk", from: wire.aID).count,
                       AttachmentChunking.chunkCount(forByteCount: picture.count, chunkSize: AttachmentLANSync.chunkBytes))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: landed.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["generated_1.png"], "no temp file may be left beside the installed one")
    }

    func testOnlyTwoFilesAreInFlightAtOnceAndTheRestFollow() throws {
        let names = ["one.png", "two.png", "three.png"]
        var originals: [String: Data] = [:]
        for (index, name) in names.enumerated() {
            let data = bytes(40_000 + index, seed: UInt8(index))
            originals[name] = data
            try put(data, baseA, .generatedImages, name)
        }

        a.announce(conversation(images: names))

        XCTAssertTrue(waitUntil {
            names.allSatisfy { (try? Data(contentsOf: self.url(self.baseB, .generatedImages, $0))) == originals[$0] }
        })
        let counts = requestedCounts()
        XCTAssertEqual(counts.first, AttachmentLANSync.maxFilesInFlight, "the first ask fills the in-flight budget")
        XCTAssertEqual(counts.reduce(0, +), names.count, "every file is asked for exactly once")
        XCTAssertTrue(counts.allSatisfy { $0 <= AttachmentLANSync.maxFilesInFlight })
    }

    func testAFileThePeerAlreadyHoldsIsNeverRequested() throws {
        let picture = bytes(10_000)
        try put(picture, baseA, .generatedImages, "same.png")
        try put(picture, baseB, .generatedImages, "same.png")

        a.announce(conversation(images: ["same.png"]))

        XCTAssertTrue(waitUntil { self.wire.frames("attachmentManifest").count == 1 })
        b.waitForQueuedWork()
        XCTAssertTrue(wire.frames("attachmentRequest").isEmpty)
        XCTAssertTrue(wire.frames("attachmentChunk").isEmpty)
    }

    func testReannouncingIsThrottledAndAReconnectOffersEverythingAgain() throws {
        try put(bytes(5_000), baseA, .generatedImages, "again.png")
        let convo = conversation(images: ["again.png"])

        a.announce(convo)
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.url(self.baseB, .generatedImages, "again.png").path) })

        a.announce(convo)   // within the announce interval, and already offered
        a.waitForQueuedWork()
        XCTAssertEqual(wire.frames("attachmentManifest").count, 1)

        a.peerConnected()
        a.announce(convo)
        XCTAssertTrue(waitUntil { self.wire.frames("attachmentManifest").count == 2 },
                      "a new connection must be offered what was offered before")
        b.waitForQueuedWork()
        XCTAssertEqual(wire.frames("attachmentRequest").count, 1, "the peer already has it, so it asks for nothing")
    }

    func testNothingIsAnnouncedWithoutAConnectedPeer() {
        peersConnected = false
        a.announce(conversation(images: ["whatever.png"]))
        a.waitForQueuedWork()
        XCTAssertTrue(wire.frames.isEmpty)
    }

    func testAConversationWithNoAttachmentsSendsNoManifest() throws {
        a.announce(conversation(images: []))
        a.waitForQueuedWork()
        XCTAssertTrue(wire.frames.isEmpty)
    }

    // MARK: - Private conversations

    func testAPrivateManifestTravelsEncryptedAndTheSealedFileLands() throws {
        let sealed = try EncryptionManager.shared.encrypt(bytes(20_000))
        try put(sealed, baseA, .privateGeneratedImages, "secret_image.png")

        a.announce(conversation(images: ["secret_image.png"], isPrivate: true))

        let landed = url(baseB, .privateGeneratedImages, "secret_image.png")
        XCTAssertTrue(waitUntil { (try? Data(contentsOf: landed)) == sealed },
                      "the private file must arrive as the same ciphertext")
        let manifestFrame = try XCTUnwrap(wire.frames("attachmentManifest").first)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(AttachmentManifest.self, from: manifestFrame.payload)
        XCTAssertTrue(manifest.isPrivate)
        XCTAssertTrue(manifest.isEncrypted)
        XCTAssertNil(manifest.body.range(of: Data("secret_image".utf8)), "a private manifest must not name its files in the clear")
    }

    func testAPlaintextManifestClaimingToBePrivateIsRefused() throws {
        let entry = AttachmentManifestEntry(fileID: UUID(), directory: "PrivateGeneratedImages",
                                            filename: "x.png", size: 10, sha256: String(repeating: "a", count: 64))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = AttachmentManifest(conversationID: UUID(), sourceDeviceID: wire.aID,
                                          isPrivate: true, isEncrypted: false,
                                          body: try encoder.encode([entry]))
        b.handle(type: "attachmentManifest", payload: try encoder.encode(manifest))
        b.waitForQueuedWork()
        XCTAssertTrue(wire.frames("attachmentRequest").isEmpty)
    }

    func testAnUndecryptableManifestIsSkipped() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = AttachmentManifest(conversationID: UUID(), sourceDeviceID: wire.aID,
                                          isPrivate: true, isEncrypted: true,
                                          body: Data(repeating: 3, count: 64))
        b.handle(type: "attachmentManifest", payload: try encoder.encode(manifest))
        b.waitForQueuedWork()
        XCTAssertTrue(wire.frames.isEmpty)
    }

    // MARK: - Integrity and addressing

    func testACorruptedChunkIsDiscardedAndNothingIsInstalled() throws {
        let picture = bytes(200 * 1024)
        try put(picture, baseA, .generatedImages, "fragile.png")
        wire.tamper = { frame in
            guard frame.type == "attachmentChunk",
                  var chunk = try? JSONDecoder().decode(AttachmentChunk.self, from: frame.payload),
                  chunk.index == 0 else { return frame.payload }
            chunk.data[0] ^= 0xFF
            return try? JSONEncoder().encode(chunk)
        }

        a.announce(conversation(images: ["fragile.png"]))

        let expected = AttachmentChunking.chunkCount(forByteCount: picture.count, chunkSize: AttachmentLANSync.chunkBytes)
        XCTAssertTrue(waitUntil { self.wire.frames("attachmentChunk").count == expected })
        b.waitForQueuedWork()
        let folder = baseB.appendingPathComponent(AttachmentDirectory.generatedImages.rawValue)
        let present = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        XCTAssertEqual(present, [], "a hash mismatch writes nothing — not the file, not a temp file")
    }

    func testAChunkOverrunningThePromisedSizeAbandonsTheTransfer() throws {
        let picture = bytes(150 * 1024)
        try put(picture, baseA, .generatedImages, "liar.png")
        wire.tamper = { frame in
            guard frame.type == "attachmentChunk",
                  var chunk = try? JSONDecoder().decode(AttachmentChunk.self, from: frame.payload) else { return frame.payload }
            chunk.data.append(Data(repeating: 1, count: 200 * 1024))
            return try? JSONEncoder().encode(chunk)
        }

        a.announce(conversation(images: ["liar.png"]))

        XCTAssertTrue(waitUntil { !self.wire.frames("attachmentChunk").isEmpty })
        XCTAssertTrue(waitUntil { self.wire.frames("attachmentChunk").count == 2 })
        b.waitForQueuedWork()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url(baseB, .generatedImages, "liar.png").path))
    }

    func testRequestsAndChunksMeantForAnotherDeviceAreIgnored() throws {
        try put(bytes(4_000), baseA, .generatedImages, "mine.png")
        a.announce(conversation(images: ["mine.png"]))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.url(self.baseB, .generatedImages, "mine.png").path) })
        let offeredID = try XCTUnwrap(
            JSONDecoder().decode(AttachmentRequest.self, from: XCTUnwrap(wire.frames("attachmentRequest").first).payload).fileIDs.first)
        let before = wire.frames.count

        let misaddressed = AttachmentRequest(conversationID: UUID(), requesterDeviceID: wire.bID,
                                             targetDeviceID: "somebody-else", fileIDs: [offeredID])
        a.handle(type: "attachmentRequest", payload: try JSONEncoder().encode(misaddressed))
        let unknown = AttachmentRequest(conversationID: UUID(), requesterDeviceID: wire.bID,
                                        targetDeviceID: wire.aID, fileIDs: [UUID()])
        a.handle(type: "attachmentRequest", payload: try JSONEncoder().encode(unknown))
        let stray = AttachmentChunk(fileID: UUID(), sourceDeviceID: wire.aID, targetDeviceID: wire.bID,
                                    index: 0, count: 1, data: Data("never asked".utf8))
        b.handle(type: "attachmentChunk", payload: try JSONEncoder().encode(stray))
        b.handle(type: "attachmentChunk", payload: nil)
        b.handle(type: "somethingElse", payload: Data())
        a.waitForQueuedWork()
        b.waitForQueuedWork()

        XCTAssertEqual(wire.frames.count, before, "nothing answered a request it was not owed")
    }

    func testAFileDeletedAfterItWasOfferedIsSkippedQuietly() throws {
        try put(bytes(6_000), baseA, .generatedImages, "fleeting.png")
        var heldRequest: Data?
        wire.tamper = { frame in
            if frame.type == "attachmentRequest" { heldRequest = frame.payload; return nil }
            return frame.payload
        }
        a.announce(conversation(images: ["fleeting.png"]))
        XCTAssertTrue(waitUntil { heldRequest != nil })

        try FileManager.default.removeItem(at: url(baseA, .generatedImages, "fleeting.png"))
        wire.tamper = nil
        a.handle(type: "attachmentRequest", payload: try XCTUnwrap(heldRequest))
        a.waitForQueuedWork()

        XCTAssertTrue(wire.frames("attachmentChunk").isEmpty)
    }

    func testAManifestFromThisSameDeviceIsIgnored() throws {
        let entry = AttachmentManifestEntry(fileID: UUID(), directory: "GeneratedImages",
                                            filename: "echo.png", size: 10, sha256: String(repeating: "b", count: 64))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = AttachmentManifest(conversationID: UUID(), sourceDeviceID: wire.bID,
                                          isPrivate: false, isEncrypted: false,
                                          body: try encoder.encode([entry]))
        b.handle(type: "attachmentManifest", payload: try encoder.encode(manifest))
        b.handle(type: "attachmentManifest", payload: Data("garbage".utf8))
        b.waitForQueuedWork()
        XCTAssertTrue(wire.frames.isEmpty)
    }

    // MARK: - Formatting

    func testHumanSizes() {
        XCTAssertEqual(AttachmentLANSync.human(512), "512B")
        XCTAssertEqual(AttachmentLANSync.human(4096), "4KB")
        XCTAssertEqual(AttachmentLANSync.human(3 * 1024 * 1024 + 512 * 1024), "3.5MB")
    }
}
