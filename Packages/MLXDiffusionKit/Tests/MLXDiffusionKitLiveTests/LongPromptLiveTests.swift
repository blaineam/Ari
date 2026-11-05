//
//  LongPromptLiveTests.swift
//  MLXDiffusionKitLiveTests
//
//  MANUAL, OPT-IN, like RealCheckpointLiveTests (same environment variables).
//
//  The claim under test: the END of a prompt longer than CLIP's 75 usable
//  tokens still steers the picture. Before long-prompt chunking, everything
//  past token 75 was thrown away, so two prompts that differed only after it
//  produced byte-identical pictures. Here the same seed, the same first ~90
//  tokens and a different closing clause must produce DIFFERENT pictures —
//  by clearly more than the run-to-run noise, which a repeat of the first
//  prompt measures.
//

import XCTest
import CoreGraphics
import ImageIO
import CheckpointKit
@testable import MLXDiffusionKit
import MLX

final class LongPromptLiveTests: XCTestCase {

    func testTheEndOfALongPromptStillChangesThePicture() throws {
        guard let path = ProcessInfo.processInfo.environment["ARI_CHECKPOINT"], !path.isEmpty else {
            throw XCTSkip("Set ARI_CHECKPOINT to an SDXL .safetensors checkpoint to run this.")
        }
        let source = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let description = try CheckpointInspector.inspect(fileAt: source)

        let opening = String(
            repeating: "a quiet harbour town at dawn, soft mist, pastel colours, wooden boats, calm water, ",
            count: 4)
        let redTail = "and one enormous glowing red balloon filling the whole sky"
        let blueTail = "and one enormous glowing blue whale filling the whole sky"

        let tokenizer = try CLIPTokenizer.bundled()
        let tokensBeforeTail = tokenizer.encode(opening).count
        XCTAssertGreaterThan(tokensBeforeTail, CLIPTokenizer.chunkLength,
                             "the tail must start past the point where prompts used to be cut")
        XCTAssertGreaterThan(tokenizer.chunkCount(for: opening + redTail), 1)

        Memory.cacheLimit = 512 << 20
        let pipeline = try CheckpointPipeline(
            checkpointAt: source, checkpoint: description, options: CheckpointLoadOptions(unetBits: nil)
        )
        // Optional: write the pictures out (ARI_LIVE_OUTPUT_DIR) to look at them.
        let outputDirectory = ProcessInfo.processInfo.environment["ARI_LIVE_OUTPUT_DIR"]
        func picture(_ prompt: String, name: String? = nil) throws -> [UInt8] {
            let image = try pipeline.generate(CheckpointGenerationParameters(
                prompt: prompt, negativePrompt: "blurry",
                width: 512, height: 512, steps: 6,
                guidance: description.family.defaultGuidance, seed: 7
            ))
            if let outputDirectory, let name {
                let url = URL(fileURLWithPath: outputDirectory).appendingPathComponent("\(name).png")
                if let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, image, nil)
                    CGImageDestinationFinalize(destination)
                }
            }
            return try XCTUnwrap(Self.pixels(of: image))
        }

        let red = try picture(opening + redTail, name: "long-red")
        let redAgain = try picture(opening + redTail)
        let blue = try picture(opening + blueTail, name: "long-blue")
        // Control for the eye: the same settings with a prompt that fits in one
        // window, so any look that comes from the checkpoint (a Turbo/Lightning
        // model run at default guidance, say) isn't blamed on chunking.
        _ = try picture("a quiet harbour town at dawn, soft mist, pastel colours, wooden boats, calm water", name: "short")
        Memory.clearCache()

        let noise = Self.meanAbsoluteDifference(red, redAgain)
        let effect = Self.meanAbsoluteDifference(red, blue)
        print("[live] same prompt twice: \(noise) / 255; different closing clause: \(effect) / 255")
        XCTAssertGreaterThan(effect, 2.0, "a changed ending past token 75 must change the picture")
        XCTAssertGreaterThan(effect, noise * 4, "and by far more than run-to-run noise")
    }

    static func pixels(of image: CGImage) -> [UInt8]? {
        guard let data = image.dataProvider?.data as Data? else { return nil }
        return [UInt8](data)
    }

    static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var total = 0
        for i in 0..<n { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(n)
    }
}
