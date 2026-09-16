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
    private func getOrCreateEncryptionKeySync() throws -> SymmetricKey {
        if let currentKey = PassphraseManager.shared.getCurrentPassphrase() {
            return currentKey
        }

        // Only a keychain that says "not stored", on a device with no private
        // conversations, may get a new key. A failed read — locked, syncing —
        // is not "none"; and with encrypted conversations on disk a new key is
        // a guarantee they never open again. Refusing costs one save; minting
        // costs every private conversation, and `setPassphrase` deletes the
        // stored key as it writes the new one.
        switch KeychainManager.shared.readData(forKey: KeychainManager.encryptionPassphraseKey) {
        case .found, .failed:
            DispatchDiagnosticLog.log("⚠️ Encryption key not readable right now; refusing to create a replacement")
            throw EncryptionError.keyUnavailable
        case .notFound:
            if PassphraseManager.shared.hasExistingPrivateConversations() {
                DispatchDiagnosticLog.log("⚠️ No encryption key stored, but private conversations exist; waiting for the iCloud Keychain rather than creating one")
                throw EncryptionError.keyUnavailable
            }
        }

        // Generate new key if none exists.
        //
        // This is the quiet way two devices end up permanently unable to read
        // each other: a keychain read that comes back nil — locked device,
        // iCloud Keychain not settled — used to mint a fresh random key and
        // carry on, after which nothing this device writes can be opened
        // anywhere else, and nothing from elsewhere can be opened here. Still
        // generate, since callers need a key, but make it impossible to miss.
        print("[EncryptionManager] WARNING: Generating passphrase synchronously without sync check")
        DispatchDiagnosticLog.log("⚠️ MINTED A NEW ENCRYPTION KEY — the keychain read returned nil. This device can no longer decrypt anything written with the previous key, and other devices cannot read what it writes from now on.")
        let newKey = SymmetricKey(size: .bits256)
        PassphraseManager.shared.setPassphrase(newKey)
        return newKey
    }

    // MARK: - Encryption/Decryption

    /// Encrypts data using AES-256-GCM
    func encrypt(_ data: Data) throws -> Data {
        let key = try getOrCreateEncryptionKeySync()
        let sealedBox = try AES.GCM.seal(data, using: key)

        guard let combined = sealedBox.combined else {
            throw EncryptionError.encryptionFailed
        }

        return combined
    }

    /// Decrypts data using AES-256-GCM (tries current passphrase and history)
    func decrypt(_ data: Data) throws -> Data {
        try decryptReportingLegacy(data).data
    }

    /// Decrypts, and reports whether a *historical* passphrase was needed.
    ///
    /// Callers that own the file the ciphertext came from should re-encrypt and
    /// rewrite it when `usedLegacyKey` is true. Without that, every launch pays
    /// the full cost again: `decryptWithHistory` tries the current key, fails,
    /// then runs AES-GCM over the entire payload once per historical key until
    /// one opens it. Across a few hundred restored conversations — some of them
    /// approaching a megabyte — that is enough sustained work to trip the iOS
    /// launch watchdog, which is exactly how 5.9.0 (602) died on device while
    /// surviving on macOS (no watchdog) and in a fresh simulator (no such data).
    func decryptReportingLegacy(_ data: Data) throws -> (data: Data, usedLegacyKey: Bool) {
        // Current key first — the overwhelmingly common case, and the one we
        // want to stay on the fast path.
        let currentKey = try getOrCreateEncryptionKeySync()
        if let sealedBox = try? AES.GCM.SealedBox(combined: data),
           let decrypted = try? AES.GCM.open(sealedBox, using: currentKey) {
            return (decrypted, false)
        }

        // Try decrypting with passphrase history for automatic migration
        if let (decryptedData, usedKey) = PassphraseManager.shared.decryptWithHistory(data: data) {
            return (decryptedData, usedKey != currentKey)
        }

        // Neither the current key nor any historical one opened it. Re-run the
        // current-key path without `try?` so the caller gets the real CryptoKit
        // error rather than a generic failure.
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        let decrypted = try AES.GCM.open(sealedBox, using: currentKey)
        return (decrypted, false)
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
    /// The key exists (or may) but cannot be read now. Never answered by
    /// making a new one.
    case keyUnavailable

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
        case .keyUnavailable:
            return "The encryption key isn't available yet"
        }
    }
}
