//
//  EncryptionMigrationHelperTests.swift
//  AriTests
//
//  Changing the encryption passphrase re-encrypts the private conversation
//  store and every private image and attachment. A mistake here makes someone's
//  private data unreadable, so the migration is pinned: it must decrypt with
//  the old key, rewrite with the new one, report failure (and change nothing)
//  when it cannot decrypt, and tolerate files it cannot read.
//

import XCTest
import CryptoKit
@testable import Ari

final class EncryptionMigrationHelperTests: XCTestCase {

    private var cloud: URL!
    private var monolith: URL!
    private var movedAside: [URL: URL] = [:]
    private var originalKey: SymmetricKey?
    private let privateDirs = ["PrivateUserImages", "PrivateGeneratedImages", "PrivateAttachedDocuments"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
        originalKey = PassphraseManager.shared.getCurrentPassphrase()
        cloud = Storage.getURL(for: .cloud)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        monolith = cloud.appendingPathComponent("private_conversations.encrypted")
        // Whatever the simulator container already holds is parked, not touched.
        for name in ["private_conversations.encrypted"] + privateDirs {
            let url = cloud.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                let parked = cloud.appendingPathComponent("\(name).parked-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: url, to: parked)
                movedAside[url] = parked
            }
        }
    }

    override func tearDownWithError() throws {
        for name in ["private_conversations.encrypted"] + privateDirs {
            try? FileManager.default.removeItem(at: cloud.appendingPathComponent(name))
        }
        for (original, parked) in movedAside {
            try? FileManager.default.moveItem(at: parked, to: original)
        }
        movedAside = [:]
        if let originalKey { PassphraseManager.shared.setPassphrase(originalKey) }
        try super.tearDownWithError()
    }

    private func makeConversations() -> [Conversation] {
        var c = Conversation()
        c.title = "migration subject"
        c.isPrivate = true
        c.messages = [Message(content: "secret question", isCurrentUser: true),
                      Message(content: "secret answer", isCurrentUser: false)]
        return [c]
    }

    private func seal(_ data: Data, with key: SymmetricKey) throws -> Data {
        try XCTUnwrap(AES.GCM.seal(data, using: key).combined)
    }

    func testWithNoPrivateStoreItJustAdoptsTheNewPassphrase() async throws {
        let newKey = SymmetricKey(size: .bits256)
        let ok = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(newPassphrase: newKey)
        XCTAssertTrue(ok)
        let current = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        XCTAssertEqual(current.withUnsafeBytes { Data($0) }, newKey.withUnsafeBytes { Data($0) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: monolith.path), "nothing is created from nothing")
    }

    func testMigrationReEncryptsConversationsImagesAndDocumentsWithTheNewKey() async throws {
        let conversations = makeConversations()
        let oldKey = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        try seal(JSONEncoder().encode(conversations), with: oldKey).write(to: monolith)

        let payloads: [String: Data] = [
            "PrivateUserImages": Data("user image bytes".utf8),
            "PrivateGeneratedImages": Data("generated image bytes".utf8),
            "PrivateAttachedDocuments": Data("document bytes".utf8),
        ]
        for (dir, bytes) in payloads {
            let dirURL = cloud.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try seal(bytes, with: oldKey).write(to: dirURL.appendingPathComponent("a.enc"))
        }
        // A file that was never encrypted with the old key is left alone, not fatal.
        let junk = cloud.appendingPathComponent("PrivateUserImages/not-encrypted.enc")
        try Data("plain".utf8).write(to: junk)

        let newKey = SymmetricKey(size: .bits256)
        let ok = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(newPassphrase: newKey)
        XCTAssertTrue(ok)

        let migrated = try Data(contentsOf: monolith)
        XCTAssertThrowsError(try AES.GCM.open(AES.GCM.SealedBox(combined: migrated), using: oldKey),
                             "the old key no longer opens the store")
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: migrated), using: newKey)
        let decoded = try JSONDecoder().decode([Conversation].self, from: plain)
        XCTAssertEqual(decoded.map(\.title), ["migration subject"])
        XCTAssertEqual(decoded[0].messages.map(\.content), ["secret question", "secret answer"])

        for (dir, bytes) in payloads {
            let file = cloud.appendingPathComponent(dir).appendingPathComponent("a.enc")
            let reopened = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file)), using: newKey)
            XCTAssertEqual(reopened, bytes, "\(dir) must open with the new key")
        }
        XCTAssertEqual(try Data(contentsOf: junk), Data("plain".utf8), "an unreadable file is skipped untouched")
    }

    func testMigrationFailsAndKeepsTheOldPassphraseWhenNoKeyOpensTheStore() async throws {
        let stranger = SymmetricKey(size: .bits256)
        let sealed = try seal(JSONEncoder().encode(makeConversations()), with: stranger)
        try sealed.write(to: monolith)
        let before = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())

        let ok = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(
            newPassphrase: SymmetricKey(size: .bits256))
        XCTAssertFalse(ok)
        let after = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        XCTAssertEqual(before.withUnsafeBytes { Data($0) }, after.withUnsafeBytes { Data($0) },
                       "a failed migration must not change the passphrase")
        XCTAssertEqual(try Data(contentsOf: monolith), sealed, "…or rewrite the store")
    }

    func testMigrationFailsWhenTheDecryptedStoreIsNotConversations() async throws {
        let oldKey = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        try seal(Data("{\"not\":\"an array\"}".utf8), with: oldKey).write(to: monolith)
        let ok = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(
            newPassphrase: SymmetricKey(size: .bits256))
        XCTAssertFalse(ok)
    }

    func testStoreEncryptedWithAnOlderHistoricalKeyIsStillMigrated() async throws {
        let ancient = SymmetricKey(size: .bits256)
        PassphraseManager.shared.setPassphrase(ancient)          // history now holds it
        PassphraseManager.shared.setPassphrase(SymmetricKey(size: .bits256))   // …and it is no longer current
        try seal(JSONEncoder().encode(makeConversations()), with: ancient).write(to: monolith)

        let newKey = SymmetricKey(size: .bits256)
        let ok = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(newPassphrase: newKey)
        XCTAssertTrue(ok, "decryptWithHistory should find the older key")
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: monolith)), using: newKey)
        XCTAssertEqual(try JSONDecoder().decode([Conversation].self, from: plain).count, 1)
    }
}
