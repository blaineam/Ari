//
//  KeychainManager.swift
//  Ari
//
//  Secure storage using iCloud Keychain for sensitive data like API keys and passphrases.
//  Data syncs securely across devices via iCloud Keychain.
//

import CryptoKit
import Foundation
import Security

/// Manages secure storage in iCloud Keychain
/// Used for sensitive data that needs to sync across devices securely
public final class KeychainManager {

    public static let shared = KeychainManager()

    /// Service identifier for keychain items
    private let service: String

    /// True only for test instances built with `init(service:bypassingMemoryStore:)`.
    /// A live instance talks to the real Security framework even under XCTest,
    /// but only ever under its own throwaway `service`, so it can never see or
    /// touch an item Ari itself stored.
    private let bypassesMemoryStore: Bool

    private init() {
        service = "com.blainemiller.Ari"
        bypassesMemoryStore = false
    }

    /// Test seam: a manager over an isolated keychain service. With
    /// `bypassingMemoryStore` it exercises the real SecItem code paths (the
    /// ones the shared instance never reaches under XCTest) against a service
    /// name nothing else uses.
    init(service: String, bypassingMemoryStore: Bool) {
        self.service = service
        self.bypassesMemoryStore = bypassingMemoryStore
    }

    // MARK: - Screenshot mode (never reaches the keychain)
    //
    // A `-AriScreenshotMode` launch must never call SecItem*. The Mac capture
    // rig runs the REAL app on the owner's desktop, and reading an item that a
    // differently-signed Ari wrote raises a SecurityAgent dialog per read —
    // the chat and API-settings scenes turned 43 launches into a dialog storm
    // (2026-09-02). There are ~100 call sites across the app, so gating them
    // one by one is unprovable; the gate lives HERE, in the only type that
    // owns these SecItem calls:
    //
    //   • every public entry point (getString/getData/readData/exists/
    //     setString/setData/delete/migrateFromLegacyStorage) short-circuits to
    //     `screenshotStore` BEFORE it builds a query;
    //   • every Security call site below sits behind `liveOnly()`, which traps
    //     if a future entry point forgets the check — a trap in the capture rig
    //     is a visible bug, a prompt on the owner's desktop is not.
    //
    // The store is in-memory and seeded with the fictional `AriDemoSecrets`
    // so the settings scenes render as configured; it is consistent within a
    // launch (a write is visible to the next read, a delete hides the seed)
    // and nothing ever persists.
    //
    // Proof: `grep -n "SecItem\|SecAccessControl\|liveOnly()" Ari/KeychainManager.swift`
    // — every Security call is preceded by liveOnly() inside the same function.
    // The other direct keychain users (LocalAPITokenStore, GitCredentialStore)
    // carry the same gate; PassphraseManager and GrokAuthService gate above it.
    private final class ScreenshotStore: @unchecked Sendable {
        private let lock = NSLock()
        /// A `nil` value is a tombstone: deleted, and it hides the seed too.
        private var items: [String: Data?] = [:]

        init(seeded: Bool = true) {
            guard seeded else { return }
            for (key, value) in AriDemoSecrets.keychainSeed { items[key] = value }
        }

        func read(_ key: String) -> Data? { lock.withLock { items[key] ?? nil } }
        func write(_ key: String, _ data: Data) { lock.withLock { items[key] = data } }
        func delete(_ key: String) { lock.withLock { _ = items.updateValue(nil, forKey: key) } }
    }

    private static let screenshotStore = ScreenshotStore()

    // MARK: - XCTest (never reaches the keychain either)
    //
    // AriTests used to run against the REAL keychain. On a Mac that is the
    // owner's login session: `PassphraseManagerTests` minted a passphrase over
    // the synced one and every private conversation became undecryptable on
    // every device (2026-08-04). Under XCTest the same in-memory store stands
    // in — unseeded, so tests see an empty keychain — and nothing persists
    // past the test process. Production launches never take this path:
    // `isRunningTests` is only true inside an XCTest host.
    private static let testStore: ScreenshotStore? =
        (AriScreenshotMode.isRunningTests && !AriScreenshotMode.isActive) ? ScreenshotStore(seeded: false) : nil

