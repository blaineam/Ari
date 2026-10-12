//
//  AriEncryptionProviderTests.swift
//  AriTests
//
//  The AES-GCM envelope MediaStream's thumbnail/metadata caches and downloads
//  sit in, keyed by an HKDF of the private-conversation passphrase. A passphrase
//  change re-encrypts every cached `.enc` file in place and deletes the ones it
//  cannot read. The keychain is the in-memory store inside an XCTest host.
//

import XCTest
import CryptoKit
import MediaStream
@testable import Ari

final class AriEncryptionProviderTests: XCTestCase {

    private let provider = AriEncryptionProvider.shared
    private var created: [URL] = []

    override func setUp() {
        super.setUp()
        TestEncryptionKey.ensure()
    }

    override func tearDown() {
        for url in created { try? FileManager.default.removeItem(at: url) }
        created = []
        super.tearDown()
    }

    // MARK: - Envelope

    func testEncryptThenDecryptReturnsTheOriginalBytes() throws {
        let plain = Data("a thumbnail".utf8)
        let sealed = try provider.encrypt(plain)

        XCTAssertNotEqual(sealed, plain)
        XCTAssertGreaterThan(sealed.count, plain.count, "nonce + tag ride along")
        XCTAssertEqual(try provider.decrypt(sealed), plain)
    }

    func testEveryEncryptionUsesAFreshNonce() throws {
        let plain = Data("same input".utf8)
        XCTAssertNotEqual(try provider.encrypt(plain), try provider.encrypt(plain))
    }

    func testTamperedCiphertextIsRefused() throws {
        var sealed = try provider.encrypt(Data("payload".utf8))
        sealed[sealed.count - 1] ^= 0xFF
        XCTAssertThrowsError(try provider.decrypt(sealed))
    }

    func testTruncatedCiphertextIsRefused() {
        XCTAssertThrowsError(try provider.decrypt(Data([1, 2, 3])))
    }

    func testDecryptWithAnExplicitKeyOnlyOpensWhatThatKeySealed() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try XCTUnwrap(AES.GCM.seal(Data("hi".utf8), using: key).combined)

        XCTAssertEqual(try provider.decrypt(sealed, withKey: key), Data("hi".utf8))
        XCTAssertThrowsError(try provider.decrypt(sealed, withKey: SymmetricKey(size: .bits256)))
        XCTAssertThrowsError(try provider.decrypt(sealed), "the passphrase-derived key is a different key")
    }

    func testErrorsHaveReadableDescriptions() {
        XCTAssertEqual(AriEncryptionError.noPassphrase.errorDescription,
                       "No encryption passphrase available. Please set up private conversations first.")
        XCTAssertEqual(AriEncryptionError.encryptionFailed.errorDescription, "Failed to encrypt data")
        XCTAssertEqual(AriEncryptionError.decryptionFailed.errorDescription, "Failed to decrypt data")
    }

    // MARK: - Re-encryption on passphrase change

    private func cacheFile(_ bytes: Data, ext: String = "enc") throws -> URL {
        let directory = try XCTUnwrap(DiskThumbnailCache.shared.cacheDirectories.first)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("reenc-\(UUID().uuidString).\(ext)")
        try bytes.write(to: url)
        created.append(url)
        return url
    }

    func testReencryptionMovesCacheFilesToTheNewKeyAndBack() async throws {
        let current = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        let other = SymmetricKey(size: .bits256)
        let plain = Data("cached thumbnail bytes".utf8)
        let file = try cacheFile(try provider.encrypt(plain))

        await provider.reencryptAllCaches(oldPassphrase: current, newPassphrase: other)

        let moved = try Data(contentsOf: file)
        XCTAssertThrowsError(try provider.decrypt(moved), "the file is no longer under the current passphrase's key")

        await provider.reencryptAllCaches(oldPassphrase: other, newPassphrase: current)

        XCTAssertEqual(try provider.decrypt(try Data(contentsOf: file)), plain, "round trip restores readable content")
    }

    func testReencryptionDeletesFilesItCannotReadAndLeavesOtherFilesAlone() async throws {
        let current = try XCTUnwrap(PassphraseManager.shared.getCurrentPassphrase())
        let garbage = try cacheFile(Data("not ciphertext".utf8))
        let staleKey = try cacheFile(try {
            let foreign = SymmetricKey(size: .bits256)
            return try XCTUnwrap(AES.GCM.seal(Data("x".utf8), using: foreign).combined)
        }())
        let plainFile = try cacheFile(Data("keep me".utf8), ext: "json")

        await provider.reencryptAllCaches(oldPassphrase: current, newPassphrase: SymmetricKey(size: .bits256))

        XCTAssertFalse(FileManager.default.fileExists(atPath: garbage.path), "unreadable cache entries are dropped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleKey.path), "entries sealed under another key are dropped")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plainFile.path), "only .enc files are processed")
    }

    func testTheMediaStreamHookIsAHarmlessNoOp() async throws {
        // Re-encryption is driven by reencryptAllCaches; the protocol hook must not throw.
        try await provider.reencryptCaches(from: provider, directories: [])
    }
}
