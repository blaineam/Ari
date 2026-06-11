//
//  SensitiveContentGuard.swift
//  Ari
//
//  Sensitive-content interstitials for chat media: every image Ari displays
//  (user-attached, AI-generated, incoming/remote) is checked with the system
//  SensitiveContentAnalysis framework BEFORE it is shown. Flagged images are
//  covered by a blurred interstitial with an explicit "Show Anyway" action.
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
//    • SCA active + image flagged → blurred interstitial w/ "Show Anyway".
//      Reveals are per-image and session-only — never persisted.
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

    func isSensitive(imageData: Data) async throws -> Bool {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOpts),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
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

    /// Per-image session verdicts (true = flagged). Never persisted.
    private(set) var verdicts: [String: Bool] = [:]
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
    /// and the platform can run the request (never on macOS).
    var canOfferVerification: Bool {
        !isAdultVerified && ageVerifier.isAvailable
    }

    // MARK: Verdicts (analyze-once per session, failures not cached)

    /// Whether the image behind `key` is sensitive. `false` whenever the
    /// guard is inactive. Analysis failures return `false` and are NOT
    /// cached, so a transient error can't permanently mark an image either
    /// way.
    func verdict(forKey key: String,
                 dataProvider: @escaping @Sendable () async -> Data?) async -> Bool {
        guard isGuardActive else { return false }
        if let cached = verdicts[key] { return cached }
        if let running = inFlight[key] {
            return await running.value ?? false
        }
        let analyzer = self.analyzer
        let task = Task<Bool?, Never>(priority: .userInitiated) {
            guard let data = await dataProvider() else { return nil }
            return try? await analyzer.isSensitive(imageData: data)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if let result {
            verdicts[key] = result
            return result
        }
        return false
    }

    // MARK: Reveal state ("Show Anyway", session-only)

    func isRevealed(_ key: String) -> Bool { revealedKeys.contains(key) }

    func reveal(_ key: String) { revealedKeys.insert(key) }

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
    @State private var isFlagged = false

    private var isShielded: Bool {
        isFlagged && center.isGuardActive && !center.isRevealed(key)
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if isShielded {
                    shield
                }
            }
            .task(id: TaskKey(key: key, guardActive: center.isGuardActive)) {
                guard center.isGuardActive else {
                    isFlagged = false
                    return
                }
                isFlagged = await center.verdict(forKey: key, dataProvider: dataProvider)
            }
    }

    /// Blurred interstitial covering the image until "Show Anyway".
    private var shield: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(.ultraThinMaterial)
            VStack(spacing: 6) {
                Image(systemName: "eye.slash.fill")
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text("Sensitive Content")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Button("Show Anyway") {
                    center.reveal(key)
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(8)
        }
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
        // Swallow taps so the underlying open-preview gesture can't fire
        // while the interstitial is up.
        .onTapGesture {}
    }

    /// Re-runs the analysis task when the key OR the guard policy changes
    /// (e.g. the user toggles the 18+ bypass while this view is visible).
    private struct TaskKey: Equatable, Hashable {
        let key: String
        let guardActive: Bool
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
                        Text("Verify Age to Allow Skipping Warnings…")
                        Spacer()
                        if isRequestingVerification { ProgressView().controlSize(.small) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isRequestingVerification)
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
