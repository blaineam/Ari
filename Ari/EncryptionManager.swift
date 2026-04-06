//
//  EncryptionManager.swift
//  Ari
//
//  Handles encryption for private conversations using AES-256-GCM
//

import Foundation
import CryptoKit

class EncryptionManager {
    static let shared = EncryptionManager()

    private init() {}

    // MARK: - Key Management

    /// Gets existing encryption key or creates a new one if none exists
    /// Uses PassphraseManager which stores keys in iCloud Keychain
    private func getOrCreateEncryptionKey() async -> SymmetricKey {
        return await PassphraseManager.shared.getOrCreatePassphrase()
    }

    /// Synchronous version for compatibility (uses current passphrase only)
    private func getOrCreateEncryptionKeySync() -> SymmetricKey {
        if let currentKey = PassphraseManager.shared.getCurrentPassphrase() {
            return currentKey
        }

        // Generate new key if none exists (shouldn't happen normally)
        print("[EncryptionManager] WARNING: Generating passphrase synchronously without sync check")
        let newKey = SymmetricKey(size: .bits256)
        PassphraseManager.shared.setPassphrase(newKey)
        return newKey
    }

    // MARK: - Encryption/Decryption

    /// Encrypts data using AES-256-GCM
    func encrypt(_ data: Data) throws -> Data {
        let key = getOrCreateEncryptionKeySync()
        let sealedBox = try AES.GCM.seal(data, using: key)

        guard let combined = sealedBox.combined else {
            throw EncryptionError.encryptionFailed
        }

        return combined
    }

    /// Decrypts data using AES-256-GCM (tries current passphrase and history)
    func decrypt(_ data: Data) throws -> Data {
        // Try decrypting with passphrase history for automatic migration
        if let (decryptedData, _) = PassphraseManager.shared.decryptWithHistory(data: data) {
            return decryptedData
        }

        // Fallback to current key only
        let key = getOrCreateEncryptionKeySync()
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        let decrypted = try AES.GCM.open(sealedBox, using: key)

        return decrypted
    }

    /// Encrypts a string
    func encrypt(_ string: String) throws -> Data {
        guard let data = string.data(using: .utf8) else {
            throw EncryptionError.invalidData
        }
        return try encrypt(data)
    }

    /// Decrypts to a string
    func decryptToString(_ data: Data) throws -> String {
        let decryptedData = try decrypt(data)
        guard let string = String(data: decryptedData, encoding: .utf8) else {
            throw EncryptionError.invalidData
        }
        return string
    }

    // MARK: - File Encryption

    /// Encrypts a file and writes to destination
    func encryptFile(at sourceURL: URL, to destinationURL: URL) throws {
        let data = try Data(contentsOf: sourceURL)
        let encryptedData = try encrypt(data)

        // Ensure directory exists
        let directory = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try encryptedData.write(to: destinationURL, options: [.atomic, .completeFileProtection])
    }

    /// Decrypts a file and returns the data
    func decryptFile(at url: URL) throws -> Data {
        let encryptedData = try Data(contentsOf: url)
        return try decrypt(encryptedData)
    }

    /// Encrypts image data for storage
    func encryptImage(_ data: Data) throws -> Data {
        return try encrypt(data)
    }

    /// Decrypts image data
    func decryptImage(_ data: Data) throws -> Data {
        return try decrypt(data)
    }
}

// MARK: - Errors

enum EncryptionError: Error {
    case encryptionFailed
    case decryptionFailed
    case invalidData
    case keyGenerationFailed

    var localizedDescription: String {
        switch self {
        case .encryptionFailed:
            return "Failed to encrypt data"
        case .decryptionFailed:
            return "Failed to decrypt data"
        case .invalidData:
            return "Invalid data format"
        case .keyGenerationFailed:
            return "Failed to generate encryption key"
        }
    }
}
