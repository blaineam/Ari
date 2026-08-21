//
//  KeychainManager.swift
//  Ari
//
//  Secure storage using iCloud Keychain for sensitive data like API keys and passphrases.
//  Data syncs securely across devices via iCloud Keychain.
//

import Foundation
import Security

/// Manages secure storage in iCloud Keychain
/// Used for sensitive data that needs to sync across devices securely
public final class KeychainManager {

    public static let shared = KeychainManager()

    /// Service identifier for keychain items
    private let service = "com.blainemiller.Ari"

    private init() {}

    // MARK: - Public API

    /// Store a string value in iCloud Keychain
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
        // First try to delete any existing item
        delete(forKey: key)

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
            query[kSecAttrSynchronizable as String] = false
            status = SecItemAdd(query as CFDictionary, nil)
        }

        if status != errSecSuccess {
            print("Warning: [KeychainManager] Failed to store \(key): \(status)")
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

    /// Delete an item from iCloud Keychain
    /// - Parameter key: The key to delete
    /// - Returns: True if successful or item didn't exist
    @discardableResult
    public func delete(forKey key: String) -> Bool {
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

    // Migration flag
    public static let migrationCompletedKey = "ari-keychain-migration-v1"
}

// MARK: - Migration

extension KeychainManager {

    /// Migrate secrets from UserDefaults/iCloud KVP to iCloud Keychain
    /// Call this once during app startup
    public func migrateFromLegacyStorage() {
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
