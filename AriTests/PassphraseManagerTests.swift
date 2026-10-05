//
//  PassphraseManagerTests.swift
//  AriTests
//
//  Tests for PassphraseManager - encryption key management with history
//

import XCTest
import CryptoKit
@testable import Ari

final class PassphraseManagerTests: XCTestCase {

    // MARK: - PassphraseEntry Tests

    func testPassphraseEntryInit() {
        let entry = PassphraseManager.PassphraseEntry(
            passphraseBase64: "dGVzdA==",
            createdDate: Date(),
            lastUsedDate: Date(),
            isActive: true
        )

        XCTAssertEqual(entry.passphraseBase64, "dGVzdA==")
        XCTAssertTrue(entry.isActive)
    }

    func testPassphraseEntryDisplayDate() {
        let entry = PassphraseManager.PassphraseEntry(
            passphraseBase64: "dGVzdA==",
            createdDate: Date(),
            lastUsedDate: Date(),
            isActive: true
        )

        XCTAssertFalse(entry.displayDate.isEmpty)
    }

    func testPassphraseEntryCodable() throws {
        let entry = PassphraseManager.PassphraseEntry(
            passphraseBase64: "dGVzdA==",
            createdDate: Date(),
            lastUsedDate: Date(),
            isActive: true
        )

        let encoder = JSONEncoder()
        let data = try encoder.encode(entry)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(PassphraseManager.PassphraseEntry.self, from: data)

        XCTAssertEqual(decoded.passphraseBase64, entry.passphraseBase64)
        XCTAssertEqual(decoded.isActive, entry.isActive)
    }

    // MARK: - Hermetic fixtures
    //
    // Everything below runs against `FakePassphraseStore` and a temp
    // conversations folder. These tests used to call `PassphraseManager.shared`,
    // i.e. the REAL keychain — on a Mac that minted a passphrase over the
    // owner's synced one (2026-08-04). Never point them back at `.shared`.

