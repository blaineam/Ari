//
//  AriLicenseConfig.swift
//  Ari
//
//  Tessera licensing configuration for the Ari app.
//  Runtime detection determines App Store vs direct distribution — no compiler flags needed.
//

import Foundation
import SwiftUI
import Tessera

/// Tessera licensing configuration for Ari.
///
/// Manual license management only — no Stripe, no trial registry.
/// Generate licenses with: python3 tessera/Tools/tessera_cli.py generate --private-key <key> --tier pro
/// Manage licenses via the Tessera dashboard at https://blaineam.github.io/Tessera/dashboard.html
enum AriLicense {
    // MARK: - Configuration

    /// Ed25519 public key (base64-encoded, 32 bytes).
    /// The matching private key is stored securely offline for license generation.
    static let publicKey = "c7v+qAODcAANhHNLSyzseaA9ElJgqivtglC3cxL/Z2c="

    /// Remote revocation list URL — hosted on GitHub Pages via the Tessera repo.
    static let revocationURL = URL(string: "https://tessera.wemiller.com/apps/ari/licensing/revoked.json")!

    /// Where users can request a license.
    static let purchaseURL = URL(string: "https://wemiller.com/apps/ari-helper/")!

    /// Trial duration in days. Set to 0 to require a license immediately (no free trial).
    static let trialDays = 7

    /// Load the trial registry secret from Keychain (never hardcode secrets in source).
    /// Set this value in Keychain during first-run provisioning or via server-side config.
    private static var trialRegistrySecret: String? {
        KeychainManager.shared.getString(forKey: KeychainManager.trialRegistrySecretKey)
    }

    /// The configured Tessera instance.
    /// Access via `AriLicense.shared` throughout the app.
    @MainActor
    static let shared: Tessera = {
        let secret = trialRegistrySecret ?? ""
        if secret.isEmpty {
            print("⚠️ [AriLicense] Trial registry secret not found in Keychain — trial registration will fail. Provision via KeychainManager.")
        }
        let config = TesseraConfiguration(
            publicKeyBase64: publicKey,
            revocationURL: revocationURL,
            trialDurationDays: trialDays,
            appIdentifier: "com.blainemiller.ari",
            offlineGracePeriodDays: 7,
            revocationCheckIntervalHours: 24,
            trialSalt: "ari-tessera-v1-2026",
            purchaseURL: purchaseURL,
            appDisplayName: "Ari",
            trialRegistryURL: URL(string: "https://tessera.blaineams3.workers.dev")!,
            trialRegistrySecret: secret,
            expectedTeamID: "8ZVSPZYSVF"
        )
        return Tessera(configuration: config)
    }()
}
