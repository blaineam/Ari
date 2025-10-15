//
//  EncryptionManager.swift
//  Ari
//
//  Handles encryption for private conversations using AES-256-GCM
//

import Foundation
import CryptoKit
import Security

class EncryptionManager {
    static let shared = EncryptionManager()

    private let keychainService = "com.ari.encryption"
    private let keychainAccount = "privateConversationsKey"
    private let iCloudKeyValueStore = NSUbiquitousKeyValueStore.default
    private let iCloudPassphraseKey = "encryptionPassphrase"

    private init() {
        // Ensure encryption key is generated on first launch
        _ = getOrCreateEncryptionKey()

        // Listen for iCloud Key-Value Store changes to sync encryption key across devices
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(iCloudStoreDidChange),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: iCloudKeyValueStore
        )

        // Ensure iCloud KV Store is synchronized
        iCloudKeyValueStore.synchronize()
    }

    @objc private func iCloudStoreDidChange(notification: Notification) {
        // Force re-sync when iCloud updates
        iCloudKeyValueStore.synchronize()
        print("🔄 iCloud Key-Value Store updated - encryption key synced")
    }

    // MARK: - Key Management

    /// Gets existing encryption key or creates a new one if none exists
    /// Uses iCloud Key-Value Store for sync across devices
    private func getOrCreateEncryptionKey() -> SymmetricKey {
        // Try to load from iCloud KV Store first
        if let passphraseString = iCloudKeyValueStore.string(forKey: iCloudPassphraseKey),
           let passphraseData = Data(base64Encoded: passphraseString) {
            return SymmetricKey(data: passphraseData)
        }

        // If not in iCloud, try local keychain (for backward compatibility or sync delays)
        if let existingKey = loadKeyFromKeychain() {
            // Also save to iCloud for future use
            saveKeyToiCloud(existingKey)
            return existingKey
        }

        // Generate new key if none exists
        let newKey = generateSecureKey()
        saveKeyToKeychain(newKey)
        saveKeyToiCloud(newKey)

        return newKey
    }

    /// Generates a cryptographically secure 256-bit encryption key
    private func generateSecureKey() -> SymmetricKey {
        return SymmetricKey(size: .bits256)
    }

    /// Saves encryption key to iCloud Key-Value Store for cross-device sync
    private func saveKeyToiCloud(_ key: SymmetricKey) {
        let keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()
        iCloudKeyValueStore.set(base64String, forKey: iCloudPassphraseKey)
        iCloudKeyValueStore.synchronize()
    }

    /// Saves encryption key to local keychain as backup
    private func saveKeyToKeychain(_ key: SymmetricKey) {
        let keyData = key.withUnsafeBytes { Data($0) }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        // Delete any existing key first
        SecItemDelete(query as CFDictionary)

        // Add new key
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            print("Error saving encryption key to keychain: \(status)")
        }
    }

    /// Loads encryption key from keychain
    private func loadKeyFromKeychain() -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let keyData = result as? Data else {
            return nil
        }

        return SymmetricKey(data: keyData)
    }

    // MARK: - Encryption/Decryption

    /// Encrypts data using AES-256-GCM
    func encrypt(_ data: Data) throws -> Data {
        let key = getOrCreateEncryptionKey()
        let sealedBox = try AES.GCM.seal(data, using: key)

        guard let combined = sealedBox.combined else {
            throw EncryptionError.encryptionFailed
        }

        return combined
    }

    /// Decrypts data using AES-256-GCM
    func decrypt(_ data: Data) throws -> Data {
        let key = getOrCreateEncryptionKey()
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

        try encryptedData.write(to: destinationURL)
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
