//
//  SensitiveContentGuard.swift
//  Ari
//
//  Sensitive-content interstitials for chat media: every image Ari displays
//  (user-attached, AI-generated, incoming/remote) is checked with the system
//  SensitiveContentAnalysis framework BEFORE it is shown. Flagged images are
//  covered by a blurred interstitial; ONLY a Declared-Age-Range-verified
//  18+ user gets a "Show Anyway" action.
//
//  ENTITLEMENTS (both REQUIRED, runtime-failure otherwise — Pinline lesson):
//    • com.apple.developer.sensitivecontentanalysis.client = [analysis]
//      (SCSensitivityAnalyzer throws/always-disabled without it; the matching
//      capability must be enabled on the com.blaineam.Ari App ID so signing
//      embeds it in the provisioning profile)
//    • com.apple.developer.declared-age-range = true (adult bypass below)
//
//  POLICY MATRIX:
//    • SCA policy disabled in system Settings → no analysis, no interstitials
//      (the OS owns this switch; Ari only honors it).
//    • SCA active + image flagged → blurred interstitial. The "Show Anyway"
//      reveal affordance exists ONLY for users verified 18+ via the Declared
//      Age Range API; minors and undetermined/unverified users get the blur
//      with NO reveal affordance whatsoever. Reveals are per-image and
//      session-only — never persisted.
//    • FAIL CLOSED: when analysis cannot run (undecodable data, decrypt
//      failure, SCA error/throw) the image is treated as flagged. Verified
//      adults see an error-state card with a manual reveal; everyone else
//      sees the blur with no reveal. Failures are never cached, so a
//      transient error can be retried.
//    • ADULT BYPASS: a user verified 18+ via the Declared Age Range API may
//      enable "Skip sensitive content warnings" (default OFF). Minors and
//      unverified users never see the toggle and the guard is always on.
//    • macOS: Declared Age Range verification is iOS-only, so on macOS the
//      bypass is structurally unavailable — interstitials are always on when
//      SCA flags an image.
//    • Verification failures (config error / no age range on the Apple
//      Account / declined) are NEVER persisted as a determination — the user
//      may retry. Each failure mode gets its own actionable message.
//
//  Analysis verdicts are cached in memory only (session), keyed by image URL.
//  Nothing derived from sensitive-content analysis is ever written to disk.
//

import SwiftUI
import Foundation
import Combine
import ImageIO
import MediaStream
import os
#if canImport(SensitiveContentAnalysis)
import SensitiveContentAnalysis
#endif
#if canImport(DeclaredAgeRange) && os(iOS)
import DeclaredAgeRange
#endif
#if os(iOS)
import UIKit
#endif

// MARK: - Sensitivity analyzer abstraction (mockable for unit tests)

/// Thin protocol over SCSensitivityAnalyzer so unit tests inject a mock and
/// never depend on the system analysis policy / QR model.
protocol SensitiveImageAnalyzing: Sendable {
    /// True when the OS-level Sensitive Content Analysis policy is enabled
    /// (Settings › Privacy & Security › Sensitive Content Warning).
    var isAnalysisActive: Bool { get }
    /// True → the image contains sensitive content. Throws when analysis
    /// could not run (undecodable data, framework error).
    func isSensitive(imageData: Data) async throws -> Bool
}

struct SensitiveAnalysisError: Error {}

/// Production analyzer backed by the SensitiveContentAnalysis framework.
final class SystemSensitiveImageAnalyzer: SensitiveImageAnalyzing {
    #if canImport(SensitiveContentAnalysis)
    private let analyzer = SCSensitivityAnalyzer()

    /// Cached because reading it is not free: `SCSensitivityAnalyzer.analysisPolicy`
    /// is a SYNCHRONOUS XPC round-trip to the SensitiveContentAnalysis service.
    /// SwiftUI evaluates this from `ChatView.body` (via conversationSensitiveShield),
    /// so every conversation switch parked the main thread on a semaphore —
    /// measured at 2.7s to 9.78s on device, and 9.78s is a hair under the 10s
    /// scene-update watchdog that SIGKILLs the app with 0x8BADF00D. macOS never
    /// showed it because the sensitivecontentanalysis entitlement is omitted
    /// there, so the policy reads as disabled without any IPC.
    ///
    /// The policy only changes when the user edits Screen Time / Communication
    /// Safety settings, so a cached value is correct between foregrounds. Until
    /// the first read completes we report `true` — the protective answer — so a
    /// shield is never dropped just because the cache is cold.
    private static let policyLock = NSLock()
    private static var cachedPolicyActive: Bool?
    private static var policyWarmInFlight = false

    var isAnalysisActive: Bool {
        Self.policyLock.lock()
        if let cached = Self.cachedPolicyActive {
            Self.policyLock.unlock()
            return cached
        }
        let alreadyWarming = Self.policyWarmInFlight
        Self.policyWarmInFlight = true
        Self.policyLock.unlock()

        if !alreadyWarming { warmPolicyCache() }
        return true
    }

    /// Reads the policy off the main thread and publishes it to the cache.
    private func warmPolicyCache() {
        let analyzer = self.analyzer
        DispatchQueue.global(qos: .userInitiated).async {
            let active = analyzer.analysisPolicy != .disabled
            Self.policyLock.lock()
            Self.cachedPolicyActive = active
            Self.policyWarmInFlight = false
            Self.policyLock.unlock()
        }
    }

