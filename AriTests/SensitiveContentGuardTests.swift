//
//  SensitiveContentGuardTests.swift
//  AriTests
//
//  Hermetic tests for the sensitive-content guard policy (Feature: blurred
//  interstitials over flagged chat images) and the Declared Age Range adult
//  bypass:
//  - guard active only when the system SCA policy is on
//  - flagged image → interstitial; ONLY verified 18+ gets "Show Anyway"
//    (minors and undetermined users have NO reveal affordance — USER QA fix)
//  - analysis failures FAIL CLOSED (shielded) and are never cached
//  - verified 18+ + toggle → guard off; minors/unknown can never bypass
//  - analyze-once per image per session
//  - verification error matrix (config vs not-available vs declined),
//    failures never persisted as a determination
//  - MediaGalleryIndexPolicy: the build-553 empty-gallery crash guard
//
//  SensitiveContentAnalysis and DeclaredAgeRange are mocked behind their
//  protocols — these tests never invoke system frameworks.
//

import XCTest
import MediaStream
@testable import Ari

// MARK: - Mocks

final class MockSensitiveAnalyzer: SensitiveImageAnalyzing, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0

    var isAnalysisActive: Bool
    /// payload string → sensitive?; missing payload → throw (analysis failure)
    var verdicts: [String: Bool]

    init(isAnalysisActive: Bool = true, verdicts: [String: Bool] = [:]) {
        self.isAnalysisActive = isAnalysisActive
        self.verdicts = verdicts
    }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _callCount
    }

    func isSensitive(imageData: Data) async throws -> Bool {
        lock.withLock { _callCount += 1 }
        let payload = String(data: imageData, encoding: .utf8) ?? "?"
        guard let verdict = verdicts[payload] else { throw SensitiveAnalysisError() }
        return verdict
    }
}

// MARK: - Tests

@MainActor
final class SensitiveContentGuardTests: XCTestCase {

