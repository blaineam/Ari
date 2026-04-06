//
//  AriEncryptionProvider.swift
//  Ari
//
//  Encryption provider for MediaStream cache that uses the private conversation passphrase.
//  Encrypts cached thumbnails and metadata JSON using AES-GCM.
//

import Foundation
import CryptoKit
import MediaStream

/// Encryption provider for MediaStream cache that uses the private conversation passphrase
public final class AriEncryptionProvider: MediaStreamEncryptionProvider, @unchecked Sendable {

    /// Singleton instance
    public static let shared = AriEncryptionProvider()

    /// Keychain key for the per-device random cache salt
    private static let cacheSaltKeychainKey = "ari-mediastream-cache-salt"

    /// Per-device random salt (generated once, stored in Keychain)
    private lazy var cacheSalt: Data = {
        if let existing = KeychainManager.shared.getData(forKey: Self.cacheSaltKeychainKey) {
            return existing
        }
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        KeychainManager.shared.setData(salt, forKey: Self.cacheSaltKeychainKey)
        return salt
    }()

    private init() {}

    // MARK: - Key Derivation

    /// Get the current encryption key derived from the private conversation passphrase
    private func getEncryptionKey() throws -> SymmetricKey {
        guard let passphrase = PassphraseManager.shared.getCurrentPassphrase() else {
            throw AriEncryptionError.noPassphrase
        }

        // Derive a cache-specific key from the passphrase using HKDF with a per-device random salt.
        // The passphrase is a 256-bit random key (not user-chosen), so a single HKDF expand is sufficient.
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: passphrase,
            salt: cacheSalt,
            info: Data("ari-cache-v2".utf8),
            outputByteCount: 32
        )
    }

    // MARK: - MediaStreamEncryptionProvider

    /// Encrypt data using AES-GCM
    public func encrypt(_ data: Data) throws -> Data {
        let key = try getEncryptionKey()
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce)

        guard let combined = sealedBox.combined else {
            throw AriEncryptionError.encryptionFailed
        }

        return combined
    }

    /// Decrypt data using AES-GCM
    public func decrypt(_ data: Data) throws -> Data {
        let key = try getEncryptionKey()
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(sealedBox, using: key)
    }

    /// Decrypt data using a specific key (for re-encryption during passphrase change)
    public func decrypt(_ data: Data, withKey key: SymmetricKey) throws -> Data {
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(sealedBox, using: key)
    }

    /// Re-encrypt all cache files when the passphrase changes
    public func reencryptCaches(from oldProvider: MediaStreamEncryptionProvider, directories: [URL]) async throws {
        // This is handled by reencryptAllCaches which is called when passphrase changes
    }

    // MARK: - Cache Re-encryption

    /// Re-encrypt all MediaStream cache files and downloaded media from old passphrase to new passphrase
    /// - Parameters:
    ///   - oldPassphrase: The old passphrase (SymmetricKey) to decrypt with
    ///   - newPassphrase: The new passphrase (SymmetricKey) to encrypt with
    public func reencryptAllCaches(oldPassphrase: SymmetricKey, newPassphrase: SymmetricKey) async {
        print("[AriEncryptionProvider] Starting cache re-encryption...")

        // Derive old and new cache keys using HKDF with per-device salt
        let salt = cacheSalt
        let info = Data("ari-cache-v2".utf8)
        let oldKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: oldPassphrase, salt: salt, info: info, outputByteCount: 32)
        let newKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: newPassphrase, salt: salt, info: info, outputByteCount: 32)

        // Get MediaStream cache directories + downloaded media directory
        let cacheDirectories = DiskThumbnailCache.shared.cacheDirectories
        let downloadDir = await MainActor.run { MediaDownloadManager.shared.downloadDirectory }
        let directories = cacheDirectories + [downloadDir]

        var reencryptedCount = 0
        var failedCount = 0

        let fileManager = FileManager.default

        for directory in directories {
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let fileURL = enumerator.nextObject() as? URL {
                // Only process encrypted files
                guard fileURL.pathExtension == "enc" else { continue }

                do {
                    // Read encrypted data
                    let encryptedData = try Data(contentsOf: fileURL)

                    // Decrypt with old key
                    let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                    let decryptedData = try AES.GCM.open(sealedBox, using: oldKey)

                    // Re-encrypt with new key
                    let newNonce = AES.GCM.Nonce()
                    let newSealedBox = try AES.GCM.seal(decryptedData, using: newKey, nonce: newNonce)

                    guard let newEncryptedData = newSealedBox.combined else {
                        throw AriEncryptionError.encryptionFailed
                    }

                    // Write back
                    try newEncryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
                    reencryptedCount += 1

                } catch {
                    print("[AriEncryptionProvider] Failed to re-encrypt \(fileURL.lastPathComponent): \(error)")
                    // Delete files that can't be re-encrypted (stale data)
                    try? fileManager.removeItem(at: fileURL)
                    failedCount += 1
                }
            }
        }

        print("[AriEncryptionProvider] Re-encryption complete: \(reencryptedCount) files re-encrypted, \(failedCount) files removed")
    }
}

