//
//  AriApp.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI
import StoreKit
#if os(macOS)
import AppKit
#endif

// MARK: - Active Bot Tracker
// Allows the app delegate to access the active Bot for cleanup during termination
class ActiveBotTracker {
    static let shared = ActiveBotTracker()
    weak var activeBot: Bot?

    private init() {}
}

#if os(macOS)
// MARK: - macOS App Delegate
// Handles graceful termination to prevent crashes when quitting during LLM inference
class AriAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Check if there's an active bot with a local model running
        guard let bot = ActiveBotTracker.shared.activeBot else {
            // No active bot, safe to terminate immediately
            return .terminateNow
        }

        // Check if the bot is currently working (inference in progress)
        if bot.working {
            print("🛑 Termination requested during active inference - stopping LLM...")

            // Stop inference immediately
            bot.stop()

            // Schedule cleanup and force exit
            Task {
                // Give the inference a moment to stop
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms

                // Clean up resources
                bot.cleanup()

                // Give Metal resources time to be freed
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms

                // Force immediate exit to skip C++ static destructors
                // which cause crashes in ggml_metal_device cleanup
                // _exit() skips atexit handlers and C++ destructors
                await MainActor.run {
                    fflush(nil) // Flush any buffered output
                    Darwin._exit(0)
                }
            }

            return .terminateLater
        }

        // Bot exists but not working - check if a local model was ever loaded
        // If so, we need to clean up and force exit to avoid Metal cleanup crash
        bot.stop()
        bot.cleanup()

        // If the bot has a local LLM model, force exit to avoid crash
        if bot.hasLocalModel {
            Task {
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms for cleanup
                await MainActor.run {
                    fflush(nil)
                    Darwin._exit(0)
                }
            }
            return .terminateLater
        }

        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Final cleanup - ensure any remaining resources are freed
        if let bot = ActiveBotTracker.shared.activeBot {
            bot.stop()
            bot.cleanup()
        }
    }
}
#endif

@main
struct AriApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AriAppDelegate.self) var appDelegate
    #endif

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
