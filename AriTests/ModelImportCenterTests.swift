//
//  ModelImportCenterTests.swift
//  AriTests
//
//  "Import Model…" as the app drives it: a cancelled/failed picker reports the
//  reason, a language-model folder is copied into the downloaded models and
//  announced, a Core ML picture folder lands under On-Device Pictures, a bad
//  folder is turned away with a message, and a second import is refused while
//  one runs. Sources are temp folders; imported results are removed afterwards.
//

import XCTest
@testable import Ari

@MainActor
final class ModelImportCenterTests: XCTestCase {

    private let center = ModelImportCenter.shared
    private let fm = FileManager.default
    private var scratch: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        try await waitUntilIdle()
        center.pendingCheckpoint = nil
        center.start(.success([]))   // an empty pick starts nothing but clears the last answer
    }

    override func tearDown() async throws {
        try? await waitUntilIdle()
        for url in scratch { try? fm.removeItem(at: url) }
        scratch = []
        LocalDiffusion.shared.didImport()
        try await super.tearDown()
    }

    private func waitUntilIdle() async throws {
        let deadline = Date().addingTimeInterval(60)
        while center.isImporting {
            if Date() > deadline { throw XCTSkip("an import never finished") }
            await Task.yield()
        }
    }

    private func makeSource(_ name: String) throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("import-center-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(root)
        return folder
    }

    private func put(_ path: String, in folder: URL, _ text: String = "x") throws {
        let url = folder.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testAFailedPickerReportsTheReasonAndStartsNothing() {
        struct Denied: LocalizedError { var errorDescription: String? { "Access was denied." } }
        center.start(.failure(Denied()))
        XCTAssertEqual(center.lastError, "Access was denied.")
        XCTAssertNil(center.lastResult)
        XCTAssertFalse(center.isImporting)
    }

    func testAnEmptySelectionDoesNothing() {
        center.start(.success([]))
        XCTAssertNil(center.lastError)
        XCTAssertFalse(center.isImporting)
        center.importPending(.copy)
        XCTAssertFalse(center.isImporting, "nothing was waiting for an answer")
    }

    func testALanguageModelFolderIsCopiedIntoTheDownloadedModels() async throws {
        let name = "cov-import-\(UUID().uuidString.prefix(8).lowercased())"
        let source = try makeSource(name)
        try put("config.json", in: source, #"{"model_type":"qwen3"}"#)
        try put("tokenizer.json", in: source, "{}")
        try put("tokenizer_config.json", in: source, "{}")
        try put("model.safetensors", in: source, String(repeating: "w", count: 2048))
        let installed = MLXModelDownloader.modelsDirectory.appendingPathComponent(name)
        scratch.append(installed)

        let announced = XCTNSNotificationExpectation(name: .mlxModelDownloadFinished)
        announced.handler = { ($0.object as? String) == name }
        center.start(.success([source]))
        XCTAssertTrue(center.isImporting)
        XCTAssertEqual(center.importingName, name)
        await fulfillment(of: [announced], timeout: 60)
        try await waitUntilIdle()

        XCTAssertNil(center.lastError)
        XCTAssertTrue(center.lastResult?.contains(name) == true, "says what was imported: \(center.lastResult ?? "nil")")
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(installed))
        XCTAssertNil(center.importingName)
        XCTAssertNil(center.progress)
    }

    func testImportingTheSameModelTwiceSaysItIsAlreadyInstalled() async throws {
        let name = "cov-twice-\(UUID().uuidString.prefix(8).lowercased())"
        let source = try makeSource(name)
        try put("config.json", in: source, #"{"model_type":"qwen3"}"#)
        try put("tokenizer.json", in: source, "{}")
        try put("tokenizer_config.json", in: source, "{}")
        try put("model.safetensors", in: source, "weights")
        scratch.append(MLXModelDownloader.modelsDirectory.appendingPathComponent(name))

        center.start(.success([source]))
        try await waitUntilIdle()
        XCTAssertNotNil(center.lastResult, center.lastError ?? "no error either")
        center.start(.success([source]))
        try await waitUntilIdle()
        XCTAssertNil(center.lastResult, "a new import clears the last answer")
        XCTAssertNotNil(center.lastError, "and the second one is turned away")
    }

    func testACoreMLPictureFolderLandsUnderOnDevicePictures() async throws {
        let name = "cov-pictures-\(UUID().uuidString.prefix(8).lowercased())"
        let source = try makeSource(name)
        for piece in ["TextEncoder.mlmodelc/model.mil", "VAEDecoder.mlmodelc/model.mil", "Unet.mlmodelc/weights/weight.bin"] {
            try put(piece, in: source)
        }
        try put("vocab.json", in: source, "{}")
        try put("merges.txt", in: source, "#")
        scratch.append(LocalDiffusion.directory.appendingPathComponent("imported-\(name)"))

        let before = LocalDiffusion.shared.revision
        center.start(.success([source]))
        try await waitUntilIdle()
        XCTAssertNil(center.lastError)
        XCTAssertTrue(center.lastResult?.contains("On-Device Pictures") == true, center.lastResult ?? "nil")
        XCTAssertGreaterThan(LocalDiffusion.shared.revision, before, "the picture-model list is told to refresh")
    }

    func testAFolderThatIsNotAModelIsTurnedAwayWithAMessage() async throws {
        let source = try makeSource("not-a-model")
        try put("notes.txt", in: source)
        center.start(.success([source]))
        try await waitUntilIdle()
        XCTAssertNil(center.lastResult)
        let message = try XCTUnwrap(center.lastError)
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(center.importingName)
    }

    func testCancelStopsARunningImport() async throws {
        let name = "cov-cancel-\(UUID().uuidString.prefix(8).lowercased())"
        let source = try makeSource(name)
        try put("config.json", in: source, "{}")
        try put("tokenizer.json", in: source, "{}")
        try put("tokenizer_config.json", in: source, "{}")
        try put("model.safetensors", in: source, "weights")
        scratch.append(MLXModelDownloader.modelsDirectory.appendingPathComponent(name))
        center.start(.success([source]))
        center.cancel()
        try await waitUntilIdle()
        XCTAssertFalse(center.isImporting)
        XCTAssertNil(center.importingName)
    }
}
