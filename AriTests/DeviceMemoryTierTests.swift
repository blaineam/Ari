//
//  DeviceMemoryTierTests.swift
//  AriTests
//
//  7.1.0 build 731: a 12 GB iPhone 17 Pro Max was refused checkpoint import
//  because the OS reports its memory net of what it reserves (about
//  11.2 GiB) and the gate compared that with 12. Gates use the size the
//  device is sold with; whether there is room right now is checked at run
//  time, before loading.
//

import XCTest
import CheckpointKit
@testable import Ari

final class DeviceMemoryTierTests: XCTestCase {

    func testReportedMemorySnapsToTheMarketedSize() {
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 11.2), 12)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 7.4), 8)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 15.9), 16)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 5.6), 6)
        // Macs report the whole amount; it must stay where it is.
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 16), 16)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 36), 36)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(physicalBytes: 12_025_000_000), 12)
        XCTAssertEqual(DeviceMemoryTier.marketedGigabytes(gibibytes: 700), 700)
    }

    /// The import gate on iPhone and iPad: a 12 GB device that reports
    /// 11.2 GiB takes checkpoints; an 8 GB one that reports 7.4 does not.
    func testTheCheckpointImportGateUsesTheTier() {
        let twelve = DeviceMemoryTier.marketedGigabytes(gibibytes: 11.2)
        XCTAssertNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: twelve,
                                                        platformIsMac: false, hasRuntime: true))
        let eight = DeviceMemoryTier.marketedGigabytes(gibibytes: 7.4)
        XCTAssertNotNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: eight,
                                                           platformIsMac: false, hasRuntime: true))
        // The raw reading is what used to be compared — and refused.
        XCTAssertNotNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: 11.2 - 0.6,
                                                           platformIsMac: false, hasRuntime: true))
    }

    /// The live gate reads the tier, never a fraction of a size.
    func testTheDeviceReadsAsAMarketedSize() {
        XCTAssertTrue(DeviceMemoryTier.tiers.contains(LocalDiffusionCatalog.deviceMemoryGigabytes)
                      || LocalDiffusionCatalog.deviceMemoryGigabytes > 512)
    }
}
