//
//  SensitiveSettingsAndShieldTests.swift
//  AriTests
//
//  The sensitive-content settings rows in each state they can be in (analysis
//  off, on and unverified, verified adult) and the per-image shield modifier
//  as hosted in a window: a flagged image gets a session verdict, a safe one
//  passes, and nothing is analysed when the guard is inactive.
//

import XCTest
import SwiftUI
import UIKit
import MediaStream
@testable import Ari

@MainActor
final class SensitiveSettingsAndShieldTests: XCTestCase {

    private var original: SensitiveMediaGuard!
    private var suites: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        original = SensitiveMediaGuard.shared
    }

    override func tearDown() async throws {
        SensitiveMediaGuard.shared = original
        for name in suites { UserDefaults().removePersistentDomain(forName: name) }
        suites = []
        try await super.tearDown()
    }

    private func install(analysisActive: Bool, verifierAvailable: Bool = true,
                         verdicts: [String: Bool] = [:], ageStatus: AriAgeStatus? = nil) -> (SensitiveMediaGuard, MockSensitiveAnalyzer) {
        let name = "SensitiveSettingsAndShieldTests-\(UUID().uuidString)"
        suites.append(name)
        let defaults = UserDefaults(suiteName: name)!
        if let ageStatus { defaults.set(ageStatus.rawValue, forKey: SensitiveMediaGuard.ageStatusDefaultsKey) }
        let analyzer = MockSensitiveAnalyzer(isAnalysisActive: analysisActive, verdicts: verdicts)
        let guardian = SensitiveMediaGuard(analyzer: analyzer,
                                           ageVerifier: StaticAgeVerifier(outcome: .verifiedAdult, isAvailable: verifierAvailable),
                                           defaults: defaults)
        SensitiveMediaGuard.shared = guardian
        return (guardian, analyzer)
    }

    private func rows() -> some View {
        Form {
            SensitiveContentSettingsRows()
            VisualIndexingSettingsRows()
        }
    }

    // MARK: Settings rows

    func testWithAnalysisOffTheRowsPointToSystemSettings() async throws {
        _ = install(analysisActive: false)
        let host = try XCTUnwrap(ChatUIHost(rows()))
        await host.settle()
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Sensitive Content Warning"), "\(host.accessibilityStrings())")
            XCTAssertFalse(host.hasText("Verify Age"))
        }
    }

    func testAnUnverifiedUserIsOfferedAgeVerification() async throws {
        let (guardian, _) = install(analysisActive: true)
        XCTAssertTrue(guardian.canOfferVerification)
        let host = try XCTUnwrap(ChatUIHost(rows()))
        await host.settle()
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Sensitive images are blurred"), "\(host.accessibilityStrings())")
            XCTAssertTrue(host.hasText("Verify Age"), "\(host.accessibilityStrings())")
            XCTAssertFalse(host.hasText("Skip Sensitive Content Warnings"))
        }
    }

    func testAVerifiedAdultGetsTheBypassToggleInsteadOfTheVerifyRow() async throws {
        let (guardian, _) = install(analysisActive: true, ageStatus: .adultVerified)
        XCTAssertTrue(guardian.isAdultVerified)
        let host = try XCTUnwrap(ChatUIHost(rows()))
        await host.settle()
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Skip Sensitive Content Warnings"), "\(host.accessibilityStrings())")
            XCTAssertFalse(host.hasText("Verify Age"))
        }
    }

    func testTheImageIndexingToggleReflectsTheSpotlightSetting() async throws {
        _ = install(analysisActive: false)
        let host = try XCTUnwrap(ChatUIHost(VisualIndexingSettingsRows()))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 30)
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("Index Image Contents"), "\(host.accessibilityStrings())") }
    }

    // MARK: Shield modifier

    private func shielded(_ key: String, payload: String) -> some View {
        Color.red.frame(width: 120, height: 120)
            .sensitiveContentShield(key: key) { Data(payload.utf8) }
    }

    func testAFlaggedImageGetsAFlaggedVerdictAndASafeOneDoesNot() async throws {
        let (guardian, analyzer) = install(analysisActive: true, verdicts: ["nsfw": true, "safe": false])
        let flaggedKey = "chatui-flagged-\(UUID())"
        let safeKey = "chatui-safe-\(UUID())"

        let flagged = try XCTUnwrap(ChatUIHost(shielded(flaggedKey, payload: "nsfw")))
        let done = await flagged.settle(until: { guardian.verdicts[flaggedKey] != nil })
        XCTAssertTrue(done, "the shield analyses the image once it appears")
        XCTAssertEqual(guardian.verdicts[flaggedKey], .sensitive)

        let safe = try XCTUnwrap(ChatUIHost(shielded(safeKey, payload: "safe")))
        await safe.settle(until: { guardian.verdicts[safeKey] != nil })
        XCTAssertEqual(guardian.verdicts[safeKey], .safe)
        XCTAssertEqual(analyzer.callCount, 2)
    }

    func testNothingIsAnalysedWhileTheGuardIsOff() async throws {
        let (guardian, analyzer) = install(analysisActive: false, verdicts: ["nsfw": true])
        let key = "chatui-off-\(UUID())"
        let host = try XCTUnwrap(ChatUIHost(shielded(key, payload: "nsfw")))
        await host.settle(turns: 20)
        XCTAssertEqual(analyzer.callCount, 0, "with the OS policy off the image is shown without being read")
        XCTAssertNil(guardian.verdicts[key])
    }
}