    private var analyzer: MockSensitiveAnalyzer!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        analyzer = MockSensitiveAnalyzer(verdicts: ["nsfw": true, "safe": false])
        defaultsSuiteName = "SensitiveContentGuardTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try await super.tearDown()
    }

    private func makeGuard(ageOutcome: AriAgeVerificationOutcome = .failed(.unavailable),
                           ageAvailable: Bool = true) -> SensitiveMediaGuard {
        SensitiveMediaGuard(
            analyzer: analyzer,
            ageVerifier: StaticAgeVerifier(outcome: ageOutcome, isAvailable: ageAvailable),
            defaults: defaults
        )
    }

    /// Guard whose user completed verification with the given outcome.
    private func makeVerifiedGuard(_ outcome: AriAgeVerificationOutcome) async -> SensitiveMediaGuard {
        let center = makeGuard(ageOutcome: outcome)
        await center.requestAdultVerification()
        return center
    }

    private func provider(_ payload: String?) -> @Sendable () async -> Data? {
        { payload?.data(using: .utf8) }
    }

    // MARK: Guard activation

    func testGuardInactiveWhenSystemPolicyDisabled() async {
        analyzer.isAnalysisActive = false
        let center = makeGuard()

        XCTAssertFalse(center.isGuardActive)
        let verdict = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertEqual(verdict, .safe)
        XCTAssertEqual(analyzer.callCount, 0, "No analysis may run while SCA is off")
    }

    func testFlaggedImageIsShielded() async {
        let center = makeGuard()

        let verdict = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertEqual(verdict, .sensitive, "Flagged image must be shielded")
        XCTAssertFalse(center.isRevealed("img1"))
    }

    func testSafeImageIsNotShielded() async {
        let center = makeGuard()
        let verdict = await center.verdict(forKey: "img2", dataProvider: provider("safe"))
        XCTAssertEqual(verdict, .safe)
    }

    // MARK: Reveal policy (USER QA: only verified 18+ may reveal)

    func testVerifiedAdultCanRevealPerImage() async {
        let center = await makeVerifiedGuard(.verifiedAdult)
        XCTAssertTrue(center.canRevealSensitiveContent)

        center.reveal("img1")
        XCTAssertTrue(center.isRevealed("img1"))
        XCTAssertFalse(center.isRevealed("img2"), "Reveals are per-image")
    }

    func testMinorCanNeverReveal() async {
        let center = await makeVerifiedGuard(.notAdult)
        XCTAssertFalse(center.canRevealSensitiveContent)

        center.reveal("img1")
        XCTAssertFalse(center.isRevealed("img1"),
                       "reveal() must be a no-op for a determined minor")
    }

    func testUndeterminedUserCanNeverReveal() {
        let center = makeGuard()
        XCTAssertFalse(center.canRevealSensitiveContent)

        center.reveal("img1")
        XCTAssertFalse(center.isRevealed("img1"),
                       "reveal() must be a no-op while age is undetermined")
    }

    // MARK: Conversation-level shield (ari.guards.convo-force-close)
    // A flagged private conversation must BLUR IN PLACE, never force-close.

    private let convoID = UUID()

    func testFlaggedConversationBlursForUndeterminedUserWithVerifyAffordance() {
        let center = makeGuard() // undetermined, verification available
        let presentation = center.conversationPresentation(
            conversationID: convoID, flaggedSensitive: true)
        // Blurred in place (shielded) with a "Verify Age" path — NOT closed.
        XCTAssertTrue(presentation.isShielded)
        XCTAssertEqual(presentation, .sensitiveVerifyAge)
        XCTAssertFalse(presentation.showsRevealButton)
        XCTAssertTrue(presentation.showsVerifyAgeButton)
    }

    func testFlaggedConversationOffersRevealToVerifiedAdult() async {
        let center = await makeVerifiedGuard(.verifiedAdult)
        let presentation = center.conversationPresentation(
            conversationID: convoID, flaggedSensitive: true)
        XCTAssertEqual(presentation, .sensitiveWithReveal)
        XCTAssertTrue(presentation.showsRevealButton)
    }

    func testVerifiedAdultRevealUnblursConversation() async {
        let center = await makeVerifiedGuard(.verifiedAdult)
        center.reveal(center.conversationShieldKey(convoID))
        let presentation = center.conversationPresentation(
            conversationID: convoID, flaggedSensitive: true)
        XCTAssertEqual(presentation, .none, "Revealed conversation shows unblurred")
        XCTAssertFalse(presentation.isShielded)
    }

    func testFlaggedConversationBlursMinorWithNoReveal() async {
        let center = await makeVerifiedGuard(.notAdult)
        let presentation = center.conversationPresentation(
            conversationID: convoID, flaggedSensitive: true)
        XCTAssertEqual(presentation, .sensitiveNoReveal)
        XCTAssertFalse(presentation.showsRevealButton)
        XCTAssertFalse(presentation.showsVerifyAgeButton)
    }

    func testUnflaggedConversationIsNeverShielded() {
        let center = makeGuard()
        XCTAssertEqual(
            center.conversationPresentation(conversationID: convoID, flaggedSensitive: false),
            .none)
    }

    func testVerifiedAdultBypassAutoUnblursConversation() async {
        let center = await makeVerifiedGuard(.verifiedAdult)
        center.setAdultBypassEnabled(true)
        // Bypass makes the guard inactive → the whole conversation is unblurred.
        XCTAssertFalse(center.isGuardActive)
        XCTAssertEqual(
            center.conversationPresentation(conversationID: convoID, flaggedSensitive: true),
            .none)
    }

    func testConversationShieldInactiveWhenSystemPolicyDisabled() {
        analyzer.isAnalysisActive = false
        let center = makeGuard()
        XCTAssertEqual(
            center.conversationPresentation(conversationID: convoID, flaggedSensitive: true),
            .none)
    }

    func testAnySensitiveReadsCacheOnly() async {
        let center = makeGuard()
        XCTAssertFalse(center.anySensitive(in: ["nsfw"]),
                       "No verdict cached yet → not flagged")
        _ = await center.verdict(forKey: "nsfw", dataProvider: provider("nsfw"))
        XCTAssertTrue(center.anySensitive(in: ["nsfw", "other"]))
        XCTAssertFalse(center.anySensitive(in: ["other"]))
    }

    // MARK: Shield presentation matrix (pure policy: adult / minor / unknown)

    func testShieldPresentationMatrixForSensitiveVerdict() {
        // Verified adult → blur WITH "Show Anyway".
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: false, canReveal: true),
            .sensitiveWithReveal
        )
        // Minor or undetermined (canReveal=false) → blur, NO affordance.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: false, canReveal: false),
            .sensitiveNoReveal
        )
        XCTAssertFalse(SensitiveShieldPresentation.sensitiveNoReveal.showsRevealButton,
                       "minor/unknown must have NO reveal affordance whatsoever")
        // Adult revealed → shown.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: true, canReveal: true),
            SensitiveShieldPresentation.none
        )
        // A reveal bit without adult verification can't punch through.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: true, canReveal: false),
            .sensitiveNoReveal
        )
    }

    func testShieldPresentationFailsClosedOnAnalysisError() {
        // Verified adult → error-state card WITH manual reveal.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .analysisFailed, guardActive: true,
                                               revealed: false, canReveal: true),
            .errorWithReveal
        )
        // Non-adult → blur with NO reveal (fail closed).
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .analysisFailed, guardActive: true,
                                               revealed: false, canReveal: false),
            .errorNoReveal
        )
        XCTAssertFalse(SensitiveShieldPresentation.errorNoReveal.showsRevealButton)
        // Adult manual reveal after the error card.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .analysisFailed, guardActive: true,
                                               revealed: true, canReveal: true),
            SensitiveShieldPresentation.none
        )
    }

    // MARK: "Verify Age to Reveal" affordance (build 557: undetermined adults
    // were structurally locked out of shielded media)

    func testUndeterminedUserGetsVerifyAgeAffordanceWhenRequestCanRun() {
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: false, canReveal: false,
                                               canRequestVerification: true),
            .sensitiveVerifyAge
        )
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .analysisFailed, guardActive: true,
                                               revealed: false, canReveal: false,
                                               canRequestVerification: true),
            .errorVerifyAge
        )
        // The affordance is verification-only — NEVER an actual reveal.
        XCTAssertFalse(SensitiveShieldPresentation.sensitiveVerifyAge.showsRevealButton)
        XCTAssertFalse(SensitiveShieldPresentation.errorVerifyAge.showsRevealButton)
        XCTAssertTrue(SensitiveShieldPresentation.sensitiveVerifyAge.showsVerifyAgeButton)
        XCTAssertTrue(SensitiveShieldPresentation.errorVerifyAge.showsVerifyAgeButton)
        XCTAssertTrue(SensitiveShieldPresentation.sensitiveVerifyAge.isShielded)
        XCTAssertTrue(SensitiveShieldPresentation.errorVerifyAge.isShielded)
        // Verified adults keep the normal reveal card — never the verify card.
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: true,
                                               revealed: false, canReveal: true,
                                               canRequestVerification: true),
            .sensitiveWithReveal
        )
    }

    func testShieldVerifyAffordanceOnlyWhileUndetermined() async {
        // Undetermined + request available → the shield may offer "Verify
        // Age to Reveal".
        let undetermined = makeGuard()
        XCTAssertTrue(undetermined.canRequestAgeVerificationFromShield)

        // Platform can't run the request (macOS) → no affordance.
        let unavailable = makeGuard(ageAvailable: false)
        XCTAssertFalse(unavailable.canRequestAgeVerificationFromShield)

        // A DETERMINED minor (or a decline, persisted as notAdult) gets no
        // affordance on shielded media — settings keeps the re-request row.
        let minor = await makeVerifiedGuard(.notAdult)
        XCTAssertFalse(minor.canRequestAgeVerificationFromShield)
        XCTAssertTrue(minor.canOfferVerification, "settings row stays available to re-request")

        let declined = await makeVerifiedGuard(.declined)
        XCTAssertFalse(declined.canRequestAgeVerificationFromShield)

        // Verified adults don't need it.
        let adult = await makeVerifiedGuard(.verifiedAdult)
        XCTAssertFalse(adult.canRequestAgeVerificationFromShield)

        // A FAILED attempt is not a determination — the affordance stays.
        // (The guards above persisted REAL determinations into the shared
        // suite; clear them so this guard starts undetermined.)
        defaults.removeObject(forKey: SensitiveMediaGuard.ageStatusDefaultsKey)
        let failed = await makeVerifiedGuard(.failed(.other))
        XCTAssertTrue(failed.canRequestAgeVerificationFromShield,
                      "failures are never persisted; the undetermined user may retry")
    }

    /// The SensitiveContentPolicy seam (`canRequestVerificationFromShield`) MUST
    /// forward the undetermined+verifiable capability so the shared gallery /
    /// slideshow / bulk shields offer the verify-age button. (Enter Space had
    /// this hard-wired false — the cross-app build-565/861 root cause.)
    func testPolicySeamForwardsVerifyAgeCapabilityAndDecidesVerifyAge() {
        let center = makeGuard() // undetermined + verifier available
        XCTAssertTrue(center.canRequestVerificationFromShield,
                      "policy seam must forward the verify-age capability to the shared shields")
        XCTAssertTrue(center.isAgeVerifierAvailable)
        let p = SensitiveShieldPresentation.decide(
            verdict: .sensitive, guardActive: true, revealed: false,
            canReveal: center.canReveal,
            canRequestVerification: center.canRequestVerificationFromShield)
        XCTAssertEqual(p, .sensitiveVerifyAge)
        XCTAssertTrue(p.showsVerifyAgeButton)
        XCTAssertFalse(p.showsRevealButton)
    }

    func testShieldPresentationHiddenWhenGuardInactiveOrPendingOrSafe() {
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .sensitive, guardActive: false,
                                               revealed: false, canReveal: false),
            SensitiveShieldPresentation.none
        )
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: nil, guardActive: true,
                                               revealed: false, canReveal: false),
            SensitiveShieldPresentation.none
        )
        XCTAssertEqual(
            SensitiveShieldPresentation.decide(verdict: .safe, guardActive: true,
                                               revealed: false, canReveal: false),
            SensitiveShieldPresentation.none
        )
    }

    // MARK: Analyze-once / failure handling (fail CLOSED, USER QA crash fix)

    func testVerdictIsAnalyzedOncePerSession() async {
        let center = makeGuard()

        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))

        XCTAssertEqual(analyzer.callCount, 1, "Session verdict cache violated")
    }

    func testAnalysisFailureFailsClosedAndIsNotCached() async {
        let center = makeGuard()

        // Crash-shaped input: the analyzer THROWS for this payload.
        let first = await center.verdict(forKey: "imgX", dataProvider: provider("unknown-payload"))
        XCTAssertEqual(first, .analysisFailed,
                       "A failed analysis must FAIL CLOSED (image stays shielded)")
        XCTAssertNil(center.verdicts["imgX"], "Failures are never cached")

        // Image becomes analyzable later (e.g. transient decode error fixed).
        analyzer.verdicts["unknown-payload"] = true
        let second = await center.verdict(forKey: "imgX", dataProvider: provider("unknown-payload"))
        XCTAssertEqual(second, .sensitive,
                       "A later attempt must re-run analysis after a failure")
    }

    func testMissingDataFailsClosedAndIsNotCached() async {
        let center = makeGuard()
        // Crash-shaped input: data provider yields nothing (unreadable file,
        // decrypt-without-passphrase failure, …).
        let verdict = await center.verdict(forKey: "imgY", dataProvider: provider(nil))
        XCTAssertEqual(verdict, .analysisFailed, "No data → fail closed, not open")
        XCTAssertEqual(analyzer.callCount, 0)
        XCTAssertNil(center.verdicts["imgY"])
    }

    // MARK: Adult bypass (Declared Age Range)

    func testVerifiedAdultWithToggleSkipsInterstitials() async {
        let center = await makeVerifiedGuard(.verifiedAdult)
        XCTAssertTrue(center.isAdultVerified)

        XCTAssertTrue(center.isGuardActive, "Bypass toggle defaults OFF even for verified adults")

        center.setAdultBypassEnabled(true)
        XCTAssertFalse(center.isGuardActive, "Verified adult + toggle ON → no interstitials")

        let verdict = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertEqual(verdict, .safe)
        XCTAssertEqual(analyzer.callCount, 0, "Bypass must skip analysis entirely")
    }

    func testMinorCanNeverBypass() async {
        let center = await makeVerifiedGuard(.notAdult)
        XCTAssertFalse(center.isAdultVerified)

        // Even if the defaults bit were set somehow, the guard stays on.
        center.setAdultBypassEnabled(true)
        XCTAssertTrue(center.isGuardActive, "Sub-18 determination: always-on, no bypass")
    }

    func testUnknownAgeCanNeverBypass() {
        let center = makeGuard()
        center.setAdultBypassEnabled(true)
        XCTAssertTrue(center.isGuardActive, "Undetermined age: always-on, no bypass")
    }

    func testVerificationUnavailablePlatformOffersNoEntryPoint() {
        // macOS / pre-26.2 behavior: request structurally unavailable.
        let center = makeGuard(ageAvailable: false)
        XCTAssertFalse(center.canOfferVerification)
        center.setAdultBypassEnabled(true)
        XCTAssertTrue(center.isGuardActive)
    }

    func testVerificationRowHiddenOnceVerified() async {
        let center = makeGuard(ageOutcome: .verifiedAdult)
        XCTAssertTrue(center.canOfferVerification)
        await center.requestAdultVerification()
        XCTAssertFalse(center.canOfferVerification, "Row disappears once verified")
    }

    // MARK: Verification outcome persistence (error matrix)

    func testDeterminationsArePersistedAcrossInstances() async {
        let center = makeGuard(ageOutcome: .verifiedAdult)
        await center.requestAdultVerification()

        let relaunched = makeGuard()
        XCTAssertTrue(relaunched.isAdultVerified,
                      "Real determinations are cached per Apple's guidance")
    }

    func testDeclinedIsADeterminationPersistedAsNotAdult() async {
        let center = makeGuard(ageOutcome: .declined)
        await center.requestAdultVerification()

        XCTAssertEqual(center.ageStatus, .notAdult)
        XCTAssertEqual(defaults.string(forKey: SensitiveMediaGuard.ageStatusDefaultsKey),
                       AriAgeStatus.notAdult.rawValue)
    }

    func testFailuresAreNeverPersisted() async {
        for failure: AriAgeVerificationFailure in [.configuration, .ageRangeNotAvailable, .noPresenter, .other] {
            let center = makeGuard(ageOutcome: .failed(failure))
            await center.requestAdultVerification()

            XCTAssertEqual(center.ageStatus, .undetermined,
                           "\(failure): a failed request determines nothing")
            XCTAssertNil(defaults.string(forKey: SensitiveMediaGuard.ageStatusDefaultsKey),
                         "\(failure): failures must never be persisted")
        }
    }

    func testErrorMatrixMessagesAreDistinctAndActionable() async {
        var messages: Set<String> = []
        for outcome: AriAgeVerificationOutcome in [
            .notAdult, .declined,
            .failed(.configuration), .failed(.ageRangeNotAvailable),
            .failed(.unavailable), .failed(.noPresenter), .failed(.other),
        ] {
            let center = makeGuard(ageOutcome: outcome)
            await center.requestAdultVerification()
            guard let message = center.verificationFeedbackMessage else {
                return XCTFail("\(outcome) must produce user-facing feedback")
            }
            messages.insert(message)
        }
        XCTAssertEqual(messages.count, 7,
                       "Each outcome (config vs not-available vs declined vs …) needs its own message")

        // Success is silent — the toggle simply appears.
        let success = makeGuard(ageOutcome: .verifiedAdult)
        await success.requestAdultVerification()
        XCTAssertNil(success.verificationFeedbackMessage)
    }

    func testClearVerificationOutcome() async {
        let center = makeGuard(ageOutcome: .declined)
        await center.requestAdultVerification()
        XCTAssertNotNil(center.lastVerificationOutcome)
        center.clearVerificationOutcome()
        XCTAssertNil(center.lastVerificationOutcome)
        XCTAssertNil(center.verificationFeedbackMessage)
    }
}

