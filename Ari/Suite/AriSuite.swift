//
//  AriSuite.swift
//  Ari
//
//  The Miller Suite freemium layer. One answer to "is this person entitled to
//  Ari's extra features?", and one helper to gate an entry point on it.
//
//  Entitled means ANY of:
//    - bought Ari before it went freemium (grandfathered, forever, on any platform),
//    - runs the Developer ID build with a valid license,
//    - owns Ari's own one-time unlock,
//    - holds a Miller Suite / Ultimate subscription that covers Ari.
//
//  Free tier: chatting with on-device models (at most three installed at
//  once, see `AriModelCap`), Apple Intelligence, Privacy/Fortress, encryption.
//  Everything else is on the approved gate list: see `AriFeature`.
//

import Foundation
import SwiftUI
import StoreKit
import Security
import CryptoKit
import MillerSuite
#if DIRECT_DISTRIBUTION
import Combine
import Tessera
#endif

// MARK: - Configuration

/// The value is the first build number that is NOT paid up-front, i.e. the first freemium
/// build. Everyone whose original purchase is a lower build keeps every feature forever. Must be set to the
/// real number at release (the shipping build today is 780); a wrong value either gives the paid features
/// away or locks out people who paid.
let AriFreemiumFirstBuild = 781

/// macOS reports the marketing version of the original purchase, not a build. nil means Mac buyers are NOT
/// grandfathered (the package fails closed). MUST be set to the first freemium marketing version (for example
/// "7.6.0") before the freemium build ships, or Mac buyers lose their features.
let AriFreemiumFirstMacVersion: String? = "7.6.0"

/// When Ari stopped costing money to download: the start of the free price in App Store Connect. Anyone whose
/// original purchase is earlier paid and keeps everything. TestFlight cannot see that purchase, so there the age
/// of the app's own data stands in for it (see `SuiteGrandfather.testerHadAppBefore`).
let AriFreeSince = Date(timeIntervalSince1970: 1_797_552_000) // 2026-12-18 00:00 UTC, provisional

/// Ari still costs money to download, so every App Store buyer paid and keeps everything. Set to false only in
/// the release that ships with the free price, together with the real `AriFreeSince`.
let AriStillPaid = true

enum AriSuiteConfig {
    /// The app's real bundle id (matches the private registry entry).
    static let bundleID = "com.blaineam.Ari"
    /// The app's own one-time unlock (to be created in App Store Connect).
    static let lifetimeProductID = "com.blaineam.Ari.lifetime"
    /// Ari's own standalone plans, in the same subscription group as the Suite plans.
    static let ownSubscriptionIDs = ["com.blaineam.Ari.pro.monthly", "com.blaineam.Ari.pro.yearly"]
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
    /// A fourth (or later) on-device model. Free keeps three installed at once.
    case moreModels
    /// Templated prompts ("templated:" with {a,b} options).
    case promptTemplates
    /// Any model call that leaves the device: cloud APIs, API-key providers, OpenAI-compatible and self-hosted servers.
    case networkedModels
    /// Steps, guidance, seed, size, sampler and negative prompt for picture and video generation.
    case mediaGenerationSettings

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
        case .moreModels:      return String(localized: "More than three on-device models")
        case .promptTemplates: return String(localized: "Prompt templates")
        case .networkedModels: return String(localized: "Cloud and server models")
        case .mediaGenerationSettings: return String(localized: "Picture and video settings")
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
        case .moreModels:      return "square.stack.3d.up"
        case .promptTemplates: return "curlybraces"
        case .networkedModels: return "cloud"
        case .mediaGenerationSettings: return "slider.horizontal.3"
        }
    }
}

// MARK: - Ari's own entitlement

/// What Ari contributes to the Suite check: grandfathering or its own lifetime unlock.
struct AriOwnEntitlement: SuiteAppEntitlement {
    var appID: String { AriSuiteConfig.bundleID }
    var ownProductIDs: [String] { [AriSuiteConfig.lifetimeProductID] + AriSuiteConfig.ownSubscriptionIDs }

