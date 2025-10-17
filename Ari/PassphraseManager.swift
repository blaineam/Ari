//
//  PassphraseManager.swift
//  Ari
//
//  Manages encryption passphrases with history tracking and iCloud sync detection
//

import Foundation
import CryptoKit
import Security

class PassphraseManager {
    static let shared = PassphraseManager()

    private let iCloudKeyValueStore = NSUbiquitousKeyValueStore.default
    private let iCloudPassphraseKey = "encryptionPassphrase"
    private let iCloudPassphraseHistoryKey = "passphraseHistory"
    private let iCloudFirstSyncCompleteKey = "firstSyncComplete"

    // Local UserDefaults keys for fallback when iCloud is unavailable
    private let localPassphraseKey = "encryptionPassphrase_local"
    private let localPassphraseHistoryKey = "passphraseHistory_local"

    // Track if we're waiting for iCloud sync
    private var isSyncingFromiCloud = false

    private init() {
        // Listen for iCloud Key-Value Store changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(iCloudStoreDidChange),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: iCloudKeyValueStore
        )

        // Listen for iCloud availability changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(iCloudAvailabilityChanged),
            name: iCloudManager.iCloudAvailabilityChangedNotification,
            object: nil
        )

        // Force initial sync if iCloud is available
        if iCloudManager.shared.isICloudAvailable {
            iCloudKeyValueStore.synchronize()
        }

        print("🔑 PassphraseManager initialized. iCloud available: \(iCloudManager.shared.isICloudAvailable)")
    }

    @objc private func iCloudStoreDidChange(notification: Notification) {
        iCloudKeyValueStore.synchronize()
        print("🔄 PassphraseManager: iCloud Key-Value Store updated")

        // Sync from iCloud to local
        syncFromICloudToLocal()
    }

    @objc private func iCloudAvailabilityChanged(notification: Notification) {
        print("🔄 PassphraseManager: iCloud availability changed to \(iCloudManager.shared.isICloudAvailable)")

        if iCloudManager.shared.isICloudAvailable {
            // iCloud became available - migrate local data to iCloud
            migrateLocalToICloud()
        }
    }

    // MARK: - Storage Helpers

    /// Gets a string value, checking iCloud first, then falling back to local
    private func getString(forKey key: String) -> String? {
        if iCloudManager.shared.isICloudAvailable {
            if let value = iCloudKeyValueStore.string(forKey: key) {
                return value
            }
        }

        // Fallback to local storage
        let localKey = key == iCloudPassphraseKey ? localPassphraseKey : localPassphraseHistoryKey
        return UserDefaults.standard.string(forKey: localKey)
    }

    /// Gets data value, checking iCloud first, then falling back to local
    private func getData(forKey key: String) -> Data? {
        if iCloudManager.shared.isICloudAvailable {
            if let value = iCloudKeyValueStore.data(forKey: key) {
                return value
            }
        }

        // Fallback to local storage
        let localKey = key == iCloudPassphraseKey ? localPassphraseKey : localPassphraseHistoryKey
        return UserDefaults.standard.data(forKey: localKey)
    }

    /// Sets a string value, storing in both iCloud (if available) and local
    private func setString(_ value: String, forKey key: String) {
        // Store in local UserDefaults first (always)
        let localKey = key == iCloudPassphraseKey ? localPassphraseKey : localPassphraseHistoryKey
        UserDefaults.standard.set(value, forKey: localKey)

        // Also store in iCloud if available
        if iCloudManager.shared.isICloudAvailable {
            iCloudKeyValueStore.set(value, forKey: key)
            iCloudKeyValueStore.synchronize()
        }
    }

    /// Sets data value, storing in both iCloud (if available) and local
    private func setData(_ value: Data, forKey key: String) {
        // Store in local UserDefaults first (always)
        let localKey = key == iCloudPassphraseKey ? localPassphraseKey : localPassphraseHistoryKey
        UserDefaults.standard.set(value, forKey: localKey)

        // Also store in iCloud if available
        if iCloudManager.shared.isICloudAvailable {
            iCloudKeyValueStore.set(value, forKey: key)
            iCloudKeyValueStore.synchronize()
        }
    }

    /// Syncs data from iCloud to local storage
    private func syncFromICloudToLocal() {
        guard iCloudManager.shared.isICloudAvailable else { return }

        // Sync passphrase
        if let iCloudPassphrase = iCloudKeyValueStore.string(forKey: iCloudPassphraseKey) {
            UserDefaults.standard.set(iCloudPassphrase, forKey: localPassphraseKey)
        }

        // Sync passphrase history
        if let iCloudHistory = iCloudKeyValueStore.data(forKey: iCloudPassphraseHistoryKey) {
            UserDefaults.standard.set(iCloudHistory, forKey: localPassphraseHistoryKey)
        }

        print("✅ Synced passphrase data from iCloud to local")
    }

    /// Migrates data from local storage to iCloud
    private func migrateLocalToICloud() {
        guard iCloudManager.shared.isICloudAvailable else { return }

        var migrated = false

        // Migrate passphrase if it exists locally but not in iCloud
        if let localPassphrase = UserDefaults.standard.string(forKey: localPassphraseKey),
           iCloudKeyValueStore.string(forKey: iCloudPassphraseKey) == nil {
            iCloudKeyValueStore.set(localPassphrase, forKey: iCloudPassphraseKey)
            migrated = true
            print("🔄 Migrated passphrase to iCloud")
        }

        // Migrate history if it exists locally but not in iCloud
        if let localHistory = UserDefaults.standard.data(forKey: localPassphraseHistoryKey),
           iCloudKeyValueStore.data(forKey: iCloudPassphraseHistoryKey) == nil {
            iCloudKeyValueStore.set(localHistory, forKey: iCloudPassphraseHistoryKey)
            migrated = true
            print("🔄 Migrated passphrase history to iCloud")
        }

        if migrated {
            iCloudKeyValueStore.synchronize()
            print("✅ Completed passphrase migration to iCloud")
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

    /// Gets all passphrase history entries
    func getPassphraseHistory() -> [PassphraseEntry] {
        guard let historyData = getData(forKey: iCloudPassphraseHistoryKey),
              let history = try? JSONDecoder().decode([PassphraseEntry].self, from: historyData) else {
            return []
        }
        return history.sorted { $0.lastUsedDate > $1.lastUsedDate }
    }

    /// Saves passphrase history (to both iCloud and local)
    private func savePassphraseHistory(_ history: [PassphraseEntry]) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        setData(data, forKey: iCloudPassphraseHistoryKey)
    }

    /// Adds a new passphrase to history
    private func addToHistory(_ key: SymmetricKey, isActive: Bool = true) {
        var history = getPassphraseHistory()

        let keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()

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
            print("🔍 No private conversations file found")
            return false
        }

        // Check if file has content (not just a placeholder)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: privateConversationsURL.path),
           let fileSize = attributes[.size] as? UInt64 {
            print("🔍 Private conversations file size: \(fileSize) bytes")
            return fileSize > 0
        }

        return false
    }

    /// Waits for passphrase to sync before returning (only if iCloud is available)
    func waitForPassphraseSyncIfNeeded() async -> Bool {
        // If iCloud is not available, we can proceed immediately with local storage
        guard iCloudManager.shared.isICloudAvailable else {
            print("✅ iCloud not available, using local storage")
            return true
        }

        // Check if there are existing private conversations
        guard hasExistingPrivateConversations() else {
            print("✅ No existing private conversations, safe to generate new passphrase")
            return true
        }

        // Check if passphrase is already available (iCloud or local)
        if getString(forKey: iCloudPassphraseKey) != nil {
            print("✅ Passphrase already available")
            return true
        }

        print("⏳ Waiting for iCloud to sync passphrase...")

        // Wait up to 10 seconds for iCloud to sync
        let maxWaitTime = 10.0
        let checkInterval = 0.5
        var elapsedTime = 0.0

        while elapsedTime < maxWaitTime {
            try? await Task.sleep(nanoseconds: UInt64(checkInterval * 1_000_000_000))
            elapsedTime += checkInterval

            // Force sync
            if iCloudManager.shared.isICloudAvailable {
                iCloudKeyValueStore.synchronize()
            }

            // Check if passphrase is now available
            if getString(forKey: iCloudPassphraseKey) != nil {
                print("✅ Passphrase synced after \(elapsedTime) seconds")
                return true
            }
        }

        print("⚠️ Timeout waiting for passphrase sync")
        return false
    }

    // MARK: - Passphrase Management

    /// Gets the current active passphrase or creates a new one
    func getOrCreatePassphrase() async -> SymmetricKey {
        // Wait for sync if needed (only relevant when iCloud is available)
        let syncComplete = await waitForPassphraseSyncIfNeeded()

        if !syncComplete {
            print("⚠️ WARNING: Sync incomplete, but proceeding anyway")
        }

        // Try to load from storage (iCloud or local)
        if let passphraseString = getString(forKey: iCloudPassphraseKey),
           let passphraseData = Data(base64Encoded: passphraseString) {
            let key = SymmetricKey(data: passphraseData)
            addToHistory(key, isActive: true)
            return key
        }

        // Generate new passphrase
        print("🔑 Generating new passphrase")
        let newKey = SymmetricKey(size: .bits256)
        setPassphrase(newKey)

        return newKey
    }

    /// Gets the current active passphrase without creating one
    func getCurrentPassphrase() -> SymmetricKey? {
        // Try to load from storage (iCloud or local)
        if let passphraseString = getString(forKey: iCloudPassphraseKey),
           let passphraseData = Data(base64Encoded: passphraseString) {
            return SymmetricKey(data: passphraseData)
        }

        return nil
    }

    /// Sets a new passphrase (used for manual override)
    func setPassphrase(_ key: SymmetricKey) {
        // Save current passphrase to history as inactive BEFORE changing
        if let currentKey = getCurrentPassphrase() {
            addToHistory(currentKey, isActive: false)
            print("📝 Saved current passphrase to history")
        }

        let keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()

        // Save to storage (both iCloud if available and local)
        setString(base64String, forKey: iCloudPassphraseKey)

        // Add new passphrase to history as active
        addToHistory(key, isActive: true)

        print("✅ Passphrase set and saved")
    }

    /// Restores a previous passphrase from history (makes it active again)
    func restorePassphrase(_ entry: PassphraseEntry) {
        guard let keyData = Data(base64Encoded: entry.passphraseBase64) else {
            print("❌ Failed to decode passphrase from history")
            return
        }

        let key = SymmetricKey(data: keyData)

        // Save current passphrase to history as inactive BEFORE changing
        if let currentKey = getCurrentPassphrase() {
            let currentKeyData = currentKey.withUnsafeBytes { Data($0) }
            let currentBase64 = currentKeyData.base64EncodedString()

            // Only save if it's different from the one we're restoring
            if currentBase64 != entry.passphraseBase64 {
                addToHistory(currentKey, isActive: false)
                print("📝 Saved current passphrase to history")
            }
        }

        // Set restored passphrase as active
        let base64String = entry.passphraseBase64
        setString(base64String, forKey: iCloudPassphraseKey)

        // Update history to mark this one as active
        addToHistory(key, isActive: true)

        print("✅ Restored passphrase from \(entry.displayDate)")
    }

    /// Creates a passphrase from a user-provided string
    func createPassphraseFromString(_ string: String) -> SymmetricKey? {
        guard let data = string.data(using: .utf8) else { return nil }

        // Use SHA-256 to create a 256-bit key from the string
        let hashed = SHA256.hash(data: data)
        return SymmetricKey(data: Data(hashed))
    }

    /// Gets the current passphrase as a displayable string
    func getCurrentPassphraseString() -> String? {
        guard let key = getCurrentPassphrase() else { return nil }
        let keyData = key.withUnsafeBytes { Data($0) }
        return keyData.base64EncodedString()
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
            guard let keyData = Data(base64Encoded: entry.passphraseBase64) else { continue }
            let key = SymmetricKey(data: keyData)

            if let decrypted = try? AES.GCM.SealedBox(combined: data),
               let result = try? AES.GCM.open(decrypted, using: key) {
                print("✅ Successfully decrypted with historical passphrase from \(entry.displayDate)")
                return (result, key)
            }
        }

        return nil
    }
}