    private var docsDir: URL!
    private var store: FakePassphraseStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        docsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PassphraseManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        store = FakePassphraseStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: docsDir)
        try super.tearDownWithError()
    }

    private func makeManager(syncWait: TimeInterval = 10) -> PassphraseManager {
        let dir = docsDir!
        return PassphraseManager(store: store, documentsDirectory: { dir }, syncWaitTimeout: syncWait)
    }

    private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
    private func base64(_ key: SymmetricKey) -> String { bytes(key).base64EncodedString() }

    private func storeActive(_ key: SymmetricKey) {
        store.items[KeychainManager.encryptionPassphraseKey] = Data(base64(key).utf8)
    }

    private func seal(_ text: String, with key: SymmetricKey) throws -> Data {
        try XCTUnwrap(AES.GCM.seal(Data(text.utf8), using: key).combined)
    }

    private func addPrivateConversationFile() throws {
        let perFile = docsDir.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: perFile, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: perFile.appendingPathComponent("\(UUID().uuidString).encrypted"))
    }

    // MARK: - getOrCreatePassphrase: nil-vs-absent (the clobber)

    func testGetOrCreateMintsAndStoresKeyOnlyWhenGenuinelyAbsent() async {
        let manager = makeManager()
        let key = await manager.getOrCreatePassphrase()

        let stored = store.items[KeychainManager.encryptionPassphraseKey]
        XCTAssertEqual(stored.flatMap { String(data: $0, encoding: .utf8) }, base64(key),
                       "a minted key must be persisted, or the next launch mints another")
        let history = manager.getPassphraseHistory()
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.passphraseBase64, base64(key))
        XCTAssertEqual(history.first?.isActive, true)

        // Second call returns the same key rather than minting again.
        let again = await manager.getOrCreatePassphrase()
        XCTAssertEqual(bytes(again), bytes(key))
    }

    func testGetOrCreateReturnsStoredKey() async {
        let existing = SymmetricKey(size: .bits256)
        storeActive(existing)
        let key = await makeManager().getOrCreatePassphrase()
        XCTAssertEqual(bytes(key), bytes(existing))
    }

    func testFailedReadNeverCreatesOrOverwritesThePassphrase() async {
        // errSecInteractionNotAllowed: the keychain is locked. NOT "absent".
        store.failingReads[KeychainManager.encryptionPassphraseKey] = errSecInteractionNotAllowed
        let manager = makeManager()

        let sessionKey = await manager.getOrCreatePassphrase()

        XCTAssertFalse(store.writes.contains(KeychainManager.encryptionPassphraseKey),
                       "a failed read must never write a replacement passphrase")
        XCTAssertNil(store.items[KeychainManager.encryptionPassphraseKey])
        // The session-only key is not adopted as the active passphrase either.
        XCTAssertNil(manager.getCurrentPassphrase())
        XCTAssertEqual(bytes(sessionKey).count, 32)
    }

    func testFailedReadWithExistingPrivateConversationsWaitsThenStillDoesNotCreate() async throws {
        try addPrivateConversationFile()
        store.failingReads[KeychainManager.encryptionPassphraseKey] = errSecInteractionNotAllowed
        let manager = makeManager(syncWait: 0.5)

        let synced = await manager.waitForPassphraseSyncIfNeeded()
        XCTAssertFalse(synced, "with private conversations on disk and no readable key, sync is incomplete")

        _ = await manager.getOrCreatePassphrase()
        XCTAssertFalse(store.writes.contains(KeychainManager.encryptionPassphraseKey))
    }

    func testMalformedStoredPassphraseIsNotReplaced() async {
        let garbage = Data("not base64 at all!!".utf8)
        store.items[KeychainManager.encryptionPassphraseKey] = garbage
        _ = await makeManager().getOrCreatePassphrase()
        XCTAssertEqual(store.items[KeychainManager.encryptionPassphraseKey], garbage)
        XCTAssertFalse(store.writes.contains(KeychainManager.encryptionPassphraseKey))
    }

    // MARK: - Private-conversation detection

    func testHasExistingPrivateConversationsDetectsPerFileStore() throws {
        let manager = makeManager()
        XCTAssertFalse(manager.hasExistingPrivateConversations())
        try addPrivateConversationFile()
        XCTAssertTrue(manager.hasExistingPrivateConversations())
    }

    func testHasExistingPrivateConversationsCountsUndownloadedICloudPlaceholders() throws {
        let perFile = docsDir.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: perFile, withIntermediateDirectories: true)
        try Data().write(to: perFile.appendingPathComponent(".abc.encrypted.icloud"))
        XCTAssertTrue(makeManager().hasExistingPrivateConversations(),
                      "a not-yet-downloaded private conversation still forbids minting a key")
    }

    func testHasExistingPrivateConversationsMonolithNeedsContent() throws {
        let manager = makeManager()
        let monolith = docsDir.appendingPathComponent("private_conversations.encrypted")
        try Data().write(to: monolith)
        XCTAssertFalse(manager.hasExistingPrivateConversations(), "an empty placeholder is not a conversation")
        try Data([9, 9, 9]).write(to: monolith)
        XCTAssertTrue(manager.hasExistingPrivateConversations())
    }

    func testWaitForSyncReturnsImmediatelyWithoutPrivateConversations() async {
        store.failingReads[KeychainManager.encryptionPassphraseKey] = errSecInteractionNotAllowed
        let synced = await makeManager(syncWait: 30).waitForPassphraseSyncIfNeeded()
        XCTAssertTrue(synced)
    }

    // MARK: - Cache invalidation

    func testCurrentPassphraseIsCachedUntilClearCaches() {
        let first = SymmetricKey(size: .bits256)
        storeActive(first)
        let manager = makeManager()
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(first))

        let readsAfterFirst = store.readCount
        let second = SymmetricKey(size: .bits256)
        storeActive(second)   // changed behind the manager's back (e.g. iCloud Keychain sync)
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(first), "served from cache")
        XCTAssertEqual(store.readCount, readsAfterFirst, "a cached read must not hit the keychain")

        manager.clearCaches()
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(second))
    }

    func testSetPassphraseUpdatesCacheAndArchivesThePreviousKey() {
        let old = SymmetricKey(size: .bits256)
        storeActive(old)
        let manager = makeManager()
        _ = manager.getCurrentPassphrase()   // warm the cache with the old key

        let new = SymmetricKey(size: .bits256)
        manager.setPassphrase(new)

        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(new), "stale cache after a change")
        let history = manager.getPassphraseHistory()
        XCTAssertEqual(Set(history.map(\.passphraseBase64)), [base64(old), base64(new)])
        XCTAssertEqual(history.filter(\.isActive).map(\.passphraseBase64), [base64(new)],
                       "exactly one active key, and it is the new one")
    }

    func testDecryptWithHistoryFallsBackToAnOldKey() throws {
        let old = SymmetricKey(size: .bits256)
        storeActive(old)
        let manager = makeManager()
        manager.setPassphrase(old, isNewCreation: true)
        let sealedWithOld = try seal("written before the change", with: old)

        manager.setPassphrase(SymmetricKey(size: .bits256))

        let result = try XCTUnwrap(manager.decryptWithHistory(data: sealedWithOld))
        XCTAssertEqual(String(data: result.decryptedData, encoding: .utf8), "written before the change")
        XCTAssertEqual(bytes(result.usedKey), bytes(old))
    }

    func testDecryptWithHistoryRejectsUnknownKeyAndGarbage() throws {
        let manager = makeManager()
        manager.setPassphrase(SymmetricKey(size: .bits256), isNewCreation: true)
        XCTAssertNil(manager.decryptWithHistory(data: try seal("x", with: SymmetricKey(size: .bits256))))
        XCTAssertNil(manager.decryptWithHistory(data: Data([0x01, 0x02, 0x03])))
    }

    func testRestorePassphraseMakesHistoricalKeyActiveAgain() throws {
        let manager = makeManager()
        let original = SymmetricKey(size: .bits256)
        manager.setPassphrase(original, isNewCreation: true)
        let replacement = SymmetricKey(size: .bits256)
        manager.setPassphrase(replacement)

        let entry = try XCTUnwrap(manager.getPassphraseHistory().first { $0.passphraseBase64 == base64(original) })
        manager.restorePassphrase(entry)

        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(original))
        manager.clearCaches()
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(original), "persisted, not just cached")
        let history = manager.getPassphraseHistory()
        XCTAssertEqual(history.filter(\.isActive).map(\.passphraseBase64), [base64(original)])
        XCTAssertTrue(history.contains { $0.passphraseBase64 == base64(replacement) && !$0.isActive },
                      "the key being replaced must survive in history")
    }

    // MARK: - Migration / recovery merge

    func testMigrateToSyncedKeychainKeepsEveryStoredCopy() throws {
        let synced = SymmetricKey(size: .bits256)
        let deviceOnly = SymmetricKey(size: .bits256)
        let historical = SymmetricKey(size: .bits256)
        storeActive(synced)
        // A second, device-only copy of the passphrase item — the one that a
        // read-one-write-back migration deleted on 2026-08-21.
        store.extraCopies[KeychainManager.encryptionPassphraseKey] = [Data(base64(deviceOnly).utf8)]
        let oldHistory = [PassphraseManager.PassphraseEntry(passphraseBase64: base64(historical),
                                                             createdDate: .distantPast,
                                                             lastUsedDate: .distantPast,
                                                             isActive: false)]
        store.extraCopies[KeychainManager.encryptionPassphraseHistoryKey] = [try JSONEncoder().encode(oldHistory)]

        let manager = makeManager()
        manager.migrateToSyncedKeychain()

        let keys = Set(manager.getPassphraseHistory().map(\.passphraseBase64))
        XCTAssertTrue(keys.isSuperset(of: [base64(synced), base64(deviceOnly), base64(historical)]),
                      "every key any copy held must survive the migration")
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(synced), "active key unchanged")

        // Anything any of those keys sealed is still readable.
        XCTAssertNotNil(manager.decryptWithHistory(data: try seal("device-only era", with: deviceOnly)))
    }

    /// The history is shown (and tried by decryptWithHistory) most recently
    /// used first, whatever order the keychain stored it in.
    func testPassphraseHistoryIsSortedMostRecentlyUsedFirst() throws {
        let now = Date()
        let entries = [-300.0, -10.0, -86_400.0, -60.0].map { offset in
            PassphraseManager.PassphraseEntry(passphraseBase64: base64(SymmetricKey(size: .bits256)),
                                              createdDate: now.addingTimeInterval(offset),
                                              lastUsedDate: now.addingTimeInterval(offset),
                                              isActive: offset == -10)
        }
        store.items[KeychainManager.encryptionPassphraseHistoryKey] = try JSONEncoder().encode(entries)

        let history = makeManager().getPassphraseHistory()
        XCTAssertEqual(history.map(\.passphraseBase64),
                       [entries[1], entries[3], entries[0], entries[2]].map(\.passphraseBase64))
        XCTAssertTrue(history.first?.isActive == true)
    }

    func testAdoptRecoveredKeysAddsInactiveEntriesOnce() {
        let manager = makeManager()
        let active = SymmetricKey(size: .bits256)
        manager.setPassphrase(active, isNewCreation: true)
        let recovered = SymmetricKey(size: .bits256)

        manager.adoptRecoveredKeys([recovered, recovered, active])

        let history = manager.getPassphraseHistory()
        XCTAssertEqual(history.filter { $0.passphraseBase64 == base64(recovered) }.count, 1)
        XCTAssertEqual(history.first { $0.passphraseBase64 == base64(recovered) }?.isActive, false)
        XCTAssertEqual(history.filter(\.isActive).map(\.passphraseBase64), [base64(active)])
        XCTAssertEqual(manager.getCurrentPassphrase().map(bytes), bytes(active))
    }

    // MARK: - Fingerprint & user passphrases

    func testFingerprintIsShortStableAndKeySpecific() {
        let manager = makeManager()
        XCTAssertEqual(manager.passphraseFingerprint(), "none")
        let key = SymmetricKey(size: .bits256)
        manager.setPassphrase(key, isNewCreation: true)
        let fp = manager.passphraseFingerprint()
        XCTAssertEqual(fp.count, 8)
        XCTAssertTrue(fp.allSatisfy { $0.isHexDigit })
        XCTAssertFalse(base64(key).contains(fp), "fingerprint must not leak key material")

        let other = PassphraseManager(store: FakePassphraseStore(), documentsDirectory: { URL(fileURLWithPath: "/nonexistent") })
        other.setPassphrase(key, isNewCreation: true)
        XCTAssertEqual(other.passphraseFingerprint(), fp, "same key on two devices → same fingerprint")
        other.setPassphrase(SymmetricKey(size: .bits256))
        XCTAssertNotEqual(other.passphraseFingerprint(), fp)
    }

    func testCreatePassphraseFromStringIsDeterministicPerDeviceSalt() throws {
        let manager = makeManager()
        let a = try XCTUnwrap(manager.createPassphraseFromString("correct horse"))
        let b = try XCTUnwrap(manager.createPassphraseFromString("correct horse"))
        let c = try XCTUnwrap(manager.createPassphraseFromString("battery staple"))
        XCTAssertEqual(bytes(a), bytes(b))
        XCTAssertNotEqual(bytes(a), bytes(c))
        XCTAssertEqual(bytes(a).count, 32)
        XCTAssertEqual(store.writes.filter { $0 == "ari-user-passphrase-salt" }.count, 1, "salt minted once, then reused")

        // Another device (another salt) derives a different key from the same words.
        let otherDevice = PassphraseManager(store: FakePassphraseStore(), documentsDirectory: { URL(fileURLWithPath: "/nonexistent") })
        let d = try XCTUnwrap(otherDevice.createPassphraseFromString("correct horse"))
        XCTAssertNotEqual(bytes(a), bytes(d))
    }

    func testCurrentPassphraseStringIsBase64OfActiveKey() {
        let manager = makeManager()
        XCTAssertNil(manager.getCurrentPassphraseString())
        let key = SymmetricKey(size: .bits256)
        manager.setPassphrase(key, isNewCreation: true)
        XCTAssertEqual(manager.getCurrentPassphraseString(), base64(key))
    }

    // MARK: - SymmetricKey Tests

    func testSymmetricKeySize() {
        let key = SymmetricKey(size: .bits256)

        let keyData = key.withUnsafeBytes { Data($0) }
        XCTAssertEqual(keyData.count, 32) // 256 bits = 32 bytes
    }

    func testSymmetricKeyFromData() {
        let keyData = Data(repeating: 0xAB, count: 32)
        let key = SymmetricKey(data: keyData)

        let extractedData = key.withUnsafeBytes { Data($0) }
        XCTAssertEqual(extractedData, keyData)
    }

    // MARK: - AES-GCM Encryption Tests

    func testAESGCMEncryptDecrypt() {
        let key = SymmetricKey(size: .bits256)
        let plaintext = "Hello, AES-GCM!".data(using: .utf8)!

        do {
            // Encrypt
            let sealedBox = try AES.GCM.seal(plaintext, using: key)
            guard let ciphertext = sealedBox.combined else {
                XCTFail("Failed to get combined ciphertext")
                return
            }

            // Decrypt
            let restoredBox = try AES.GCM.SealedBox(combined: ciphertext)
            let decrypted = try AES.GCM.open(restoredBox, using: key)

            XCTAssertEqual(decrypted, plaintext)
        } catch {
            XCTFail("AES-GCM operation failed: \(error)")
        }
    }

    func testAESGCMDifferentNonces() {
        let key = SymmetricKey(size: .bits256)
        let plaintext = "Same plaintext".data(using: .utf8)!

        do {
            let sealed1 = try AES.GCM.seal(plaintext, using: key)
            let sealed2 = try AES.GCM.seal(plaintext, using: key)

            // Different nonces should produce different ciphertexts
            XCTAssertNotEqual(sealed1.combined, sealed2.combined)

            // But both should decrypt to the same plaintext
            let decrypted1 = try AES.GCM.open(sealed1, using: key)
            let decrypted2 = try AES.GCM.open(sealed2, using: key)

            XCTAssertEqual(decrypted1, plaintext)
            XCTAssertEqual(decrypted2, plaintext)
        } catch {
            XCTFail("AES-GCM operation failed: \(error)")
        }
    }

    func testAESGCMWrongKeyFails() {
        let key1 = SymmetricKey(size: .bits256)
        let key2 = SymmetricKey(size: .bits256)
        let plaintext = "Secret message".data(using: .utf8)!

        do {
            let sealed = try AES.GCM.seal(plaintext, using: key1)
            guard let ciphertext = sealed.combined else {
                XCTFail("Failed to get ciphertext")
                return
            }

            // Try to decrypt with wrong key
            let restoredBox = try AES.GCM.SealedBox(combined: ciphertext)
            XCTAssertThrowsError(try AES.GCM.open(restoredBox, using: key2))
        } catch {
            XCTFail("Encryption failed: \(error)")
        }
    }

    // MARK: - SHA256 Tests

    func testSHA256Consistency() {
        let data = "Test input".data(using: .utf8)!

        let hash1 = SHA256.hash(data: data)
        let hash2 = SHA256.hash(data: data)

        XCTAssertEqual(Data(hash1), Data(hash2))
    }

    func testSHA256DifferentInputs() {
        let data1 = "Input 1".data(using: .utf8)!
        let data2 = "Input 2".data(using: .utf8)!

        let hash1 = SHA256.hash(data: data1)
        let hash2 = SHA256.hash(data: data2)

        XCTAssertNotEqual(Data(hash1), Data(hash2))
    }

    func testSHA256OutputSize() {
        let data = "Any input".data(using: .utf8)!
        let hash = SHA256.hash(data: data)

        XCTAssertEqual(Data(hash).count, 32) // 256 bits = 32 bytes
    }
}
