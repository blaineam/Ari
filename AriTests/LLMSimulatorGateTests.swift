//
//  LLMSimulatorGateTests.swift
//  AriTests
//
//  Releasing the local engine must not touch MLX in the Simulator, where MLX
//  can't create a Metal device and aborts the process
//  (reference_mlx_simulator_abort). Switching a conversation to a cloud model
//  runs `LLM.cleanup()`, and so does every Bot's deinit; both called
//  `Memory.clearCache()` and killed the test host mid-run (found 2026-10-09
//  when a test flipped "UseSelectedModel"). Reaching the assertions is the
//  test: before the gate, the first call aborted.
//

import XCTest
@testable import Ari

final class LLMSimulatorGateTests: XCTestCase {

    func testReleasingTheLocalEngineNeverTouchesMLXHere() {
        LLM.clearGPUCache()
        LLM.clearSharedModelCache()
        XCTAssertFalse(LLM.isGenerating, "nothing was loaded, and nothing aborted on the way")
    }
}
