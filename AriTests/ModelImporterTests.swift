//
//  ModelImporterTests.swift
//  AriTests
//
//  "Import Model…" must accept exactly what Ari's runtimes load and turn
//  everything else away before a byte is copied, with a reason. Also checks
//  the on-device picture catalog offers each platform the conversions it can
//  actually run.
//

import XCTest
import CheckpointKit
@testable import Ari

final class ModelImporterTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Builders

    @discardableResult
    private func file(_ path: String, in folder: URL, _ contents: String = "x") throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func mlxFolder(_ name: String = "Qwen3-4B-4bit", shards: [String] = ["model.safetensors"]) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try file("config.json", in: folder, #"{"model_type":"qwen3"}"#)
        try file("tokenizer.json", in: folder, "{}")
        try file("tokenizer_config.json", in: folder, "{}")
        for shard in shards { try file(shard, in: folder, String(repeating: "w", count: 4096)) }
        return folder
    }

    @discardableResult
    private func diffusionFolder(_ folder: URL, xl: Bool = false, chunked: Bool = false) throws -> URL {
        try file("TextEncoder.mlmodelc/model.mil", in: folder)
        if xl { try file("TextEncoder2.mlmodelc/model.mil", in: folder) }
        if chunked {
            try file("UnetChunk1.mlmodelc/model.mil", in: folder)
            try file("UnetChunk2.mlmodelc/model.mil", in: folder)
        } else {
            try file("Unet.mlmodelc/weights/weight.bin", in: folder, String(repeating: "u", count: 8192))
        }
        try file("VAEDecoder.mlmodelc/model.mil", in: folder)
        try file("vocab.json", in: folder, "{}")
        try file("merges.txt", in: folder, "#")
        return folder
    }

    private func planError(_ url: URL) -> ModelImportError? {
        do {
            _ = try ModelImporter.plan(for: url)
            return nil
        } catch let error as ModelImportError {
            return error
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    // MARK: Accepted

    func testAnMLXFolderIsALanguageModel() throws {
        let folder = try mlxFolder()
        let plan = try ModelImporter.plan(for: folder)
        XCTAssertEqual(plan.kind, .languageModel)
        XCTAssertEqual(plan.displayName, "Qwen3-4B-4bit")
        XCTAssertEqual(Set(plan.files), ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"])
        XCTAssertGreaterThan(plan.totalBytes, 4096)
    }

    func testCoreMLResourcesAreAnImageModel() throws {
        let folder = try diffusionFolder(root.appendingPathComponent("my-sd", isDirectory: true))
        let plan = try ModelImporter.plan(for: folder)
        XCTAssertEqual(plan.kind, .imageModel(.stableDiffusion))
        XCTAssertTrue(plan.files.contains("Unet.mlmodelc/weights/weight.bin"))
    }

    func testAChunkedXLSetIsRecognisedAsXL() throws {
        let folder = try diffusionFolder(root.appendingPathComponent("xl", isDirectory: true), xl: true, chunked: true)
        XCTAssertEqual(try ModelImporter.plan(for: folder).kind, .imageModel(.stableDiffusionXL))
    }

    /// Picking Apple's whole repository folder finds the compiled set inside
    /// and names it after the repository, not "compiled".
    func testTheCompiledFolderIsFoundInsideARepository() throws {
        let repo = root.appendingPathComponent("coreml-stable-diffusion-2-1-base", isDirectory: true)
        try file("README.md", in: repo)
        try diffusionFolder(repo.appendingPathComponent("split_einsum/compiled", isDirectory: true))
        let plan = try ModelImporter.plan(for: repo)
        XCTAssertEqual(plan.kind, .imageModel(.stableDiffusion))
        XCTAssertEqual(plan.displayName, "coreml-stable-diffusion-2-1-base")
        XCTAssertEqual(plan.source.lastPathComponent, "compiled")
    }

    // MARK: Turned away

    /// A lone .safetensors file is now read as a checkpoint (see
    /// CheckpointImportTests); one that isn't really safetensors says so. A
    /// pickle (.ckpt) is still refused, and the reason points at .safetensors.
    func testALoneWeightsFileIsJudgedByWhatItIs() throws {
        let checkpoint = try file("sd_xl_base_1.0.safetensors", in: root)
        XCTAssertEqual(planError(checkpoint), .checkpoint(.notSafetensors))
        XCTAssertEqual(planError(try file("model.ckpt", in: root)), .loneWeights("ckpt"))
        XCTAssertTrue(ModelImportError.loneWeights("ckpt").errorDescription?.contains(".safetensors") == true)
    }

    func testGGUFIsRefused() throws {
        XCTAssertEqual(planError(try file("llama-3.gguf", in: root)), .gguf)
        let folder = root.appendingPathComponent("gguf-folder", isDirectory: true)
        try file("model-Q4_K_M.gguf", in: folder)
        XCTAssertEqual(planError(folder), .gguf)
    }

    func testADiffusersCheckpointIsRefused() throws {
        let folder = root.appendingPathComponent("stable-diffusion-xl-base-1.0", isDirectory: true)
        try file("model_index.json", in: folder, "{}")
        try file("unet/diffusion_pytorch_model.safetensors", in: folder)
        XCTAssertEqual(planError(folder), .diffusersCheckpoint)
    }

    func testUncompiledPackagesAreRefused() throws {
        let folder = root.appendingPathComponent("packages", isDirectory: true)
        try file("Unet.mlpackage/Manifest.json", in: folder)
        XCTAssertEqual(planError(folder), .uncompiledCoreML)
        XCTAssertEqual(planError(folder.appendingPathComponent("Unet.mlpackage")), .uncompiledCoreML)
    }

    func testAMissingShardIsNamed() throws {
        let folder = try mlxFolder("big", shards: ["model-00001-of-00002.safetensors"])
        try file("model.safetensors.index.json", in: folder, #"""
        {"weight_map": {"a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors"}}
        """#)
        XCTAssertEqual(planError(folder), .incompleteLanguageModel(["model-00002-of-00002.safetensors"]))
    }

    func testAMissingTokenizerIsNamed() throws {
        let folder = root.appendingPathComponent("no-tokenizer", isDirectory: true)
        try file("config.json", in: folder, #"{"model_type":"llama"}"#)
        try file("model.safetensors", in: folder)
        XCTAssertEqual(planError(folder), .incompleteLanguageModel(["tokenizer.json"]))
    }

    func testAConfigWithoutAModelTypeIsRefused() throws {
        let folder = try mlxFolder("odd")
        try file("config.json", in: folder, #"{"hidden_size": 8}"#)
        XCTAssertEqual(planError(folder), .unreadableConfig)
    }

    func testAnIncompleteImageModelNamesWhatIsMissing() throws {
        let folder = root.appendingPathComponent("half", isDirectory: true)
        try file("TextEncoder.mlmodelc/model.mil", in: folder)
        try file("vocab.json", in: folder)
        guard case .incompleteImageModel(let missing) = planError(folder) else {
            return XCTFail("expected an incomplete image model")
        }
        XCTAssertEqual(Set(missing), ["merges.txt", "VAEDecoder.mlmodelc", "Unet.mlmodelc"])
    }

    func testArchivesAndStrangersAreRefused() throws {
        XCTAssertEqual(planError(try file("model.zip", in: root)), .archive)
        XCTAssertEqual(planError(try file("notes.txt", in: root)), .notAModel)
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertEqual(planError(empty), .notAModel)
    }

    // MARK: Copying

    func testTheCopyIsByteExactAndReportsProgressToOne() throws {
        let folder = try diffusionFolder(root.appendingPathComponent("copy-me", isDirectory: true))
        let plan = try ModelImporter.plan(for: folder)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let reports = LockedList()
        try ModelImporter.copy(plan, to: staging) { reports.append($0) }

        for relative in plan.files {
            XCTAssertEqual(
                try Data(contentsOf: folder.appendingPathComponent(relative)),
                try Data(contentsOf: staging.appendingPathComponent(relative)),
                relative
            )
        }
        XCTAssertEqual(reports.values.first, 0)
        XCTAssertEqual(reports.values.last, 1)
        XCTAssertEqual(reports.values, reports.values.sorted(), "progress went backwards")
        XCTAssertEqual(LocalDiffusionResources.architecture(at: staging), .stableDiffusion)
    }

    /// End to end through the public entry point: the imported image model
    /// shows up in the on-device list under the folder's name.
    @MainActor
    func testAnImportedImageModelIsListed() async throws {
        let folder = try diffusionFolder(root.appendingPathComponent("Import Test SD \(UUID().uuidString.prefix(6))", isDirectory: true))
        let result = try await ModelImporter.importModel(from: folder) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }

        let listed = LocalDiffusion.shared.importedModels().first { $0.id == result.location.lastPathComponent }
        XCTAssertEqual(listed?.displayName, folder.lastPathComponent)
        XCTAssertEqual(listed?.isImported, true)
        XCTAssertTrue(LocalDiffusion.shared.isInstalled(try XCTUnwrap(listed)))

        // A second import of the same folder is refused rather than merged.
        do {
            _ = try await ModelImporter.importModel(from: folder) { _ in }
            XCTFail("a duplicate import went through")
        } catch let error as ModelImportError {
            guard case .alreadyInstalled = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: The on-device catalog

    func testEachPlatformIsOfferedConversionsItCanRun() {
        #if os(macOS)
        XCTAssertEqual(LocalDiffusionCatalog.all.map(\.id), ["sd-1-5", "sd-2-1-base", "sdxl-base"])
        #else
        XCTAssertEqual(LocalDiffusionCatalog.all.map(\.id), ["sd-1-5-palettized", "sd-2-1-base-palettized", "sdxl-base-ios"])
        // Neural Engine conversions only: iOS refuses GPU work in the background.
        XCTAssertTrue(LocalDiffusionCatalog.all.allSatisfy(\.prefersNeuralEngine))
        #endif
        for model in LocalDiffusionCatalog.all {
            XCTAssertNotNil(model.repository)
            XCTAssertTrue(model.resources.contains("vocab.json") && model.resources.contains("merges.txt"), model.id)
            XCTAssertFalse(model.resources.contains { $0.hasSuffix(".safetensors") || $0.hasSuffix(".ckpt") }, model.id)
        }
    }

    func testXLIsWithheldFromDevicesWithoutTheMemory() {
        XCTAssertNotNil(LocalDiffusionCatalog.unsupportedReason(LocalDiffusionCatalog.sdxlMobile, memoryGigabytes: 6))
        XCTAssertNil(LocalDiffusionCatalog.unsupportedReason(LocalDiffusionCatalog.sdxlMobile, memoryGigabytes: 8))
        XCTAssertNil(LocalDiffusionCatalog.unsupportedReason(LocalDiffusionCatalog.sd21Mobile, memoryGigabytes: 6))
    }

    func testNothingIsInstalledFromAnEmptyFolder() {
        let empty = root.appendingPathComponent("nothing", isDirectory: true)
        XCTAssertNil(LocalDiffusionResources.architecture(at: empty))
        XCTAssertEqual(Set(LocalDiffusionResources.missingPieces(at: empty)),
                       ["vocab.json", "merges.txt", "TextEncoder.mlmodelc", "VAEDecoder.mlmodelc", "Unet.mlmodelc"])
    }
}

/// Progress arrives through a @Sendable closure.
private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Double] = []
    func append(_ value: Double) { lock.withLock { items.append(value) } }
    var values: [Double] { lock.withLock { items } }
}
