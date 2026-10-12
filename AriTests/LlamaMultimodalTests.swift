//
//  LlamaMultimodalTests.swift
//  AriTests
//
//  Vision-model detection by name, and the legacy mmproj manager that now only
//  answers "built in" for those models.
//

import XCTest
@testable import Ari

final class LlamaMultimodalTests: XCTestCase {

    func testVisionModelsAreRecognisedByName() {
        for name in ["Qwen2.5-VL-3B-Instruct-4bit", "qwen2-vl-2b", "SmolVLM-500M-Instruct-bf16", "foo-vlm", "vlm-bar",
                     "model-vl-4bit", "llava-vision", "gemma-4-e2b-it-4bit", "Gemma4-x"] {
            XCTAssertTrue(isMLXVisionModel(name), name)
        }
        for name in ["Qwen3-4B-4bit", "DeepSeek-R1-Distill-Qwen-1.5B-4bit", "gemma-3n-E2B-it-lm-4bit", "gpt-oss-20b-MXFP4-Q4"] {
            XCTAssertFalse(isMLXVisionModel(name), name)
        }
    }

    func testTheManagerReportsBuiltInVisionAndNoSeparateProjector() {
        let manager = LlamaMultimodalManager.shared
        XCTAssertTrue(manager.modelHasVisionSupport("gemma-4-e4b-it-4bit"))
        XCTAssertFalse(manager.modelHasVisionSupport("Qwen3-4B-4bit"))
        XCTAssertEqual(manager.getMmprojName(forModel: "SmolVLM-500M"), "Built-in VLM")
        XCTAssertNil(manager.getMmprojName(forModel: "Qwen3-4B-4bit"))
        XCTAssertNil(manager.getMmprojPath(forModel: "SmolVLM-500M"))
    }

    func testTheLegacyAssociationCallsAreHarmlessNoOps() {
        let manager = LlamaMultimodalManager.shared
        manager.setMmproj("x.gguf", forModel: "SmolVLM-500M")
        manager.removeMmprojAssociation(forModel: "SmolVLM-500M")
        manager.refreshMmprojList()
        XCTAssertTrue(manager.downloadedMmproj.isEmpty)
        XCTAssertEqual(manager.mmprojDirectory().lastPathComponent, "mmproj")
        XCTAssertTrue(isLocalVisionEnabled)
    }
}
