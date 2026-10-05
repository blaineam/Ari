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

/// The keychain operations PassphraseManager needs. `KeychainManager` is the
/// production store; tests inject a fake so they can model a locked or
/// not-yet-synced keychain (`.failed`), which is exactly the case that used
/// to mint a replacement passphrase and orphan every private conversation.
protocol PassphraseSecretStore: AnyObject {
    func readData(forKey key: String) -> KeychainManager.ReadOutcome
    func getData(forKey key: String) -> Data?
    func getString(forKey key: String) -> String?
    func readAllData(forKey key: String) -> [Data]
    @discardableResult func setData(_ data: Data, forKey key: String) -> Bool
    @discardableResult func setString(_ value: String, forKey key: String) -> Bool
}

extension KeychainManager: PassphraseSecretStore {}

class PassphraseManager {
    static let shared = PassphraseManager()

    /// Where the passphrase and its history are stored. Always the keychain in
    /// the app; injectable for tests.
    private let store: PassphraseSecretStore
    /// The directory holding the conversation store, consulted to decide
    /// whether minting a new key is safe.
    private let documentsDirectory: () -> URL
    /// How long `waitForPassphraseSyncIfNeeded` waits for iCloud Keychain.
    private let syncWaitTimeout: TimeInterval

    private convenience init() {
        self.init(store: KeychainManager.shared,
                  documentsDirectory: { iCloudManager.shared.getDocumentsDirectory() })
    }

    /// Test seam: a PassphraseManager over any store and conversations folder.
    init(store: PassphraseSecretStore,
         documentsDirectory: @escaping () -> URL,
         syncWaitTimeout: TimeInterval = 10.0) {
        self.store = store
        self.documentsDirectory = documentsDirectory
        self.syncWaitTimeout = syncWaitTimeout
        print("[PassphraseManager] Initialized")
    }

    // MARK: - Screenshot mode
    //
    // `-AriScreenshotMode` launches never touch the keychain (KeychainManager
    // is gated the same way) and never look at the real iCloud container. The
    // private-conversation key is the fixed, fictional `AriDemoSecrets` key so
    // every layer that derives from it — EncryptionManager, the MediaStream
    // cache, the passphrase UI — agrees without a stored item, and nothing
    // here posts the passphrase notifications that clear real caches.
    private static let demoKey = SymmetricKey(data: AriDemoSecrets.passphraseData)
    private static let demoHistory = [AriDemoSecrets.passphraseHistoryEntry]

    /// In-memory copies of the keychain-backed material. Guarded because
    /// decryption happens from both the main actor and background tasks.
    private let cacheLock = NSLock()
    private var cachedPassphrase: SymmetricKey?
    private var cachedHistory: [PassphraseEntry]?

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

    /// Gets all passphrase history entries from iCloud Keychain.
    /// Cached for the same reason as the active passphrase — `decryptWithHistory`
    /// walks this list on every failed decrypt.
    func getPassphraseHistory() -> [PassphraseEntry] {
        if AriScreenshotMode.isActive { return Self.demoHistory }
        if let cached = cacheLock.withLock({ cachedHistory }) {
            return cached
        }
        guard let historyData = store.getData(forKey: KeychainManager.encryptionPassphraseHistoryKey),
              let history = try? JSONDecoder().decode([PassphraseEntry].self, from: historyData) else {
            return []
        }
        let sorted = history.sorted { $0.lastUsedDate > $1.lastUsedDate }
        cacheLock.withLock { cachedHistory = sorted }
        return sorted
    }

