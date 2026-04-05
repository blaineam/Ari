//
//  TrialManager.swift
//  Tessera
//
//  Hardware-anchored, tamper-resistant trial system.
//
//  Trial tokens are stored in three independent locations to survive app deletion:
//  1. macOS Keychain (persists through app uninstall)
//  2. Hidden file in ~/Library (persists through app uninstall)
//  3. UserDefaults (fastest access, first to be checked)
//
//  Each token contains:
//  - Trial start date
//  - Short hardware fingerprint (binds token to this machine)
//  - HMAC proving the token wasn't tampered with
//
//  Anti-bypass measures:
//  - If ANY anchor has a valid token, the trial is considered started
//  - If anchors disagree on the start date, the EARLIEST date wins
//  - Hardware fingerprint prevents copying tokens between machines
//  - Monotonic date tracking detects clock manipulation
//

import Foundation
import CryptoKit

/// A trial token stored in each anchor location.
struct TrialToken: Codable {
    let start: TimeInterval  // Unix timestamp of trial start
    let hw: String           // Short hardware fingerprint
    let hmac: String         // HMAC-SHA256 proving integrity
}

/// Manages the hardware-anchored trial system.
struct TrialManager {
    private let configuration: TesseraConfiguration
    private let keychain: KeychainStore

    private static let trialTokenKey = "trial_token"
    private static let lastSeenDateKey = "last_seen_date"

    init(configuration: TesseraConfiguration) {
        self.configuration = configuration
        self.keychain = KeychainStore(appIdentifier: configuration.appIdentifier)
    }

    /// The HMAC key derived from hardware identity + app salt.
    /// This ensures tokens can't be forged or transferred between machines.
    private var hmacKey: SymmetricKey? {
        guard let fingerprint = HardwareFingerprint.generate(salt: configuration.trialSalt) else {
            return nil
        }
        let keyMaterial = "\(fingerprint):\(configuration.appIdentifier):\(configuration.trialSalt)"
        let hash = SHA256.hash(data: Data(keyMaterial.utf8))
        return SymmetricKey(data: hash)
    }

    // MARK: - Public API

    /// Check the current trial status.
    ///
    /// Returns the number of days remaining, or an error if the trial is expired/tampered.
    func checkTrial() -> Result<Int, TesseraError> {
        guard configuration.trialDurationDays > 0 else {
            return .failure(.trialExpired)
        }

        // Check for clock tampering
        if isClockTampered() {
            return .failure(.clockTampered)
        }

        // Record current date for future tampering detection
        recordCurrentDate()

        // Collect valid tokens from all anchors
        let tokens = collectValidTokens()

        if tokens.isEmpty {
            // No existing trial — this is a fresh start
            if startNewTrial() {
                return .success(configuration.trialDurationDays)
            }
            return .failure(.trialTampered)
        }

        // Use the earliest start date (prevents backdating attacks)
        let earliestStart = tokens.map(\.start).min()!
        let startDate = Date(timeIntervalSince1970: earliestStart)
        let elapsed = Date().timeIntervalSince(startDate)
        let trialDuration = TimeInterval(configuration.trialDurationDays * 86400)

        if elapsed >= trialDuration {
            return .failure(.trialExpired)
        }

        let daysRemaining = Int(ceil((trialDuration - elapsed) / 86400))
        return .success(max(1, daysRemaining))
    }

    /// Whether a trial has ever been started on this machine.
    var hasExistingTrial: Bool {
        !collectValidTokens().isEmpty
    }

    /// Clear all trial data (for testing/development only).
    func resetTrial() {
        keychain.delete(Self.trialTokenKey)
        keychain.delete(Self.lastSeenDateKey)
        removeHiddenFileToken()
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
    }

    // MARK: - Token Storage Anchors