    /// The in-memory stand-in for this process, if any: the demo store in
    /// screenshot mode, the empty test store under XCTest, nil in production.
    private static var sharedMemoryStore: ScreenshotStore? {
        AriScreenshotMode.isActive ? screenshotStore : testStore
    }

    private var memoryStore: ScreenshotStore? {
        bypassesMemoryStore ? nil : Self.sharedMemoryStore
    }

    /// Guards every Security call site: traps if one is reached in screenshot
    /// mode. The public entry points check the gate first, so this only fires
    /// when a new entry point forgets to.
    @inline(__always)
    private func liveOnly(_ function: StaticString = #function) {
        precondition(memoryStore == nil,
                     "[KeychainManager] \(function) reached the keychain in screenshot mode / under XCTest")
    }

    // MARK: - Public API

    /// Store a string value in iCloud Keychain
    /// (screenshot mode: handled by `setData`, see above)
    /// - Parameters:
    ///   - value: The string to store
    ///   - key: The key to store it under
    /// - Returns: True if successful
    @discardableResult
    public func setString(_ value: String, forKey key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return setData(data, forKey: key)
    }

    /// Retrieve a string value from iCloud Keychain
    /// (screenshot mode: handled by `getData`, see above)
    /// - Parameter key: The key to look up
    /// - Returns: The stored string, or nil if not found
    public func getString(forKey key: String) -> String? {
        guard let data = getData(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Keys that hold highly sensitive material and should use stricter access control
    /// (device-passcode-protected, non-syncable) when stored locally
    /// Keys stored with access control instead of iCloud sync.
    ///
    /// The encryption passphrase and its history are deliberately NOT here.
    /// `kSecAttrAccessControl` cannot be combined with `kSecAttrSynchronizable`,
    /// so listing them here silently made them ThisDeviceOnly — every device
    /// minted its own key, and private conversations and private remote
    /// dispatch could never work across devices, which is the entire reason
    /// they are supposed to live in the iCloud Keychain. They sync, protected
    /// with `kSecAttrAccessibleAfterFirstUnlock`.
    private static let highSensitivityKeys: Set<String> = [
        trialRegistrySecretKey
    ]

    /// Keys whose whole purpose is being available on every device; a
    /// local-only fallback for these is a functional failure, not a downgrade.
    private static let syncCriticalKeys: Set<String> = [
        encryptionPassphraseKey,
        encryptionPassphraseHistoryKey
    ]

    /// Store data in iCloud Keychain
    /// - Parameters:
    ///   - data: The data to store
    ///   - key: The key to store it under
    /// - Returns: True if successful
    @discardableResult
    public func setData(_ data: Data, forKey key: String) -> Bool {
        if let store = memoryStore { store.write(key, data); return true }
        // Round 11: keep the previous value so that a failed add (device locked, interaction not allowed, iCloud conflict) cannot leave the
        // key empty: the delete-then-add used to turn a failed update into the loss of the working credential.
        var previous: Data?
        if case .found(let old) = readData(forKey: key) { previous = old }
        // First try to delete any existing item
        delete(forKey: key)
        liveOnly()

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            // Enable iCloud Keychain sync
            kSecAttrSynchronizable as String: true
        ]

        // For high-sensitivity keys, use access control that requires device passcode.
        // kSecAttrAccessControl cannot be combined with kSecAttrSynchronizable, so these
        // are stored locally only with stricter protection.
        if Self.highSensitivityKeys.contains(key) {
            query.removeValue(forKey: kSecAttrSynchronizable as String)
            query.removeValue(forKey: kSecAttrAccessible as String)
            var error: Unmanaged<CFError>?
            if let accessControl = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                [],  // No biometric required (that would block background decryption)
                &error
            ) {
                query[kSecAttrAccessControl as String] = accessControl
            } else {
                // Fall back to standard protection if access control creation fails
                query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        }

        var status = SecItemAdd(query as CFDictionary, nil)

        // If iCloud sync fails, fall back to a local item so the write still
        // lands — but say so loudly. A passphrase that silently degrades to
        // local-only is indistinguishable from one that syncs, right up until
        // another device cannot read anything this one wrote.
        if status == errSecMissingEntitlement || status == -34018 {
            print("[KeychainManager] iCloud sync not available, using local keychain for \(key)")
            if Self.syncCriticalKeys.contains(key) {
                DispatchDiagnosticLog.log("⚠️ Keychain item '\(key)' could NOT be stored in the iCloud Keychain (status \(status)) and fell back to LOCAL ONLY. Cross-device private conversations and dispatch will not work until this syncs.")
            }
            // (Round 14: never on a highly sensitive item: access control plus an explicit synchronizable attribute is errSecParam.)
            if !Self.highSensitivityKeys.contains(key) { query[kSecAttrSynchronizable as String] = false }
            status = SecItemAdd(query as CFDictionary, nil)
        }

        if status != errSecSuccess {
            print("Warning: [KeychainManager] Failed to store \(key): \(status)")
            if let previous {
                // Put the old value back. Round 14: the restore query is built for THIS key's kind of item. It used to reuse the new add's query and, when
                // that failed, set `kSecAttrSynchronizable = false` on it: an item with an access-control object and an explicit synchronizable attribute is
                // rejected (errSecParam), so the restore failed for exactly the highly sensitive credential it was written to protect.
                var restore = query
                restore[kSecValueData as String] = previous
                var rs = SecItemAdd(restore as CFDictionary, nil)
                if rs != errSecSuccess && rs != errSecDuplicateItem && !Self.highSensitivityKeys.contains(key) {
                    restore[kSecAttrSynchronizable as String] = false
                    rs = SecItemAdd(restore as CFDictionary, nil)
                }
                if rs == errSecDuplicateItem { rs = errSecSuccess }
                if rs != errSecSuccess { print("Warning: [KeychainManager] Could not restore the previous value of \(key): \(rs)") }
            }
            return false
        }

        return true
    }

    /// Retrieve data from iCloud Keychain
    /// - Parameter key: The key to look up
    /// - Returns: The stored data, or nil if not found
    /// Distinguishes "this key genuinely isn't stored" from "the read failed".
    /// A nil from `getData` covers both, and treating a locked or not-yet-synced
    /// keychain as "absent" is how an app destroys user data — see
    /// `PassphraseManager.getOrCreatePassphrase`.
    public enum ReadOutcome {
        case found(Data)
        case notFound
        case failed(OSStatus)
    }

    public func readData(forKey key: String) -> ReadOutcome {
        if let store = memoryStore {
            if let data = store.read(key) { return .found(data) }
            return .notFound
        }
        liveOnly()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess, let data = result as? Data else {
            print("Warning: [KeychainManager] Failed to retrieve \(key): \(status)")
            return .failed(status)
        }
        return .found(data)
    }

    public func getData(forKey key: String) -> Data? {
        if let store = memoryStore { return store.read(key) }
        liveOnly()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            // Search both synced and non-synced items
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }

        if status != errSecSuccess {
            print("Warning: [KeychainManager] Failed to retrieve \(key): \(status)")
            return nil
        }

        return result as? Data
    }

