//
//  PrivateConversationRecoveryTests.swift
//  AriTests
//
//  ari.private-convos.recover-and-create — hermetic tests for recovering
//  private conversations that were stranded in a monolithic encrypted store
//  (`private_conversations.encrypted` / `.migrated` / `.zip`) after a per-file
//  migration renamed the monolith WITHOUT writing the private convos into the
//  per-file store (the index ended up with 0 private entries).
//
//  The recovery must:
//   - decrypt the monolith and import the private convos into per-file storage
//     (one `<UUID>.encrypted` file each) + persist the index private entries,
//   - NEVER delete the `.migrated` / `.zip` source backups (data-safe),
//   - be a no-op when private convos are already present in the per-file store.
//

import XCTest
import CryptoKit
@testable import Ari

final class PrivateConversationRecoveryTests: XCTestCase {

    private var cloudURL: URL!
    private var convosDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        cloudURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-privrecover-\(UUID().uuidString)", isDirectory: true)
        convosDir = cloudURL.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convosDir, withIntermediateDirectories: true)
        // These tests encrypt with whatever key is current. With none stored,
        // EncryptionManager only mints one when no private conversations exist
        // on disk — and earlier suites leave some in the simulator's container,
        // so in a full run this class failed with keyUnavailable while passing
        // alone. Give it a key of its own (the keychain is in-memory in tests).
        if PassphraseManager.shared.getCurrentPassphrase() == nil {
            PassphraseManager.shared.setPassphrase(SymmetricKey(size: .bits256), isNewCreation: true)
        }
    }

    override func tearDownWithError() throws {
        if let dir = cloudURL { try? FileManager.default.removeItem(at: dir) }
        cloudURL = nil
        convosDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makePrivate(title: String) -> Conversation {
        var c = Conversation()
        c.title = title
        c.isPrivate = true
        // Two messages → not the single-default-message placeholder, so the
        // recovery's placeholder filter keeps it.
        c.messages = [
            Message(content: "secret \(title)", isCurrentUser: true),
            Message(content: "reply \(title)", isCurrentUser: false)
        ]
        return c
    }

    /// Write an encrypted monolithic private store (the real format the app
    /// decrypts): JSON-encoded `[Conversation]` → EncryptionManager.encrypt.
    private func writeEncryptedMonolith(_ convos: [Conversation], named name: String) throws {
        let json = try JSONEncoder().encode(convos)
        let encrypted = try EncryptionManager.shared.encrypt(json)
        try encrypted.write(to: cloudURL.appendingPathComponent(name), options: .atomic)
    }

    private func writeIndex(_ entries: [ChatModel.ConversationIndexEntry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries)
            .write(to: convosDir.appendingPathComponent("index.json"), options: .atomic)
    }

    private func readIndex() throws -> [ChatModel.ConversationIndexEntry] {
        let data = try Data(contentsOf: convosDir.appendingPathComponent("index.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([ChatModel.ConversationIndexEntry].self, from: data)
    }

    // MARK: - Recovery from .migrated

    /// Empty per-file private store + a `.migrated` monolith present → recovery
    /// imports the private convos into per-file storage AND persists private
    /// index entries, and the `.migrated` backup is left on disk.
    func testRecoversFromMigratedWhenPerFilePrivateEmpty() throws {
        let convos = [makePrivate(title: "Alpha"), makePrivate(title: "Bravo")]
        try writeEncryptedMonolith(convos, named: "private_conversations.encrypted.migrated")

        // Index has only regular entries (the stranded-private bug shape).
        try writeIndex([])

        let recovered = ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL,
            convosDir: convosDir,
            currentIndex: try readIndex()
        )

        let result = try XCTUnwrap(recovered, "Recovery should fire when private store is empty + .migrated exists")
        XCTAssertEqual(Set(result.map(\.id)), Set(convos.map(\.id)))
        XCTAssertTrue(result.allSatisfy { $0.isPrivate })

        // Per-file encrypted files were written for each recovered convo.
        for c in convos {
            let url = convosDir.appendingPathComponent("\(c.id.uuidString).encrypted")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                          "Per-file encrypted conversation written for \(c.title)")
        }

        // Index now lists the recovered private entries.
        let index = try readIndex()
        XCTAssertEqual(index.filter { $0.isPrivate }.count, 2)
        XCTAssertEqual(Set(index.filter { $0.isPrivate }.map(\.id)), Set(convos.map(\.id)))

        // DATA-SAFE: the .migrated backup is NOT deleted.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: cloudURL.appendingPathComponent("private_conversations.encrypted.migrated").path),
            ".migrated backup must be preserved")
    }

    /// The recovered per-file convos round-trip: re-encoding then decrypting the
    /// written `<UUID>.encrypted` file yields the same conversation.
    func testRecoveredPerFileConvosDecryptRoundTrip() throws {
        let convo = makePrivate(title: "RoundTrip")
        try writeEncryptedMonolith([convo], named: "private_conversations.encrypted.migrated")
        try writeIndex([])

        _ = try XCTUnwrap(ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: try readIndex()))

        let url = convosDir.appendingPathComponent("\(convo.id.uuidString).encrypted")
        let encrypted = try Data(contentsOf: url)
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Conversation.self, from: decrypted)
        XCTAssertEqual(decoded.id, convo.id)
        XCTAssertEqual(decoded.title, convo.title)
        XCTAssertTrue(decoded.isPrivate)
    }

    /// Active `private_conversations.encrypted` takes priority over `.migrated`.
    func testActiveMonolithPreferredOverMigrated() throws {
        let active = [makePrivate(title: "FromActive")]
        let migrated = [makePrivate(title: "FromMigrated")]
        try writeEncryptedMonolith(active, named: "private_conversations.encrypted")
        try writeEncryptedMonolith(migrated, named: "private_conversations.encrypted.migrated")
        try writeIndex([])

        let recovered = try XCTUnwrap(ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: try readIndex()))
        XCTAssertEqual(recovered.map(\.id), active.map(\.id),
                       "Active monolith is the priority source")
    }

    /// Placeholder/empty private convos in the monolith are not imported.
    func testPlaceholderPrivateConvosAreSkipped() throws {
        var placeholder = Conversation()      // single default message, empty history
        placeholder.isPrivate = true
        let real = makePrivate(title: "Real")
        try writeEncryptedMonolith([placeholder, real], named: "private_conversations.encrypted.migrated")
        try writeIndex([])

        let recovered = try XCTUnwrap(ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: try readIndex()))
        XCTAssertEqual(recovered.map(\.id), [real.id], "Only the real convo is recovered")
    }

    // MARK: - No-op cases

    /// No monolith anywhere → recovery returns nil, nothing written.
    func testNoRecoveryWhenNoMonolithExists() throws {
        try writeIndex([])
        let recovered = ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: try readIndex())
        XCTAssertNil(recovered)
    }

    /// Idempotent: re-running recovery when the per-file files already exist does
    /// not duplicate index entries.
    func testRecoveryIsIdempotent() throws {
        let convos = [makePrivate(title: "X"), makePrivate(title: "Y")]
        try writeEncryptedMonolith(convos, named: "private_conversations.encrypted.migrated")
        try writeIndex([])

        _ = try XCTUnwrap(ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: try readIndex()))
        let firstIndex = try readIndex()

        // Run again against the now-populated index.
        _ = ChatModel.recoverStrandedPrivateConversations(
            cloudURL: cloudURL, convosDir: convosDir, currentIndex: firstIndex)

        let secondIndex = try readIndex()
        XCTAssertEqual(secondIndex.filter { $0.isPrivate }.count, 2,
                       "No duplicate private index entries on re-run")
    }
}

