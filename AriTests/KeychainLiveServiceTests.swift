//
//  KeychainLiveServiceTests.swift
//  AriTests
//
//  The shared KeychainManager never reaches Security under XCTest (it swaps in
//  an in-memory store), which left every SecItem query in the file untested.
//  These tests build a manager over a throwaway keychain SERVICE with the
//  memory store bypassed, so the real query code runs — but only ever against
//  items under a service name nothing else uses, and only in the simulator,
//  whose keychain is the simulator's own (never the owner's login keychain or
//  iCloud Keychain). Every test deletes what it wrote.
//

import XCTest
import Security
@testable import Ari

#if targetEnvironment(simulator)

final class KeychainLiveServiceTests: XCTestCase {

    private var service: String!
    private var keychain: KeychainManager!
    private var written: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        service = "com.blainemiller.Ari.tests.\(UUID().uuidString)"
        // Ari keeps its secrets as iCloud-synchronizable items, which the
        // keychain refuses (errSecMissingEntitlement) to a host that was not
        // code-signed with an application identifier — the Soren unit suite
        // builds unsigned. That is a property of the host, not of the code
        // under test, so say so rather than report 8 phantom failures.
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service!,
            kSecAttrAccount as String: "entitlement-probe",
            kSecValueData as String: Data([1]),
            kSecAttrSynchronizable as String: true,
        ]
        let status = SecItemAdd(probe as CFDictionary, nil)
        SecItemDelete(probe as CFDictionary)
        try XCTSkipIf(status == errSecMissingEntitlement,
                      "this test host is unsigned, so the keychain refuses synchronizable items (\(status))")
        keychain = KeychainManager(service: service, bypassingMemoryStore: true)
        written = []
    }

    override func tearDown() {
        for key in written { keychain?.delete(forKey: key) }
        super.tearDown()
    }

    private func key(_ name: String = "k") -> String {
        let value = "\(name)-\(UUID().uuidString)"
        written.append(value)
        return value
    }

    func testRoundTripThroughRealSecItem() {
        let k = key()
        XCTAssertFalse(keychain.exists(forKey: k))
        XCTAssertNil(keychain.getData(forKey: k))
        XCTAssertNil(keychain.getString(forKey: k))

        XCTAssertTrue(keychain.setString("hunter2", forKey: k))
        XCTAssertTrue(keychain.exists(forKey: k))
        XCTAssertEqual(keychain.getString(forKey: k), "hunter2")
        XCTAssertEqual(keychain.getData(forKey: k), Data("hunter2".utf8))
    }

    func testReadDataSeparatesFoundFromNotFound() {
        let k = key()
        guard case .notFound = keychain.readData(forKey: k) else {
            return XCTFail("an absent key must read as .notFound, never .failed")
        }
        keychain.setData(Data([9, 8, 7]), forKey: k)
        guard case .found(let data) = keychain.readData(forKey: k) else {
            return XCTFail("a stored key must read back as .found")
        }
        XCTAssertEqual(data, Data([9, 8, 7]))
    }

    func testSetOverwritesInsteadOfDuplicating() {
        let k = key()
        keychain.setString("one", forKey: k)
        keychain.setString("two", forKey: k)
        XCTAssertEqual(keychain.getString(forKey: k), "two")
        XCTAssertEqual(keychain.readAllData(forKey: k), [Data("two".utf8)],
                       "setData deletes the old item first, so exactly one copy may remain")
    }

    func testDeleteRemovesAndIsIdempotent() {
        let k = key()
        keychain.setString("x", forKey: k)
        XCTAssertTrue(keychain.delete(forKey: k))
        XCTAssertFalse(keychain.exists(forKey: k))
        XCTAssertTrue(keychain.delete(forKey: k), "deleting an absent item counts as success")
        XCTAssertEqual(keychain.readAllData(forKey: k), [])
    }

    func testServicesAreIsolated() {
        let k = key()
        let other = KeychainManager(service: service + ".other", bypassingMemoryStore: true)
        keychain.setString("mine", forKey: k)
        XCTAssertNil(other.getData(forKey: k), "a different service must not see this service's items")
        XCTAssertFalse(other.exists(forKey: k))
    }

    func testEveryStoredValueEnumeratesAServiceWhateverTheAccountName() {
        let a = key("a"), b = key("b")
        keychain.setString("alpha", forKey: a)
        keychain.setString("beta", forKey: b)
        let values = keychain.everyStoredValue(services: [service]).map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(Set(values), ["alpha", "beta"])
        XCTAssertEqual(keychain.everyStoredValue(services: [service + ".none"]), [])
    }

    func testHighSensitivityKeyStillStoresAndReads() {
        // The trial-registry secret takes the access-control branch (no iCloud
        // sync); it must remain readable on this device.
        let k = KeychainManager.trialRegistrySecretKey
        written.append(k)
        XCTAssertTrue(keychain.setString("trial-secret", forKey: k))
        XCTAssertEqual(keychain.getString(forKey: k), "trial-secret")
    }

    func testSyncCriticalKeyStores() {
        let k = KeychainManager.encryptionPassphraseKey
        written.append(k)
        XCTAssertTrue(keychain.setString("pass", forKey: k))
        XCTAssertEqual(keychain.getString(forKey: k), "pass")
    }

    // MARK: Migration from legacy storage

    private let legacyDefaults = [
        "OpenAI_API_Key", "Grok_API_Key", "Anthropic_API_Key", "DrawThings_SharedSecret",
        "encryptionPassphrase_local", "passphraseHistory_local",
    ]

    func testMigrationMovesLegacySecretsIntoTheKeychainAndScrubsThem() {
        let defaults = UserDefaults.standard
        let saved = legacyDefaults.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (k, v) in saved { if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) } }
        }
        defaults.set("sk-openai", forKey: "OpenAI_API_Key")
        defaults.set("xai-grok", forKey: "Grok_API_Key")
        defaults.set("sk-ant", forKey: "Anthropic_API_Key")
        defaults.set("dt-secret", forKey: "DrawThings_SharedSecret")
        defaults.set("legacy-passphrase", forKey: "encryptionPassphrase_local")
        defaults.set(Data([1, 2, 3]), forKey: "passphraseHistory_local")
        for k in [KeychainManager.openAIAPIKey, KeychainManager.grokAPIKey, KeychainManager.anthropicAPIKey,
                  KeychainManager.drawThingsSharedSecret, KeychainManager.encryptionPassphraseKey,
                  KeychainManager.encryptionPassphraseHistoryKey, KeychainManager.migrationCompletedKey] {
            written.append(k)
        }

        XCTAssertFalse(keychain.exists(forKey: KeychainManager.migrationCompletedKey))
        keychain.migrateFromLegacyStorage()

        XCTAssertEqual(keychain.getString(forKey: KeychainManager.openAIAPIKey), "sk-openai")
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.grokAPIKey), "xai-grok")
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.anthropicAPIKey), "sk-ant")
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.drawThingsSharedSecret), "dt-secret")
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.encryptionPassphraseKey), "legacy-passphrase")
        XCTAssertEqual(keychain.getData(forKey: KeychainManager.encryptionPassphraseHistoryKey), Data([1, 2, 3]))
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.migrationCompletedKey), "1")

        for k in legacyDefaults {
            XCTAssertNil(defaults.object(forKey: k), "legacy copy of \(k) must be scrubbed after a successful migration")
        }

        // Second run is a no-op even if new legacy values appear.
        defaults.set("late", forKey: "OpenAI_API_Key")
        keychain.migrateFromLegacyStorage()
        XCTAssertEqual(keychain.getString(forKey: KeychainManager.openAIAPIKey), "sk-openai")
        XCTAssertEqual(defaults.string(forKey: "OpenAI_API_Key"), "late")
    }

    func testMigrationWithNothingToMigrateLeavesNoCompletionFlag() {
        let defaults = UserDefaults.standard
        let saved = legacyDefaults.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (k, v) in saved { if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) } }
        }
        for k in legacyDefaults { defaults.removeObject(forKey: k) }
        written.append(KeychainManager.migrationCompletedKey)

        keychain.migrateFromLegacyStorage()
        XCTAssertFalse(keychain.exists(forKey: KeychainManager.migrationCompletedKey),
                       "the flag is only written when something was actually migrated")
    }
}