    /// Every stored value for a key — synced and device-only alike.
    ///
    /// A key can exist twice: once as a device-only item and once as an
    /// iCloud Keychain item. `getData` returns whichever `kSecMatchLimitOne`
    /// happens to pick, and `setData` deletes both before writing. Moving the
    /// passphrase to the iCloud Keychain read one, wrote it back, and so
    /// deleted the other — which is how every private conversation written
    /// before 2026-08-21 lost its key. Anything that merges keys reads them all.
    public func readAllData(forKey key: String) -> [Data] {
        if let store = memoryStore { return store.read(key).map { [$0] } ?? [] }
        liveOnly()
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnPersistentRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(listQuery as CFDictionary, &result) == errSecSuccess,
              let refs = result as? [Data] else { return [] }

        return refs.compactMap { ref in
            let itemQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecValuePersistentRef as String: ref,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var item: AnyObject?
            guard SecItemCopyMatching(itemQuery as CFDictionary, &item) == errSecSuccess else { return nil }
            return item as? Data
        }
    }

    /// Every value stored under the given services, whatever its account name,
    /// synced or device-only — and on the Mac, from the login keychain as well
    /// as the data-protection keychain.
    ///
    /// For key recovery only: older versions kept the encryption key under
    /// other names (`com.ari.encryption`) and, on a Mac without iCloud
    /// Keychain access, in the login keychain.
    public func everyStoredValue(services: [String]) -> [Data] {
        if memoryStore != nil { return [] }
        liveOnly()
        var keychains: [[String: Any]] = [[:]]
        #if os(macOS)
        keychains = [[kSecUseDataProtectionKeychain as String: true],
                     [kSecUseDataProtectionKeychain as String: false]]
        #endif
        var values: [Data] = []
        for service in services {
            for extra in keychains {
                var listQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecReturnPersistentRef as String: true,
                    kSecMatchLimit as String: kSecMatchLimitAll,
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                listQuery.merge(extra) { $1 }
                var result: AnyObject?
                guard SecItemCopyMatching(listQuery as CFDictionary, &result) == errSecSuccess,
                      let refs = result as? [Data] else { continue }
                for ref in refs {
                    var itemQuery: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecValuePersistentRef as String: ref,
                        kSecReturnData as String: true,
                        kSecMatchLimit as String: kSecMatchLimitOne
                    ]
                    itemQuery.merge(extra) { $1 }
                    var item: AnyObject?
                    if SecItemCopyMatching(itemQuery as CFDictionary, &item) == errSecSuccess,
                       let data = item as? Data {
                        values.append(data)
                    }
                }
            }
        }
        return values
    }

    /// Delete an item from iCloud Keychain
    /// - Parameter key: The key to delete
    /// - Returns: True if successful or item didn't exist
    @discardableResult
    public func delete(forKey key: String) -> Bool {
        if let store = memoryStore { store.delete(key); return true }
        liveOnly()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            // Delete both synced and non-synced items
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        let status = SecItemDelete(query as CFDictionary)

        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Check if a key exists in the Keychain
    /// - Parameter key: The key to check
    /// - Returns: True if the key exists
    public func exists(forKey key: String) -> Bool {
        if let store = memoryStore { return store.read(key) != nil }
        liveOnly()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: false,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }
}