// MARK: - Create-new-private persists + survives a reload

/// Exercises the live ChatModel: a freshly created private conversation must
/// persist to the per-file private store AND survive a subsequent
/// `loadConversationsAsync()` reload (the iCloud-late-resolution clobber that
/// kicked the user back to the no-private state).
@MainActor
final class PrivateConvoCreateSurvivesReloadTests: XCTestCase {

    private var model: ChatModel!

    override func setUp() async throws {
        try await super.setUp()
        model = ChatModel.shared
        model.isPrivateSectionUnlocked = true
        // Clear any private convos from a prior run.
        for convo in model.privateConversations {
            model.remove(convo)
        }
    }

    override func tearDown() async throws {
        for convo in model.privateConversations where convo.title.hasPrefix("HermeticPriv-") {
            model.remove(convo)
        }
        try await super.tearDown()
    }

    /// add() a private convo with real content → it is in privateConversations,
    /// is selected as current, and SURVIVES a loadConversationsAsync() reload
    /// (the rescue guard preserves the just-created convo whose debounced save
    /// may not have flushed yet) and is reachable as current afterward.
    func testCreatedPrivateConvoSurvivesReload() async throws {
        var convo = Conversation()
        convo.isPrivate = true
        convo.title = "HermeticPriv-\(UUID().uuidString.prefix(8))"
        convo.messages = [
            Message(content: "private prompt", isCurrentUser: true),
            Message(content: "private reply", isCurrentUser: false)
        ]
        let id = convo.id

        model.add(convo)

        XCTAssertTrue(model.privateConversations.contains { $0.id == id },
                      "New private convo is in privateConversations after add()")
        XCTAssertEqual(model.current?.id, id, "New private convo is selected")

        // Simulate the late iCloud-resolved reload that previously clobbered the
        // in-memory private store with a freshly-loaded (possibly empty) set.
        await model.loadConversationsAsync()

        XCTAssertTrue(model.privateConversations.contains { $0.id == id },
                      "Private convo SURVIVES the reload (rescue guard preserved it)")
        XCTAssertEqual(model.current?.id, id,
                       "User stays on the newly created private convo after reload")
    }
}