    /// Drop the cached policy so the next read re-queries. Call when the app
    /// returns to the foreground, since the user may have changed the setting
    /// in Settings while away.
    static func invalidatePolicyCache() {
        policyLock.lock()
        cachedPolicyActive = nil
        policyLock.unlock()
    }

    /// Max pixel dimension fed to SCA. Decoding a full-resolution CGImage
    /// of a modern 48 MP photo costs ~190 MB; several images analyzed at
    /// once while a multi-GB local model is resident is a jetsam. SCA is
    /// reliable on a bounded thumbnail decode.
    static let analysisMaxPixelSize = 2_048

    func isSensitive(imageData: Data) async throws -> Bool {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOpts) else {
            throw SensitiveAnalysisError()
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.analysisMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            throw SensitiveAnalysisError()
        }
        let response = try await analyzer.analyzeImage(cgImage)
        return response.isSensitive
    }
    #else
    var isAnalysisActive: Bool { false }
    func isSensitive(imageData: Data) async throws -> Bool { false }
    #endif
}

/// Inert analyzer for XCTest / screenshot runs — guard structurally off.
final class NoOpSensitiveImageAnalyzer: SensitiveImageAnalyzing {
    var isAnalysisActive: Bool { false }
    func isSensitive(imageData: Data) async throws -> Bool { false }
}

/// QA/debug seam (simulator real-UI verification): an always-active analyzer
/// that flags EVERY item, so the sim can reach the gallery blurred/shielded
/// state deterministically WITHOUT real flagged media. Activated by the
/// `-AriSensitiveDebugFlagAll` launch argument (or the matching defaults bool)
/// and never present in a normal user session. Mirrors Enter Space's
/// DebugFlagAllSensitiveAnalyzer so both apps verify identically.
final class DebugFlagAllSensitiveAnalyzer: SensitiveImageAnalyzing {
    private static let logger = os.Logger(subsystem: "com.blainemiller.Ari", category: "SensitiveGuard")
    var isAnalysisActive: Bool { true }
    func isSensitive(imageData: Data) async throws -> Bool {
        Self.logger.notice("🧪 [SCA-DEBUG] analyzer invoked (\(imageData.count) bytes) → flagged")
        return true
    }
}

// MARK: - Age verification abstraction (Declared Age Range)

/// Persisted age determination. Mirrors the Pinline AgeGate precedent:
/// only REAL determinations are cached; failures keep the prior state.
enum AriAgeStatus: String {
    case adultVerified
    case notAdult
    case undetermined

    var isAdultVerified: Bool { self == .adultVerified }
}

/// Why a verification attempt produced no shared age range. Distinguished so
/// the user-facing copy is actionable (config vs not-available vs declined).
enum AriAgeVerificationFailure: Equatable, Sendable {
    /// Build misconfiguration (missing declared-age-range entitlement, …).
    case configuration
    /// The Apple Account has no age range available to share.
    case ageRangeNotAvailable
    /// No view controller available to present the system sheet.
    case noPresenter
    /// Platform can't run the request (macOS / unsupported OS).
    case unavailable
    /// Anything else (network, cancellation, unknown errors).
    case other
}

/// Outcome of one user-triggered verification request.
enum AriAgeVerificationOutcome: Equatable, Sendable {
    case verifiedAdult
    case notAdult
    case declined
    case failed(AriAgeVerificationFailure)

    /// True when the outcome is a real determination that should be
    /// persisted. Failures are NOT determinations — caching them would
    /// wedge the gate on a transient or config error.
    var isDetermination: Bool {
        if case .failed = self { return false }
        return true
    }

    /// Status to persist for a determination.
    var persistedStatus: AriAgeStatus {
        switch self {
        case .verifiedAdult:       return .adultVerified
        case .notAdult, .declined: return .notAdult
        case .failed:              return .undetermined
        }
    }
}

/// Anything that can run the system age-range request (mockable for tests).
protocol AdultAgeVerifying: Sendable {
    /// Whether the platform/OS can run a Declared Age Range request at all.
    var isAvailable: Bool { get }
    @MainActor func requestOutcome() async -> AriAgeVerificationOutcome
}

/// Production requester backed by the Declared Age Range API (iOS 26.2+,
/// matching the Pinline precedent: only from 26.2 is the request dependable
/// for all account types). On macOS this is structurally unavailable.
struct SystemAdultAgeVerifier: AdultAgeVerifying {

    static let adultAgeThreshold = 18

    var isAvailable: Bool {
        #if canImport(DeclaredAgeRange) && os(iOS)
        if #available(iOS 26.2, *) { return true }
        return false
        #else
        return false
        #endif
    }

