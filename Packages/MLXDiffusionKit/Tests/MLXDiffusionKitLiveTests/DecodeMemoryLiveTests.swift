//
//  DecodeMemoryLiveTests.swift
//  MLXDiffusionKitLiveTests
//
//  MANUAL, OPT-IN, like RealCheckpointLiveTests: skipped unless
//  ARI_CHECKPOINT names a real SDXL / SD checkpoint.
//
//  - testTiledDecodeMatchesWholeDecode: one latent from the real model,
//    decoded whole and in tiles; the pictures must agree.
//  - testPipelineMemory: one whole generation from the 4-bit on-device copy,
//    with the phone's memory policy (ARI_MEMORY_MODE=phone, the default) or
//    the old behaviour (ARI_MEMORY_MODE=unconstrained), reporting the
//    process's peak physical footprint — what iOS's memory limit counts —
//    and MLX's own peak. Run each mode in its own process (one
//    -only-testing per xcodebuild) so the lifetime peak is that run's.
//
//    TEST_RUNNER_ARI_CHECKPOINT=~/Downloads/yih.safetensors \
//    TEST_RUNNER_ARI_COMPACT_DIR=/tmp/ari-compact \
//    TEST_RUNNER_ARI_CHECKPOINT_SIZE=512 TEST_RUNNER_ARI_MEMORY_MODE=phone \
//    xcodebuild test -scheme MLXDiffusionKit-Package -destination 'platform=macOS' \
//      -only-testing:MLXDiffusionKitLiveTests/DecodeMemoryLiveTests/testPipelineMemory
//
//  ARI_COMPACT_DIR keeps the on-device copy between runs (it is written once,
//  in a separate process, so its own peak doesn't count).
//

import XCTest
import CoreGraphics
import CheckpointKit
@testable import MLXDiffusionKit
import MLX