// MARK: - Keychain Keys

extension KeychainManager {
    // API Keys
    public static let openAIAPIKey = "ari-openai-api-key"
    public static let grokAPIKey = "ari-grok-api-key"
    /// SuperGrok / SpaceXAI OAuth session (access token used as Bearer on api.x.ai)
    public static let grokOAuthAccessToken = "ari-grok-oauth-access-token"
    public static let grokOAuthRefreshToken = "ari-grok-oauth-refresh-token"
    public static let grokOAuthExpiresAt = "ari-grok-oauth-expires-at"
    public static let grokOAuthEmail = "ari-grok-oauth-email"
    public static let grokOAuthClientID = "ari-grok-oauth-client-id"
    public static let grokOAuthIssuer = "ari-grok-oauth-issuer"
    public static let anthropicAPIKey = "ari-anthropic-api-key"
    public static let geminiAPIKey = "ari-gemini-api-key"
    public static let drawThingsSharedSecret = "ari-drawthings-secret"
    /// Optional bearer token for the user's own OpenAI-compatible endpoint.
    /// LM Studio needs none; vLLM, LiteLLM and hosted gateways usually do.
    public static let openAICompatibleAPIKey = "ari-openai-compatible-api-key"

    // AWS Bedrock
    public static let bedrockAccessKeyID = "ari-bedrock-access-key-id"
    public static let bedrockSecretAccessKey = "ari-bedrock-secret-access-key"
    public static let bedrockSessionToken = "ari-bedrock-session-token"
    public static let bedrockAPIKey = "ari-bedrock-api-key"

    // Hugging Face — user access token used for downloading gated models
    public static let huggingFaceTokenKey = "ari-huggingface-token"

    // Encryption
    public static let encryptionPassphraseKey = "ari-encryption-passphrase"
    public static let encryptionPassphraseHistoryKey = "ari-encryption-passphrase-history"

    // Licensing
    public static let trialRegistrySecretKey = "ari-trial-registry-secret"

