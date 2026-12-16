//
//  AriModelCapTests.swift
//  AriTests
//
//  The free tier keeps three on-device models installed at once. These check the
//  decision (pure), that nobody entitled or grandfathered is ever limited, that an
//  existing library over the cap is never touched, and the provider and plan wiring.
//

import XCTest
@testable import Ari

final class AriModelCapTests: XCTestCase {

    func testFreeAllowsInstallsBelowTheCap() {
        XCTAssertEqual(AriModelCap.decide(installed: 0, entitled: false), .allowed)
        XCTAssertEqual(AriModelCap.decide(installed: 1, entitled: false), .allowed)
        XCTAssertEqual(AriModelCap.decide(installed: 2, entitled: false), .allowed)
    }

    func testFreeBlocksTheFourthInstall() {
        XCTAssertEqual(AriModelCap.decide(installed: 3, entitled: false), .blocked(limit: 3, installed: 3))
    }

    func testDownloadsInFlightCountSoTwoTapsCannotBothPass() {
        XCTAssertEqual(AriModelCap.decide(installed: 2, inFlight: 1, entitled: false), .blocked(limit: 3, installed: 3))
        XCTAssertEqual(AriModelCap.decide(installed: 1, inFlight: 1, entitled: false), .allowed)
    }

    func testAnExistingLibraryOverTheCapOnlyBlocksNewInstalls() {
        // Five already installed: nothing is removed or disabled, a new one is simply refused.
        XCTAssertEqual(AriModelCap.decide(installed: 5, entitled: false), .blocked(limit: 3, installed: 5))
    }

    func testEntitledAndGrandfatheredAreNeverLimited() {
        XCTAssertEqual(AriModelCap.decide(installed: 3, entitled: true), .allowed)
        XCTAssertEqual(AriModelCap.decide(installed: 40, inFlight: 5, entitled: true), .allowed)
    }

    func testNegativeCountsAreTreatedAsZero() {
        XCTAssertEqual(AriModelCap.decide(installed: -2, inFlight: -1, entitled: false), .allowed)
    }

    func testTheFreeLimitIsThree() {
        XCTAssertEqual(AriModelCap.freeLimit, 3)
        XCTAssertTrue(AriModelCap.message().contains("3"))
    }

    // MARK: Providers

    func testOnlyOnDeviceProvidersStayFree() {
        for provider in ModelProvider.allCases {
            let free = provider == .local || provider == .appleIntelligence
            XCTAssertEqual(provider.requiresAriPaidTier, !free, "\(provider.rawValue)")
        }
    }

    // MARK: Gate list and plans

    func testNewFeaturesAreOnTheGateListWithUniqueSymbols() {
        for feature in [AriFeature.moreModels, .promptTemplates, .networkedModels, .mediaGenerationSettings] {
            XCTAssertTrue(AriFeature.allCases.contains(feature))
            XCTAssertFalse(feature.title.isEmpty)
        }
        let symbols = AriFeature.allCases.map(\.symbol)
        XCTAssertEqual(Set(symbols).count, symbols.count)
    }

    func testStandalonePlansAreWiredIntoTheOwnEntitlement() {
        XCTAssertEqual(AriSuiteConfig.ownSubscriptionIDs, ["com.blaineam.Ari.pro.monthly", "com.blaineam.Ari.pro.yearly"])
        let own = AriOwnEntitlement().ownProductIDs
        XCTAssertTrue(own.contains(AriSuiteConfig.lifetimeProductID))
        for id in AriSuiteConfig.ownSubscriptionIDs { XCTAssertTrue(own.contains(id)) }
    }

    @MainActor
    func testScreenshotAndTestHostsKeepFullAccess() {
        // The rig and XCTest hosts must never be limited.
        XCTAssertTrue(AriScreenshotMode.skipsLaunchServices)
        XCTAssertTrue(AriSuite.shared.hasFullAccess)
    }

    // MARK: Picture settings

    @MainActor
    func testFreePictureSettingsAreTheModelDefaults() throws {
        guard let model = LocalDiffusionCatalog.all.first else { throw XCTSkip("no catalog model on this platform") }
        let defaults = PictureSettingsResolution.defaultSettings(for: model)
        var overrides = PictureOverrides()
        overrides.steps = 77
        overrides.seed = 5
        let customised = PictureSettingsResolution.effective(for: model, conversation: overrides).settings
        XCTAssertNotEqual(defaults.steps, customised.steps)
        XCTAssertNil(defaults.seed)
        XCTAssertEqual(defaults.negativePrompt, "")
    }
}
