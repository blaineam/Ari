//
//  TrialManager.swift
//  Tessera
//
//  Hardware-anchored, tamper-resistant trial system.
//
//  Trial tokens are stored in FIVE independent locations to survive app deletion:
//  1. macOS Keychain (persists through app uninstall)
//  2. Hidden file in ~/Library (persists through app uninstall)
//  3. UserDefaults (fastest access, first to be checked)
//  4. Extended attribute on ~/Library/Preferences (very hard to discover)
//  5. Secondary Keychain entry under an unrelated service name (decoy)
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
//  - Anchor count tracking: if we EVER had 5 anchors but now have 0,
//    that's evidence of deliberate wipe → trial denied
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
    private static let anchorCountKey = "anchor_watermark"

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
        let previousWatermark = getAnchorWatermark()

        if tokens.isEmpty {
            // No valid tokens anywhere — but was there ever a trial?
            // If we previously recorded a watermark > 0, someone wiped the anchors.
            if previousWatermark > 0 {
                return .failure(.trialTampered)
            }

            // Truly fresh — no prior trial on this machine
            if startNewTrial() {
                return .success(configuration.trialDurationDays)
            }
            return .failure(.trialTampered)
        }

        // Update the watermark to the highest number of anchors we've ever seen.
        // This only goes UP — a drop from 5 to 1 means 4 were deliberately deleted.
        if tokens.count > previousWatermark {
            setAnchorWatermark(tokens.count)
        }

        // If anchor count dropped significantly, someone is clearing anchors.
        // Allow some degradation (e.g. one anchor lost is normal), but
        // if more than half are gone compared to what we've seen, flag it.
        if previousWatermark >= 4 && tokens.count <= 1 {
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

        // Re-heal: write token back to any missing anchors so they're harder to
        // fully wipe next time. This is silent self-repair.
        rehealAnchors(startTime: earliestStart)

        return .success(max(1, daysRemaining))
    }

    /// Whether a trial has ever been started on this machine.
    var hasExistingTrial: Bool {
        !collectValidTokens().isEmpty || getAnchorWatermark() > 0
    }

    /// Clear all trial data (for testing/development only).
    func resetTrial() {
        keychain.delete(Self.trialTokenKey)
        keychain.delete(Self.lastSeenDateKey)
        keychain.delete(Self.anchorCountKey)
        decoyKeychain.delete(decoyTokenKey)
        removeHiddenFileToken()
        removeExtendedAttributeToken()
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
    }

    // MARK: - Anchor Watermark

    /// The anchor watermark is stored in a SEPARATE keychain entry under a
    /// generic-looking service name. It records the highest number of anchors
    /// we've ever seen. If all anchors are wiped but this survives, we know
    /// someone tampered. If this is ALSO wiped, we still have the decoy anchor.
    private func getAnchorWatermark() -> Int {
        guard let str = keychain.getString(Self.anchorCountKey),
              let val = Int(str) else { return 0 }
        return val
    }

    private func setAnchorWatermark(_ count: Int) {
        try? keychain.setString(String(count), for: Self.anchorCountKey)
    }

    // MARK: - Token Storage Anchors

    /// Collect valid tokens from all five storage locations.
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

        // Anchor 4: Extended attribute on ~/Library/Preferences
        if let token = loadExtendedAttributeToken(), validateToken(token) {
            tokens.append(token)
        }

        // Anchor 5: Decoy keychain entry (looks like an unrelated system preference)
        if let token = loadDecoyKeychainToken(), validateToken(token) {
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

        // Write to all five anchors
        saveKeychainToken(token)
        saveHiddenFileToken(token)
        saveUserDefaultsToken(token)
        saveExtendedAttributeToken(token)
        saveDecoyKeychainToken(token)

        // Record initial watermark
        setAnchorWatermark(5)

        return true
    }

    /// Re-write the token to any anchors that are missing (silent self-repair).
    /// This way if a user deletes one or two anchors, they get silently rewritten
    /// on the next launch, making a complete wipe a moving target.
    private func rehealAnchors(startTime: TimeInterval) {
        guard let hwFingerprint = HardwareFingerprint.shortFingerprint(salt: configuration.trialSalt),
              let key = hmacKey else { return }

        let token = createToken(start: startTime, hw: hwFingerprint, key: key)

        if loadKeychainToken() == nil { saveKeychainToken(token) }
        if loadHiddenFileToken() == nil { saveHiddenFileToken(token) }
        if loadUserDefaultsToken() == nil { saveUserDefaultsToken(token) }
        if loadExtendedAttributeToken() == nil { saveExtendedAttributeToken(token) }
        if loadDecoyKeychainToken() == nil { saveDecoyKeychainToken(token) }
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

    // MARK: - Anchor 4: Extended Attribute
    //
    // Stores the trial token as a macOS extended attribute (xattr) on the
    // ~/Library/Preferences directory itself. This is extremely hard to discover:
    // - `ls -la` doesn't show xattrs
    // - You need `xattr -l` to even see them
    // - Most "clean my Mac" tools don't touch xattrs on system directories
    // - The attribute name is intentionally generic-looking

    #if os(macOS)
    /// The xattr name is deliberately bland — looks like a system cache marker.
    private var xattrName: String {
        let hash = SHA256.hash(data: Data("tessera:\(configuration.appIdentifier)".utf8))
        let short = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "com.apple.metadata.ts_\(short)"
    }

    private var xattrTargetPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Preferences").path
    }

    private func loadExtendedAttributeToken() -> TrialToken? {
        let path = xattrTargetPath
        let name = xattrName

        // Get the size of the xattr
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }

        // Read the data
        var buffer = Data(count: size)
        let readSize = buffer.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, size, 0, 0)
        }
        guard readSize == size else { return nil }

        return try? JSONDecoder().decode(TrialToken.self, from: buffer)
    }

    private func saveExtendedAttributeToken(_ token: TrialToken) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        let path = xattrTargetPath
        let name = xattrName

        data.withUnsafeBytes { ptr in
            _ = setxattr(path, name, ptr.baseAddress, data.count, 0, 0)
        }
    }

    private func removeExtendedAttributeToken() {
        removexattr(xattrTargetPath, xattrName, 0)
    }
    #else
    // iOS doesn't support user-accessible xattrs
    private func loadExtendedAttributeToken() -> TrialToken? { nil }
    private func saveExtendedAttributeToken(_ token: TrialToken) {}
    private func removeExtendedAttributeToken() {}
    #endif

    // MARK: - Anchor 5: Decoy Keychain Entry
    //
    // A second Keychain entry stored under a completely different service name
    // that doesn't contain "tessera" at all. Even if someone searches Keychain
    // Access for "tessera" and deletes everything, this one survives.

    /// The decoy keychain uses a service name derived from the hardware fingerprint,
    /// so it's unique per-machine but contains no "tessera" branding.
    private var decoyKeychain: KeychainStore {
        // Use a generic-looking service name that varies per machine
        guard let hwHash = HardwareFingerprint.shortFingerprint(salt: "decoy-\(configuration.trialSalt)") else {
            return KeychainStore(appIdentifier: "sys.preference.\(configuration.appIdentifier.hashValue)")
        }
        return KeychainStore(appIdentifier: "com.apple.preference.\(hwHash.prefix(8))")
    }

    private var decoyTokenKey: String {
        "cache_metadata"
    }

    private func loadDecoyKeychainToken() -> TrialToken? {
        guard let data = decoyKeychain.getData(decoyTokenKey) else { return nil }
        return try? JSONDecoder().decode(TrialToken.self, from: data)
    }

    private func saveDecoyKeychainToken(_ token: TrialToken) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        try? decoyKeychain.setData(data, for: decoyTokenKey)
    }
}

// MARK: - TrialToken Equatable (for nil checks in reheal)

extension TrialToken: Equatable {
    static func == (lhs: TrialToken, rhs: TrialToken) -> Bool {
        lhs.start == rhs.start && lhs.hw == rhs.hw && lhs.hmac == rhs.hmac
    }
}