    /// Saves passphrase history to iCloud Keychain
    private func savePassphraseHistory(_ history: [PassphraseEntry]) {
        if AriScreenshotMode.isActive { return }
        guard var data = try? JSONEncoder().encode(history) else { return }
        store.setData(data, forKey: KeychainManager.encryptionPassphraseHistoryKey)
        zeroData(&data)
        cacheLock.withLock { cachedHistory = nil }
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
        if AriScreenshotMode.isActive { return false }
        let cloudURL = documentsDirectory()

        // The per-file store, which is where private conversations have lived
        // since the monolith was retired. Checking only the monolith answered
        // "none" on every current install, and "none" is what licenses
        // minting a new key.
        let perFile = cloudURL.appendingPathComponent("conversations", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: perFile.path),
           names.contains(where: { $0.hasSuffix(".encrypted") || $0.hasSuffix(".encrypted.icloud") }) {
            return true
        }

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
        if AriScreenshotMode.isActive { return true }
        // Check if there are existing private conversations
        guard hasExistingPrivateConversations() else {
            print("[PassphraseManager] No existing private conversations, safe to generate new passphrase")
            return true
        }

        // Check if passphrase is already available in Keychain
        if store.getString(forKey: KeychainManager.encryptionPassphraseKey) != nil {
            print("[PassphraseManager] Passphrase already available in Keychain")
            return true
        }

        print("[PassphraseManager] Waiting for iCloud Keychain to sync passphrase...")

        // Wait up to 10 seconds for iCloud Keychain to sync
        let maxWaitTime = syncWaitTimeout
        let checkInterval = 0.5
        var elapsedTime = 0.0

        while elapsedTime < maxWaitTime {
            try? await Task.sleep(nanoseconds: UInt64(checkInterval * 1_000_000_000))
            elapsedTime += checkInterval

            // Check if passphrase is now available
            if store.getString(forKey: KeychainManager.encryptionPassphraseKey) != nil {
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
        if AriScreenshotMode.isActive { return getCurrentPassphrase() ?? Self.demoKey }
        // Wait for sync if needed
        let syncComplete = await waitForPassphraseSyncIfNeeded()

        if !syncComplete {
            print("[PassphraseManager] WARNING: Sync incomplete, but proceeding anyway")
        }

        // Try to load from iCloud Keychain.
        switch store.readData(forKey: KeychainManager.encryptionPassphraseKey) {
        case .found(let stored):
            if let string = String(data: stored, encoding: .utf8),
               var passphraseData = Data(base64Encoded: string) {
                let key = SymmetricKey(data: passphraseData)
                zeroData(&passphraseData)
                cacheLock.withLock { cachedPassphrase = key }
                addToHistory(key, isActive: true)
                return key
            }
            // Stored but unreadable — minting a replacement would orphan every
            // encrypted conversation, so hand back a session-only key instead.
            print("[PassphraseManager] ⚠️ Stored passphrase is malformed; NOT replacing it")
            return SymmetricKey(size: .bits256)

        case .failed(let status):
            // Locked keychain, iCloud Keychain not synced yet, entitlement
            // hiccup after a reinstall — all report as a failed read, none of
            // them mean "no passphrase exists". Creating a new one here is what
            // makes every existing conversation undecryptable.
            print("[PassphraseManager] ⚠️ Passphrase read failed (OSStatus \(status)); NOT creating a replacement")
            return SymmetricKey(size: .bits256)

        case .notFound:
            // Genuinely absent — safe to create one.
            print("[PassphraseManager] Generating new passphrase (none stored)")
            let newKey = SymmetricKey(size: .bits256)
            setPassphrase(newKey, isNewCreation: true)
            return newKey
        }
    }

    /// Gets the current active passphrase without creating one.
    ///
    /// The result is cached in memory. Every `SecItemCopyMatching` is a
    /// synchronous XPC round-trip to securityd, and callers decrypt in loops —
    /// one call per queued prompt, per message — so an uncached read beachballs
    /// the app for as long as the loop runs. The key is already resident while
    /// decrypting, so holding it costs nothing extra; `clearCaches()` drops it
    /// whenever the passphrase changes.
    func getCurrentPassphrase() -> SymmetricKey? {
        if let cached = cacheLock.withLock({ cachedPassphrase }) {
            return cached
        }
        if AriScreenshotMode.isActive { return Self.demoKey }

        // Try to load from iCloud Keychain
        if let passphraseString = store.getString(forKey: KeychainManager.encryptionPassphraseKey),
           var passphraseData = Data(base64Encoded: passphraseString) {
            let key = SymmetricKey(data: passphraseData)
            zeroData(&passphraseData)
            cacheLock.withLock { cachedPassphrase = key }
            return key
        }

        return nil
    }

    /// Move the passphrase and its history onto the iCloud Keychain, without
    /// making anything already encrypted unreadable.
    ///
    /// These two items used to be written ThisDeviceOnly (access control and
    /// `kSecAttrSynchronizable` are mutually exclusive), so every device minted
    /// and kept its own key. Simply enabling sync would let one device's key
    /// win and leave the other device unable to read its own private
    /// conversations. So before adopting anything, this device's current key is
    /// folded into the history, and the history itself is MERGED with whatever
    /// is already in the keychain rather than overwriting it — every key any
    /// device has used survives, and `decryptWithHistory` can open anything
    /// written by any of them.
    ///
    /// Safe to run on every launch: it is a no-op once the merged history and
    /// the current key are already stored as synchronizable items.
    func migrateToSyncedKeychain() {
        if AriScreenshotMode.isActive { return }
        clearCaches()

        // Whatever is readable right now — local item, synced item, or both.
        // ALL of them: reading one and writing it back deletes the rest.
        let decoder = JSONDecoder()
        var existingHistory = store
            .readAllData(forKey: KeychainManager.encryptionPassphraseHistoryKey)
            .flatMap { (try? decoder.decode([PassphraseEntry].self, from: $0)) ?? [] }
        if existingHistory.isEmpty {
            existingHistory = getPassphraseHistory()
        }
        let currentKey = getCurrentPassphrase()

        // Every stored copy of the passphrase itself, too. Any that is not
        // the one being kept as active goes into the history, inactive.
        for stored in store.readAllData(forKey: KeychainManager.encryptionPassphraseKey) {
            guard let base64 = String(data: stored, encoding: .utf8),
                  Data(base64Encoded: base64) != nil else { continue }
            existingHistory.append(PassphraseEntry(
                passphraseBase64: base64,
                createdDate: Date.distantPast,
                lastUsedDate: Date.distantPast,
                isActive: false
            ))
        }

        var merged: [String: PassphraseEntry] = [:]
        for entry in existingHistory {
            if let seen = merged[entry.passphraseBase64] {
                // Keep the newest usage stamp, and never downgrade active.
                merged[entry.passphraseBase64] = PassphraseEntry(
                    passphraseBase64: entry.passphraseBase64,
                    createdDate: min(seen.createdDate, entry.createdDate),
                    lastUsedDate: max(seen.lastUsedDate, entry.lastUsedDate),
                    isActive: seen.isActive || entry.isActive
                )
            } else {
                merged[entry.passphraseBase64] = entry
            }
        }

        // This device's active key must be in the history no matter what, or
        // enabling sync could orphan the conversations it already encrypted.
        if let currentKey {
            var keyData = currentKey.withUnsafeBytes { Data($0) }
            let base64 = keyData.base64EncodedString()
            zeroData(&keyData)
            if merged[base64] == nil {
                merged[base64] = PassphraseEntry(
                    passphraseBase64: base64,
                    createdDate: Date(),
                    lastUsedDate: Date(),
                    isActive: true
                )
            }
        }

        guard !merged.isEmpty else { return }
        let mergedHistory = merged.values.sorted { $0.lastUsedDate > $1.lastUsedDate }

        // Rewriting re-adds the items, and with the passphrase keys no longer
        // treated as access-controlled they land as synchronizable.
        savePassphraseHistory(mergedHistory)
        if let currentKey {
            var keyData = currentKey.withUnsafeBytes { Data($0) }
            store.setString(keyData.base64EncodedString(),
                                             forKey: KeychainManager.encryptionPassphraseKey)
            zeroData(&keyData)
        }
        clearCaches()

        DispatchDiagnosticLog.log("passphrase migrated to iCloud Keychain — active fingerprint \(passphraseFingerprint()), \(mergedHistory.count) key(s) in merged history")
    }

    /// Keeps keys found by `ConversationStoreRepair.recoverKeys`, as inactive
    /// history entries merged with every stored copy of the history.
    func adoptRecoveredKeys(_ keys: [SymmetricKey]) {
        guard !keys.isEmpty, !AriScreenshotMode.isActive else { return }
        var history = store
            .readAllData(forKey: KeychainManager.encryptionPassphraseHistoryKey)
            .compactMap { try? JSONDecoder().decode([PassphraseEntry].self, from: $0) }
            .flatMap { $0 }
        if history.isEmpty { history = getPassphraseHistory() }
        var known = Set(history.map(\.passphraseBase64))
        for key in keys {
            var keyData = key.withUnsafeBytes { Data($0) }
            let base64 = keyData.base64EncodedString()
            zeroData(&keyData)
            guard known.insert(base64).inserted else { continue }
            history.append(PassphraseEntry(
                passphraseBase64: base64,
                createdDate: .distantPast,
                lastUsedDate: .distantPast,
                isActive: false
            ))
        }
        var unique: [String: PassphraseEntry] = [:]
        for entry in history where unique[entry.passphraseBase64] == nil || entry.isActive {
            unique[entry.passphraseBase64] = entry
        }
        savePassphraseHistory(unique.values.sorted { $0.lastUsedDate > $1.lastUsedDate })
        clearCaches()
    }

    /// A short, non-reversible fingerprint of the ACTIVE passphrase, for
    /// comparing two devices without ever moving or displaying the key.
    ///
    /// Private-conversation dispatch fails with "passphrase differs from
    /// sender" whenever two devices disagree, and there was previously no way
    /// to tell a genuine mismatch from a stale cache or an unsynced keychain
    /// item — the key is synchronizable and cannot be inspected from outside
    /// the app. Matching fingerprints mean the keys match.
    func passphraseFingerprint() -> String {
        guard let key = getCurrentPassphrase() else { return "none" }
        let digest = key.withUnsafeBytes { SHA256.hash(data: Data($0)) }
        return digest.compactMap { String(format: "%02x", $0) }.joined().prefix(8).description
    }

    /// Drops the in-memory copies so the next read goes back to the keychain.
    /// Call this any time the stored passphrase or its history changes.
    func clearCaches() {
        cacheLock.withLock {
            cachedPassphrase = nil
            cachedHistory = nil
        }
    }

    /// Sets a new passphrase (used for manual override or creation)
    /// - Parameters:
    ///   - key: The new passphrase key
    ///   - isNewCreation: True if this is the first passphrase being created (not a change)
    func setPassphrase(_ key: SymmetricKey, isNewCreation: Bool = false) {
        // Screenshot mode: in-memory only — no keychain write, and no
        // AriPassphraseChanged/Created notification (it would clear real caches).
        if AriScreenshotMode.isActive {
            cacheLock.withLock { cachedPassphrase = key }
            return
        }
        // Save current passphrase to history as inactive BEFORE changing (only if not new creation)
        if !isNewCreation, let currentKey = getCurrentPassphrase() {
            addToHistory(currentKey, isActive: false)
            print("[PassphraseManager] Saved current passphrase to history")
        }

        var keyData = key.withUnsafeBytes { Data($0) }
        let base64String = keyData.base64EncodedString()
        zeroData(&keyData)

        // Save to iCloud Keychain
        store.setString(base64String, forKey: KeychainManager.encryptionPassphraseKey)
        cacheLock.withLock { cachedPassphrase = key }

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

        if AriScreenshotMode.isActive {
            cacheLock.withLock { cachedPassphrase = key }
            return
        }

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
        store.setString(base64String, forKey: KeychainManager.encryptionPassphraseKey)
        cacheLock.withLock { cachedPassphrase = key }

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

        // Get or create a per-device salt (fixed in screenshot mode: no keychain)
        let salt: Data
        if AriScreenshotMode.isActive {
            salt = AriDemoSecrets.salt
        } else if let existing = store.getData(forKey: Self.userPassphraseSaltKey) {
            salt = existing
        } else {
            var newSalt = Data(count: 16)
            _ = newSalt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            store.setData(newSalt, forKey: Self.userPassphraseSaltKey)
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
