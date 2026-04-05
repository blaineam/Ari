//
//  AriLicenseConfig.swift
//  Ari
//
//  Tessera licensing configuration for the Ari app.
//  This file configures the licensing system for direct (non-MAS) distribution.
//

import Foundation
import SwiftUI

// Import Tessera when building for direct distribution.
// For App Store builds, the APPSTORE flag disables all licensing code.
#if !APPSTORE

/// Tessera licensing configuration for Ari.
///
/// Setup:
/// 1. Generate an Ed25519 keypair using the Tessera CLI tool
/// 2. Replace the placeholder public key below with your real one
/// 3. Host revoked.json at the revocationURL
/// 4. Build without the APPSTORE flag for direct distribution
enum AriLicense {
    // MARK: - Configuration

    /// Ed25519 public key (base64-encoded, 32 bytes).
    /// Generate with: python3 Tessera/Tools/tessera_cli.py generate-keypair
    /// IMPORTANT: Replace this placeholder with your real public key!
    static let publicKey = "REPLACE_WITH_YOUR_ED25519_PUBLIC_KEY_BASE64"

    /// Remote revocation list URL — hosted on your domain for portability.
    static let revocationURL = URL(string: "https://wemiller.com/apps/ari-helper/licensing/revoked.json")!

    /// Where users can purchase a license.
    static let purchaseURL = URL(string: "https://tessera.wemiller.com/#pricing")!

    /// Trial duration in days.
    static let trialDays = 14

    /// The configured Tessera instance.
    /// Access via `AriLicense.shared` throughout the app.
    /// Trial registry URL (Cloudflare Worker).
    /// Prevents trial resets even if all local storage is wiped.
    static let trialRegistryURL = URL(string: "https://tessera.wemiller.workers.dev")

    /// Shared secret for trial registry authentication.
    /// IMPORTANT: Replace with your actual TRIAL_SECRET from the Cloudflare Worker.
    static let trialRegistrySecret = "REPLACE_WITH_YOUR_TRIAL_SECRET"

    /// The configured Tessera instance.
    /// Access via `AriLicense.shared` throughout the app.
    @MainActor
    static let shared: Tessera = {
        let config = TesseraConfiguration(
            publicKeyBase64: publicKey,
            revocationURL: revocationURL,
            trialDurationDays: trialDays,
            appIdentifier: "com.blainemiller.ari",
            offlineGracePeriodDays: 30,
            revocationCheckIntervalHours: 24,
            trialSalt: "ari-tessera-v1-2026",
            purchaseURL: purchaseURL,
            appDisplayName: "Ari",
            trialRegistryURL: trialRegistryURL,
            trialRegistrySecret: trialRegistrySecret
        )
        return Tessera(configuration: config)
    }()
}

#endif