    @MainActor
    func requestOutcome() async -> AriAgeVerificationOutcome {
        #if canImport(DeclaredAgeRange) && os(iOS)
        guard #available(iOS 26.2, *) else { return .failed(.unavailable) }
        guard let presenter = Self.topMostViewController() else {
            return .failed(.noPresenter)
        }
        do {
            let response = try await AgeRangeService.shared.requestAgeRange(
                ageGates: Self.adultAgeThreshold,
                in: presenter
            )
            switch response {
            case .declinedSharing:
                return .declined
            case .sharing(let range):
                if let lower = range.lowerBound, lower >= Self.adultAgeThreshold {
                    return .verifiedAdult
                }
                return .notAdult
            @unknown default:
                return .failed(.other)
            }
        } catch let error as AgeRangeService.Error {
            print("⚠️ [SensitiveGuard] Age range request failed: \(error)")
            switch error {
            case .invalidRequest:
                return .failed(.configuration)
            case .notAvailable:
                return .failed(.ageRangeNotAvailable)
            default:
                // `default`, not `@unknown default`: the OS 27 SDK adds
                // invalidAccount, declinedOnboarding and network, which the
                // OS 26 SDK does not know, so naming them would not compile
                // there. All three mean the same to Ari — no range could be
                // obtained — which is what the unknown-case path already did.
                return .failed(.other)
            }
        } catch {
            print("⚠️ [SensitiveGuard] Age range request failed: \(error)")
            return .failed(.other)
        }
        #else
        return .failed(.unavailable)
        #endif
    }

    #if os(iOS)
    @MainActor
    private static func topMostViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController { top = presented }
        return top
    }
    #endif
}

// MARK: - Verdict + shield presentation policy
//
// `SensitiveContentVerdict` and `SensitiveShieldPresentation` (the pure
// decision table) now live in the shared MediaStream package
// (Sources/MediaStream/SensitiveContent.swift) so Enter Space and Ari decide
// identically. This file consumes them via `import MediaStream`.

// MARK: - Guard center (policy + verdict cache + reveal state)

/// Central policy object for sensitive-content interstitials. All display
/// surfaces consult this one instance so the policy lives in exactly one
/// place. Verdicts and reveals are SESSION-ONLY (memory) — analysis results
/// for displayed media are never persisted.
@MainActor
final class SensitiveMediaGuard: ObservableObject {

    /// Device-log channel for the gallery shield decision (build 565 root-cause
    /// instrumentation). `log show --predicate 'subsystem == "com.blaineam.Ari"
    /// && category == "sca"'` reveals, on the real device, WHY a user gets
    /// `.sensitiveNoReveal` vs `.sensitiveVerifyAge`: the resolved ageStatus,
    /// canReveal, the undetermined+verifiable flag, and verifier availability.
    static let scaLogger = os.Logger(subsystem: "com.blaineam.Ari", category: "sca")

    /// Swappable for unit tests; production only reads it.
    static var shared = SensitiveMediaGuard.makeDefault()

    /// "Skip sensitive content warnings" (18+ verified only), default OFF.
    static let adultBypassDefaultsKey = "SensitiveContentAdultBypass"
    /// Persisted age determination (real determinations only).
    static let ageStatusDefaultsKey = "SensitiveContentAgeStatus"

    private let analyzer: SensitiveImageAnalyzing
    private let ageVerifier: AdultAgeVerifying
    private let defaults: UserDefaults

    /// Per-image session verdicts (.safe / .sensitive only — failures are
    /// never cached so they can be retried). Never persisted.
    private(set) var verdicts: [String: SensitiveContentVerdict] = [:]
    /// Keys currently being analyzed (dedupes concurrent requests).
    private var inFlight: [String: Task<Bool?, Never>] = [:]
    /// Images the user explicitly revealed via "Show Anyway". Session-only.
    @Published private(set) var revealedKeys: Set<String> = []
    /// Set by a verified adult's BULK unblock on a conversation / gallery block
    /// (the shared `sensitiveSurfaceBlock`). Once true, every sensitive item in
    /// the session reads as revealed so the whole surface un-blurs at once
    /// (the reported "reveal did not unblur all" fix). Session-only, never
    /// persisted, and only a verified adult can set it.
    @Published private(set) var revealedAllInSession = false
    @Published private(set) var ageStatus: AriAgeStatus
    /// Outcome of the most recent verification attempt (drives the settings
    /// alert so failures are never silent). Cleared by the UI.
    @Published var lastVerificationOutcome: AriAgeVerificationOutcome?

    /// Cached blur-overlay controller for the MediaStream gallery (build 566)
    /// + its republish subscription. Built lazily by `sharedOverlayController()`.
    private var _overlayController: SensitiveOverlayController?
    private var _overlayControllerCancellable: AnyCancellable?

    /// Gallery keys whose most-recent analysis FAILED (fail-closed). Session-
    /// transient (retried), NOT a cached determination — the overlay must keep
    /// these shielded since `verdicts` never stores `.analysisFailed`.
    private var galleryAnalysisFailedKeys: Set<String> = []

