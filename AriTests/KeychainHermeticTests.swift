//
//  KeychainHermeticTests.swift
//  AriTests
//
//  AriTests must never touch the real keychain: on a Mac that is the owner's
//  login session, and Ari's items are iCloud-synchronizable, so a test write
//  propagates to every device. These tests pin the XCTest stand-in in place
//  and cover KeychainManager's found / not-found / delete contract.
//

import XCTest
import Security
@testable import Ari

final class KeychainHermeticTests: XCTestCase {

    private var key: String!

    override func setUp() {
        super.setUp()
        key = "ari-hermetic-test-\(UUID().uuidString)"
    }

    override func tearDown() {
        KeychainManager.shared.delete(forKey: key)
        super.tearDown()
    }

    /// The decisive check: a value written through KeychainManager under XCTest
    /// must NOT be visible to a direct SecItem query against the real keychain.
    func testWritesUnderXCTestNeverReachTheRealKeychain() {
        XCTAssertTrue(AriScreenshotMode.isRunningTests)
        XCTAssertTrue(KeychainManager.shared.setString("secret", forKey: key))
        XCTAssertEqual(KeychainManager.shared.getString(forKey: key), "secret")

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.blainemiller.Ari",
            kSecAttrAccount as String: key!,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        XCTAssertNotEqual(status, errSecSuccess, "test write leaked into the real keychain")
    }

    func testReadDataDistinguishesFoundFromNotFound() {
        if case .found = KeychainManager.shared.readData(forKey: key) {
            XCTFail("fresh key must read as notFound")
        }
        guard case .notFound = KeychainManager.shared.readData(forKey: key) else {
            return XCTFail("absent must be .notFound, not .failed — only .notFound licenses minting a key")
        }
        KeychainManager.shared.setData(Data([1, 2, 3]), forKey: key)
        guard case .found(let data) = KeychainManager.shared.readData(forKey: key) else {
            return XCTFail("written value must read back as .found")
        }
        XCTAssertEqual(data, Data([1, 2, 3]))
    }

    func testSetOverwritesAndDeleteRemoves() {
        KeychainManager.shared.setString("one", forKey: key)
        KeychainManager.shared.setString("two", forKey: key)
        XCTAssertEqual(KeychainManager.shared.getString(forKey: key), "two")
        XCTAssertEqual(KeychainManager.shared.readAllData(forKey: key), [Data("two".utf8)])
        XCTAssertTrue(KeychainManager.shared.exists(forKey: key))

        XCTAssertTrue(KeychainManager.shared.delete(forKey: key))
        XCTAssertFalse(KeychainManager.shared.exists(forKey: key))
        XCTAssertNil(KeychainManager.shared.getData(forKey: key))
        XCTAssertEqual(KeychainManager.shared.readAllData(forKey: key), [])
    }

    func testTestStoreIsNotSeededWithScreenshotDemoSecrets() {
        // The screenshot store is seeded with fictional provider keys; tests
        // must see an empty keychain or "no key configured" paths go untested.
        // (Another test may legitimately have written one of these keys, so
        // the check is "never holds the demo VALUE", not "is absent".)
        XCTAssertFalse(AriDemoSecrets.keychainSeed.isEmpty)
        for (demoKey, demoValue) in AriDemoSecrets.keychainSeed {
            XCTAssertNotEqual(KeychainManager.shared.getData(forKey: demoKey), demoValue,
                              "\(demoKey) holds the screenshot demo secret — the test store was seeded")
        }
        XCTAssertNotEqual(KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey),
                          AriDemoSecrets.apiKey)
    }

    func testRecoveryScanNeverEnumeratesTheRealKeychain() {
        XCTAssertEqual(KeychainManager.shared.everyStoredValue(services: ["com.blainemiller.Ari", "com.ari.encryption"]), [])
    }

    @MainActor
    func testGitCredentialStoreUsesTheTestStandIn() throws {
        let host = "hermetic-\(UUID().uuidString).example"
        let store = GitCredentialStore.shared
        try store.setToken("ghp_test", host: host)
        XCTAssertEqual(store.token(host: host), "ghp_test")
        XCTAssertTrue(store.storedHosts().contains(host))

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.blainemiller.Ari.git-pat",
            kSecAttrAccount as String: host,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        XCTAssertNotEqual(SecItemCopyMatching(query as CFDictionary, nil), errSecSuccess)

        try store.setToken("", host: host)   // empty token = delete
        XCTAssertNil(store.token(host: host))
        XCTAssertFalse(store.storedHosts().contains(host))
    }

    func testLocalAPITokenStoreUsesTheTestStandIn() {
        let saved = LocalAPITokenStore.read()
        defer { if let saved { LocalAPITokenStore.write(saved) } else { LocalAPITokenStore.delete() } }

        XCTAssertTrue(LocalAPITokenStore.write("ari-test-token"))
        XCTAssertEqual(LocalAPITokenStore.read(), "ari-test-token")
        // (No direct SecItem probe here: on a Mac the owner's real token is a
        // login-keychain item, and reading it from a differently signed test
        // host raises a SecurityAgent prompt.)
        LocalAPITokenStore.delete()
        XCTAssertNil(LocalAPITokenStore.read())
    }
}