    /// Collect valid tokens from all three storage locations.
    private func collectValidTokens() -> [TrialToken] {
        var tokens: [TrialToken] = []

        // Anchor 1: Keychain
        if let token = loadKeychainToken(), validateToken(token) {
            tokens.append(token)
        }

        // Anchor 2: Hidden file
        if let token = loadHiddenFileToken(), validateToken(token) {
            tokens.append(token)
        }

        // Anchor 3: UserDefaults
        if let token = loadUserDefaultsToken(), validateToken(token) {
            tokens.append(token)
        }

        return tokens
    }

    /// Start a new trial and write tokens to all anchors.
    private func startNewTrial() -> Bool {
        guard let hwFingerprint = HardwareFingerprint.shortFingerprint(salt: configuration.trialSalt),
              let key = hmacKey else {
            return false
        }

        let startTime = Date().timeIntervalSince1970
        let token = createToken(start: startTime, hw: hwFingerprint, key: key)

        // Write to all three anchors
        saveKeychainToken(token)
        saveHiddenFileToken(token)
        saveUserDefaultsToken(token)

        return true
    }

    // MARK: - Token Creation & Validation

    private func createToken(start: TimeInterval, hw: String, key: SymmetricKey) -> TrialToken {
        let message = "\(start):\(hw)"
        let hmac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        let hmacString = Data(hmac).base64EncodedString()
        return TrialToken(start: start, hw: hw, hmac: hmacString)
    }

    private func validateToken(_ token: TrialToken) -> Bool {
        guard let key = hmacKey,
              let currentHW = HardwareFingerprint.shortFingerprint(salt: configuration.trialSalt) else {
            return false
        }

        // Check hardware fingerprint matches this machine
        guard token.hw == currentHW else { return false }

        // Verify HMAC integrity
        let message = "\(token.start):\(token.hw)"
        guard let expectedHMAC = Data(base64Encoded: token.hmac) else { return false }

        return HMAC<SHA256>.isValidAuthenticationCode(expectedHMAC, authenticating: Data(message.utf8), using: key)
    }

    // MARK: - Clock Tampering Detection

    private func isClockTampered() -> Bool {
        guard let lastSeen = keychain.getDate(Self.lastSeenDateKey) else { return false }
        // Allow 1 hour of clock drift (DST, NTP corrections, etc.)
        return Date().timeIntervalSince(lastSeen) < -3600
    }

    private func recordCurrentDate() {
        try? keychain.setDate(Date(), for: Self.lastSeenDateKey)
    }

    // MARK: - Anchor 1: Keychain

    private func loadKeychainToken() -> TrialToken? {
        guard let data = keychain.getData(Self.trialTokenKey) else { return nil }
        return try? JSONDecoder().decode(TrialToken.self, from: data)
    }

    private func saveKeychainToken(_ token: TrialToken) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        try? keychain.setData(data, for: Self.trialTokenKey)
    }

    // MARK: - Anchor 2: Hidden File

    private var hiddenFilePath: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/.tessera_\(configuration.appIdentifier)")
    }

    private func loadHiddenFileToken() -> TrialToken? {
        guard let data = try? Data(contentsOf: hiddenFilePath) else { return nil }
        return try? JSONDecoder().decode(TrialToken.self, from: data)
    }

    private func saveHiddenFileToken(_ token: TrialToken) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        try? data.write(to: hiddenFilePath, options: [.atomic])
        // Hide the file (best effort)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: hiddenFilePath.path
        )
    }

    private func removeHiddenFileToken() {
        try? FileManager.default.removeItem(at: hiddenFilePath)
    }

    // MARK: - Anchor 3: UserDefaults

    private var userDefaultsKey: String {
        "com.tessera.\(configuration.appIdentifier).trial"
    }

    private func loadUserDefaultsToken() -> TrialToken? {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(TrialToken.self, from: data)
    }

    private func saveUserDefaultsToken(_ token: TrialToken) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        UserDefaults.standard.set(data, forKey: userDefaultsKey)
    }
}
