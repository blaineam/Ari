//
//  SensitiveAnalyzerSystemTests.swift
//  AriTests
//
//  The production analyzer behind the sensitive-content shield: until the
//  system policy has been read it answers "active" (a shield is never dropped
//  because a cache is cold), bytes that are not an image are an analysis
//  FAILURE rather than "safe", and the hermetic factory used by unit-test hosts
//  can never run real analysis.
//

import XCTest
@testable import Ari

final class SensitiveAnalyzerSystemTests: XCTestCase {

    func testAColdPolicyCacheReportsActiveSoNoShieldIsDroppedEarly() {
        SystemSensitiveImageAnalyzer.invalidatePolicyCache()
        XCTAssertTrue(SystemSensitiveImageAnalyzer().isAnalysisActive)
        SystemSensitiveImageAnalyzer.invalidatePolicyCache()
    }

    func testBytesThatAreNotAnImageThrowInsteadOfBeingCalledSafe() async {
        do {
            let verdict = try await SystemSensitiveImageAnalyzer().isSensitive(imageData: Data("not an image".utf8))
            XCTFail("expected a failure, got verdict \(verdict)")
        } catch {
            XCTAssertTrue(error is SensitiveAnalysisError)
        }
    }

    func testTheNoOpAnalyzerIsInactiveAndNeverFlagsAnything() async throws {
        let analyzer = NoOpSensitiveImageAnalyzer()
        XCTAssertFalse(analyzer.isAnalysisActive)
        let flagged = try await analyzer.isSensitive(imageData: Data([1, 2, 3]))
        XCTAssertFalse(flagged)
    }

    @MainActor
    func testTheFactoryUnderXCTestBuildsAGuardWithNoRealAnalysis() {
        let guardian = SensitiveMediaGuard.makeDefault()
        if SensitiveMediaGuard.isDebugFlagAllActive {
            XCTAssertTrue(guardian.isAnalysisAvailable, "the QA flag-all seam is on for this run")
        } else {
            XCTAssertFalse(guardian.isAnalysisAvailable, "a unit-test host must never run the system analyzer")
            XCTAssertFalse(guardian.isGuardActive)
        }
    }
}
