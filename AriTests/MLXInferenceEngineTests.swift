//
//  MLXInferenceEngineTests.swift
//  AriTests
//
//  The streaming engine's answers when no model is loaded. Loading and
//  unloading touch MLX, which aborts in the Simulator, so only the paths that
//  return before any MLX call are exercised here.
//

import XCTest
import UIKit
@testable import Ari

@MainActor
final class MLXInferenceEngineTests: XCTestCase {

    private func collect(_ stream: AsyncStream<String>) async -> [String] {
        var out: [String] = []
        for await piece in stream { out.append(piece) }
        return out
    }

    func testANewEngineHoldsNothing() {
        let engine = MLXInferenceEngine()
        XCTAssertFalse(engine.isLoaded)
        XCTAssertFalse(engine.isVisionModel)
        XCTAssertNil(engine.modelPath)
        XCTAssertNil(engine.modelConfig)
    }

    func testTextGenerationWithoutAModelSaysSo() async {
        let engine = MLXInferenceEngine()
        let pieces = await collect(engine.generate(prompt: "hello", systemPrompt: "s", history: [("user", "a"), ("assistant", "b")]))
        XCTAssertEqual(pieces, ["Error: No model loaded"])
    }

    func testVisionGenerationWithoutAVisionModelSaysSo() async throws {
        let engine = MLXInferenceEngine()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let image = renderer.image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let pieces = await collect(engine.generateWithVision(prompt: "what is this?", image: image))
        XCTAssertEqual(pieces, ["Error: No vision model loaded. Use a VLM model for image understanding."])
    }

    func testStoppingAnIdleEngineIsHarmless() {
        let engine = MLXInferenceEngine()
        engine.stop()
        XCTAssertFalse(engine.isLoaded)
    }
}
