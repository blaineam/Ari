//
//  SensitiveContentGuardTests.swift
//  AriTests
//
//  Hermetic tests for the sensitive-content guard policy (Feature: blurred
//  interstitials over flagged chat images) and the Declared Age Range adult
//  bypass:
//  - guard active only when the system SCA policy is on
//  - flagged image → interstitial required until "Show Anyway" (session-only)
//  - verified 18+ + toggle → guard off; minors/unknown can never bypass
//  - analyze-once per image per session; analysis failures NOT cached
//  - verification error matrix (config vs not-available vs declined),
//    failures never persisted as a determination
//
//  SensitiveContentAnalysis and DeclaredAgeRange are mocked behind their
//  protocols — these tests never invoke system frameworks.
//

import XCTest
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

    private func provider(_ payload: String?) -> @Sendable () async -> Data? {
        { payload?.data(using: .utf8) }
    }

    // MARK: Guard activation

    func testGuardInactiveWhenSystemPolicyDisabled() async {
        analyzer.isAnalysisActive = false
        let center = makeGuard()

        XCTAssertFalse(center.isGuardActive)
        let flagged = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertFalse(flagged)
        XCTAssertEqual(analyzer.callCount, 0, "No analysis may run while SCA is off")
    }

    func testFlaggedImageRequiresInterstitialUntilRevealed() async {
        let center = makeGuard()

        let flagged = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertTrue(flagged, "Flagged image must be shielded")
        XCTAssertFalse(center.isRevealed("img1"), "Interstitial stays until 'Show Anyway'")

        center.reveal("img1")
        XCTAssertTrue(center.isRevealed("img1"))
        XCTAssertFalse(center.isRevealed("img2"), "Reveals are per-image")
    }

    func testSafeImageIsNotShielded() async {
        let center = makeGuard()
        let flagged = await center.verdict(forKey: "img2", dataProvider: provider("safe"))
        XCTAssertFalse(flagged)
    }

    // MARK: Analyze-once / failure handling

    func testVerdictIsAnalyzedOncePerSession() async {
        let center = makeGuard()

        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        _ = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))

        XCTAssertEqual(analyzer.callCount, 1, "Session verdict cache violated")
    }

    func testAnalysisFailureIsNotCachedAndFailsOpen() async {
        let center = makeGuard()

        let first = await center.verdict(forKey: "imgX", dataProvider: provider("unknown-payload"))
        XCTAssertFalse(first, "A failed analysis must not block the image")
        XCTAssertNil(center.verdicts["imgX"], "Failures are never cached")

        // Image becomes analyzable later (e.g. transient decode error fixed).
        analyzer.verdicts["unknown-payload"] = true
        let second = await center.verdict(forKey: "imgX", dataProvider: provider("unknown-payload"))
        XCTAssertTrue(second, "A later attempt must re-run analysis after a failure")
    }

    func testMissingDataIsNotCached() async {
        let center = makeGuard()
        let flagged = await center.verdict(forKey: "imgY", dataProvider: provider(nil))
        XCTAssertFalse(flagged)
        XCTAssertEqual(analyzer.callCount, 0)
        XCTAssertNil(center.verdicts["imgY"])
    }

    // MARK: Adult bypass (Declared Age Range)

    func testVerifiedAdultWithToggleSkipsInterstitials() async {
        let center = makeGuard(ageOutcome: .verifiedAdult)
        await center.requestAdultVerification()
        XCTAssertTrue(center.isAdultVerified)

        XCTAssertTrue(center.isGuardActive, "Bypass toggle defaults OFF even for verified adults")

        center.setAdultBypassEnabled(true)
        XCTAssertFalse(center.isGuardActive, "Verified adult + toggle ON → no interstitials")

        let flagged = await center.verdict(forKey: "img1", dataProvider: provider("nsfw"))
        XCTAssertFalse(flagged)
        XCTAssertEqual(analyzer.callCount, 0, "Bypass must skip analysis entirely")
    }

    func testMinorCanNeverBypass() async {
        let center = makeGuard(ageOutcome: .notAdult)
        await center.requestAdultVerification()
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