    // MCP auth tokens (prefix — actual key is prefix + server UUID)
    public static let mcpAuthTokenPrefix = "ari-mcp-auth-"
    // MCP custom headers (JSON object; prefix + server UUID)
    public static let mcpHeadersPrefix = "ari-mcp-headers-"

    // Migration flag
    public static let migrationCompletedKey = "ari-keychain-migration-v1"
}

// MARK: - Migration

extension KeychainManager {

    /// Migrate secrets from UserDefaults/iCloud KVP to iCloud Keychain
    /// Call this once during app startup
    public func migrateFromLegacyStorage() {
        // Screenshot mode: nothing to migrate and nowhere to put it — this also
        // keeps the real iCloud KV store untouched. Same under XCTest.
        if memoryStore != nil { return }
        // Check if migration already completed
        if exists(forKey: KeychainManager.migrationCompletedKey) {
            print("[KeychainManager] Migration already completed")
            return
        }

        print("[KeychainManager] Starting migration from legacy storage...")

        let kvStore = NSUbiquitousKeyValueStore.default
        var migrated = false

        // Migrate OpenAI API Key
        if let key = kvStore.string(forKey: "OpenAI_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.openAIAPIKey) {
                print("[KeychainManager] Migrated OpenAI API key")
                migrated = true
            }
        } else if let key = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.openAIAPIKey) {
                print("[KeychainManager] Migrated OpenAI API key from UserDefaults")
                migrated = true
            }
        }

        // Migrate Grok API Key
        if let key = kvStore.string(forKey: "Grok_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.grokAPIKey) {
                print("[KeychainManager] Migrated Grok API key")
                migrated = true
            }
        } else if let key = UserDefaults.standard.string(forKey: "Grok_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.grokAPIKey) {
                print("[KeychainManager] Migrated Grok API key from UserDefaults")
                migrated = true
            }
        }

        // Migrate Anthropic API Key
        if let key = kvStore.string(forKey: "Anthropic_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.anthropicAPIKey) {
                print("[KeychainManager] Migrated Anthropic API key")
                migrated = true
            }
        } else if let key = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !key.isEmpty {
            if setString(key, forKey: KeychainManager.anthropicAPIKey) {
                print("[KeychainManager] Migrated Anthropic API key from UserDefaults")
                migrated = true
            }
        }

        // Migrate Draw Things Shared Secret
        if let secret = UserDefaults.standard.string(forKey: "DrawThings_SharedSecret"), !secret.isEmpty {
            if setString(secret, forKey: KeychainManager.drawThingsSharedSecret) {
                print("[KeychainManager] Migrated Draw Things secret")
                migrated = true
            }
        }

        // Migrate Encryption Passphrase
        if let passphrase = kvStore.string(forKey: "encryptionPassphrase"), !passphrase.isEmpty {
            if setString(passphrase, forKey: KeychainManager.encryptionPassphraseKey) {
                print("[KeychainManager] Migrated encryption passphrase")
                migrated = true
            }
        } else if let passphrase = UserDefaults.standard.string(forKey: "encryptionPassphrase_local"), !passphrase.isEmpty {
            if setString(passphrase, forKey: KeychainManager.encryptionPassphraseKey) {
                print("[KeychainManager] Migrated encryption passphrase from UserDefaults")
                migrated = true
            }
        }

        // Migrate Passphrase History
        if let historyData = kvStore.data(forKey: "passphraseHistory") {
            if setData(historyData, forKey: KeychainManager.encryptionPassphraseHistoryKey) {
                print("[KeychainManager] Migrated passphrase history")
                migrated = true
            }
        } else if let historyData = UserDefaults.standard.data(forKey: "passphraseHistory_local") {
            if setData(historyData, forKey: KeychainManager.encryptionPassphraseHistoryKey) {
                print("[KeychainManager] Migrated passphrase history from UserDefaults")
                migrated = true
            }
        }

        if migrated {
            // Migration writes the passphrase behind PassphraseManager's back,
            // so drop anything it may already be holding.
            PassphraseManager.shared.clearCaches()

            // Only mark migration as completed if we actually migrated something
            if setString("1", forKey: KeychainManager.migrationCompletedKey) {
                // Clear legacy storage after successful migration
                clearLegacyStorage()
                print("[KeychainManager] Migration completed successfully")
            } else {
                print("[KeychainManager] Warning: Migration succeeded but couldn't save completion flag")
            }
        } else {
            print("[KeychainManager] No data to migrate")
        }
    }

    /// Clear sensitive data from legacy storage locations
    private func clearLegacyStorage() {
        let kvStore = NSUbiquitousKeyValueStore.default

        // Clear from iCloud KVP
        kvStore.removeObject(forKey: "OpenAI_API_Key")
        kvStore.removeObject(forKey: "Grok_API_Key")
        kvStore.removeObject(forKey: "Anthropic_API_Key")
        kvStore.removeObject(forKey: "encryptionPassphrase")
        kvStore.removeObject(forKey: "passphraseHistory")
        kvStore.synchronize()

        // Clear from UserDefaults
        UserDefaults.standard.removeObject(forKey: "OpenAI_API_Key")
        UserDefaults.standard.removeObject(forKey: "Grok_API_Key")
        UserDefaults.standard.removeObject(forKey: "Anthropic_API_Key")
        UserDefaults.standard.removeObject(forKey: "DrawThings_SharedSecret")
        UserDefaults.standard.removeObject(forKey: "encryptionPassphrase_local")
        UserDefaults.standard.removeObject(forKey: "passphraseHistory_local")

        print("[KeychainManager] Cleared legacy storage")
    }
}