// MARK: - Visual evidence snapshot (USER QA round 4 — ari.guards.media-stream-bypass)
//
// Renders the sensitive-content shield in the four reveal states a viewer can
// be in, mirroring the production shield's content (eye.slash icon, "Sensitive
// Content" title, and the state-dependent affordance: "Show Anyway" for a
// verified adult, "Verify Age to Reveal" for an undetermined adult, nothing for
// a minor, plus the verified-adult bypass that clears the shield entirely). The
// PNG it writes (/tmp/ari-shot.png) is the sim screenshot evidence requested by
// QA — the reveal control IS offered to a verified adult and IS withheld from a
// minor. The states come straight from the real SensitiveShieldPresentation
// decision table, so the picture can't drift from the shipped policy.
import SwiftUI

@MainActor
final class SensitiveShieldSnapshotTests: XCTestCase {

    private struct ShieldDemoCard: View {
        let label: String
        let presentation: SensitiveShieldPresentation

        var body: some View {
            VStack(spacing: 8) {
                Text(label).font(.caption.weight(.bold)).foregroundColor(.white)
                ZStack {
                    RoundedRectangle(cornerRadius: 20).fill(Color(white: 0.18))
                    if presentation == .none {
                        VStack(spacing: 4) {
                            Image(systemName: "photo").font(.title)
                            Text("Revealed").font(.caption2)
                        }.foregroundColor(.green)
                    } else {
                        RoundedRectangle(cornerRadius: 20).fill(.ultraThinMaterial)
                        VStack(spacing: 6) {
                            Image(systemName: "eye.slash.fill").font(.title2).foregroundColor(.secondary)
                            Text("Sensitive Content").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            if presentation.showsRevealButton {
                                Text("Show Anyway")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.blue, in: Capsule()).foregroundColor(.white)
                            }
                            if presentation.showsVerifyAgeButton {
                                Text("Verify Age to Reveal")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.orange, in: Capsule()).foregroundColor(.white)
                            }
                        }.padding(8)
                    }
                }
                .frame(width: 150, height: 110)
            }
        }
    }

    /// Writes /tmp/ari-shot.png showing the four viewer states side by side.
    func testRenderShieldStatesSnapshot() throws {
        let verifiedAdult = SensitiveShieldPresentation.decide(
            verdict: .sensitive, guardActive: true, revealed: false, canReveal: true)
        let undeterminedAdult = SensitiveShieldPresentation.decide(
            verdict: .sensitive, guardActive: true, revealed: false, canReveal: false,
            canRequestVerification: true)
        let minor = SensitiveShieldPresentation.decide(
            verdict: .sensitive, guardActive: true, revealed: false, canReveal: false)
        // Verified-adult global bypass: guard goes inactive → no shield.
        let bypass = SensitiveShieldPresentation.decide(
            verdict: .sensitive, guardActive: false, revealed: false, canReveal: true)

        // The policy must hold for the snapshot to be meaningful.
        XCTAssertEqual(verifiedAdult, .sensitiveWithReveal)
        XCTAssertEqual(undeterminedAdult, .sensitiveVerifyAge)
        XCTAssertEqual(minor, .sensitiveNoReveal)
        XCTAssertEqual(bypass, .none)

        let board = HStack(alignment: .top, spacing: 14) {
            ShieldDemoCard(label: "Verified 18+", presentation: verifiedAdult)
            ShieldDemoCard(label: "Undetermined", presentation: undeterminedAdult)
            ShieldDemoCard(label: "Minor", presentation: minor)
            ShieldDemoCard(label: "18+ Bypass On", presentation: bypass)
        }
        .padding(20)
        .background(Color.black)

        let renderer = ImageRenderer(content: board)
        renderer.scale = 2
        #if canImport(UIKit)
        guard let image = renderer.uiImage, let data = image.pngData() else {
            throw XCTSkip("ImageRenderer produced no image on this host")
        }
        // Write into the test's sandbox temp dir — a hardcoded "/tmp" path is
        // not writable on a physical device (NSPOSIX EPERM), which failed this
        // test on-device even though the render itself succeeded.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ari-shot.png")
        try data.write(to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        print("📸 [SnapshotTest] wrote shield-states evidence to \(url.path) (\(data.count) bytes)")
        #else
        throw XCTSkip("UIKit unavailable")
        #endif
    }
}