    /// QA/debug seam: `-AriSensitiveDebugFlagAll` forces the flag-everything
    /// analyzer so the simulator can drive the real gallery/conversation
    /// sensitive states deterministically. Takes precedence over the screenshot
    /// NoOp short-circuit (we still need AriScreenshotMode.skipsLaunchServices
    /// to launch on the sim without the MLX/CloudKit crash, but we WANT the
    /// guard active for the proof). Inert in any normal session.
    static var isDebugFlagAllActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-AriSensitiveDebugFlagAll")
            || UserDefaults.standard.bool(forKey: "AriSensitiveDebugFlagAll")
    }

    static func makeDefault() -> SensitiveMediaGuard {
        // QA flag-all wins so the sim reaches the shielded states even under
        // screenshot mode. Age verification is stubbed from the persisted/
        // launch-arg age status (verified-adult vs minor) via a static verifier.
        if isDebugFlagAllActive {
            return SensitiveMediaGuard(analyzer: DebugFlagAllSensitiveAnalyzer(),
                                       ageVerifier: StaticAgeVerifier(outcome: .verifiedAdult,
                                                                      isAvailable: true))
        }
        // HERMETIC GUARDS: unit tests never run real SCA / age requests via
        // app singletons; screenshot runs must never blur demo assets.
        if NSClassFromString("XCTestCase") != nil || AriScreenshotMode.isActive {
            return SensitiveMediaGuard(analyzer: NoOpSensitiveImageAnalyzer(),
                                       ageVerifier: StaticAgeVerifier(outcome: .failed(.unavailable),
                                                                      isAvailable: false))
        }
        return SensitiveMediaGuard(analyzer: SystemSensitiveImageAnalyzer(),
                                   ageVerifier: SystemAdultAgeVerifier())
    }

    init(analyzer: SensitiveImageAnalyzing,
         ageVerifier: AdultAgeVerifying,
         defaults: UserDefaults = .standard) {
        self.analyzer = analyzer
        self.ageVerifier = ageVerifier
        self.defaults = defaults
        self.ageStatus = defaults.string(forKey: Self.ageStatusDefaultsKey)
            .flatMap(AriAgeStatus.init(rawValue:)) ?? .undetermined
    }

    // MARK: Policy

    /// True when the OS Sensitive Content Analysis policy is on at all.
    var isAnalysisAvailable: Bool { analyzer.isAnalysisActive }

    var isAdultVerified: Bool { ageStatus.isAdultVerified }

    /// The 18+ bypass toggle value (raw preference, default OFF).
    var isAdultBypassEnabled: Bool {
        defaults.bool(forKey: Self.adultBypassDefaultsKey)
    }

    func setAdultBypassEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.adultBypassDefaultsKey)
        objectWillChange.send()
    }

    /// THE policy gate: analysis runs and interstitials appear only when SCA
    /// is active AND no verified-adult bypass is in effect. The bypass is
    /// only effective for a VERIFIED adult — minors/unknown users can never
    /// disable the guard, even if the defaults bit were set somehow.
    ///
    /// In DEBUG, the conversation force-sensitive test override also keeps the
    /// guard active (unless a verified adult has the bypass on) so the
    /// blur-in-place flow can be screenshot-verified on a sim whose system SCA
    /// policy is off. Inert in release.
    var isGuardActive: Bool {
        if analyzer.isAnalysisActive && !(isAdultBypassEnabled && isAdultVerified) {
            return true
        }
        #if DEBUG
        if forceConversationSensitiveForTesting && !(isAdultBypassEnabled && isAdultVerified) {
            return true
        }
        #endif
        return false
    }

    /// Settings: offer the verification row only when not already verified
    /// and the platform can run the request (never on macOS). Includes
    /// determined minors/decliners — the row is how they re-request age
    /// sharing if their Apple Account age range changes.
    var canOfferVerification: Bool {
        !isAdultVerified && ageVerifier.isAvailable
    }

    /// Blur-card affordance: "Verify Age to Reveal" is offered ONLY while
    /// the age is UNDETERMINED (never shared / never asked) and the system
    /// request can run. A determined minor (including a decline, persisted
    /// as notAdult) gets NO affordance on the card — settings keeps the
    /// re-request row, but shielded media never advertises a way through
    /// to a known minor.
    var canRequestAgeVerificationFromShield: Bool {
        ageStatus == .undetermined && ageVerifier.isAvailable
    }

    /// Whether the Declared Age Range verifier reports itself runnable on this
    /// device — so the gallery host can choose between the in-app
    /// "Verify Age to Reveal" affordance and the Settings fallback rather than
    /// leaving an adult with a silent dead-end blur.
    var isAgeVerifierAvailable: Bool { ageVerifier.isAvailable }

    /// Root-cause instrumentation (build 565): record exactly why the gallery
    /// shield resolved to the presentation it did, so a device `log show` proves
    /// whether an undetermined adult lands on `.sensitiveVerifyAge` (button) or
    /// `.sensitiveNoReveal` (the reported dead-end blur), and whether the real
    /// Declared-Age-Range verifier is available on the device.
    func logShieldDecision(key: String,
                           verdict: SensitiveContentVerdict,
                           presentation: SensitiveShieldPresentation) {
        Self.scaLogger.notice(
            "🛡️ [sca] gallery shield key=\(key, privacy: .public) verdict=\(String(describing: verdict), privacy: .public) ageStatus=\(self.ageStatus.rawValue, privacy: .public) isAdultVerified=\(self.isAdultVerified, privacy: .public) canReveal=\(self.canRevealSensitiveContent, privacy: .public) canRequestVerification=\(self.canRequestAgeVerificationFromShield, privacy: .public) verifierAvailable=\(self.isAgeVerifierAvailable, privacy: .public) → \(String(describing: presentation), privacy: .public)"
        )
    }

    // MARK: Verdicts (analyze-once per session, failures fail CLOSED, not cached)

    /// Verdict for the image behind `key`. `.safe` whenever the guard is
    /// inactive. When analysis cannot run (no data, decrypt failure, SCA
    /// throw) the result is `.analysisFailed` — FAIL CLOSED, the display
    /// surface keeps the image shielded — and is NOT cached, so a
    /// transient error can't permanently mark an image either way.
    func verdict(forKey key: String,
                 dataProvider: @escaping @concurrent @Sendable () async -> Data?) async -> SensitiveContentVerdict {
        guard isGuardActive else { return .safe }
        if let cached = verdicts[key] { return cached }
        if let running = inFlight[key] {
            guard let flagged = await running.value else { return .analysisFailed }
            return flagged ? .sensitive : .safe
        }
        let analyzer = self.analyzer
        let task = Task<Bool?, Never>(priority: .userInitiated) {
            guard let data = await dataProvider() else { return nil }
            return try? await analyzer.isSensitive(imageData: data)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        guard let result else { return .analysisFailed }
        let verdict: SensitiveContentVerdict = result ? .sensitive : .safe
        verdicts[key] = verdict
        return verdict
    }

    /// True when the image behind `key` may be shown WITHOUT its
    /// interstitial right now (safe, revealed by a verified adult, or guard
    /// inactive). Fullscreen surfaces that present raw pixels outside the
    /// SwiftUI shield overlay (QuickLook preview, NSWorkspace.open) MUST
    /// check this before presenting. Fail closed: pending or failed
    /// analysis blocks the display (USER QA, build 554 gallery wave).
    func allowsUnshieldedDisplay(forKey key: String,
                                 dataProvider: @escaping @Sendable () async -> Data?) async -> Bool {
        let verdict = await verdict(forKey: key, dataProvider: dataProvider)
        return !SensitiveShieldPresentation.decide(
            verdict: verdict,
            guardActive: isGuardActive,
            revealed: isRevealed(key),
            canReveal: canRevealSensitiveContent
        ).isShielded
    }

    // MARK: Reveal state ("Show Anyway", session-only, verified 18+ ONLY)

    /// Reveal affordances exist only for verified adults. Minors and
    /// undetermined users can never reveal a shielded image.
    var canRevealSensitiveContent: Bool { ageStatus.isAdultVerified }

    func isRevealed(_ key: String) -> Bool {
        revealedAllInSession || revealedKeys.contains(key)
    }

    /// No-op unless the user is a verified adult (defense in depth — the
    /// UI never offers the button to anyone else, but even a stray call
    /// can't punch through the policy).
    func reveal(_ key: String) {
        guard canRevealSensitiveContent else { return }
        revealedKeys.insert(key)
        galleryAnalysisFailedKeys.remove(key)
    }

    /// BULK reveal from a conversation / gallery block: a verified adult's
    /// single unblock reveals EVERY sensitive item in the session at once.
    /// Structural no-op for minors / undetermined users.
    func revealAll() {
        guard canRevealSensitiveContent else { return }
        revealedAllInSession = true
        galleryAnalysisFailedKeys.removeAll()
    }

    /// RE-GUARD (sca.reveal-reguard-on-return): a reveal is EPHEMERAL. Clear ALL
    /// session reveal state — per-item `revealedKeys` and the bulk
    /// `revealedAllInSession` flag — so sensitive content RE-BLURS. Called when
    /// the app returns from the background to the foreground, and when the user
    /// leaves and re-enters a conversation. Verdicts (the analysis cache) are
    /// intentionally KEPT so re-blurred items don't have to re-run SCA; only the
    /// user's "show anyway" decision is forgotten. Publishes so every shield /
    /// surface block re-renders blurred immediately.
    ///
    /// No-op (no publish) when nothing is revealed, so a transient scene churn
    /// that didn't reveal anything stays cheap.
    func reguardRevealedContent() {
        guard revealedAllInSession || !revealedKeys.isEmpty else { return }
        revealedAllInSession = false
        revealedKeys.removeAll()
    }

    // MARK: Gallery blur-OVERLAY seam (build 566 — not a baked bitmap)

    /// Overlay verdict for a gallery cell / slideshow item (build 566). Reads
    /// the SESSION verdict cache (analysis already ran via the gallery item's
    /// `ensureAnalyzed`) + reveal state. Pure cache read; never analyzes.
    func overlayVerdict(forGateKey key: String) -> SensitiveOverlayVerdict {
        guard isGuardActive else { return .none }
        if isRevealed(key) && canRevealSensitiveContent { return .none }
        switch verdicts[key] {
        case .sensitive:      return .shielded(isError: false)
        case .analysisFailed: return .shielded(isError: true)
        case .safe:           return .none
        case .none:
            // Fail CLOSED only if a prior analysis actually FAILED (retryable);
            // a not-yet-analyzed item shows no overlay until the verdict lands
            // (the item analyzes BEFORE handing the gallery the real pixels).
            return galleryAnalysisFailedKeys.contains(key) ? .shielded(isError: true) : .none
        }
    }

    /// Ensure the verdict for a gallery item is analyzed (populating the cache
    /// the overlay reads) WITHOUT baking blur. Records fail-closed keys so the
    /// overlay shields them even though `.analysisFailed` is never cached.
    /// Returns the resolved verdict.
    @discardableResult
    func ensureGalleryAnalyzed(
        key: String,
        dataProvider: @escaping @Sendable () async -> Data?
    ) async -> SensitiveContentVerdict {
        let v = await verdict(forKey: key, dataProvider: dataProvider)
        if v == .analysisFailed { galleryAnalysisFailedKeys.insert(key) }
        else { galleryAnalysisFailedKeys.remove(key) }
        logShieldDecision(key: key, verdict: v, presentation: SensitiveShieldPresentation.decide(
            verdict: v, guardActive: isGuardActive, revealed: isRevealed(key),
            canReveal: canRevealSensitiveContent,
            canRequestVerification: canRequestAgeVerificationFromShield))
        return v
    }

    /// The shared overlay controller for this guard (build 566). Reused so its
    /// `@ObservedObject` identity is stable; republishes when reveal / age state
    /// flips so the gallery un-blurs live.
    func sharedOverlayController() -> SensitiveOverlayController {
        if let existing = _overlayController { return existing }
        let controller = makeOverlayController()
        _overlayController = controller
        _overlayControllerCancellable = objectWillChange.sink { [weak controller] _ in
            Task { @MainActor in controller?.notifyChanged() }
        }
        return controller
    }

    private func makeOverlayController() -> SensitiveOverlayController {
        SensitiveOverlayController(
            overlayVerdict: { [weak self] key in self?.overlayVerdict(forGateKey: key) ?? .none },
            // Ari already gates the gallery decorator's diskCacheKey to nil while
            // guarded; the overlay disk gate mirrors "safe or revealed".
            diskPersistable: { [weak self] key in
                guard let self else { return true }
                if !self.isGuardActive { return true }
                if self.isRevealed(key) && self.canRevealSensitiveContent { return true }
                return self.verdicts[key] == .safe
            },
            canRevealKey: { [weak self] key in
                guard let self else { return false }
                return self.overlayVerdict(forGateKey: key).isShielded && self.canRevealSensitiveContent
            },
            canVerifyKey: { [weak self] key in
                guard let self else { return false }
                return self.overlayVerdict(forGateKey: key).isShielded && self.canRequestAgeVerificationFromShield
            },
            revealKey: { [weak self] key in self?.reveal(key) },
            revealAllAction: { [weak self] in self?.revealAll() },
            requestVerification: { [weak self] in await self?.requestAdultVerification() ?? false },
            isActive: { [weak self] in self?.isGuardActive ?? false }
        )
    }

    // MARK: Age verification

    /// Run the system age-range request (user-triggered from Settings).
    /// Persists REAL determinations only; failures keep the prior status so
    /// the user may retry. Returns the new adult flag.
    @discardableResult
    func requestAdultVerification() async -> Bool {
        if isAdultVerified { return true }
        let outcome = await ageVerifier.requestOutcome()
        if outcome.isDetermination {
            ageStatus = outcome.persistedStatus
            defaults.set(ageStatus.rawValue, forKey: Self.ageStatusDefaultsKey)
        }
        lastVerificationOutcome = outcome
        return isAdultVerified
    }

    /// User-facing message for the most recent verification attempt, or nil
    /// when verified (the toggle simply appears). Each failure mode is
    /// actionable and distinct (config vs not-available vs declined).
    var verificationFeedbackMessage: String? {
        guard let outcome = lastVerificationOutcome else { return nil }
        switch outcome {
        case .verifiedAdult:
            return nil
        case .notAdult:
            return "Your declared age range is under 18, so sensitive-content warnings stay on for this device."
        case .declined:
            return "You chose not to share your age range, so sensitive-content warnings stay on. You can verify any time from Settings."
        case .failed(.ageRangeNotAvailable):
            return "Your Apple Account doesn't have an age range available to share yet. Add one in Settings › [your name] › Personal Information › Age Range for Apps, then try again."
        case .failed(.configuration):
            return "Apple's age check couldn't run because this copy of Ari is missing its age-verification configuration. Please update the app — if that doesn't help, contact support."
        case .failed(.unavailable):
            return "Apple's age check isn't available on this device. It requires iOS 26.2 or later."
        case .failed(.noPresenter):
            return "The age check couldn't be shown. Close any open dialogs and try again."
        case .failed(.other):
            return "Apple's age check didn't finish. Check your connection and try again."
        }
    }

    func clearVerificationOutcome() {
        lastVerificationOutcome = nil
    }

    // MARK: Conversation-level shield (USER QA build 558 — ari.guards.convo-force-close)

    /// Debug / UI-test override forcing the open conversation to read as
    /// sensitive WITHOUT running SCA on real media — lets the iOS sim verify
    /// the blur-in-place flow deterministically. Inert in release builds.
    #if DEBUG
    @Published var forceConversationSensitiveForTesting = false
    #endif

    /// Stable shield key for a whole conversation (distinct namespace from
    /// per-image keys so a revealed conversation and a revealed image never
    /// collide).
    func conversationShieldKey(_ conversationID: UUID) -> String {
        "conversation:\(conversationID.uuidString)"
    }

    /// True when ANY of `keys` has ALREADY been analyzed as `.sensitive`
    /// (cache read only — never triggers analysis). The conversation-level
    /// shield uses this to decide whether to blur the whole conversation;
    /// the per-image shields keep analyzing media as it scrolls into view,
    /// so this flips on as soon as the first sensitive item is seen.
    func anySensitive(in keys: [String]) -> Bool {
        keys.contains { verdicts[$0] == .sensitive }
    }

    /// GALLERY-BYPASS GUARD (ari.guards.gallery-bypass-via-menu): true when a
    /// conversation is showing the sensitive cover UNREVEALED — exactly when a
    /// direct media-gallery open (cog/••• menu "View Media Gallery", a chat
    /// image tap that jumps to the gallery, the QA gallery scene) would expose
    /// sensitive media WITHOUT the user ever revealing. The cog/••• menu BUTTON
    /// itself stays reachable (build 569 navigation fix); only the gallery-OPEN
    /// ACTIONS consult this so they disappear/disable while covered.
    ///
    /// `flaggedSensitive` mirrors the conversation cover's own flag (any media
    /// analyzed sensitive, or the debug force override). Reuses the same
    /// guard-active + not-revealed test the conversation cover uses, so the menu
    /// gate and the on-screen cover are always consistent. Once a verified adult
    /// reveals (or the bypass is on), this returns false and the gallery opens.
    func conversationDirectMediaBlocked(
        conversationID: UUID,
        flaggedSensitive: Bool
    ) -> Bool {
        #if DEBUG
        // Under -AriSensitiveDebugFlagAll the analyzer flags EVERYTHING, so any
        // media conversation is sensitive even before per-item analysis has been
        // cached. Treat that as flagged so the gallery fail-closes the instant it
        // is reached (no scroll-in analysis window where it could leak) — mirrors
        // the real-world guarantee: guard active + analyzer would flag ⇒ block.
        let flagged = flaggedSensitive
            || forceConversationSensitiveForTesting
            || (Self.isDebugFlagAllActive && !(isAdultBypassEnabled && isAdultVerified))
        let active = isGuardActive
            || (forceConversationSensitiveForTesting && !(isAdultBypassEnabled && isAdultVerified))
        #else
        let flagged = flaggedSensitive
        let active = isGuardActive
        #endif
        guard active, flagged else { return false }
        return !isRevealed(conversationShieldKey(conversationID))
    }

    /// How a flagged conversation should be presented. Pre-558 a private
    /// conversation that contained sensitive content FORCE-CLOSED on open
    /// (navigation popped back to a regular conversation) when the user's age
    /// was undetermined. The required behavior: NEVER close — blur the
    /// conversation IN PLACE with an explanation, give a verified adult an
    /// unblur, and an undetermined adult a "Verify Age" affordance. A revealed
    /// (or bypass-enabled verified) adult sees `.none`.
    ///
    /// `flaggedSensitive` is supplied by the caller (true when any media in
    /// the conversation analyzed sensitive, or the debug override is set).
    func conversationPresentation(
        conversationID: UUID,
        flaggedSensitive: Bool
    ) -> SensitiveShieldPresentation {
        #if DEBUG
        let forced = forceConversationSensitiveForTesting
        let flagged = flaggedSensitive || forced
        // The debug override also forces the guard active so the blur-in-place
        // flow is verifiable even when the sim's SCA policy is off.
        let active = isGuardActive || (forced && !(isAdultBypassEnabled && isAdultVerified))
        #else
        let flagged = flaggedSensitive
        let active = isGuardActive
        #endif
        guard active, flagged else { return .none }
        let key = conversationShieldKey(conversationID)
        return SensitiveShieldPresentation.decide(
            verdict: .sensitive,
            guardActive: active,
            revealed: isRevealed(key),
            canReveal: canRevealSensitiveContent,
            canRequestVerification: canRequestAgeVerificationFromShield
        )
    }
}

