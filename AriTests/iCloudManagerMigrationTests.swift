//
//  iCloudManagerMigrationTests.swift
//  AriTests
//
//  iCloudManager's job is deciding WHERE data lives and moving it when iCloud
//  appears. The singleton can't be pointed anywhere, so these build instances
//  whose "account", "ubiquity container" and "local Documents" are temp
//  folders. Nothing here touches the real container.
//

import XCTest
@testable import Ari

final class iCloudManagerMigrationTests: XCTestCase {

    private var root: URL!
    private var local: URL!
    private var cloud: URL!
    private var signedIn = true

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("iCloudMigration-\(UUID().uuidString)")
        local = root.appendingPathComponent("local")
        cloud = root.appendingPathComponent("cloud/Documents")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        signedIn = true
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    /// Stands in for the iCloud key-value store, which an unsigned test host
    /// cannot use and a signed one must never be allowed to touch.
    private final class MemoryKeyValueStore: UbiquitousKeyValueStoring {
        var values: [String: Any] = [:]
        func string(forKey key: String) -> String? { values[key] as? String }
        func data(forKey key: String) -> Data? { values[key] as? Data }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
        func synchronize() -> Bool { true }
    }

    private let kvStore = MemoryKeyValueStore()

    private func makeManager(container: URL? = nil, useContainer: Bool = true) -> iCloudManager {
        iCloudManager(isSignedIn: { [unowned self] in self.signedIn },
                      containerURL: useContainer ? (container ?? cloud) : nil,
                      localDocuments: local,
                      keyValueStore: kvStore)
    }

    private func convo(_ title: String, id: UUID = UUID(), modified: Date = Date(), isPrivate: Bool = false) -> Conversation {
        var c = Conversation()
        c.id = id
        c.title = title
        c.lastModified = modified
        c.isPrivate = isPrivate
        return c
    }

    private func decode(_ url: URL) throws -> [Conversation] {
        try JSONDecoder().decode([Conversation].self, from: Data(contentsOf: url))
    }

    // MARK: Where data lives

    func testSignedInWithResolvedContainerUsesTheContainer() {
        let m = makeManager()
        XCTAssertTrue(m.isICloudAvailable)
        XCTAssertEqual(m.getICloudContainerURL(), cloud)
        XCTAssertEqual(m.getDocumentsDirectory(), cloud)
        XCTAssertFalse(m.isStillResolving)
    }

    func testSignedOutFallsBackToLocalAndHidesTheContainer() {
        signedIn = false
        let m = makeManager()
        XCTAssertFalse(m.isICloudAvailable)
        XCTAssertNil(m.getICloudContainerURL())
        XCTAssertFalse(m.isStillResolving, "no account means nothing to wait for")
        XCTAssertEqual(m.getLocalDocumentsDirectory(), local)
        XCTAssertNotEqual(m.getDocumentsDirectory(), cloud)
    }

    func testSignedInButNoContainerAnswersNilContainer() {
        let m = makeManager(useContainer: false)
        XCTAssertTrue(m.isICloudAvailable)
        XCTAssertNil(m.getICloudContainerURL())
    }

    func testDocumentsDirectoryOverrideWinsOverEverything() {
        let m = makeManager()
        let override = root.appendingPathComponent("override")
        m.documentsDirectoryOverride = override
        XCTAssertEqual(m.getDocumentsDirectory(), override)
        XCTAssertEqual(m.getLocalDocumentsDirectory(), local, "the local directory is never redirected by the override")
    }

    // MARK: Account changes

    func testAccountSigningInPostsChangeAndLeavesNothingToMigrateQuietly() {
        signedIn = false
        let m = makeManager()
        let posted = expectation(forNotification: iCloudManager.iCloudAvailabilityChangedNotification, object: m)
        signedIn = true
        m.ubiquityIdentityDidChange(notification: Notification(name: .NSUbiquityIdentityDidChange))
        wait(for: [posted], timeout: 5)
    }

    func testAccountChangeWithSameAvailabilityPostsNothing() {
        let m = makeManager()
        let none = expectation(forNotification: iCloudManager.iCloudAvailabilityChangedNotification, object: m)
        none.isInverted = true
        // Still signed in: a token swap between two accounts is not an availability change.
        m.ubiquityIdentityDidChange(notification: Notification(name: .NSUbiquityIdentityDidChange))
        wait(for: [none], timeout: 0.2)
    }

    func testAccountSigningOutPostsChange() {
        let m = makeManager()
        let posted = expectation(forNotification: iCloudManager.iCloudAvailabilityChangedNotification, object: m)
        signedIn = false
        m.ubiquityIdentityDidChange(notification: Notification(name: .NSUbiquityIdentityDidChange))
        wait(for: [posted], timeout: 5)
    }