final class DecodeMemoryLiveTests: XCTestCase {

    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func checkpointURL() throws -> URL {
        guard let path = environment["ARI_CHECKPOINT"], !path.isEmpty else {
            throw XCTSkip("Set ARI_CHECKPOINT to a .safetensors checkpoint to run this.")
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    /// The 4-bit on-device copy of ARI_CHECKPOINT, written once.
    private func compactCopy() throws -> URL {
        let source = try checkpointURL()
        let directory = URL(fileURLWithPath: ((environment["ARI_COMPACT_DIR"] ?? NSTemporaryDirectory() + "ari-compact") as NSString).expandingTildeInPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = directory.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-q4.safetensors")
        if CompactCacheInfo.read(fileAt: cache) == nil {
            let description = try CheckpointInspector.inspect(fileAt: source)
            try CheckpointPipeline.writeCompactCache(from: source, checkpoint: description, bits: 4, to: cache)
            Memory.clearCache()
            print("[memory] wrote the on-device copy to \(cache.path)")
        }
        return cache
    }

    func testTiledDecodeMatchesWholeDecode() throws {
        let cache = try compactCopy()
        let size = Int(environment["ARI_CHECKPOINT_SIZE"] ?? "") ?? 512
        let pipeline = try CheckpointPipeline(compactCacheAt: cache)
        let parameters = CheckpointGenerationParameters(
            prompt: "a lighthouse on a cliff at sunset, oil painting",
            negativePrompt: "blurry, low quality",
            width: size, height: size, steps: 8,
            guidance: pipeline.checkpoint.family.defaultGuidance, seed: 42
        )
        let latent = try pipeline.denoise(parameters, policy: .unconstrained, previewEvery: 0, onPreview: nil, onStep: { _, _ in true })
        eval(latent)
        pipeline.releaseDenoiser()
        Memory.clearCache()

        var started = Date()
        let whole = try pipeline.decode(latent, tiling: nil)
        let wholeSeconds = Date().timeIntervalSince(started)
        started = Date()
        let tiled = try pipeline.decode(latent, tiling: .standard)
        let tiledSeconds = Date().timeIntervalSince(started)
        let (meanError, psnr, maxError) = try XCTUnwrap(Self.compare(whole, tiled))
        print("[decode] \(size) px, tiled vs whole: mean |Δ| \(String(format: "%.3f", meanError)) / 255, max |Δ| \(maxError), PSNR \(String(format: "%.1f", psnr)) dB; whole \(String(format: "%.2f", wholeSeconds)) s, tiled \(String(format: "%.2f", tiledSeconds)) s")
        // bfloat16 rounding differs between the paths in a handful of
        // high-contrast pixels; the picture as a whole must not move.
        XCTAssertLessThan(meanError, 1.0, "tiled decode drifts from the whole-picture decode")
        XCTAssertGreaterThan(psnr, 40, "tiled decode drifts from the whole-picture decode")
    }

    func testPipelineMemory() throws {
        let cache = try compactCopy()
        let size = Int(environment["ARI_CHECKPOINT_SIZE"] ?? "") ?? 512
        let steps = Int(environment["ARI_CHECKPOINT_STEPS"] ?? "") ?? 8
        let mode = environment["ARI_MEMORY_MODE"] ?? "phone"
        let sampler = FootprintSampler()
        sampler.start()
        defer { sampler.stop() }

        var policy: CheckpointMemoryPolicy
        if mode == "unconstrained" {
            policy = .unconstrained
        } else {
            // What a 12 GB iPhone gets: about 8 GB to Ari (the budget the app
            // computes from os_proc_available_memory at the start).
            let budget = Int(environment["ARI_MEMORY_BUDGET_MB"] ?? "") ?? 7_000
            policy = .constrained(
                budgetBytes: budget << 20,
                availableBytes: { Int64(budget << 20) - FootprintSampler.footprint() },
                stageLog: { stage in
                    print("[memory] \(stage): footprint \(FootprintSampler.footprint() >> 20) MB, MLX active \(Memory.activeMemory >> 20) MB, cache \(Memory.cacheMemory >> 20) MB")
                }
            )
        }
        if mode == "phone-whole" { policy.tiling = nil }
        let started = Date()
        let pipeline = try CheckpointPipeline(compactCacheAt: cache)
        let image = try pipeline.generate(
            CheckpointGenerationParameters(
                prompt: "a lighthouse on a cliff at sunset, oil painting",
                negativePrompt: "blurry, low quality",
                width: size, height: size, steps: steps,
                guidance: pipeline.checkpoint.family.defaultGuidance, seed: 42
            ),
            memory: policy,
            onDecode: { sampler.mark(); print("[memory] decode starts: footprint \(FootprintSampler.footprint() >> 20) MB, peak so far \(sampler.peak >> 20) MB") }
        )
        sampler.stop()
        XCTAssertEqual(image.width, size)
        print("[memory] RESULT mode=\(mode) size=\(size) steps=\(steps): peak footprint \(sampler.peak >> 20) MB (ledger \(FootprintSampler.lifetimePeak() >> 20) MB), MLX peak \(Memory.peakMemory >> 20) MB, decode-phase peak \(sampler.peakSinceMark >> 20) MB, \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }

    /// Mean and max absolute 8-bit difference, and PSNR.
    static func compare(_ a: CGImage, _ b: CGImage) -> (Double, Double, Int)? {
        guard a.width == b.width, a.height == b.height,
              let da = a.dataProvider?.data as Data?, let db = b.dataProvider?.data as Data?,
              da.count == db.count else { return nil }
        var sum = 0.0
        var squares = 0.0
        var maxError = 0
        for (x, y) in zip(da, db) {
            let d = abs(Int(x) - Int(y))
            sum += Double(d)
            squares += Double(d * d)
            maxError = max(maxError, d)
        }
        let n = Double(da.count)
        let mse = squares / n
        return (sum / n, mse == 0 ? 99 : 10 * log10(255 * 255 / mse), maxError)
    }
}

/// Samples the process's physical footprint every 5 ms and keeps the peak.
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var _peak: Int64 = 0
    private var _peakSinceMark: Int64 = 0
    private var thread: Thread?

    var peak: Int64 { lock.withLock { _peak } }
    var peakSinceMark: Int64 { lock.withLock { _peakSinceMark } }

    func mark() { lock.withLock { _peakSinceMark = 0 } }

    func start() {
        running = true
        let thread = Thread { [weak self] in
            while let self, self.lock.withLock({ self.running }) {
                let now = Self.footprint()
                self.lock.withLock {
                    self._peak = max(self._peak, now)
                    self._peakSinceMark = max(self._peakSinceMark, now)
                }
                usleep(5_000)
            }
        }
        self.thread = thread
        thread.start()
    }

    func stop() { lock.withLock { running = false } }

    static func footprint() -> Int64 {
        vmInfo().map { Int64($0.phys_footprint) } ?? 0
    }

    static func lifetimePeak() -> Int64 {
        vmInfo().map { Int64($0.ledger_phys_footprint_peak) } ?? 0
    }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}