// MARK: - SensitiveContentPolicy conformance (shared MediaStream component)

/// Adapts Ari's age-verification guard to the MediaStream `SensitiveContentPolicy`
/// seam so the shared SwiftUI shield / full-screen block consume the SAME
/// policy object Enter Space injects. Age verification (Declared Age Range)
/// stays app-side; only the presentation + decision logic are shared.
extension SensitiveMediaGuard: SensitiveContentPolicy {
    /// Maps the protocol's `canReveal` to Ari's verified-adult gate.
    var canReveal: Bool { canRevealSensitiveContent }
    /// Maps the protocol's verify-age-from-shield seam to Ari's gate.
    var canRequestVerificationFromShield: Bool { canRequestAgeVerificationFromShield }
}

/// Fixed-answer verifier for tests, previews, and inert default instances.
struct StaticAgeVerifier: AdultAgeVerifying {
    let outcome: AriAgeVerificationOutcome
    let isAvailable: Bool

    @MainActor func requestOutcome() async -> AriAgeVerificationOutcome { outcome }
}

// MARK: - Shield view modifiers (shared MediaStream component)
//
// Ari's per-image shield and full-conversation block now delegate to the
// UNIFIED SwiftUI components in MediaStream (sensitiveContentShield /
// sensitiveSurfaceBlock). The old Ari-local SensitiveContentShieldModifier and
// ConversationSensitiveShieldModifier (which duplicated the decision table and
// rendered a separate card) are DELETED — both apps now present identically.

