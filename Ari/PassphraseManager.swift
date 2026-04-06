//
//  PassphraseManager.swift
//  Ari
//
//  Manages encryption passphrases with history tracking and iCloud Keychain sync
//

import Foundation
import CryptoKit
import Security
import CommonCrypto

class PassphraseManager {
    static let shared = PassphraseManager()

    private init() {
        print("[PassphraseManager] Initialized")
    }

    /// Zero-out sensitive Data in memory to prevent key material from lingering after use
    private func zeroData(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress {
                memset(base, 0, buffer.count)
            }
        }
    }

    // MARK: - Passphrase History

    struct PassphraseEntry: Codable {
        let passphraseBase64: String
        let createdDate: Date
        let lastUsedDate: Date
        let isActive: Bool

        var displayDate: String {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: lastUsedDate)
        }
    }

    /// Gets all passphrase history entries from iCloud Keychain
    func getPassphraseHistory() -> [PassphraseEntry] {
        guard let historyData = KeychainManager.shared.getData(forKey: KeychainManager.encryptionPassphraseHistoryKey),
              let history = try? JSONDecoder().decode([PassphraseEntry].self, from: historyData) else {
            return []
        }
        return history.sorted { $0.lastUsedDate > $1.lastUsedDate }
    }

    /// Saves passphrase history to iCloud Keychain
    private func savePassphraseHistory(_ history: [PassphraseEntry]) {
        guard var data = try? JSONEncoder().encode(history) else { return }
        KeychainManager.shared.setData(data, forKey: KeychainManager.encryptionPassphraseHistoryKey)
        zeroData(&data)
    }

    /// Adds a new passphrase to history
    private func addToHistory(_ key: SymmetricKey, isActive: Bool = true) {
        var history = getPassphraseHistory()

        var keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()
        zeroData(&keyData)

        // Check if this passphrase already exists in history
        if let index = history.firstIndex(where: { $0.passphraseBase64 == base64String }) {
            // Update existing entry
            history[index] = PassphraseEntry(
                passphraseBase64: base64String,
                createdDate: history[index].createdDate,
                lastUsedDate: Date(),
                isActive: isActive
            )
        } else {
            // Add new entry
            let entry = PassphraseEntry(
                passphraseBase64: base64String,
                createdDate: Date(),
                lastUsedDate: Date(),
                isActive: isActive
            )
            history.append(entry)
        }

        // Mark all other entries as inactive if this one is active
        if isActive {
            history = history.map { entry in
                PassphraseEntry(
                    passphraseBase64: entry.passphraseBase64,
                    createdDate: entry.createdDate,
                    lastUsedDate: entry.lastUsedDate,
                    isActive: entry.passphraseBase64 == base64String
                )
            }
        }

        savePassphraseHistory(history)
    }

    // MARK: - iCloud Sync Detection

    /// Checks if there are any encrypted private conversation files
    func hasExistingPrivateConversations() -> Bool {
        let cloudURL = iCloudManager.shared.getDocumentsDirectory()
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        // Check if file exists
        if !FileManager.default.fileExists(atPath: privateConversationsURL.path) {
            return false
        }

        // Check if file has content (not just a placeholder)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: privateConversationsURL.path),
           let fileSize = attributes[.size] as? UInt64 {
            return fileSize > 0
        }

        return false
    }

    /// Waits for passphrase to sync before returning (only if iCloud is available)
    func waitForPassphraseSyncIfNeeded() async -> Bool {
        // Check if there are existing private conversations
        guard hasExistingPrivateConversations() else {
            print("[PassphraseManager] No existing private conversations, safe to generate new passphrase")
            return true
        }

        // Check if passphrase is already available in Keychain
        if KeychainManager.shared.getString(forKey: KeychainManager.encryptionPassphraseKey) != nil {
            print("[PassphraseManager] Passphrase already available in Keychain")
            return true
        }

        print("[PassphraseManager] Waiting for iCloud Keychain to sync passphrase...")

        // Wait up to 10 seconds for iCloud Keychain to sync
        let maxWaitTime = 10.0
        let checkInterval = 0.5
        var elapsedTime = 0.0

        while elapsedTime < maxWaitTime {
            try? await Task.sleep(nanoseconds: UInt64(checkInterval * 1_000_000_000))
            elapsedTime += checkInterval

            // Check if passphrase is now available
            if KeychainManager.shared.getString(forKey: KeychainManager.encryptionPassphraseKey) != nil {
                print("[PassphraseManager] Passphrase synced after \(elapsedTime) seconds")
                return true
            }
        }

        print("[PassphraseManager] Timeout waiting for passphrase sync")
        return false
    }

    // MARK: - Passphrase Management

    /// Gets the current active passphrase or creates a new one
    func getOrCreatePassphrase() async -> SymmetricKey {
        // Wait for sync if needed
        let syncComplete = await waitForPassphraseSyncIfNeeded()

        if !syncComplete {
            print("[PassphraseManager] WARNING: Sync incomplete, but proceeding anyway")
        }

        // Try to load from iCloud Keychain
        if let passphraseString = KeychainManager.shared.getString(forKey: KeychainManager.encryptionPassphraseKey),
           var passphraseData = Data(base64Encoded: passphraseString) {
            let key = SymmetricKey(data: passphraseData)
            zeroData(&passphraseData)
            addToHistory(key, isActive: true)
            return key
        }

        // Generate new passphrase
        print("[PassphraseManager] Generating new passphrase")
        let newKey = SymmetricKey(size: .bits256)
        setPassphrase(newKey, isNewCreation: true)

        return newKey
    }

    /// Gets the current active passphrase without creating one
    func getCurrentPassphrase() -> SymmetricKey? {
        // Try to load from iCloud Keychain
        if let passphraseString = KeychainManager.shared.getString(forKey: KeychainManager.encryptionPassphraseKey),
           var passphraseData = Data(base64Encoded: passphraseString) {
            let key = SymmetricKey(data: passphraseData)
            zeroData(&passphraseData)
            return key
        }

        return nil
    }

    /// Sets a new passphrase (used for manual override or creation)
    /// - Parameters:
    ///   - key: The new passphrase key
    ///   - isNewCreation: True if this is the first passphrase being created (not a change)
    func setPassphrase(_ key: SymmetricKey, isNewCreation: Bool = false) {
        // Save current passphrase to history as inactive BEFORE changing (only if not new creation)
        if !isNewCreation, let currentKey = getCurrentPassphrase() {
            addToHistory(currentKey, isActive: false)
            print("[PassphraseManager] Saved current passphrase to history")
        }

        var keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()
        zeroData(&keyData)

        // Save to iCloud Keychain
        KeychainManager.shared.setString(base64String, forKey: KeychainManager.encryptionPassphraseKey)

        // Add new passphrase to history as active
        addToHistory(key, isActive: true)

        // Post appropriate notification (without sensitive key material)
        if isNewCreation {
            // First time passphrase creation
            NotificationCenter.default.post(
                name: Notification.Name("AriPassphraseCreated"),
                object: nil
            )
            print("[PassphraseManager] New passphrase created and saved to iCloud Keychain")
        } else {
            // Passphrase change (existing passphrase being replaced)
            NotificationCenter.default.post(
                name: Notification.Name("AriPassphraseChanged"),
                object: nil
            )
            print("[PassphraseManager] Passphrase changed and saved to iCloud Keychain")
        }
    }

    /// Restores a previous passphrase from history (makes it active again)
    func restorePassphrase(_ entry: PassphraseEntry) {
        guard var keyData = Data(base64Encoded: entry.passphraseBase64) else {
            print("[PassphraseManager] Failed to decode passphrase from history")
            return
        }

        let key = SymmetricKey(data: keyData)
        zeroData(&keyData)

        // Save current passphrase to history as inactive BEFORE changing
        if let currentKey = getCurrentPassphrase() {
            var currentKeyData = currentKey.withUnsafeBytes { Data($0) }
            let currentBase64 = currentKeyData.base64EncodedString()
            zeroData(&currentKeyData)

            // Only save if it's different from the one we're restoring
            if currentBase64 != entry.passphraseBase64 {
                addToHistory(currentKey, isActive: false)
                print("[PassphraseManager] Saved current passphrase to history")
            }
        }

        // Set restored passphrase as active
        let base64String = entry.passphraseBase64
        KeychainManager.shared.setString(base64String, forKey: KeychainManager.encryptionPassphraseKey)

        // Update history to mark this one as active
        addToHistory(key, isActive: true)

        print("[PassphraseManager] Restored passphrase from \(entry.displayDate)")
    }

    /// Keychain key for the PBKDF2 salt used in user-provided passphrase derivation
    private static let userPassphraseSaltKey = "ari-user-passphrase-salt"

    /// Creates a passphrase from a user-provided string using PBKDF2 with a per-device random salt.
    /// The salt is stored in Keychain so the same input always produces the same key on this device.
    func createPassphraseFromString(_ string: String) -> SymmetricKey? {
        guard let data = string.data(using: .utf8) else { return nil }

        // Get or create a per-device salt
        let salt: Data
        if let existing = KeychainManager.shared.getData(forKey: Self.userPassphraseSaltKey) {
            salt = existing
        } else {
            var newSalt = Data(count: 16)
            _ = newSalt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            KeychainManager.shared.setData(newSalt, forKey: Self.userPassphraseSaltKey)
            salt = newSalt
        }

        // PBKDF2 derivation: 600,000 iterations per OWASP 2023 recommendation
        // CryptoKit doesn't expose PBKDF2 directly, so use HKDF on the user input.
        // Since HKDF is not a password-based KDF, we use CommonCrypto's PBKDF2 via Security framework.
        var derivedKey = Data(count: 32)
        let result = derivedKey.withUnsafeMutableBytes { derivedBytes in
            data.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                        data.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        600_000,
                        derivedBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        32
                    )
                }
            }
        }
        guard result == kCCSuccess else { return nil }
        let key = SymmetricKey(data: derivedKey)
        zeroData(&derivedKey)
        return key
    }

    /// Gets the current passphrase as a displayable string
    func getCurrentPassphraseString() -> String? {
        guard let key = getCurrentPassphrase() else { return nil }
        var keyData = key.withUnsafeBytes { Data($0) }
        let result = keyData.base64EncodedString()
        zeroData(&keyData)
        return result
    }

    /// Tries to decrypt data with all passphrases in history (for migration)
    func decryptWithHistory(data: Data) -> (decryptedData: Data, usedKey: SymmetricKey)? {
        let history = getPassphraseHistory()

        // Try current passphrase first
        if let currentKey = getCurrentPassphrase() {
            if let decrypted = try? AES.GCM.SealedBox(combined: data),
               let result = try? AES.GCM.open(decrypted, using: currentKey) {
                return (result, currentKey)
            }
        }

        // Try all historical passphrases
        for entry in history {
            guard var keyData = Data(base64Encoded: entry.passphraseBase64) else { continue }
            let key = SymmetricKey(data: keyData)
            zeroData(&keyData)

            if let decrypted = try? AES.GCM.SealedBox(combined: data),
               let result = try? AES.GCM.open(decrypted, using: key) {
                print("[PassphraseManager] Successfully decrypted with historical passphrase from \(entry.displayDate)")
                return (result, key)
            }
        }

        return nil
    }
}