    // MARK: Migration: per-file store

    func testPerFileConversationsDirectoryIsCopiedWhenAbsentInCloud() async throws {
        let dir = local.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: dir.appendingPathComponent("index.json"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("a.json"))

        await makeManager().migrateToiCloud()

        let copied = cloud.appendingPathComponent("conversations")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.appendingPathComponent("index.json").path))
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("a.json")), Data("x".utf8))
    }

    func testPerFileMigrationNeverOverwritesAnExistingCloudDirectory() async throws {
        let dir = local.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: dir.appendingPathComponent("index.json"))
        try Data("local".utf8).write(to: dir.appendingPathComponent("a.json"))
        let existing = cloud.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("cloud".utf8).write(to: existing.appendingPathComponent("a.json"))

        await makeManager().migrateToiCloud()

        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("a.json")), Data("cloud".utf8),
                       "another device's data in iCloud must survive a local migration")
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing.appendingPathComponent("index.json").path))
    }

    // MARK: Migration: legacy single-file store

    func testLegacyConversationsMergeKeepsNewestPerID() async throws {
        let shared = UUID(), onlyLocal = UUID(), onlyCloud = UUID()
        let old = Date(timeIntervalSince1970: 1_000), new = Date(timeIntervalSince1970: 2_000)
        try JSONEncoder().encode([convo("local-newer", id: shared, modified: new),
                                  convo("local-only", id: onlyLocal, modified: old)])
            .write(to: local.appendingPathComponent("conversations.json"))
        try JSONEncoder().encode([convo("cloud-older", id: shared, modified: old),
                                  convo("cloud-only", id: onlyCloud, modified: old)])
            .write(to: cloud.appendingPathComponent("conversations.json"))

        await makeManager().migrateToiCloud()

        let merged = try decode(cloud.appendingPathComponent("conversations.json"))
        XCTAssertEqual(Set(merged.map(\.id)), [shared, onlyLocal, onlyCloud])
        XCTAssertEqual(merged.first { $0.id == shared }?.title, "local-newer")
    }

    func testLegacyMergeKeepsCloudCopyWhenItIsNewer() async throws {
        let id = UUID()
        try JSONEncoder().encode([convo("local-old", id: id, modified: Date(timeIntervalSince1970: 1))])
            .write(to: local.appendingPathComponent("conversations.json"))
        try JSONEncoder().encode([convo("cloud-new", id: id, modified: Date(timeIntervalSince1970: 9))])
            .write(to: cloud.appendingPathComponent("conversations.json"))

        await makeManager().migrateToiCloud()

        XCTAssertEqual(try decode(cloud.appendingPathComponent("conversations.json")).map(\.title), ["cloud-new"])
    }

    func testLegacyMigrationWithNoLocalFileWritesNothing() async throws {
        await makeManager().migrateToiCloud()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("conversations.json").path))
    }

    func testCorruptLocalConversationsAreLeftAloneAndCloudUntouched() async throws {
        try Data("not json".utf8).write(to: local.appendingPathComponent("conversations.json"))
        await makeManager().migrateToiCloud()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("conversations.json").path))
    }

    func testLegacyMigrationIntoAMissingCloudDirectoryCreatesIt() async throws {
        let fresh = root.appendingPathComponent("fresh/Documents")   // does not exist yet
        try JSONEncoder().encode([convo("a")]).write(to: local.appendingPathComponent("conversations.json"))
        await makeManager(container: fresh).migrateToiCloud()
        XCTAssertEqual(try decode(fresh.appendingPathComponent("conversations.json")).map(\.title), ["a"])
    }

    // MARK: Migration: private conversations (encrypted)

    private func writeEncrypted(_ conversations: [Conversation], to url: URL) throws {
        let json = try JSONEncoder().encode(conversations)
        try EncryptionManager.shared.encrypt(json).write(to: url)
    }

    private func readEncrypted(_ url: URL) throws -> [Conversation] {
        let plain = try EncryptionManager.shared.decrypt(Data(contentsOf: url))
        return try JSONDecoder().decode([Conversation].self, from: plain)
    }

    func testPrivateConversationsMergeAndStayEncrypted() async throws {
        let shared = UUID(), onlyLocal = UUID(), onlyCloud = UUID()
        let old = Date(timeIntervalSince1970: 1_000), new = Date(timeIntervalSince1970: 2_000)
        try writeEncrypted([convo("p-local-new", id: shared, modified: new, isPrivate: true),
                            convo("p-local-only", id: onlyLocal, modified: old, isPrivate: true)],
                           to: local.appendingPathComponent("private_conversations.encrypted"))
        try writeEncrypted([convo("p-cloud-old", id: shared, modified: old, isPrivate: true),
                            convo("p-cloud-only", id: onlyCloud, modified: old, isPrivate: true)],
                           to: cloud.appendingPathComponent("private_conversations.encrypted"))

        await makeManager().migrateToiCloud()

        let url = cloud.appendingPathComponent("private_conversations.encrypted")
        XCTAssertNil(try? JSONDecoder().decode([Conversation].self, from: Data(contentsOf: url)),
                     "the file on disk must be ciphertext, not JSON")
        let merged = try readEncrypted(url)
        XCTAssertEqual(Set(merged.map(\.id)), [shared, onlyLocal, onlyCloud])
        XCTAssertEqual(merged.first { $0.id == shared }?.title, "p-local-new")
    }

    func testPrivateMigrationToleratesAnUndecryptableCloudCopy() async throws {
        let id = UUID()
        try writeEncrypted([convo("mine", id: id, isPrivate: true)],
                           to: local.appendingPathComponent("private_conversations.encrypted"))
        try Data("garbage".utf8).write(to: cloud.appendingPathComponent("private_conversations.encrypted"))

        await makeManager().migrateToiCloud()

        XCTAssertEqual(try readEncrypted(cloud.appendingPathComponent("private_conversations.encrypted")).map(\.id), [id])
    }

    func testPrivateMigrationSkippedWhenPerFileStoreInUse() async throws {
        let dir = local.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: dir.appendingPathComponent("index.json"))
        try writeEncrypted([convo("p", isPrivate: true)],
                           to: local.appendingPathComponent("private_conversations.encrypted"))

        await makeManager().migrateToiCloud()

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: cloud.appendingPathComponent("private_conversations.encrypted").path),
                       "per-file storage already carries private conversations; the legacy blob must not be re-copied")
    }

    // MARK: Migration: media

    func testMediaDirectoriesAreCopiedWithoutOverwritingExistingFiles() async throws {
        let gen = local.appendingPathComponent("GeneratedImages")
        try FileManager.default.createDirectory(at: gen, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: gen.appendingPathComponent("a.png"))
        try Data("keep".utf8).write(to: gen.appendingPathComponent("b.png"))
        let cloudGen = cloud.appendingPathComponent("GeneratedImages")
        try FileManager.default.createDirectory(at: cloudGen, withIntermediateDirectories: true)
        try Data("cloud-b".utf8).write(to: cloudGen.appendingPathComponent("b.png"))

        let docs = local.appendingPathComponent("AttachedDocuments")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: docs.appendingPathComponent("d.pdf"))

        let empty = local.appendingPathComponent("UserImages")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        await makeManager().migrateToiCloud()

        XCTAssertEqual(try Data(contentsOf: cloudGen.appendingPathComponent("a.png")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: cloudGen.appendingPathComponent("b.png")), Data("cloud-b".utf8))
        XCTAssertEqual(try Data(contentsOf: cloud.appendingPathComponent("AttachedDocuments/d.pdf")), Data("pdf".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("UserImages").path),
                       "an empty source directory creates nothing in iCloud")
    }

    func testMigrationDoesNothingWhileSignedOut() async throws {
        signedIn = false
        try JSONEncoder().encode([convo("a")]).write(to: local.appendingPathComponent("conversations.json"))
        await makeManager().migrateToiCloud()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("conversations.json").path))
    }

    // MARK: Migration: passphrases

    func testPassphraseMigrationCopiesLocalSecretToKVStoreOnlyWhenCloudHasNone() async throws {
        let defaults = UserDefaults.standard
        let savedLocal = defaults.string(forKey: "encryptionPassphrase_local")
        let savedHistory = defaults.data(forKey: "passphraseHistory_local")
        defer {
            for (k, v) in [("encryptionPassphrase_local", savedLocal as Any?), ("passphraseHistory_local", savedHistory as Any?)] {
                if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) }
            }
        }

        defaults.set("local-pass", forKey: "encryptionPassphrase_local")
        defaults.set(Data([4, 5]), forKey: "passphraseHistory_local")
        await makeManager().migrateToiCloud()
        XCTAssertEqual(kvStore.string(forKey: "encryptionPassphrase"), "local-pass")
        XCTAssertEqual(kvStore.data(forKey: "passphraseHistory"), Data([4, 5]))

        // With an iCloud value already present, the local one must not replace it.
        kvStore.set("cloud-pass", forKey: "encryptionPassphrase")
        defaults.set("other-local", forKey: "encryptionPassphrase_local")
        await makeManager().migrateToiCloud()
        XCTAssertEqual(kvStore.string(forKey: "encryptionPassphrase"), "cloud-pass")
    }
}
