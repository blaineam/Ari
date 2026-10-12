//
//  LLMVisionAndDownloadTests.swift
//  AriTests
//
//  What the local engine does with a picture when the model can't read it (or
//  isn't loaded), how it scales a picture for a vision model, and the
//  HuggingFace helper that returns early for a file already on disk. No model
//  is ever loaded: a path with no config.json makes the loader give up before
//  MLX is touched.
//

import XCTest
import UIKit
@testable import Ari

final class LLMVisionAndDownloadTests: XCTestCase {

    private func engine(named name: String) async -> LLM {
        let llm = LLM(from: "/nonexistent/cov/\(name)")
        await llm.awaitModelLoad()
        return llm
    }

    private func picture(width: CGFloat, height: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            return format
        }()).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: Scaling for a vision model

    func testPicturesAreFittedByTheirLongerSide() async {
        let llm = await engine(named: "gemma-4-e2b-it-4bit")
        let target = CGSize(width: 100, height: 100)
        XCTAssertEqual(llm.resizeImage(picture(width: 400, height: 200), to: target)?.size, CGSize(width: 100, height: 50))
        XCTAssertEqual(llm.resizeImage(picture(width: 200, height: 400), to: target)?.size, CGSize(width: 50, height: 100))
        XCTAssertEqual(llm.resizeImage(picture(width: 300, height: 300), to: target)?.size, CGSize(width: 100, height: 100))
    }

    // MARK: Responding with a picture

    @InferenceActor
    func testAVisionModelThatIsNotLoadedExplainsHowToGetOne() async {
        let llm = LLM(from: "/nonexistent/cov/gemma-4-e2b-it-4bit")
        await llm.awaitModelLoad()
        XCTAssertTrue(llm.isVLM)
        await llm.respond(to: "describe it", with: picture(width: 64, height: 32))
        XCTAssertTrue(llm.output.contains("Vision not available for gemma-4-e2b-it-4bit"), llm.output)
        XCTAssertTrue(llm.output.contains("Qwen2.5-VL"))
    }

    @InferenceActor
    func testATextModelIsToldNotToExpectToSeeThePicture() async {
        let llm = LLM(from: "/nonexistent/cov/Qwen3-4B-4bit")
        await llm.awaitModelLoad()
        XCTAssertFalse(llm.isVLM)
        await llm.respond(to: "describe it", with: picture(width: 64, height: 32))
        XCTAssertEqual(llm.history.first?.content, "[Note: This model doesn't support images. Use a VLM model for image understanding.]\ndescribe it")
        XCTAssertTrue(llm.output.hasPrefix("Error: Model not loaded"), llm.output)
    }

    @InferenceActor
    func testWithoutAPictureItIsAnOrdinaryTurn() async {
        let llm = LLM(from: "")
        await llm.respond(to: "hello", with: nil)
        XCTAssertEqual(llm.history.first?.content, "hello")
    }

    // MARK: HuggingFace helper

    func testAFileAlreadyOnDiskIsNotFetchedAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("weights".utf8).write(to: folder.appendingPathComponent("tiny.gguf"))

        var progress: [Double] = []
        let model = HuggingFaceModel.tinyLLaMA(.Q4_K_M, "system")
        let url = try await model.download(to: folder, as: "tiny.gguf") { progress.append($0) }
        XCTAssertEqual(url, folder.appendingPathComponent("tiny.gguf"))
        XCTAssertEqual(progress, [1], "already there, so complete at once")
    }

    func testPathsAppend() {
        let base = URL(fileURLWithPath: "/tmp/base")
        XCTAssertEqual(base.appending(path: "child").path, "/tmp/base/child")
    }

    func testHuggingFaceErrorsAreDistinct() {
        let errors: [HuggingFaceError] = [.network(statusCode: 404), .noFilteredURL, .urlIsNilForSomeReason]
        XCTAssertEqual(errors.count, 3)
        if case .network(let code) = errors[0] { XCTAssertEqual(code, 404) } else { XCTFail("expected a network error") }
    }
}
