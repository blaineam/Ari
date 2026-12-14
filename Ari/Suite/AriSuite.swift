//
//  AriSuite.swift
//  Ari
//
//  The Miller Suite freemium layer. One answer to "is this person entitled to
//  Ari's extra features?", and one helper to gate an entry point on it.
//
//  Entitled means ANY of:
//    - bought Ari before it went freemium (grandfathered, forever),
//    - owns Ari's own one-time unlock,
//    - holds a Miller Suite / Ultimate subscription that covers Ari.
//
//  Approved gate list (nothing else is ever gated: chat, cloud and local
//  providers, Privacy/Fortress, encryption, Apple Intelligence stay free):
//  see `AriFeature`.
//

import Foundation
import SwiftUI
import StoreKit
import Security
import CryptoKit
import MillerSuite

// MARK: - Configuration

/// PLACEHOLDER. The real value is the first build number that is NOT paid up-front, i.e. the first freemium
/// build. Everyone whose original purchase is a lower build keeps every feature forever. Must be set to the
/// real number at release (the shipping build today is 780); a wrong value either gives the paid features
/// away or locks out people who paid.
let AriFreemiumFirstBuild = 800

/// macOS reports the marketing version of the original purchase, not a build. nil means Mac buyers are NOT
/// grandfathered (the package fails closed). MUST be set to the first freemium marketing version (for example
/// "7.6.0") before the freemium build ships, or Mac buyers lose their features.
let AriFreemiumFirstMacVersion: String? = nil

enum AriSuiteConfig {
    /// The app's real bundle id (matches the private registry entry).
    static let bundleID = "com.blaineam.Ari"
    /// The app's own one-time unlock (to be created in App Store Connect).
    static let lifetimeProductID = "com.blainemiller.ari.lifetime"
    /// Shared keychain group (without the team prefix, which is read at runtime).
    static let keychainGroup = "com.blainemiller.suite.entitlement"
    static let keychainService = "suite"
    static let cloudContainer = "iCloud.com.blainemiller.suite"
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!
    static let privacyURL = URL(string: "https://wemiller.com/privacy/")!
}

// MARK: - What is gated

/// The approved gate list. Adding a case here is a product decision.
enum AriFeature: String, CaseIterable, Identifiable {
    case mcpClient, remoteDispatch, filmStudio, soundboard, codeSession, selfHostedMedia, photoInfill

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mcpClient:       return String(localized: "MCP servers")
        case .remoteDispatch:  return String(localized: "Remote Dispatch")
        case .filmStudio:      return String(localized: "Film Studio")
        case .soundboard:      return String(localized: "Soundboard")
        case .codeSession:     return String(localized: "Code Session")
        case .selfHostedMedia: return String(localized: "Self-hosted pictures")
        case .photoInfill:     return String(localized: "Generative infill")
        }
    }

    var symbol: String {
        switch self {
        case .mcpClient:       return "puzzlepiece.extension"
        case .remoteDispatch:  return "antenna.radiowaves.left.and.right"
        case .filmStudio:      return "film.stack"
        case .soundboard:      return "music.note.list"
        case .codeSession:     return "terminal"
        case .selfHostedMedia: return "server.rack"
        case .photoInfill:     return "wand.and.stars"
        }
    }
}

// MARK: - Ari's own entitlement

/// What Ari contributes to the Suite check: grandfathering or its own lifetime unlock.
struct AriOwnEntitlement: SuiteAppEntitlement {
    var appID: String { AriSuiteConfig.bundleID }
    var ownProductIDs: [String] { [AriSuiteConfig.lifetimeProductID] }

    func hasOwnEntitlement() async -> Bool {
        let grandfathered = await SuiteGrandfather.check(
            cutoff: .init(firstFreeBuild: AriFreemiumFirstBuild, firstFreeMacVersion: AriFreemiumFirstMacVersion))
        if grandfathered { return true }
        for await result in Transaction.currentEntitlements {
            guard case .verified(let tx) = result,
                  tx.productID == AriSuiteConfig.lifetimeProductID,
                  tx.revocationDate == nil else { continue }
            return true
        }
        return false
    }
}

/// Refuses every chain. Used when the bundled Apple root is missing, so nothing is ever trusted by accident.
private struct AriDenyAllTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}

// MARK: - The model

@MainActor
final class AriSuite: ObservableObject {
    static let shared = AriSuite()

    /// True when every gated feature is available.
    @Published private(set) var isPro: Bool
    /// Set by `require` / the lock panels; the paywall host presents it.
    @Published var paywallRequestedFor: AriFeature?

    private static let lastKnownKey = "AriSuite.lastKnownPro"
    private let access: SuiteAccess
    private var refreshTask: Task<Void, Never>?
    private var updatesTask: Task<Void, Never>?
    private(set) var hasRefreshed = false

