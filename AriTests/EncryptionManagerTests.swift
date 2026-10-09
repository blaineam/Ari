//
//  EncryptionManagerTests.swift
//  AriTests
//
//  Tests for EncryptionManager - AES-256-GCM encryption/decryption
//

import XCTest
import CryptoKit
@testable import Ari

final class EncryptionManagerTests: XCTestCase {

    var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
        tempDirectory = try createTempDirectory()
    }

    override func tearDownWithError() throws {
        cleanupTempDirectory(tempDirectory)
        try super.tearDownWithError()
    }

    // MARK: - Data Encryption Tests

    func testEncryptDataReturnsData() throws {
        let testData = "Hello, World!".data(using: .utf8)!
        let encryptedData = try EncryptionManager.shared.encrypt(testData)

        XCTAssertNotNil(encryptedData)
        XCTAssertNotEqual(encryptedData, testData)
        XCTAssertGreaterThan(encryptedData.count, testData.count) // Encrypted data is larger due to nonce/tag
    }

    func testDecryptDataReturnsOriginal() throws {
        let originalData = "Secret message for testing encryption".data(using: .utf8)!
        let encryptedData = try EncryptionManager.shared.encrypt(originalData)
        let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

        XCTAssertEqual(decryptedData, originalData)
    }

    func testEncryptAndDecryptRoundTrip() throws {
        let testCases = [
            "Simple text",
            "Text with special chars: @#$%^&*()",
            "Unicode: 你好世界 🎉",
            "Empty string handling",
            String(repeating: "A", count: 10000) // Large data
        ]

        for testCase in testCases {
            let data = testCase.data(using: .utf8)!
            let encrypted = try EncryptionManager.shared.encrypt(data)
            let decrypted = try EncryptionManager.shared.decrypt(encrypted)

            XCTAssertEqual(decrypted, data, "Round trip failed for: \(testCase.prefix(20))...")
        }
    }

    // MARK: - String Encryption Tests

    func testEncryptString() throws {
        let testString = "Test string for encryption"
        let encryptedData = try EncryptionManager.shared.encrypt(testString)

        XCTAssertNotNil(encryptedData)
        XCTAssertGreaterThan(encryptedData.count, 0)
    }

    func testDecryptToString() throws {
        let originalString = "Secret message"
        let encryptedData = try EncryptionManager.shared.encrypt(originalString)
        let decryptedString = try EncryptionManager.shared.decryptToString(encryptedData)

        XCTAssertEqual(decryptedString, originalString)
    }

    func testStringEncryptionRoundTrip() throws {
        let testStrings = [
            "Hello",
            "Multi\nLine\nString",
            "Tabs\t\there",
            "Special: !@#$%^&*()",
            "Unicode: 日本語 한국어 العربية",
            ""  // Empty string
        ]

        for original in testStrings {
            let encrypted = try EncryptionManager.shared.encrypt(original)
            let decrypted = try EncryptionManager.shared.decryptToString(encrypted)

            XCTAssertEqual(decrypted, original, "String round trip failed for: '\(original)'")
        }
    }

    // MARK: - File Encryption Tests

    func testEncryptFile() throws {
        // Create a test file
        let sourceContent = "File content for encryption test"
        let sourceURL = tempDirectory.appendingPathComponent("source.txt")
        try sourceContent.write(to: sourceURL, atomically: true, encoding: .utf8)

        let destURL = tempDirectory.appendingPathComponent("encrypted.bin")

        // Encrypt the file
        try EncryptionManager.shared.encryptFile(at: sourceURL, to: destURL)

        // Verify encrypted file exists and is different
        XCTAssertTrue(FileManager.default.fileExists(atPath: destURL.path))

        let encryptedData = try Data(contentsOf: destURL)
        let sourceData = try Data(contentsOf: sourceURL)
        XCTAssertNotEqual(encryptedData, sourceData)
    }

    func testDecryptFile() throws {
        // Create, encrypt, then decrypt
        let originalContent = "File content for decryption test"
        let sourceURL = tempDirectory.appendingPathComponent("original.txt")
        try originalContent.write(to: sourceURL, atomically: true, encoding: .utf8)

        let encryptedURL = tempDirectory.appendingPathComponent("encrypted.bin")
        try EncryptionManager.shared.encryptFile(at: sourceURL, to: encryptedURL)

        // Decrypt the file
        let decryptedData = try EncryptionManager.shared.decryptFile(at: encryptedURL)
        let decryptedContent = String(data: decryptedData, encoding: .utf8)

        XCTAssertEqual(decryptedContent, originalContent)
    }

    func testEncryptFileCreatesDirectory() throws {
        let sourceContent = "Content"
        let sourceURL = tempDirectory.appendingPathComponent("source.txt")
        try sourceContent.write(to: sourceURL, atomically: true, encoding: .utf8)

        // Destination is in a non-existent subdirectory
        let destURL = tempDirectory.appendingPathComponent("subdir/encrypted.bin")

        try EncryptionManager.shared.encryptFile(at: sourceURL, to: destURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destURL.path))
    }

    // MARK: - Image Encryption Tests

    func testEncryptImage() throws {
        // Create fake image data
        let imageData = Data(repeating: 0xFF, count: 1000)
        let encryptedData = try EncryptionManager.shared.encryptImage(imageData)

        XCTAssertNotEqual(encryptedData, imageData)
        XCTAssertGreaterThan(encryptedData.count, imageData.count)
    }

    func testDecryptImage() throws {
        let originalImageData = Data(repeating: 0xAB, count: 1000)
        let encryptedData = try EncryptionManager.shared.encryptImage(originalImageData)
        let decryptedData = try EncryptionManager.shared.decryptImage(encryptedData)

        XCTAssertEqual(decryptedData, originalImageData)
    }

    // MARK: - Error Cases

    func testDecryptInvalidData() {
        let invalidData = "This is not encrypted data".data(using: .utf8)!

        XCTAssertThrowsError(try EncryptionManager.shared.decrypt(invalidData)) { error in
            // Should throw an error for invalid encrypted data
            XCTAssertNotNil(error)
        }
    }

    func testDecryptTruncatedData() {
        // Create valid encrypted data then truncate it
        let originalData = "Test data".data(using: .utf8)!
        do {
            let encrypted = try EncryptionManager.shared.encrypt(originalData)
            let truncated = encrypted.prefix(10) // Truncate to invalid length

            XCTAssertThrowsError(try EncryptionManager.shared.decrypt(Data(truncated)))
        } catch {
            XCTFail("Encryption should not fail: \(error)")
        }
    }

    func testDecryptCorruptedData() {
        let originalData = "Test data".data(using: .utf8)!
        do {
            var encrypted = try EncryptionManager.shared.encrypt(originalData)

            // Corrupt the data by flipping some bytes
            if encrypted.count > 20 {
                encrypted[10] ^= 0xFF
                encrypted[15] ^= 0xFF
            }

            XCTAssertThrowsError(try EncryptionManager.shared.decrypt(encrypted))
        } catch {
            XCTFail("Encryption should not fail: \(error)")
        }
    }

    // MARK: - Consistency Tests

    func testMultipleEncryptionsDifferent() throws {
        let data = "Same data encrypted multiple times".data(using: .utf8)!

        let encrypted1 = try EncryptionManager.shared.encrypt(data)
        let encrypted2 = try EncryptionManager.shared.encrypt(data)

        // Due to random nonce, each encryption should be different
        XCTAssertNotEqual(encrypted1, encrypted2)

        // But both should decrypt to the same original
        let decrypted1 = try EncryptionManager.shared.decrypt(encrypted1)
        let decrypted2 = try EncryptionManager.shared.decrypt(encrypted2)

        XCTAssertEqual(decrypted1, data)
        XCTAssertEqual(decrypted2, data)
    }

    func testEncryptionIsDeterministicWithSameNonce() {
        // This test verifies that AES-GCM is working correctly
        // The same key + nonce + plaintext should produce the same ciphertext
        // However, EncryptionManager uses random nonces, so each encryption is different
        // This is the expected and secure behavior

        let data = "Test".data(using: .utf8)!

        do {
            let enc1 = try EncryptionManager.shared.encrypt(data)
            let enc2 = try EncryptionManager.shared.encrypt(data)

            // Different ciphertexts (due to random nonce)
            XCTAssertNotEqual(enc1, enc2)

            // But same decrypted result
            XCTAssertEqual(try EncryptionManager.shared.decrypt(enc1), data)
            XCTAssertEqual(try EncryptionManager.shared.decrypt(enc2), data)
        } catch {
            XCTFail("Encryption failed: \(error)")
        }
    }

    // MARK: - Performance Tests

    func testEncryptionPerformance() throws {
        let data = Data(repeating: 0xAB, count: 1_000_000) // 1MB

        measure {
            do {
                _ = try EncryptionManager.shared.encrypt(data)
            } catch {
                XCTFail("Encryption failed: \(error)")
            }
        }
    }

    func testDecryptionPerformance() throws {
        let data = Data(repeating: 0xAB, count: 1_000_000) // 1MB
        let encrypted = try EncryptionManager.shared.encrypt(data)

        measure {
            do {
                _ = try EncryptionManager.shared.decrypt(encrypted)
            } catch {
                XCTFail("Decryption failed: \(error)")
            }
        }
    }

    // MARK: - Edge Cases

    func testEncryptEmptyData() throws {
        let emptyData = Data()
        let encrypted = try EncryptionManager.shared.encrypt(emptyData)
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        XCTAssertEqual(decrypted, emptyData)
    }

    func testEncryptSingleByte() throws {
        let singleByte = Data([0x42])
        let encrypted = try EncryptionManager.shared.encrypt(singleByte)
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        XCTAssertEqual(decrypted, singleByte)
    }

    func testEncryptLargeData() throws {
        let largeData = Data(repeating: 0xCD, count: 10_000_000) // 10MB
        let encrypted = try EncryptionManager.shared.encrypt(largeData)
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        XCTAssertEqual(decrypted, largeData)
    }

    func testEncryptBinaryData() throws {
        // Test with all possible byte values
        var binaryData = Data()
        for byte in UInt8.min...UInt8.max {
            binaryData.append(byte)
        }

        let encrypted = try EncryptionManager.shared.encrypt(binaryData)
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        XCTAssertEqual(decrypted, binaryData)
    }
}

// MARK: - EncryptionError Tests

final class EncryptionErrorTests: XCTestCase {

    func testEncryptionFailedDescription() {
        let error = EncryptionError.encryptionFailed
        XCTAssertEqual(error.localizedDescription, "Failed to encrypt data")
    }

    func testDecryptionFailedDescription() {
        let error = EncryptionError.decryptionFailed
        XCTAssertEqual(error.localizedDescription, "Failed to decrypt data")
    }

    func testInvalidDataDescription() {
        let error = EncryptionError.invalidData
        XCTAssertEqual(error.localizedDescription, "Invalid data format")
    }

    func testKeyGenerationFailedDescription() {
        let error = EncryptionError.keyGenerationFailed
        XCTAssertEqual(error.localizedDescription, "Failed to generate encryption key")
    }
}