extension View {
    /// Guards this image view with the shared sensitive-content interstitial.
    /// `key` must be stable per image (URL string); `dataProvider` supplies the
    /// PLAINTEXT image bytes and only runs when the guard is active.
    func sensitiveContentShield(key: String,
                                cornerRadius: CGFloat = 20,
                                dataProvider: @escaping @Sendable () async -> Data?) -> some View {
        sensitiveContentShield(key: key,
                               policy: SensitiveMediaGuard.shared,
                               cornerRadius: cornerRadius,
                               compact: false,
                               dataProvider: dataProvider)
    }

    /// Full-screen conversation block (USER QA build 558 — convo-force-close /
    /// convo-blur-cohesion). Delegates to the shared `sensitiveSurfaceBlock`,
    /// which covers the FULL screen (under nav + input) and stays put with no
    /// auto-dismiss; a verified adult's single reveal bulk-unblocks the whole
    /// conversation. `flaggedSensitive` is true when any media analyzed
    /// sensitive (or the debug override is set).
    @MainActor
    func conversationSensitiveShield(conversationID: UUID,
                                     flaggedSensitive: Bool,
                                     topInteractivePassthrough: CGFloat = 0) -> some View {
        // Honor Ari's #if DEBUG force-sensitive override exactly as the old
        // conversationPresentation did, so the iOS-sim blur-in-place flow stays
        // deterministic.
        let center = SensitiveMediaGuard.shared
        #if DEBUG
        let flagged = flaggedSensitive || center.forceConversationSensitiveForTesting
        #else
        let flagged = flaggedSensitive
        #endif
        // ari.guards.convo-blur-cohesion: pass the custom header bar's hit
        // region (header height + top safe-area inset) so the cover draws
        // full-bleed under the bar but leaves those buttons tappable — the
        // user can navigate to a different conversation themselves.
        //
        // Ari IS a conversation host, so (unlike the generic MediaStream
        // default) it passes conversation-specific copy.
        // ari.guards.convo-cover-navigation: whether the shared block is
        // actually presenting a cover right now (guard active + flagged + not
        // revealed). Used to surface a queryable `chat.sensitiveCover` marker so
        // the XCUITest asserts the cover is shown WHILE it taps the header nav
        // buttons over it (proving the buttons are live over a real cover, not
        // an absent one).
        let coverShown = center.isGuardActive
            && flagged
            && !center.isRevealed(center.conversationShieldKey(conversationID))
        return sensitiveSurfaceBlock(
            blockKey: center.conversationShieldKey(conversationID),
            policy: center,
            flaggedSensitive: flagged,
            topInteractivePassthrough: topInteractivePassthrough,
            copy: SensitiveBlockCopy(
                title: "Sensitive Content",
                revealMessage: "This conversation contains sensitive content. Tap Reveal to view it.",
                verifyMessage: "Blurred: sensitive content. Verify your age in Settings to reveal it.",
                lockedMessage: "This conversation contains sensitive content and can't be revealed on this account."
            )
        )
        // A 1pt, non-hit-testing a11y marker pinned to the top so the UI test can
        // query `chat.sensitiveCover` to confirm the blur is up. It must NOT
        // intercept touches (the header nav buttons live above the cover).
        .overlay(alignment: .top) {
            if coverShown {
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("chat.sensitiveCover")
                    .accessibilityLabel("Sensitive content cover shown")
            }
        }
    }
}