// MARK: - Errors

public enum AriEncryptionError: Error, LocalizedError {
    case noPassphrase
    case encryptionFailed
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .noPassphrase:
            return "No encryption passphrase available. Please set up private conversations first."
        case .encryptionFailed:
            return "Failed to encrypt data"
        case .decryptionFailed:
            return "Failed to decrypt data"
        }
    }
}

// MARK: - Configuration Helper

extension AriEncryptionProvider {

    /// Configure MediaStream encryption based on passphrase availability
    /// Only enables encryption when a passphrase is set up (private conversations enabled)
    /// Call this during app initialization and when passphrase state changes
    public static func configureMediaStream() {
        // Only enable encryption if a passphrase exists
        MainActor.assumeIsolated { updateEncryptionState() }

        // Listen for passphrase change notifications
        NotificationCenter.default.addObserver(
            forName: Notification.Name("AriPassphraseChanged"),
            object: nil,
            queue: .main
        ) { _ in
            // Update encryption state when passphrase changes
            MainActor.assumeIsolated { updateEncryptionState() }

            // Clear old encrypted caches and downloads (caches regenerate; downloads re-download on demand)
            Task {
                await clearEncryptedCachesAndDownloads()
            }
        }

        // Listen for passphrase creation (first time setup)
        NotificationCenter.default.addObserver(
            forName: Notification.Name("AriPassphraseCreated"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { updateEncryptionState() }
        }

        // Listen for passphrase removal (if user disables private conversations)
        NotificationCenter.default.addObserver(
            forName: Notification.Name("AriPassphraseRemoved"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { updateEncryptionState() }
            // Clear encrypted caches and downloads since we can no longer decrypt them
            Task {
                await clearEncryptedCachesAndDownloads()
            }
        }
    }

    /// Update MediaStream encryption state based on passphrase availability
    @MainActor
    private static func updateEncryptionState() {
        if PassphraseManager.shared.getCurrentPassphrase() != nil {
            // Passphrase exists — enable encryption for thumbnails, metadata, and downloads.
            // Disable background audio: encrypted files must be decrypted to temp before playback,
            // so background audio and PiP (which need direct file access) are not supported.
            MediaStreamConfiguration.encryptionProvider = AriEncryptionProvider.shared
            MediaStreamConfiguration.encryptDownloads = true
            MediaStreamConfiguration.backgroundAudioEnabled = false
            print("[AriEncryptionProvider] MediaStream encryption enabled (passphrase available)")
        } else {
            // No passphrase — disable encryption, restore background audio
            MediaStreamConfiguration.encryptionProvider = nil
            MediaStreamConfiguration.encryptDownloads = false
            MediaStreamConfiguration.backgroundAudioEnabled = true
            print("[AriEncryptionProvider] MediaStream encryption disabled (no passphrase)")
        }
    }

    /// Clear all encrypted caches and downloaded media.
    /// Thumbnails regenerate automatically; downloads will be re-fetched on demand.
    private static func clearEncryptedCachesAndDownloads() async {
        // Clear thumbnail and metadata caches (inline — same directories as before)
        let directories = DiskThumbnailCache.shared.cacheDirectories
        let fileManager = FileManager.default
        var clearedCount = 0
        for directory in directories {
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            while let fileURL = enumerator.nextObject() as? URL {
                if fileURL.pathExtension == "enc" {
                    try? fileManager.removeItem(at: fileURL)
                    clearedCount += 1
                }
            }
        }

        // Clear encrypted downloads via MediaDownloadManager
        await MainActor.run { MediaDownloadManager.shared.clearEncryptedDownloads() }

        print("[AriEncryptionProvider] Cleared \(clearedCount) encrypted cache files + downloads")
    }
}
