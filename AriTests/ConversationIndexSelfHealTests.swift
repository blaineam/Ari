//
//  ConversationIndexSelfHealTests.swift
//  AriTests
//
//  Hermetic tests for the self-healing per-file conversation index.
//  A truncated index.json (that lists fewer conversations than exist on disk)
//  must be rebuilt from the per-file <UUID>.json conversation files so the
//  user's conversations can never be stranded by an index write that went bad.
//

import XCTest
@testable import Ari

final class ConversationIndexSelfHealTests: XCTestCase {

    private var convosDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        convosDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-selfheal-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convosDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir = convosDir?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: dir)
        }
        convosDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func writeConversationFile(_ convo: Conversation) throws {
        let url = convosDir.appendingPathComponent("\(convo.id.uuidString).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(convo).write(to: url, options: .atomic)
    }

    private func writeIndex(_ entries: [ChatModel.ConversationIndexEntry]) throws {
        let url = convosDir.appendingPathComponent("index.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries).write(to: url, options: .atomic)
    }

    private func readIndex() throws -> [ChatModel.ConversationIndexEntry] {
        let url = convosDir.appendingPathComponent("index.json")
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([ChatModel.ConversationIndexEntry].self, from: data)
    }

    private func makeConversation(title: String) -> Conversation {
        var c = Conversation()
        c.title = title
        c.messages = [Message(content: "hello \(title)", isCurrentUser: true)]
        return c
    }

    // MARK: - Tests

    /// N conversation files on disk + a 1-entry index → loader rebuilds to N
    /// and the rebuilt, persisted index lists all N.
    func testRebuildsTruncatedIndexToAllFilesOnDisk() throws {
        let n = 8
        var conversations: [Conversation] = []
        for i in 0..<n {
            let c = makeConversation(title: "Convo \(i)")
            conversations.append(c)
            try writeConversationFile(c)
        }

        // Truncated index — lists only the first conversation (the bug we heal).
        try writeIndex([ChatModel.ConversationIndexEntry(from: conversations[0])])

        let existing = try readIndex()
        XCTAssertEqual(existing.count, 1, "Precondition: index starts truncated")

        let healed = ChatModel.rebuildRegularIndexIfNeeded(
            conversationsDir: convosDir,
            existingIndex: existing
        )

        // Heal occurred and recovered all N.
        let rebuilt = try XCTUnwrap(healed, "Self-heal should trigger when files > index")
        XCTAssertEqual(rebuilt.count, n, "Rebuilt index lists every on-disk conversation")
        XCTAssertEqual(Set(rebuilt.map(\.id)), Set(conversations.map(\.id)))
        XCTAssertTrue(rebuilt.allSatisfy { !$0.isPrivate })

        // The rebuilt index was persisted to disk.
        let persisted = try readIndex()
        XCTAssertEqual(Set(persisted.map(\.id)), Set(conversations.map(\.id)))

        // Entry fields are derived from the conversation files.
        let titles = Set(rebuilt.map(\.title))
        XCTAssertEqual(titles, Set(conversations.map(\.title)))
    }

    /// Missing/empty index while files exist → still rebuilds from disk.
    func testRebuildsWhenIndexEmptyButFilesExist() throws {
        let conversations = (0..<3).map { makeConversation(title: "C\($0)") }
        for c in conversations { try writeConversationFile(c) }

        let healed = ChatModel.rebuildRegularIndexIfNeeded(
            conversationsDir: convosDir,
            existingIndex: []   // empty/missing index
        )
        let rebuilt = try XCTUnwrap(healed)
        XCTAssertEqual(Set(rebuilt.map(\.id)), Set(conversations.map(\.id)))
    }

    /// A correct index (matches files on disk) is left alone — no heal.
    func testNoRebuildWhenIndexMatchesDisk() throws {
        let conversations = (0..<4).map { makeConversation(title: "C\($0)") }
        for c in conversations { try writeConversationFile(c) }
        try writeIndex(conversations.map { ChatModel.ConversationIndexEntry(from: $0) })

        let healed = ChatModel.rebuildRegularIndexIfNeeded(
            conversationsDir: convosDir,
            existingIndex: try readIndex()
        )
        XCTAssertNil(healed, "No heal when index already accounts for every file")
    }

    /// A user-deleted conversation (file removed) must NOT be resurrected:
    /// the index already lists the remaining files, so there is nothing to heal.
    func testDeletedConversationIsNotResurrected() throws {
        var conversations = (0..<3).map { makeConversation(title: "C\($0)") }
        for c in conversations { try writeConversationFile(c) }
        try writeIndex(conversations.map { ChatModel.ConversationIndexEntry(from: $0) })

        // Delete one conversation the way the app does: remove its file AND its
        // index entry.
        let deleted = conversations.removeLast()
        try FileManager.default.removeItem(
            at: convosDir.appendingPathComponent("\(deleted.id.uuidString).json"))
        try writeIndex(conversations.map { ChatModel.ConversationIndexEntry(from: $0) })

        let healed = ChatModel.rebuildRegularIndexIfNeeded(
            conversationsDir: convosDir,
            existingIndex: try readIndex()
        )
        XCTAssertNil(healed, "Deleted conversation file is gone — nothing to rebuild")

        // The index still does not contain the deleted id.
        let persisted = try readIndex()
        XCTAssertFalse(persisted.contains { $0.id == deleted.id })
    }

    /// Private (.encrypted) files are never scanned or rebuilt by the regular
    /// self-heal: only the regular index is recovered, existing private entries
    /// are preserved verbatim.
    func testPrivateEntriesPreservedAndEncryptedFilesIgnored() throws {
        // Two regular files on disk, index lists none (truncated).
        let regular = (0..<2).map { makeConversation(title: "R\($0)") }
        for c in regular { try writeConversationFile(c) }

        // A dangling encrypted file on disk + an existing private index entry.
        var priv = makeConversation(title: "Secret")
        priv.isPrivate = true
        let encURL = convosDir.appendingPathComponent("\(priv.id.uuidString).encrypted")
        try Data("not-a-json-blob".utf8).write(to: encURL)
        let privEntry = ChatModel.ConversationIndexEntry(from: priv)

        let healed = try XCTUnwrap(ChatModel.rebuildRegularIndexIfNeeded(
            conversationsDir: convosDir,
            existingIndex: [privEntry]
        ))

        // Rebuilt index = 2 regular (from disk) + the preserved private entry.
        XCTAssertEqual(healed.filter { !$0.isPrivate }.count, 2)
        XCTAssertEqual(Set(healed.filter { !$0.isPrivate }.map(\.id)), Set(regular.map(\.id)))
        XCTAssertTrue(healed.contains { $0.id == priv.id && $0.isPrivate },
                      "Existing private index entry preserved verbatim")
        // The encrypted file was never decoded into a regular entry.
        XCTAssertFalse(healed.contains { $0.id == priv.id && !$0.isPrivate })
    }
}