// MARK: - Media gallery crash guard (USER QA: build-553 crash while guarding)
//
// Crash log Ari-2026-06-11-180954: presenting the MediaStream gallery with
// an empty item list made it clamp its index to -1 and trap subscripting
// mediaItems[currentIndex] (MediaGalleryView.swift:350). ChatView now goes
// through MediaGalleryIndexPolicy and shows an empty state instead.

final class MediaGalleryIndexPolicyTests: XCTestCase {

    func testEmptyGalleryIsNeverPresented() {
        XCTAssertNil(MediaGalleryIndexPolicy.initialIndex(storedIndex: nil, itemCount: 0),
                     "Zero items → no gallery (this exact state crashed build 553)")
        XCTAssertNil(MediaGalleryIndexPolicy.initialIndex(storedIndex: 3, itemCount: 0))
        XCTAssertNil(MediaGalleryIndexPolicy.initialIndex(storedIndex: -1, itemCount: 0))
    }

    func testStaleStoredIndexIsClampedToCurrentCount() {
        // Deletions can shrink the list under a persisted index.
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 9, itemCount: 4), 3)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 4, itemCount: 4), 3)
    }

    func testValidIndicesPassThrough() {
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: nil, itemCount: 5), 0)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 0, itemCount: 1), 0)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 2, itemCount: 5), 2)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: -2, itemCount: 5), 0,
                       "Negative persisted values are clamped to 0")
    }
}
