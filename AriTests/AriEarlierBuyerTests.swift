//
//  AriEarlierBuyerTests.swift
//  AriTests
//
//  People who bought Ari while it cost money keep every feature. Uses Ari's real cutoffs, so a wrong
//  number here fails before it ships.
//

import XCTest
import MillerSuite
@testable import Ari

final class AriEarlierBuyerTests: XCTestCase {
    private let cutoff = SuiteGrandfather.Cutoff(firstFreeBuild: AriFreemiumFirstBuild,
                                                 firstFreeMacVersion: AriFreemiumFirstMacVersion, freeSince: AriFreeSince)

    private func paid(_ version: String, bought: Date? = nil, _ env: SuiteGrandfather.Environment = .production) -> Bool {
        SuiteGrandfather.isGrandfathered(originalAppVersion: version, originalPurchaseDate: bought, environment: env, cutoff: cutoff)
    }

    func testEveryPaidReleaseKeepsEverything() {
        // Phone purchases report the build, Mac purchases the version; either can be read on either device.
        for v in ["12", "16", "126", "400", "609", "780", "1.0.1", "2.6.2", "5.12.0", "7.1.5", "7.5.2", "781", "7.6.0", "785"] {
            XCTAssertTrue(paid(v), v)
        }
    }

    func testFreeDownloadsAreNotEarlierBuyers() {
        for v in ["786", "790", "7.6.1", "7.7.0", "8.0.0"] {
            XCTAssertFalse(paid(v, bought: AriFreeSince.addingTimeInterval(86_400)), v)
        }
    }

    func testAPurchaseBeforeTheFreePriceCountsWhateverTheVersion() {
        XCTAssertTrue(paid("786", bought: AriFreeSince.addingTimeInterval(-1)))
    }

    func testNobodyWhoPaysMeetsThePaywallWhileTheDownloadHasAPrice() {
        let now = SuiteGrandfather.Cutoff(firstFreeBuild: AriFreemiumFirstBuild, firstFreeMacVersion: AriFreemiumFirstMacVersion,
                                          freeSince: AriFreeSince, stillPaid: true)
        for v in ["9999", "99.0.0"] {
            XCTAssertTrue(SuiteGrandfather.isGrandfathered(originalAppVersion: v, originalPurchaseDate: AriFreeSince.addingTimeInterval(864_000), environment: .production, cutoff: now), v)
        }
    }

    func testTestFlightUsesTheAgeOfTheAppsData() {
        XCTAssertFalse(paid("1.0", bought: Date(timeIntervalSince1970: 0), .sandbox))
        XCTAssertTrue(SuiteGrandfather.testerHadAppBefore(appDataCreated: AriFreeSince.addingTimeInterval(-86_400), environment: .sandbox, cutoff: cutoff))
        XCTAssertFalse(SuiteGrandfather.testerHadAppBefore(appDataCreated: AriFreeSince.addingTimeInterval(86_400), environment: .sandbox, cutoff: cutoff))
    }
}