// MARK: - Settings rows (shared by the iOS Form and macOS card layouts)

/// "Index Image Contents" Spotlight toggle (Feature: visual media indexing).
struct VisualIndexingSettingsRows: View {
    @State private var indexImages = ConversationSpotlightIndexer.shared.isVisualIndexingEnabled

    var body: some View {
        Toggle(isOn: Binding(
            get: { indexImages },
            set: { newValue in
                indexImages = newValue
                ConversationSpotlightIndexer.shared.setVisualIndexingEnabled(newValue)
            }
        )) {
            HStack {
                Image(systemName: "photo.badge.checkmark")
                    .foregroundColor(.blue)
                Text("Index Image Contents")
            }
        }

        Text("Lets Spotlight find conversations by the text and objects in their images. Analysis happens on-device. Private conversations and Fortress Mode sessions are never indexed; turning this off removes all image-derived data from search.")
            .font(.caption)
            .foregroundColor(.secondary)
    }
}

/// Sensitive-content guard status + 18+ bypass controls.
struct SensitiveContentSettingsRows: View {
    @ObservedObject private var center = SensitiveMediaGuard.shared
    @State private var showFeedbackAlert = false
    @State private var isRequestingVerification = false

    var body: some View {
        if center.isAnalysisAvailable {
            HStack {
                Image(systemName: "eye.slash")
                    .foregroundColor(.purple)
                Text("Sensitive images are blurred until you choose to view them.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if center.isAdultVerified {
                Toggle(isOn: Binding(
                    get: { center.isAdultBypassEnabled },
                    set: { center.setAdultBypassEnabled($0) }
                )) {
                    HStack {
                        Image(systemName: "checkmark.shield")
                            .foregroundColor(.green)
                        Text("Skip Sensitive Content Warnings (18+)")
                    }
                }
                Text("Verified 18+. Images are shown without warnings while this is on.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else if center.canOfferVerification {
                Button {
                    guard !isRequestingVerification else { return }
                    isRequestingVerification = true
                    Task {
                        await center.requestAdultVerification()
                        isRequestingVerification = false
                        showFeedbackAlert = center.verificationFeedbackMessage != nil
                    }
                } label: {
                    HStack {
                        Image(systemName: "person.badge.shield.checkmark")
                            .foregroundColor(.blue)
                        Text("Verify Age (18+)…")
                        Spacer()
                        if isRequestingVerification { ProgressView().controlSize(.small) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isRequestingVerification)
                Text("Verifying 18+ via your Apple Account's age range lets you reveal blurred images (\"Show Anyway\") and optionally skip warnings entirely. You can re-request sharing any time.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                .alert("Age Verification", isPresented: $showFeedbackAlert) {
                    Button("OK") { center.clearVerificationOutcome() }
                } message: {
                    Text(center.verificationFeedbackMessage ?? "")
                }
            }
        } else {
            HStack {
                Image(systemName: "eye.slash")
                    .foregroundColor(.gray)
                Text("Turn on Sensitive Content Warning in Settings › Privacy & Security to blur sensitive images before they appear in chats.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
