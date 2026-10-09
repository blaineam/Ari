//
//  TestEncryptionKey.swift
//  AriTests
//
//  Suites that encrypt need a key. With none stored, EncryptionManager only
//  mints one when no private conversations exist on disk — the right rule
//  for the app (a new key would orphan them) and the wrong one for a test
//  host whose simulator container already holds private conversations seeded
//  by the UI tests or earlier suites. Those suites then failed with
//  keyUnavailable depending on what ran before them. They ask for a key of
//  their own here; the keychain is in-memory inside the test host.
//

import CryptoKit
@testable import Ari

enum TestEncryptionKey {
    static func ensure() {
        if PassphraseManager.shared.getCurrentPassphrase() == nil {
            PassphraseManager.shared.setPassphrase(SymmetricKey(size: .bits256), isNewCreation: true)
        }
    }
}
