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
import ImageIO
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

    var isAnalysisActive: Bool {
        analyzer.analysisPolicy != .disabled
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
            @unknown default:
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

// MARK: - Verdict + shield presentation policy (pure, unit-tested)

/// Outcome of analyzing one image.
enum SensitiveContentVerdict: Equatable, Sendable {
    /// Analysis ran and the image is fine (or the guard is inactive).
    case safe
    /// Analysis ran and flagged the image.
    case sensitive
    /// Analysis could NOT run (unreadable data, decrypt failure, SCA
    /// error). FAIL CLOSED: treated as flagged. Never cached, so a later
    /// attempt re-runs the analysis.
    case analysisFailed
}

/// What the shield overlay should render for a given verdict + policy
/// state. Pure decision table so the minor/unknown/adult matrix is
/// unit-testable without SwiftUI.
enum SensitiveShieldPresentation: Equatable {
    /// Image shown normally (safe, revealed, or guard inactive/pending).
    case none
    /// Blur, "Sensitive Content", NO reveal affordance (verified minor, or
    /// undetermined where verification can't run — e.g. macOS).
    case sensitiveNoReveal
    /// Blur, "Sensitive Content", "Show Anyway" (verified 18+ only).
    case sensitiveWithReveal
    /// Blur, "Sensitive Content", "Verify Age to Reveal" (age UNDETERMINED
    /// and the Declared Age Range request can run — USER QA build 557: an
    /// adult whose age was never shared was structurally locked out).
    case sensitiveVerifyAge
    /// Analysis failed; fail closed with NO reveal (minor/can't verify).
    case errorNoReveal
    /// Analysis failed; error-state card with manual reveal (verified 18+).
    case errorWithReveal
    /// Analysis failed; fail closed, but the undetermined user may verify.
    case errorVerifyAge

    var showsRevealButton: Bool {
        self == .sensitiveWithReveal || self == .errorWithReveal
    }

    /// "Verify Age to Reveal" affordance — never an actual reveal; it only
    /// launches the system Declared Age Range sheet. Verified 18+ unlocks
    /// the normal Show Anyway path; minor/declined/error stays locked.
    var showsVerifyAgeButton: Bool {
        self == .sensitiveVerifyAge || self == .errorVerifyAge
    }

    var isShielded: Bool { self != .none }

    /// THE reveal-policy gate: only a verified-18+ user ever gets a reveal
    /// affordance. A verified minor gets blur with no way through. An
    /// UNDETERMINED user gets no reveal either, but — when the platform can
    /// run the Declared Age Range request — a "Verify Age to Reveal"
    /// affordance that invokes the system sheet. Errors fail closed.
    static func decide(
        verdict: SensitiveContentVerdict?,
        guardActive: Bool,
        revealed: Bool,
        canReveal: Bool,
        canRequestVerification: Bool = false
    ) -> SensitiveShieldPresentation {
        guard guardActive, let verdict else { return .none }
        switch verdict {
        case .safe:
            return .none
        case .sensitive:
            if revealed && canReveal { return .none }
            if canReveal { return .sensitiveWithReveal }
            return canRequestVerification ? .sensitiveVerifyAge : .sensitiveNoReveal
        case .analysisFailed:
            if revealed && canReveal { return .none }
            if canReveal { return .errorWithReveal }
            return canRequestVerification ? .errorVerifyAge : .errorNoReveal
        }
    }
}

// MARK: - Guard center (policy + verdict cache + reveal state)

/// Central policy object for sensitive-content interstitials. All display
/// surfaces consult this one instance so the policy lives in exactly one
/// place. Verdicts and reveals are SESSION-ONLY (memory) — analysis results
/// for displayed media are never persisted.
@MainActor
final class SensitiveMediaGuard: ObservableObject {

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
    @Published private(set) var ageStatus: AriAgeStatus
    /// Outcome of the most recent verification attempt (drives the settings
    /// alert so failures are never silent). Cleared by the UI.
    @Published var lastVerificationOutcome: AriAgeVerificationOutcome?

    static func makeDefault() -> SensitiveMediaGuard {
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
    var isGuardActive: Bool {
        analyzer.isAnalysisActive && !(isAdultBypassEnabled && isAdultVerified)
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

    // MARK: Verdicts (analyze-once per session, failures fail CLOSED, not cached)

    /// Verdict for the image behind `key`. `.safe` whenever the guard is
    /// inactive. When analysis cannot run (no data, decrypt failure, SCA
    /// throw) the result is `.analysisFailed` — FAIL CLOSED, the display
    /// surface keeps the image shielded — and is NOT cached, so a
    /// transient error can't permanently mark an image either way.
    func verdict(forKey key: String,
                 dataProvider: @escaping @Sendable () async -> Data?) async -> SensitiveContentVerdict {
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

    func isRevealed(_ key: String) -> Bool { revealedKeys.contains(key) }

    /// No-op unless the user is a verified adult (defense in depth — the
    /// UI never offers the button to anyone else, but even a stray call
    /// can't punch through the policy).
    func reveal(_ key: String) {
        guard canRevealSensitiveContent else { return }
        revealedKeys.insert(key)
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

/// Fixed-answer verifier for tests, previews, and inert default instances.
struct StaticAgeVerifier: AdultAgeVerifying {
    let outcome: AriAgeVerificationOutcome
    let isAvailable: Bool

    @MainActor func requestOutcome() async -> AriAgeVerificationOutcome { outcome }
}

// MARK: - Shield view modifier (blurred interstitial + "Show Anyway")

extension View {
    /// Guards this image view with a sensitive-content interstitial. `key`
    /// must be stable per image (URL string); `dataProvider` supplies the
    /// PLAINTEXT image bytes and only runs when the guard is active.
    func sensitiveContentShield(key: String,
                                cornerRadius: CGFloat = 20,
                                dataProvider: @escaping @Sendable () async -> Data?) -> some View {
        modifier(SensitiveContentShieldModifier(key: key,
                                                cornerRadius: cornerRadius,
                                                dataProvider: dataProvider))
    }
}

struct SensitiveContentShieldModifier: ViewModifier {
    let key: String
    let cornerRadius: CGFloat
    let dataProvider: @Sendable () async -> Data?

    @ObservedObject private var center = SensitiveMediaGuard.shared
    @State private var verdict: SensitiveContentVerdict?
    @State private var isRequestingVerification = false
    @State private var showVerificationFeedback = false

    private var presentation: SensitiveShieldPresentation {
        SensitiveShieldPresentation.decide(
            verdict: verdict,
            guardActive: center.isGuardActive,
            revealed: center.isRevealed(key),
            canReveal: center.canRevealSensitiveContent,
            canRequestVerification: center.canRequestAgeVerificationFromShield
        )
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                let presentation = self.presentation
                if presentation.isShielded {
                    shield(for: presentation)
                }
            }
            .task(id: TaskKey(key: key, guardActive: center.isGuardActive)) {
                guard center.isGuardActive else {
                    verdict = nil
                    return
                }
                verdict = await center.verdict(forKey: key, dataProvider: dataProvider)
            }
    }

    /// Blurred interstitial covering the image. The reveal button exists
    /// ONLY for verified 18+ users (SensitiveShieldPresentation policy);
    /// analysis failures show an error card and stay closed for everyone
    /// else.
    private func shield(for presentation: SensitiveShieldPresentation) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(.ultraThinMaterial)
            VStack(spacing: 6) {
                Image(systemName: isErrorState(presentation)
                      ? "exclamationmark.triangle.fill" : "eye.slash.fill")
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text(shieldTitle(for: presentation))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                if presentation.showsRevealButton {
                    Button("Show Anyway") {
                        center.reveal(key)
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if presentation.showsVerifyAgeButton {
                    // One-line explanation so the locked state isn't
                    // mysterious (USER QA build 557), then the system
                    // Declared Age Range sheet. Verified 18+ swaps this
                    // for the normal "Show Anyway"; minor/declined/error
                    // stays locked (and failures are never persisted).
                    Text("Age not verified — verify to enable reveal")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        requestVerification()
                    } label: {
                        if isRequestingVerification {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Verify Age to Reveal")
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRequestingVerification)
                }
            }
            .padding(8)
        }
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
        // Swallow taps so the underlying open-preview gesture can't fire
        // while the interstitial is up.
        .onTapGesture {}
        .alert("Age Verification", isPresented: $showVerificationFeedback) {
            Button("OK") { center.clearVerificationOutcome() }
        } message: {
            Text(center.verificationFeedbackMessage ?? "")
        }
    }

    /// Launch the system age-range sheet from the blur card. Success flips
    /// the published ageStatus → the presentation recomputes to the normal
    /// "Show Anyway" card. Anything else surfaces the same actionable
    /// feedback messages the settings row uses.
    private func requestVerification() {
        guard !isRequestingVerification else { return }
        isRequestingVerification = true
        Task {
            let verified = await center.requestAdultVerification()
            isRequestingVerification = false
            if !verified {
                showVerificationFeedback = center.verificationFeedbackMessage != nil
            } else {
                center.clearVerificationOutcome()
            }
        }
    }

    private func isErrorState(_ presentation: SensitiveShieldPresentation) -> Bool {
        presentation == .errorWithReveal || presentation == .errorNoReveal
            || presentation == .errorVerifyAge
    }

    private func shieldTitle(for presentation: SensitiveShieldPresentation) -> String {
        isErrorState(presentation) ? "Couldn't Check Image" : "Sensitive Content"
    }

    /// Re-runs the analysis task when the key OR the guard policy changes
    /// (e.g. the user toggles the 18+ bypass while this view is visible).
    private struct TaskKey: Equatable, Hashable {
        let key: String
        let guardActive: Bool
    }
}

// MARK: - Conversation-level shield (USER QA build 558 — ari.guards.convo-force-close)

extension View {
    /// Blurs an entire OPEN conversation in place when it is flagged
    /// sensitive and the viewer can't reveal — instead of force-closing it
    /// (the pre-558 bug, where a private conversation popped back to a
    /// regular one when the user's age was undetermined). `flaggedSensitive`
    /// is true when any media in the conversation analyzed sensitive.
    func conversationSensitiveShield(conversationID: UUID,
                                     flaggedSensitive: Bool) -> some View {
        modifier(ConversationSensitiveShieldModifier(
            conversationID: conversationID,
            flaggedSensitive: flaggedSensitive
        ))
    }
}

struct ConversationSensitiveShieldModifier: ViewModifier {
    let conversationID: UUID
    let flaggedSensitive: Bool

    @ObservedObject private var center = SensitiveMediaGuard.shared
    @State private var isRequestingVerification = false
    @State private var showVerificationFeedback = false

    private var presentation: SensitiveShieldPresentation {
        center.conversationPresentation(
            conversationID: conversationID,
            flaggedSensitive: flaggedSensitive
        )
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                let presentation = self.presentation
                if presentation.isShielded {
                    shield(for: presentation)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: presentation)
    }

    private var key: String { center.conversationShieldKey(conversationID) }

    /// Full-area blurred interstitial. The conversation view STAYS on screen
    /// (no navigation pop). Verified adults get "Show Anyway"; an undetermined
    /// adult gets "Verify Age to Reveal"; a verified minor gets blur with no
    /// way through. Auto-unblur for a verified adult with the bypass on is
    /// handled upstream by `isGuardActive` (the guard goes inactive, so the
    /// presentation is `.none`).
    private func shield(for presentation: SensitiveShieldPresentation) -> some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "eye.slash.fill")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                Text("Sensitive Content")
                    .font(.headline)
                Text(explanation(for: presentation))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                if presentation.showsRevealButton {
                    Button {
                        center.reveal(key)
                    } label: {
                        Label("Reveal", systemImage: "eye.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
                if presentation.showsVerifyAgeButton {
                    Button {
                        requestVerification()
                    } label: {
                        if isRequestingVerification {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Verify Your Age in Settings", systemImage: "person.badge.shield.checkmark")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(isRequestingVerification)
                }
            }
            .padding(20)
        }
        // Swallow taps so the (blurred) conversation underneath can't be
        // interacted with while shielded.
        .contentShape(Rectangle())
        .onTapGesture {}
        .alert("Age Verification", isPresented: $showVerificationFeedback) {
            Button("OK") { center.clearVerificationOutcome() }
        } message: {
            Text(center.verificationFeedbackMessage ?? "")
        }
    }

    private func explanation(for presentation: SensitiveShieldPresentation) -> String {
        if presentation.showsRevealButton {
            return "This conversation contains sensitive content. Tap Reveal to view it."
        }
        if presentation.showsVerifyAgeButton {
            return "Blurred: sensitive content. Verify your age in Settings to reveal it."
        }
        // Verified minor (or platform can't verify): blur with no way through.
        return "This conversation contains sensitive content and can't be revealed on this account."
    }

    private func requestVerification() {
        guard !isRequestingVerification else { return }
        isRequestingVerification = true
        Task {
            let verified = await center.requestAdultVerification()
            isRequestingVerification = false
            if !verified {
                showVerificationFeedback = center.verificationFeedbackMessage != nil
            } else {
                center.clearVerificationOutcome()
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
