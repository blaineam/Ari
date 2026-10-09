//
//  RealCheckpointLiveTests.swift
//  MLXDiffusionKitLiveTests
//
//  MANUAL, OPT-IN. Loads a real single-file checkpoint and generates one
//  picture. Never part of CI: it needs a Mac, several gigabytes of memory and
//  a multi-gigabyte file the repository must never hold.
//
//  Run (from Packages/MLXDiffusionKit, on a quiet machine):
//
//    TEST_RUNNER_ARI_CHECKPOINT=~/Downloads/model.safetensors \
//    TEST_RUNNER_ARI_CHECKPOINT_SIZE=1024 TEST_RUNNER_ARI_CHECKPOINT_STEPS=8 \
//    xcodebuild test -scheme MLXDiffusionKit-Package -destination 'platform=macOS' \
//      -only-testing:MLXDiffusionKitLiveTests
//
//  (xcodebuild passes TEST_RUNNER_-prefixed variables to the test process
//  without the prefix.) Optional: ARI_CHECKPOINT_BITS=8 to quantize the U-Net.
//
//  The checkpoint is staged into a temporary models directory the way the
//  importer does it (copy into a hidden staging folder, rename into place) —
//  as an APFS clone, so no second copy of the gigabytes is written — and the
//  directory is deleted afterwards. The picture is checked in memory and never
//  written anywhere.
//

import XCTest
import CoreGraphics
import CheckpointKit
@testable import MLXDiffusionKit
import MLX

final class RealCheckpointLiveTests: XCTestCase {

    func testRealCheckpointGeneratesAPicture() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["ARI_CHECKPOINT"], !path.isEmpty else {
            throw XCTSkip("Set ARI_CHECKPOINT to a .safetensors checkpoint to run this.")
        }
        let source = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let size = Int(environment["ARI_CHECKPOINT_SIZE"] ?? "") ?? 768
        let steps = Int(environment["ARI_CHECKPOINT_STEPS"] ?? "") ?? 8
        let bits = Int(environment["ARI_CHECKPOINT_BITS"] ?? "")

        let manager = FileManager.default
        let models = manager.temporaryDirectory.appendingPathComponent("ari-live-models-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: models) }

        // Inspect from the header alone.
        var clock = Date()
        let description = try CheckpointInspector.inspect(fileAt: source)
        print("[live] inspected \(source.lastPathComponent): \(description.family) \(description.prediction) \(description.unetDType), \(description.parameterCount) parameters, in \(String(format: "%.2f", Date().timeIntervalSince(clock))) s")

        // Stage and rename, as the importer does.
        let staging = models.appendingPathComponent(".importing-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        try manager.copyItem(at: source, to: staging.appendingPathComponent("model.safetensors"))
        let installed = models.appendingPathComponent("imported-live", isDirectory: true)
        try manager.moveItem(at: staging, to: installed)
        let file = installed.appendingPathComponent("model.safetensors")

        Memory.cacheLimit = 512 << 20
        clock = Date()
        let pipeline = try CheckpointPipeline(
            checkpointAt: file, checkpoint: description, options: CheckpointLoadOptions(unetBits: bits)
        )
        let loadSeconds = Date().timeIntervalSince(clock)
        let afterLoad = Memory.snapshot()
        print("[live] loaded in \(String(format: "%.1f", loadSeconds)) s; active \(afterLoad.activeMemory >> 20) MB, peak \(afterLoad.peakMemory >> 20) MB")

        clock = Date()
        var firstStep: TimeInterval?
        let image = try pipeline.generate(
            CheckpointGenerationParameters(
                prompt: "a lighthouse on a cliff at sunset, oil painting",
                negativePrompt: "blurry, low quality",
                width: size, height: size, steps: steps,
                guidance: description.family.defaultGuidance, seed: 42
            ),
            onStep: { done, total in
            if done == 1 { firstStep = Date().timeIntervalSince(clock) }
            print("[live] step \(done)/\(total)")
            return true
        })
        let generateSeconds = Date().timeIntervalSince(clock)
        let afterGenerate = Memory.snapshot()
        print("[live] \(size)×\(size), \(steps) steps in \(String(format: "%.1f", generateSeconds)) s (first step incl. text encoding \(String(format: "%.1f", firstStep ?? 0)) s); MLX peak \(afterGenerate.peakMemory >> 20) MB")

        XCTAssertEqual(image.width, size)
        XCTAssertEqual(image.height, size)
        let statistics = try XCTUnwrap(Self.statistics(of: image))
        print("[live] mean \(statistics.mean), standard deviation \(statistics.deviation)")
        // Not blank, not a flat colour, not noise saturated to one end.
        XCTAssertGreaterThan(statistics.deviation, 12, "picture is nearly flat")
        XCTAssertGreaterThan(statistics.mean, 10)
        XCTAssertLessThan(statistics.mean, 245)
        Memory.clearCache()
    }

    /// The iPhone path, run on the Mac: write the 4-bit on-device copy, drop
    /// the original, load the copy and generate at the phone's 768 pixels.
    func testCompactOnDeviceCopyGeneratesAPicture() throws {
        guard let path = ProcessInfo.processInfo.environment["ARI_CHECKPOINT"], !path.isEmpty else {
            throw XCTSkip("Set ARI_CHECKPOINT to a .safetensors checkpoint to run this.")
        }
        let source = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("ari-live-compact-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }

        let description = try CheckpointInspector.inspect(fileAt: source)
        let cache = folder.appendingPathComponent("ari-compact.safetensors")
        var clock = Date()
        try CheckpointPipeline.writeCompactCache(from: source, checkpoint: description, bits: 4, to: cache)
        let bytes = try XCTUnwrap(try cache.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        print("[live] compact copy in \(String(format: "%.1f", Date().timeIntervalSince(clock))) s, \(bytes >> 20) MB")
        XCTAssertEqual(CompactCacheInfo.read(fileAt: cache)?.unetBits, 4)
        XCTAssertLessThan(Int64(bytes), description.fileSize * 6 / 10)

        Memory.clearCache()
        clock = Date()
        let pipeline = try CheckpointPipeline(compactCacheAt: cache)
        let image = try pipeline.generate(
            CheckpointGenerationParameters(
                prompt: "a lighthouse on a cliff at sunset, oil painting",
                width: 768, height: 768, steps: 8, guidance: description.family.defaultGuidance, seed: 42
            )
        )
        print("[live] compact 768×768 in \(String(format: "%.1f", Date().timeIntervalSince(clock))) s; MLX peak \(Memory.peakMemory >> 20) MB")
        let statistics = try XCTUnwrap(Self.statistics(of: image))
        XCTAssertGreaterThan(statistics.deviation, 12)
        Memory.clearCache()
    }

    /// Mean and standard deviation of the 8-bit channel values.
    static func statistics(of image: CGImage) -> (mean: Double, deviation: Double)? {
        guard let data = image.dataProvider?.data as Data? else { return nil }
        var sum = 0.0
        var squares = 0.0
        for byte in data {
            let value = Double(byte)
            sum += value
            squares += value * value
        }
        let count = Double(data.count)
        let mean = sum / count
        return (mean, (squares / count - mean * mean).squareRoot())
    }
}