// MARK: - Screenshot-mode demo secrets

/// Fictional secrets for `-AriScreenshotMode` launches (see the screenshot
/// section of `KeychainManager`). Deliberately masked: the settings scenes show
/// them in SecureFields (bullets either way), and even the "show key" toggle
/// only reveals an obviously fake placeholder. Fixed values, so every capture
/// of a scene looks the same.
enum AriDemoSecrets {
    static let apiKey = "sk-demo-••••••••••••••••••••"
    static let awsAccessKeyID = "AKIA••••••••DEMO"
    static let awsSecretAccessKey = "demo-••••••••••••••••••••••••"
    static let localAPIToken = "ari-demo-••••••••••••••••"

    /// The private-conversation key: 32 fixed bytes, so PassphraseManager,
    /// EncryptionManager and the MediaStream cache all derive the same key
    /// without a stored item.
    static let passphraseData = Data(SHA256.hash(data: Data("Ari screenshot-mode demo passphrase".utf8)))
    static var passphraseBase64: String { passphraseData.base64EncodedString() }
    /// A fixed salt for the user-passphrase derivation path.
    static let salt = Data(repeating: 0x5A, count: 16)
    /// One active history entry, stamped with a fixed date.
    static let passphraseHistoryEntry = PassphraseManager.PassphraseEntry(
        passphraseBase64: passphraseBase64,
        createdDate: Date(timeIntervalSince1970: 1_756_000_000),
        lastUsedDate: Date(timeIntervalSince1970: 1_756_000_000),
        isActive: true)

    /// What the in-memory screenshot keychain starts with. Keys that are not
    /// listed read as absent (OAuth session, MCP tokens, trial secret, salts):
    /// the app then takes its "not configured" path, which is deterministic
    /// and never involves the network.
    static var keychainSeed: [String: Data] {
        var seed: [String: Data] = [:]
        for key in [KeychainManager.openAIAPIKey, KeychainManager.grokAPIKey,
                    KeychainManager.anthropicAPIKey, KeychainManager.geminiAPIKey,
                    KeychainManager.openAICompatibleAPIKey, KeychainManager.bedrockAPIKey,
                    KeychainManager.drawThingsSharedSecret, KeychainManager.huggingFaceTokenKey] {
            seed[key] = Data(apiKey.utf8)
        }
        seed[KeychainManager.bedrockAccessKeyID] = Data(awsAccessKeyID.utf8)
        seed[KeychainManager.bedrockSecretAccessKey] = Data(awsSecretAccessKey.utf8)
        seed[KeychainManager.encryptionPassphraseKey] = Data(passphraseBase64.utf8)
        seed[KeychainManager.encryptionPassphraseHistoryKey] = try? JSONEncoder().encode([passphraseHistoryEntry])
        seed[KeychainManager.migrationCompletedKey] = Data("1".utf8)
        return seed
    }
}