#endif

/// The XCTest stand-in path and the screenshot demo seed need no simulator.
final class KeychainMemoryStoreTests: XCTestCase {

    func testEveryStoredValueIsEmptyUnderXCTest() {
        XCTAssertEqual(KeychainManager.shared.everyStoredValue(services: ["com.blainemiller.Ari"]), [])
    }

    func testMigrationIsANoOpUnderXCTest() {
        let key = KeychainManager.openAIAPIKey
        UserDefaults.standard.set("legacy-value", forKey: "OpenAI_API_Key")
        defer { UserDefaults.standard.removeObject(forKey: "OpenAI_API_Key") }
        KeychainManager.shared.delete(forKey: key)

        KeychainManager.shared.migrateFromLegacyStorage()

        XCTAssertNil(KeychainManager.shared.getString(forKey: key))
        XCTAssertEqual(UserDefaults.standard.string(forKey: "OpenAI_API_Key"), "legacy-value",
                       "the test host must never scrub or move real legacy secrets")
    }

    func testDemoSeedCoversProviderKeysAndAValidPassphrase() throws {
        let seed = AriDemoSecrets.keychainSeed
        for key in [KeychainManager.openAIAPIKey, KeychainManager.grokAPIKey, KeychainManager.anthropicAPIKey,
                    KeychainManager.geminiAPIKey, KeychainManager.bedrockAPIKey, KeychainManager.huggingFaceTokenKey] {
            XCTAssertEqual(seed[key], Data(AriDemoSecrets.apiKey.utf8), key)
        }
        XCTAssertEqual(seed[KeychainManager.bedrockAccessKeyID], Data(AriDemoSecrets.awsAccessKeyID.utf8))
        XCTAssertEqual(seed[KeychainManager.migrationCompletedKey], Data("1".utf8))
        XCTAssertNil(seed[KeychainManager.grokOAuthAccessToken], "OAuth session must read as absent in demos")

        XCTAssertEqual(AriDemoSecrets.passphraseData.count, 32)
        XCTAssertEqual(Data(base64Encoded: AriDemoSecrets.passphraseBase64), AriDemoSecrets.passphraseData)
        XCTAssertEqual(seed[KeychainManager.encryptionPassphraseKey], Data(AriDemoSecrets.passphraseBase64.utf8))

        let history = try JSONDecoder().decode([PassphraseManager.PassphraseEntry].self,
                                               from: try XCTUnwrap(seed[KeychainManager.encryptionPassphraseHistoryKey]))
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(history[0].isActive)
        XCTAssertEqual(history[0].passphraseBase64, AriDemoSecrets.passphraseBase64)
        XCTAssertEqual(AriDemoSecrets.salt.count, 16)
    }

    func testKeyNamesAreStable() {
        // These strings are the on-disk identity of stored secrets; renaming one
        // silently orphans every user's stored value.
        XCTAssertEqual(KeychainManager.encryptionPassphraseKey, "ari-encryption-passphrase")
        XCTAssertEqual(KeychainManager.encryptionPassphraseHistoryKey, "ari-encryption-passphrase-history")
        XCTAssertEqual(KeychainManager.mcpAuthTokenPrefix, "ari-mcp-auth-")
        XCTAssertEqual(KeychainManager.migrationCompletedKey, "ari-keychain-migration-v1")
        XCTAssertEqual(KeychainManager.openAIAPIKey, "ari-openai-api-key")
    }
}
