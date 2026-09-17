import XCTest
import CoreGraphics
@testable import Ari

/// The automatic side of Repair damage: what it finds, and what it leaves.
final class DamageDetectorTests: XCTestCase {

    /// A hairline over a bright sky is the case the old detector could not
    /// reach: white on near-white is barely a difference in brightness, and
    /// the scratch is only visible as a thing far thinner than the sky.
    func testAFaintHairlineOverABrightSkyIsFound() throws {
        let width = 400, height = 300
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                // A pale sky with a gentle gradient, and a little noise so the
                // test is not asking about a perfectly flat surface.
                let sky = 214 + y / 30 + ((x &* 31 &+ y &* 17) % 3)
                let index = (y * width + x) * 4
                rgba[index] = UInt8(min(255, sky - 6))
                rgba[index + 1] = UInt8(min(255, sky))
                rgba[index + 2] = UInt8(min(255, sky + 14))
            }
        }
        // One pixel wide, a shade brighter than the sky it crosses.
        var scratch = Set<Int>()
        for step in 0..<260 {
            let x = 40 + step, y = 40 + step * 2 / 3
            guard x < width, y < height else { break }
            let index = (y * width + x) * 4
            for channel in 0..<3 { rgba[index + channel] = 248 }
            scratch.insert(y * width + x)
        }

        let mask = PhotoRestorer.damageMask(rgba: rgba, width: width, height: height, sensitivity: .normal)
        let found = scratch.filter { mask[$0] > 127 }.count
        XCTAssertGreaterThan(Double(found) / Double(scratch.count), 0.9,
                             "the hairline is missed over a bright sky")
    }

    /// And the sky it crossed must come back clean: a detector that marks the
    /// picture as well as the damage hands the inpainter a licence to repaint.
    func testAnUndamagedGradientIsLeftAlone() throws {
        let width = 400, height = 300
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let sky = 214 + y / 30 + ((x &* 31 &+ y &* 17) % 3)
                let index = (y * width + x) * 4
                rgba[index] = UInt8(min(255, sky - 6))
                rgba[index + 1] = UInt8(min(255, sky))
                rgba[index + 2] = UInt8(min(255, sky + 14))
            }
        }
        let mask = PhotoRestorer.damageMask(rgba: rgba, width: width, height: height, sensitivity: .normal)
        let marked = mask.filter { $0 > 127 }.count
        XCTAssertLessThan(Double(marked) / Double(width * height), 0.01,
                          "an undamaged sky is being marked as damaged")
    }

    /// A photograph with no damage in it: whatever the search makes of real
    /// texture, it has to stay a small share of the picture, or Repair damage
    /// becomes a blur.
    func testACleanPhotographIsMostlyLeftAlone() throws {
        let demo = try XCTUnwrap(ShowcaseDemo.all.first { $0.sample == "showcase-grand_canyon" && !$0.isFilm })
        let clean = try XCTUnwrap(ShowcaseMedia.original(for: demo))
        let rgba = try XCTUnwrap(FrameBytes.rgba(from: clean))
        for level in [RestorationSensitivity.light, .normal] {
            let mask = PhotoRestorer.damageMask(rgba: rgba, width: clean.width, height: clean.height,
                                                sensitivity: level)
            let marked = Double(mask.filter { $0 > 127 }.count) / Double(clean.width * clean.height)
            XCTAssertLessThan(marked, 0.02, "\(level.rawValue) marks too much of an undamaged photograph")
        }
    }

    /// Wide things are the picture. A window-frame-sized band is not damage,
    /// however different it is from what surrounds it.
    func testABroadBandIsNotTakenForDamage() throws {
        let width = 300, height = 300
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                let value: UInt8 = (x > 90 && x < 190) ? 40 : 200
                for channel in 0..<3 { rgba[index + channel] = value }
            }
        }
        let mask = PhotoRestorer.damageMask(rgba: rgba, width: width, height: height, sensitivity: .normal)
        let inside = (100..<180).flatMap { x in (100..<200).map { y in mask[y * width + x] } }
        XCTAssertEqual(inside.filter { $0 > 127 }.count, 0, "a broad band was taken for damage")
    }
}
