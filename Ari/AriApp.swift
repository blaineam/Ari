//
//  AriApp.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI
import StoreKit

@main
struct AriApp: App {
    init() {
        // Clean up old temp files from previous sessions
        TempFileManager.shared.cleanupOldTempFiles()

        // Migrate secrets from legacy storage (UserDefaults/iCloud KVP) to iCloud Keychain
        // This only runs once - subsequent launches skip if migration already completed
        KeychainManager.shared.migrateFromLegacyStorage()

        // Configure MediaStream to encrypt cached thumbnails and metadata
        // Uses the private conversation passphrase for encryption
        AriEncryptionProvider.configureMediaStream()

        // Track app launch for rating prompt
        AppStoreRatingManager.shared.incrementLaunchCount()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