    /// Whether this person bought Ari before it went freemium. `.unknown` when the record cannot be read.
    static func earlierPurchase() async -> SuiteGrandfather.Answer {
        await SuiteGrandfather.answer(cutoff: .init(firstFreeBuild: AriFreemiumFirstBuild,
                                                    firstFreeMacVersion: AriFreemiumFirstMacVersion,
                                                    freeSince: AriFreeSince, stillPaid: AriStillPaid))
    }

    func hasOwnEntitlement() async -> Bool {
        #if DIRECT_DISTRIBUTION
        // The Developer ID build has no App Store purchase to read and nothing to buy: its license is the purchase.
        if await MainActor.run(body: { AriLicense.shared.state.isUnlocked }) { return true }
        #endif
        if await Self.earlierPurchase() == .yes { return true }
        for await result in Transaction.currentEntitlements {
            guard case .verified(let tx) = result,
                  tx.productID == AriSuiteConfig.lifetimeProductID || AriSuiteConfig.ownSubscriptionIDs.contains(tx.productID),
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
    /// A plain-language explanation shown over whatever the person is doing (model cap reached, a saved cloud
    /// provider replaced by an on-device model). The paywall host presents it with a way to see the options.
    @Published var notice: AriSuiteNotice?
    /// Screens that can present the paywall and notice (root chat, model and settings sheets). Only the most
    /// recently appeared one presents, so a request made inside a sheet is not lost behind it.
    @Published private(set) var hostStack: [UUID] = []

    private static let lastKnownKey = "AriSuite.lastKnownPro"
    private let access: SuiteAccess
    private var refreshTask: Task<Void, Never>?
    private var updatesTask: Task<Void, Never>?
    #if DIRECT_DISTRIBUTION
    private var licenseWatch: AnyCancellable?
    #endif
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

        // One rule for every app (MillerSuite): sandbox purchases count only in a build installed with a sandbox receipt
        // (TestFlight, App Review), so a Suite bought in another app's TestFlight build unlocks this one too.
        let environments = SuiteEnvironment.forThisBuild
        let verifier = SuiteVerifier(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs.union([AriSuiteConfig.bundleID]),
                                     acceptedEnvironments: environments)

        let keychain = KeychainEntitlementStore(accessGroup: Self.keychainAccessGroup(), service: AriSuiteConfig.keychainService)
        #if DIRECT_DISTRIBUTION || targetEnvironment(simulator)
        // The simulator build is not provisioned for the iCloud container (the QA guest's UI-test host traps in CKContainer(identifier:) at launch).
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
        #if DIRECT_DISTRIBUTION
        // The license is checked in the background at launch, and can be entered later.
        if licenseWatch == nil {
            licenseWatch = AriLicense.shared.$state.sink { [weak self] state in
                guard state.isUnlocked else { return }
                Task { @MainActor in self?.setPro(true) }
            }
        }
        #endif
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
        if !pro && isPro, await AriOwnEntitlement.earlierPurchase() == .unknown {
            // Could not read or verify the purchase record (offline, App Store unreachable): keep what we knew
            // rather than locking out someone who paid.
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

    /// True when nothing is limited: entitled, grandfathered, or the screenshot / test rig.
    var hasFullAccess: Bool { isPro || AriScreenshotMode.skipsLaunchServices }

    /// True when the feature is available. Otherwise presents the paywall and returns false.
    @discardableResult
    func require(_ feature: AriFeature) -> Bool {
        if hasFullAccess { return true }
        paywallRequestedFor = feature
        return false
    }

    /// Shows `message` with a "See options" button that opens the paywall for `feature`.
    func announce(_ message: String, feature: AriFeature) {
        notice = AriSuiteNotice(message: message, feature: feature)
    }

    func registerHost(_ id: UUID) {
        hostStack.removeAll { $0 == id }
        hostStack.append(id)
    }

    func unregisterHost(_ id: UUID) { hostStack.removeAll { $0 == id } }

    func isTopHost(_ id: UUID) -> Bool { hostStack.last == id }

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
        return hasFullAccess
    }

    // MARK: Free tier: networked providers

    /// A saved provider selection a free person cannot use. Returns true when `provider` may be used now.
    /// When it may not, the person is told why; the caller switches to an on-device model.
    func allowsProvider(_ provider: ModelProvider) async -> Bool {
        guard provider.requiresAriPaidTier else { return true }
        return await isEntitled()
    }

    /// Explains that a cloud or server model was replaced by the on-device model.
    func announceProviderFallback(from provider: ModelProvider) {
        announce(String(localized: "\(provider.rawValue) needs Ari Pro or Miller Suite. Ari switched to your on-device model so you can keep chatting. Your saved settings are kept."),
                 feature: .networkedModels)
    }

    // MARK: Free tier: model cap

    /// Checks (and, when over the cap, explains and refuses) one new on-device model install. `name` is the
    /// model being installed; it is not counted against itself.
    func authorizeModelInstall(named name: String) async throws {
        _ = await isEntitled()
        let entitled = hasFullAccess
        let counts = AriModelCap.currentCounts(excluding: name)
        switch AriModelCap.decide(installed: counts.installed, inFlight: counts.inFlight, entitled: entitled) {
        case .allowed:
            return
        case .blocked(let limit, _):
            announce(AriModelCap.message(limit: limit), feature: .moreModels)
            throw AriModelCapError.limitReached(limit: limit)
        }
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


// MARK: - Notice

struct AriSuiteNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let feature: AriFeature
}

// MARK: - Networked providers

extension ModelProvider {
    /// True for every provider whose calls leave the device: cloud APIs, API-key providers, OpenAI-compatible
    /// endpoints and self-hosted servers. Free keeps the on-device model and Apple Intelligence.
    var requiresAriPaidTier: Bool {
        switch self {
        case .local, .appleIntelligence: return false
        case .openai, .anthropic, .claudeAgent, .grok, .gemini, .ollama, .openAICompatible,
             .drawThings, .comfyUI, .localAI, .bedrock:
            return true
        }
    }
}

// MARK: - On-device model cap

enum AriModelCapError: LocalizedError {
    case limitReached(limit: Int)

    var errorDescription: String? {
        switch self {
        case .limitReached(let limit): return AriModelCap.message(limit: limit)
        }
    }
}

/// Free keeps three on-device models installed at once, across text, vision and picture models. Nothing is ever
/// removed or disabled: only a NEW install past the cap is refused. Entitled and grandfathered people have no cap.
enum AriModelCap {
    static let freeLimit = 3

    enum Decision: Equatable {
        case allowed
        case blocked(limit: Int, installed: Int)
    }

    /// The whole decision, pure. `inFlight` counts downloads already running so two taps cannot both pass.
    static func decide(installed: Int, inFlight: Int = 0, entitled: Bool, limit: Int = freeLimit) -> Decision {
        if entitled { return .allowed }
        let total = max(0, installed) + max(0, inFlight)
        return total >= limit ? .blocked(limit: limit, installed: total) : .allowed
    }

    static func message(limit: Int = freeLimit) -> String {
        String(localized: "Free Ari keeps up to \(limit) on-device models installed at once. Your current models stay exactly as they are and keep working. To add another, remove one you no longer use, or unlock Ari Pro.")
    }

    /// Models installed on this device right now (text, vision and picture), plus downloads in flight.
    /// Built-in and system models (Apple Intelligence) are not on disk and never count. Partial downloads
    /// are not installed models; they count only while actually running.
    @MainActor
    static func currentCounts(excluding name: String? = nil) -> (installed: Int, inFlight: Int) {
        let language = MLXModelDownloader.shared.completeModelNames()
        let gguf = legacyGGUFCount()
        let diffusion = LocalDiffusion.shared
        let pictureIDs = Set(diffusion.listedModels().filter { diffusion.isInstalled($0) }.map(\.id))
        let installed = language.count + gguf + pictureIDs.count

        var running = Set(MLXModelDownloader.shared.activeDownloads.keys).subtracting(language)
        var pictureRunning = Set(diffusion.downloadProgress.keys).subtracting(pictureIDs)
        if let name { running.remove(name); pictureRunning.remove(name) }
        return (installed, running.count + pictureRunning.count)
    }

    private static func legacyGGUFCount() -> Int {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let contents = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else { return 0 }
        return contents.filter { $0.pathExtension.lowercased() == "gguf" }.count
    }
}
