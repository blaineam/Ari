//
//  LocalEngineBackendTests.swift
//  AriTests
//
//  The ChatModelBackend adapter over the on-device engine: which model it
//  picks, whether it reports itself available, and how it fails. A model that
//  is "too large for this device" is refused before the loader reaches MLX,
//  so that is the one way to exercise a present model without aborting the
//  Simulator.
//

import XCTest
@testable import Ari

final class LocalEngineBackendTests: XCTestCase {

    private let fm = FileManager.default
    private var scratch: [URL] = []
    private var saved: SavedDefaults!

    override func setUp() {
        super.setUp()
        saved = SavedDefaults(["AppIntentsModel"])
    }

    override func tearDown() {
        saved.restore()
        for url in scratch { try? fm.removeItem(at: url) }
        scratch = []
        super.tearDown()
    }

    private func installOversizedModel(named name: String) throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("leb-\(UUID().uuidString)").appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        scratch.append(dir.deletingLastPathComponent())
        try Data(#"{"model_type": "test"}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
        let weights = dir.appendingPathComponent("model.safetensors")
        XCTAssertTrue(fm.createFile(atPath: weights.path, contents: nil))
        let handle = try FileHandle(forWritingTo: weights)
        try handle.truncate(atOffset: UInt64(ProcessInfo.processInfo.physicalMemory) * 4)
        try handle.close()
        let link = MLXModelDownloader.modelsDirectory.appendingPathComponent(name)
        try fm.createSymbolicLink(at: link, withDestinationURL: dir)
        scratch.append(link)
    }

    func testTheDisplayNameIsTheModelNameReadable() {
        XCTAssertEqual(LocalEngineBackend(modelName: "gemma-4-e2b-it-4bit").displayName, "gemma 4 e2b it")
        XCTAssertEqual(LocalEngineBackend(modelName: "Qwen3_5-4B-4bit").displayName, "Qwen3 5 4B")
    }

    func testTheModelDefaultsToTheAppIntentsChoiceThenTheRecommendedOne() {
        UserDefaults.standard.set("my-custom-model", forKey: "AppIntentsModel")
        XCTAssertEqual(LocalEngineBackend().displayName, "my custom model")
        UserDefaults.standard.removeObject(forKey: "AppIntentsModel")
        XCTAssertEqual(LocalEngineBackend().displayName,
                       LocalEngineBackend(modelName: MLXModelRegistry.recommendedLocalModelName).displayName)
    }

    func testAModelThatIsNotDownloadedIsUnavailable() {
        let backend = LocalEngineBackend(modelName: "cov-missing-\(UUID().uuidString.prefix(6))")
        XCTAssertEqual(backend.availability, .unavailable(.modelNotDownloaded))
        XCTAssertFalse(backend.availability.isAvailable)
        XCTAssertNil(LocalEngineBackend.resolveModelPath(for: "cov-missing-nothing"))
    }

    func testADownloadedModelIsAvailable() throws {
        let name = "cov-present-\(UUID().uuidString.prefix(6))"
        try installOversizedModel(named: name)
        XCTAssertEqual(LocalEngineBackend(modelName: name).availability, .available)
        XCTAssertNotNil(LocalEngineBackend.resolveModelPath(for: name))
    }

    func testRespondingWithoutTheModelThrowsNotDownloaded() async {
        let backend = LocalEngineBackend(modelName: "cov-missing-\(UUID().uuidString.prefix(6))")
        do {
            _ = try await backend.respond(to: "hi", history: [], instructions: nil)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ChatBackendError, .unavailable(.modelNotDownloaded))
        }
    }

    func testStreamingWithoutTheModelFailsTheStream() async {
        let backend = LocalEngineBackend(modelName: "cov-missing-\(UUID().uuidString.prefix(6))")
        do {
            for try await _ in backend.streamResponse(to: "hi", history: [], instructions: "ignored") {
                XCTFail("nothing to stream")
            }
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ChatBackendError, .unavailable(.modelNotDownloaded))
        }
    }

    func testAModelTooBigForTheDeviceSurfacesTheLoadError() async throws {
        let name = "cov-huge-\(UUID().uuidString.prefix(6))"
        try installOversizedModel(named: name)
        let backend = LocalEngineBackend(modelName: name)
        let history = [ChatBackendMessage(role: .user, content: "earlier"), ChatBackendMessage(role: .assistant, content: "reply")]
        do {
            _ = try await backend.respond(to: "hi", history: history, instructions: nil)
            XCTFail("expected a throw")
        } catch ChatBackendError.message(let text) {
            XCTAssertTrue(text.contains("too large for this device"), text)
        } catch {
            XCTFail("\(error)")
        }

        do {
            for try await _ in backend.streamResponse(to: "hi", history: history, instructions: nil) {
                XCTFail("nothing to stream")
            }
            XCTFail("expected a throw")
        } catch ChatBackendError.message(let text) {
            XCTAssertTrue(text.contains("too large for this device"), text)
        } catch {
            XCTFail("\(error)")
        }
    }
}
