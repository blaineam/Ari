//
//  FakePassphraseStore.swift
//  AriTests
//
//  In-memory stand-in for the keychain behind PassphraseManager, able to model
//  the states a real keychain gets into: a locked / not-yet-synced read
//  (`.failed`), and a key stored twice (device-only + iCloud copy).
//

import Foundation
import Security
@testable import Ari

final class FakePassphraseStore: PassphraseSecretStore {
    /// The primary copy of each item — what `getData`/`readData` return.
    var items: [String: Data] = [:]
    /// Additional stored copies (a device-only item next to the synced one),
    /// visible only through `readAllData`, exactly like the real keychain.
    var extraCopies: [String: [Data]] = [:]
    /// Keys whose reads fail with this OSStatus (locked keychain etc.).
    var failingReads: [String: OSStatus] = [:]
    /// Every key written, in order.
    private(set) var writes: [String] = []
    private(set) var readCount = 0

    func readData(forKey key: String) -> KeychainManager.ReadOutcome {
        readCount += 1
        if let status = failingReads[key] { return .failed(status) }
        if let data = items[key] { return .found(data) }
        return .notFound
    }

    func getData(forKey key: String) -> Data? {
        readCount += 1
        if failingReads[key] != nil { return nil }
        return items[key]
    }

    func getString(forKey key: String) -> String? {
        getData(forKey: key).flatMap { String(data: $0, encoding: .utf8) }
    }

    func readAllData(forKey key: String) -> [Data] {
        if failingReads[key] != nil { return [] }
        return (items[key].map { [$0] } ?? []) + (extraCopies[key] ?? [])
    }

    @discardableResult
    func setData(_ data: Data, forKey key: String) -> Bool {
        writes.append(key)
        items[key] = data
        extraCopies[key] = nil   // the real setData deletes every copy first
        return true
    }

    @discardableResult
    func setString(_ value: String, forKey key: String) -> Bool {
        setData(Data(value.utf8), forKey: key)
    }
}

