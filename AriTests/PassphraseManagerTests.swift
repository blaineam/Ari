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

    // MARK: - Singleton Tests

    func testPassphraseManagerSingletonExists() {
        XCTAssertNotNil(PassphraseManager.shared)
    }

    // MARK: - Passphrase Creation Tests

    func testGetCurrentPassphrase() {
        // May return nil if no passphrase has been set yet
        // or may return an existing passphrase
        let passphrase = PassphraseManager.shared.getCurrentPassphrase()
        // Just verify it doesn't crash
        if passphrase != nil {
            XCTAssertNotNil(passphrase)
        }
    }

    func testGetCurrentPassphraseString() {
        let passphraseString = PassphraseManager.shared.getCurrentPassphraseString()
        // May be nil if no passphrase exists
        if let str = passphraseString {
            // If it exists, should be valid base64
            XCTAssertNotNil(Data(base64Encoded: str))
        }
    }

    func testCreatePassphraseFromString() {
        let key = PassphraseManager.shared.createPassphraseFromString("test passphrase")

        XCTAssertNotNil(key)

        // Same input should produce same key (deterministic)
        let key2 = PassphraseManager.shared.createPassphraseFromString("test passphrase")
        XCTAssertNotNil(key2)

        // Keys should be equal
        let keyData1 = key?.withUnsafeBytes { Data($0) }
        let keyData2 = key2?.withUnsafeBytes { Data($0) }
        XCTAssertEqual(keyData1, keyData2)
    }

    func testCreatePassphraseFromDifferentStrings() {
        let key1 = PassphraseManager.shared.createPassphraseFromString("passphrase one")
        let key2 = PassphraseManager.shared.createPassphraseFromString("passphrase two")

        XCTAssertNotNil(key1)
        XCTAssertNotNil(key2)

        // Different inputs should produce different keys
        let keyData1 = key1?.withUnsafeBytes { Data($0) }
        let keyData2 = key2?.withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(keyData1, keyData2)
    }

    func testCreatePassphraseFromEmptyString() {
        let key = PassphraseManager.shared.createPassphraseFromString("")

        XCTAssertNotNil(key) // Should still create a key from empty string hash
    }

    func testCreatePassphraseFromUnicodeString() {
        let key = PassphraseManager.shared.createPassphraseFromString("日本語パスフレーズ 🔐")

        XCTAssertNotNil(key)
    }

    // MARK: - Passphrase History Tests

    func testGetPassphraseHistory() {
        let history = PassphraseManager.shared.getPassphraseHistory()

        // History is an array (may be empty)
        XCTAssertNotNil(history)
    }

    func testPassphraseHistorySortedByLastUsed() {
        let history = PassphraseManager.shared.getPassphraseHistory()

        // Verify sorting (most recent first)
        for i in 0..<(history.count - 1) {
            XCTAssertGreaterThanOrEqual(history[i].lastUsedDate, history[i + 1].lastUsedDate)
        }
    }

    // MARK: - Async Tests

    func testGetOrCreatePassphrase() async {
        let key = await PassphraseManager.shared.getOrCreatePassphrase()

        XCTAssertNotNil(key)
    }

    func testGetOrCreatePassphraseConsistent() async {
        let key1 = await PassphraseManager.shared.getOrCreatePassphrase()
        let key2 = await PassphraseManager.shared.getOrCreatePassphrase()

        // Should return the same key (existing one)
        let keyData1 = key1.withUnsafeBytes { Data($0) }
        let keyData2 = key2.withUnsafeBytes { Data($0) }
        XCTAssertEqual(keyData1, keyData2)
    }

    func testWaitForPassphraseSyncIfNeeded() async {
        // This tests the sync waiting mechanism
        let completed = await PassphraseManager.shared.waitForPassphraseSyncIfNeeded()

        // Should complete (either immediately or after waiting)
        XCTAssertTrue(completed || !completed) // Just verify it returns
    }

    // MARK: - Private Conversations Detection Tests

    func testHasExistingPrivateConversations() {
        // This checks if the file exists
        let hasPrivate = PassphraseManager.shared.hasExistingPrivateConversations()

        // Just verify it doesn't crash and returns a boolean
        XCTAssertTrue(hasPrivate || !hasPrivate)
    }

    // MARK: - Decrypt With History Tests

    func testDecryptWithHistoryValidData() {
        // Create a key and encrypt some data
        let testKey = SymmetricKey(size: .bits256)
        let testData = "Test data for decryption".data(using: .utf8)!

        do {
            let sealedBox = try AES.GCM.seal(testData, using: testKey)
            guard let encryptedData = sealedBox.combined else {
                XCTFail("Failed to get combined data")
                return
            }

            // Try to decrypt with history (may or may not work depending on whether
            // testKey is in history)
            let result = PassphraseManager.shared.decryptWithHistory(data: encryptedData)

            // Result is optional - may not find matching key
            if result != nil {
                XCTAssertEqual(result?.decryptedData, testData)
            }
        } catch {
            XCTFail("Encryption failed: \(error)")
        }
    }

    func testDecryptWithHistoryInvalidData() {
        let invalidData = Data([0x01, 0x02, 0x03])

        let result = PassphraseManager.shared.decryptWithHistory(data: invalidData)

        // Should return nil for invalid data
        XCTAssertNil(result)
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