    private init() {
        // Start from the last answer so an entitled person never sees a locked flash at launch.
        #if DEBUG
        isPro = UserDefaults.standard.bool(forKey: Self.lastKnownKey) || Self.debugForcesPro
        #else
        isPro = UserDefaults.standard.bool(forKey: Self.lastKnownKey)
        #endif

        let trust: SuiteTrust
        if let url = Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer"),
           let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            trust = AriDenyAllTrust()
        }

        let catalog: SuiteCatalog
        if let url = Bundle.main.url(forResource: "MillerSuiteRegistry", withExtension: "json"),
           let data = try? Data(contentsOf: url), let loaded = try? SuiteCatalog(registryJSON: data) {
            catalog = loaded
        } else {
            catalog = SuiteCatalog()   // private registry absent: the Suite covers nothing, own unlock still works
        }

        #if DEBUG
        let environments: Set<SuiteEnvironment> = [.production, .sandbox, .xcode]
        #else
        let environments: Set<SuiteEnvironment> = [.production]
        #endif
        let verifier = SuiteVerifier(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs.union([AriSuiteConfig.bundleID]),
                                     acceptedEnvironments: environments)

        let keychain = KeychainEntitlementStore(accessGroup: Self.keychainAccessGroup(), service: AriSuiteConfig.keychainService)
        #if DIRECT_DISTRIBUTION
        let stores: [SuiteEntitlementStore] = [keychain]
        #else
        // CKContainer traps when the container is not provisioned for the running build: never in tests or screenshots.
        let stores: [SuiteEntitlementStore] = AriScreenshotMode.skipsLaunchServices
            ? [keychain]
            : [keychain, CloudKitEntitlementStore(containerID: AriSuiteConfig.cloudContainer)]
        #endif

        access = SuiteAccess(verifier: verifier, stores: stores,
                             own: StoreKitSuiteSource(bundleID: AriSuiteConfig.bundleID), catalog: catalog)
    }

    // MARK: Refresh

    /// Call at launch. Also starts the StoreKit update listener (once).
    func start() {
        if updatesTask == nil {
            updatesTask = Task { [weak self] in
                for await update in Transaction.updates {
                    if case .verified(let tx) = update { await tx.finish() }
                    await self?.refresh()
                }
            }
        }
        Task { await refresh() }
    }

    /// Re-reads every source. Concurrent callers share one pass.
    func refresh() async {
        if let refreshTask { await refreshTask.value; return }
        let task = Task { await self.performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        #if DEBUG
        if Self.debugForcesPro { setPro(true); return }
        #endif
        _ = await access.refresh()
        var pro = await access.isUnlocked(for: AriOwnEntitlement())
        if !pro && isPro, (try? await AppTransaction.shared) == nil {
            // Could not read the purchase record (offline, App Store unreachable): keep what we knew rather
            // than locking out someone who paid.
            pro = true
        }
        setPro(pro)
    }

    private func setPro(_ value: Bool) {
        hasRefreshed = true
        if isPro != value { isPro = value }
        UserDefaults.standard.set(value, forKey: Self.lastKnownKey)
    }

    #if DEBUG
    /// UI tests and local runs: `ARI_SUITE_FORCE_PRO=1` in the environment or `-ARI_SUITE_FORCE_PRO` as an
    /// argument. Test hosts and screenshot runs are pro as well. Compiled out of release builds.
    static var debugForcesPro: Bool {
        let info = ProcessInfo.processInfo
        if info.environment["ARI_SUITE_FORCE_PRO"] == "1" { return true }
        if info.arguments.contains("-ARI_SUITE_FORCE_PRO") { return true }
        return AriScreenshotMode.skipsLaunchServices
    }
    #endif

    // MARK: Gate

    /// True when the feature is available. Otherwise presents the paywall and returns false.
    @discardableResult
    func require(_ feature: AriFeature) -> Bool {
        if isPro { return true }
        paywallRequestedFor = feature
        return false
    }

    /// For App Intents and other non-UI starts: waits for the first real answer, then throws when locked.
    func requireForIntent(_ feature: AriFeature) async throws {
        if !hasRefreshed { await refresh() }
        guard isPro else {
            throw AriIntentError.message(String(localized: "\(feature.title) needs Miller Suite or the Ari unlock. Open Ari and choose Settings, then Miller Suite, to see the options."))
        }
    }

    /// Same check for a plain async path (a repaint, a connection).
    func isEntitled() async -> Bool {
        if !hasRefreshed { await refresh() }
        return isPro
    }

    // MARK: Keychain group

    /// The shared keychain group needs the team prefix. It is read from the app's own default group by writing one
    /// probe item, so no build setting has to be threaded through.
    private static func keychainAccessGroup() -> String? {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AriSuitePrefixProbe",
            kSecAttrAccount as String: "probe",
        ]
        var query = base
        query[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound {
            var add = base
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &out)
        }
        guard status == errSecSuccess, let attrs = out as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let team = group.split(separator: ".").first, !team.isEmpty else { return nil }
        return "\(team).\(AriSuiteConfig.keychainGroup)"
    }
}
