//
//  ConversationStoreRepairTests.swift
//  AriTests
//
//  The per-file store across devices: an index that lost private
//  conversations, iCloud conflict copies, and files not downloaded yet.
//
//  Hermetic on purpose — temporary folders and a fake cipher. The real
//  EncryptionManager reads the live passphrase, and a test that touches it
//  can orphan every private conversation on every device.
//

import XCTest
import CryptoKit
@testable import Ari

final class ConversationStoreRepairTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // A reversible stand-in for AES that refuses anything it did not produce.
    private static let tag = Data("FAKE".utf8)
    private let encrypt: ConversationStoreRepair.Encrypt = { tag + Data($0.reversed()) }
    private let decrypt: ConversationStoreRepair.Decrypt = { data in
        guard data.starts(with: tag) else { throw CocoaError(.coderInvalidValue) }
        return Data(data.dropFirst(tag.count).reversed())
    }

    private func conversation(_ texts: [String], isPrivate: Bool, id: UUID = UUID()) -> Conversation {
        var messages: [Message] = []
        for (offset, text) in texts.enumerated() {
            var message = Message(content: text, isCurrentUser: offset % 2 == 0)
            message.timestamp = Date(timeIntervalSince1970: 1_000 + Double(offset))
            messages.append(message)
        }
        return Conversation(id: id, title: "t", messages: messages, isPrivate: isPrivate)
    }

    private func write(_ conversation: Conversation, name: String? = nil) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(conversation)
        let ext = conversation.isPrivate ? "encrypted" : "json"
        let bytes = conversation.isPrivate ? try encrypt(json) : json
        try bytes.write(to: directory.appendingPathComponent(name ?? "\(conversation.id.uuidString).\(ext)"))
    }

    private func read(_ id: UUID, isPrivate: Bool) throws -> Conversation {
        let url = directory.appendingPathComponent("\(id.uuidString).\(isPrivate ? "encrypted" : "json")")
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Conversation.self, from: isPrivate ? decrypt(data) : data)
    }

    // MARK: - Nothing private in the index

    func testAPrivateConversationsTitleAndDraftNeverReachTheIndex() throws {
        var secret = conversation(["a", "b"], isPrivate: true)
        secret.title = "Words from the first message"
        secret.draftPrompt = "Words not sent yet"
        var open = conversation(["c", "d"], isPrivate: false)
        open.title = "Groceries"
        open.draftPrompt = "milk"
        let encoder = JSONEncoder()
        let written = String(decoding: try encoder.encode([secret, open].map(ChatModel.ConversationIndexEntry.init(from:))), as: UTF8.self)
        XCTAssertFalse(written.contains("Words"), written)
        XCTAssertTrue(written.contains("Groceries") && written.contains("milk"))

        // An entry another device wrote with an older version, for a conversation this one doesn't hold.
        try write(secret)
        var theirs = ChatModel.ConversationIndexEntry(from: secret)
        theirs.title = secret.title
        theirs.draftPrompt = secret.draftPrompt
        XCTAssertTrue(theirs.showsPrivateText)
        let index = ConversationStoreRepair.preservingIndex([], existing: [theirs], directory: directory, held: [], deleted: [])
        XCTAssertEqual(index.map(\.id), [secret.id])
        XCTAssertFalse(index.contains(where: \.showsPrivateText))
        // The words themselves are where they belong.
        XCTAssertEqual(try read(secret.id, isPrivate: true).title, secret.title)
    }

    // MARK: - Private conversations the index lost

    func testPrivateConversationsMissingFromTheIndexAreFound() throws {
        let listed = conversation(["a", "b"], isPrivate: true)
        let lost = conversation(["c", "d"], isPrivate: true)
        try write(listed)
        try write(lost)
        // Encrypted with some other key: must be left alone, not dropped.
        try Data("not ours".utf8).write(to: directory.appendingPathComponent("\(UUID().uuidString).encrypted"))

        let index = [ChatModel.ConversationIndexEntry(from: listed)]
        let found = ConversationStoreRepair.unindexedPrivateConversations(
            in: directory, index: index, decrypt: decrypt)

        XCTAssertEqual(found.map(\.id), [lost.id], "only the one the index lost")
        XCTAssertTrue(found.allSatisfy(\.isPrivate))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 3,
                       "nothing is deleted, readable or not")
    }

    // MARK: - Writing the index

    func testAnIndexWriteKeepsWhatThisDeviceDoesNotHold() throws {
        let mine = conversation(["m"], isPrivate: false)
        let elsewhere = conversation(["e"], isPrivate: true)
        let deletedHere = conversation(["d"], isPrivate: true)
        let fileGone = conversation(["g"], isPrivate: false)
        let stillDownloading = conversation(["s"], isPrivate: true)
        try write(mine)
        try write(elsewhere)
        try write(deletedHere)
        try Data().write(to: directory.appendingPathComponent(".\(stillDownloading.id.uuidString).encrypted.icloud"))

        let existing = [elsewhere, deletedHere, fileGone, stillDownloading]
            .map(ChatModel.ConversationIndexEntry.init(from:))
        let written = ConversationStoreRepair.preservingIndex(
            [ChatModel.ConversationIndexEntry(from: mine)],
            existing: existing, directory: directory,
            held: [mine.id], deleted: [deletedHere.id])

        XCTAssertEqual(Set(written.map(\.id)), [mine.id, elsewhere.id, stillDownloading.id])
    }

    func testAnEntryThisDeviceHoldsIsNotKeptFromDisk() throws {
        // A placeholder conversation is held in memory but left out of the
        // index on purpose; the old disk entry must not bring it back.
        let placeholder = conversation(["p"], isPrivate: false)
        try write(placeholder)
        let written = ConversationStoreRepair.preservingIndex(
            [], existing: [ChatModel.ConversationIndexEntry(from: placeholder)],
            directory: directory, held: [placeholder.id], deleted: [])
        XCTAssertTrue(written.isEmpty)
    }

    // MARK: - iCloud conflict copies

    func testAConflictCopysMessagesAreKept() throws {
        let id = UUID()
        let primary = conversation(["a", "b"], isPrivate: true, id: id)
        let copy = conversation(["a", "b", "c"], isPrivate: true, id: id)
        // Same message ids for the shared part, as two devices would have.
        var sharedCopy = copy
        sharedCopy.messages[0].id = primary.messages[0].id
        sharedCopy.messages[1].id = primary.messages[1].id
        try write(primary)
        try write(sharedCopy, name: "\(id.uuidString) 2.encrypted")

        let archive = directory.appendingPathComponent("Archive", isDirectory: true)
        let changed = ConversationStoreRepair.mergeConflictCopies(
            in: directory, into: [primary], archive: archive, decrypt: decrypt, encrypt: encrypt)

        XCTAssertEqual(changed.first?.messages.map(\.content), ["a", "b", "c"])
        XCTAssertEqual(try read(id, isPrivate: true).messages.map(\.content), ["a", "b", "c"],
                       "the merge is written over the primary file")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("\(id.uuidString) 2.encrypted").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).count, 1,
                       "the copy is archived, not deleted")
    }

    func testACopyWithNothingNewIsArchivedWithoutRewriting() throws {
        let primary = conversation(["a", "b"], isPrivate: false)
        try write(primary)
        try write(primary, name: "\(primary.id.uuidString) 3.json")
        let archive = directory.appendingPathComponent("Archive", isDirectory: true)

        let changed = ConversationStoreRepair.mergeConflictCopies(
            in: directory, into: [primary], archive: archive, decrypt: decrypt, encrypt: encrypt)

        XCTAssertTrue(changed.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).count, 1)
    }

    func testConflictNamesAreRecognisedAndPrimariesAreNot() {
        let id = UUID()
        XCTAssertEqual(ConversationStoreRepair.conflictID("\(id.uuidString) 2.json", ext: "json"), id)
        XCTAssertEqual(ConversationStoreRepair.conflictID("\(id.uuidString) 12.encrypted", ext: "encrypted"), id)
        XCTAssertNil(ConversationStoreRepair.conflictID("\(id.uuidString).json", ext: "json"))
        XCTAssertNil(ConversationStoreRepair.conflictID("index 2.json", ext: "json"))
        XCTAssertEqual(ConversationStoreRepair.primaryID("\(id.uuidString).encrypted", ext: "encrypted"), id)
        XCTAssertNil(ConversationStoreRepair.primaryID("\(id.uuidString) 2.encrypted", ext: "encrypted"))
    }

    // MARK: - Files iCloud has not delivered

    func testAnIndexStillInTheCloudIsNotWrittenOver() throws {
        let index = directory.appendingPathComponent("index.json")
        try Data().write(to: ConversationStoreRepair.placeholder(for: index))

        XCTAssertTrue(ConversationStoreRepair.isOnlyInCloud(index))
        XCTAssertFalse(ConversationStoreRepair.mayWriteIndex(at: index))
        XCTAssertTrue(ConversationStoreRepair.hasPerFileStore(directory),
                      "a store whose index has not arrived is still a store — not a fresh install")
    }

    func testWaitingForAFileInTheCloudStopsAtTheBudget() throws {
        let file = directory.appendingPathComponent("\(UUID().uuidString).json")
        try Data().write(to: ConversationStoreRepair.placeholder(for: file))
        XCTAssertFalse(ConversationStoreRepair.waitForDownload(file, timeout: 0))

        try Data("{}".utf8).write(to: file)
        XCTAssertTrue(ConversationStoreRepair.waitForDownload(file, timeout: 0))
    }

    func testTheDownloadBudgetIsSharedSoTheLastFileIsNotStarved() throws {
        // The regression this guards: the index appends private conversations
        // after every regular one, and the load waited for each file in turn
        // out of ONE budget. By the time it reached the tail the deadline was
        // past, so every private entry got a zero-second wait and was dropped
        // — a phone listed one private conversation where the Mac listed
        // thirteen. One shared window has to cover the whole set.
        var urls: [URL] = []
        for _ in 0..<40 {
            let url = directory.appendingPathComponent("\(UUID().uuidString).json")
            try Data().write(to: ConversationStoreRepair.placeholder(for: url))
            urls.append(url)
        }

        // iCloud delivers them in parallel, a moment after the wait starts.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            for url in urls { try? Data("{}".utf8).write(to: url) }
        }

        XCTAssertEqual(ConversationStoreRepair.waitForDownloads(urls, timeout: 10), [],
                       "every file, the last one included, should arrive inside the shared window")
    }

    func testWaitingOnDownloadsIgnoresFilesICloudDoesNotHold() {
        // No copy here and no placeholder means it is not coming. Waiting out
        // the budget on it would cost the full timeout on every launch.
        let absent = directory.appendingPathComponent("\(UUID().uuidString).json")
        let started = Date()
        XCTAssertEqual(ConversationStoreRepair.waitForDownloads([absent], timeout: 30), [])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testWaitingOnDownloadsReportsWhatNeverArrived() throws {
        let stuck = directory.appendingPathComponent("\(UUID().uuidString).encrypted")
        try Data().write(to: ConversationStoreRepair.placeholder(for: stuck))
        let here = directory.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: here)

        XCTAssertEqual(ConversationStoreRepair.waitForDownloads([here, stuck], timeout: 0.5), [stuck])
    }

    func testAnEmptyFolderIsNotAPerFileStore() throws {
        XCTAssertFalse(ConversationStoreRepair.hasPerFileStore(directory))
        XCTAssertTrue(ConversationStoreRepair.mayWriteIndex(at: directory.appendingPathComponent("index.json")))
    }

    // MARK: Lost keys

    func testKeysAreFoundInEveryStoredFormat() throws {
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        let entry = PassphraseManager.PassphraseEntry(
            passphraseBase64: raw.base64EncodedString(),
            createdDate: Date(), lastUsedDate: Date(), isActive: false)
        let history = try JSONEncoder().encode([entry])
        for value in [raw, Data(raw.base64EncodedString().utf8), history] {
            let found = ConversationStoreRepair.keys(in: value)
            XCTAssertEqual(found.map { $0.withUnsafeBytes { Data($0) } }, [raw])
        }
        XCTAssertTrue(ConversationStoreRepair.keys(in: Data("not a key".utf8)).isEmpty)
    }

    func testOnlyKeysThatOpenAFileAreKept() throws {
        let lost = SymmetricKey(size: .bits256)
        let other = SymmetricKey(size: .bits256)
        let sealed = try AES.GCM.seal(Data("hello".utf8), using: lost).combined!
        let found = ConversationStoreRepair.keysOpening([sealed], among: [other, lost, lost])
        XCTAssertEqual(found.count, 1, "the lost key, once")
        XCTAssertEqual(found.first.map { $0.withUnsafeBytes { Data($0) } },
                       lost.withUnsafeBytes { Data($0) })
    }

    func testUnopenedFilesAreTheOnesTheDecryptorRejects() throws {
        let readable = UUID(), unreadable = UUID()
        try Data("ok".utf8).write(to: directory.appendingPathComponent("\(readable.uuidString).encrypted"))
        try Data("no".utf8).write(to: directory.appendingPathComponent("\(unreadable.uuidString).encrypted"))
        try Data("no".utf8).write(to: directory.appendingPathComponent("\(UUID().uuidString).json"))
        let unopened = ConversationStoreRepair.unopenedPrivateFiles(in: directory) { data in
            guard data == Data("ok".utf8) else { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
        XCTAssertEqual(unopened, [Data("no".utf8)])
    }

    func testKeyRecoveryRunsAtMostOnceADay() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "repair-\(UUID().uuidString)"))
        let now = Date()
        defaults.set(now.addingTimeInterval(-3600), forKey: "ConversationStoreRepair.lastKeyRecovery")
        var calls = 0
        ConversationStoreRepair.recoverKeys(for: directory, decrypt: { calls += 1; return $0 },
                                            defaults: defaults, now: now)
        try Data("x".utf8).write(to: directory.appendingPathComponent("\(UUID().uuidString).encrypted"))
        ConversationStoreRepair.recoverKeys(for: directory, decrypt: { calls += 1; return $0 },
                                            defaults: defaults, now: now)
        XCTAssertEqual(calls, 0, "an hour after the last run, nothing is opened")
        ConversationStoreRepair.recoverKeys(for: directory, decrypt: { calls += 1; return $0 },
                                            defaults: defaults, now: now.addingTimeInterval(25 * 3600))
        XCTAssertEqual(calls, 1, "a day later it looks again")
    }
}
