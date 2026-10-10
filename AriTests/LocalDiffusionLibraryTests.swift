//
//  LocalDiffusionLibraryTests.swift
//  AriTests
//
//  On-device pictures, short of making one: the models on disk (imported Core
//  ML folders and checkpoints), which of them a conversation uses here, what
//  removing one undoes, and that asking an unrunnable model for a picture
//  fails with a sentence rather than a crash. A checkpoint on the simulator
//  must be refused before MLX is ever touched — MLX aborts the process here
//  (reference_mlx_simulator_abort) — so reaching the assertion is the test.
//  Folders are created under unique ids in the simulator's own model folder
//  and removed afterwards.
//

import XCTest
import CoreML
import CheckpointKit
@testable import Ari

@MainActor
final class LocalDiffusionLibraryTests: XCTestCase {

    private let diffusion = LocalDiffusion.shared
    private var created: [URL] = []
    private var savedPreferred: String?

    override func setUp() async throws {
        try await super.setUp()
        savedPreferred = UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey)
        UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey)
        diffusion.generationContext = nil
    }

    override func tearDown() async throws {
        for url in created { try? FileManager.default.removeItem(at: url) }
        created = []
        if let savedPreferred {
            UserDefaults.standard.set(savedPreferred, forKey: LocalDiffusion.preferredModelKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey)
        }
        diffusion.generationContext = nil
        diffusion.didImport()
        try await super.tearDown()
    }

    // MARK: Fixtures

    /// An imported Core ML folder: the right names, nothing a pipeline can load.
    private func importCoreMLFolder(name: String, xl: Bool = false) throws -> String {
        let id = "cov-\(UUID().uuidString.prefix(8))"
        let folder = LocalDiffusion.directory.appendingPathComponent(id, isDirectory: true)
        created.append(folder)
        let manager = FileManager.default
        var pieces = ["TextEncoder.mlmodelc", "VAEDecoder.mlmodelc", "Unet.mlmodelc"]
        if xl { pieces.append("TextEncoder2.mlmodelc") }
        for piece in pieces {
            try manager.createDirectory(at: folder.appendingPathComponent(piece), withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("vocab.json"))
        try Data("#version: 0.2\n".utf8).write(to: folder.appendingPathComponent("merges.txt"))
        let manifest = LocalDiffusion.ImportedManifest(
            displayName: name, architecture: xl ? .stableDiffusionXL : .stableDiffusion, importedAt: Date(), checkpoint: nil)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(LocalDiffusion.manifestName))
        diffusion.didImport()
        return id
    }

    /// A copied checkpoint: a synthetic SDXL header in the model's folder.
    private func importCheckpoint(name: String) throws -> String {
        let id = "cov-ckpt-\(UUID().uuidString.prefix(8))"
        let folder = LocalDiffusion.directory.appendingPathComponent(id, isDirectory: true)
        created.append(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = "model.safetensors"
        let data = LocalDiffusion.syntheticSDXLCheckpoint()
        try data.write(to: folder.appendingPathComponent(file))
        let info = CheckpointInfo(family: .sdxl, prediction: .epsilon, fileName: file, bookmark: nil,
                                  fileSize: Int64(data.count), parameterCount: 1)
        let manifest = LocalDiffusion.ImportedManifest(displayName: name, architecture: .stableDiffusionXL,
                                                       importedAt: Date(), checkpoint: info)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(LocalDiffusion.manifestName))
        diffusion.didImport()
        return id
    }

    private func model(_ id: String) throws -> LocalDiffusionModel {
        try XCTUnwrap(diffusion.importedModels().first { $0.id == id })
    }

    // MARK: The library

    func testAnImportedFolderIsListedSelectableAndPreferred() throws {
        let id = try importCoreMLFolder(name: "Zz Cov Pictures")
        let imported = try model(id)
        XCTAssertEqual(imported.displayName, "Zz Cov Pictures")
        XCTAssertTrue(imported.isImported)
        XCTAssertEqual(imported.architecture, .stableDiffusion)
        XCTAssertEqual(imported.nativeSize, 512)
        XCTAssertTrue(diffusion.isInstalled(imported))
        XCTAssertTrue(diffusion.listedModels().contains(imported))
        XCTAssertTrue(diffusion.selectableModels().contains(imported))
        XCTAssertFalse(diffusion.selectableModels(unsupportedReason: { _ in "no" }).contains(imported))
        XCTAssertGreaterThan(diffusion.diskUsage(of: imported), 0)
        XCTAssertNil(diffusion.checkpointFileURL(imported), "not a checkpoint")

        UserDefaults.standard.set(id, forKey: LocalDiffusion.preferredModelKey)
        XCTAssertEqual(diffusion.preferredInstalledModel, imported)
        XCTAssertNil(diffusion.preferredRemotePictureModel, "a local id is not a remote tag")
    }

    func testAnXLFolderIsRecognisedByItsSecondEncoder() throws {
        let id = try importCoreMLFolder(name: "Cov XL", xl: true)
        XCTAssertEqual(try model(id).architecture, .stableDiffusionXL)
        XCTAssertEqual(try model(id).nativeSize, 1024)
    }

    func testAFolderMissingAPieceIsNotListed() throws {
        let id = try importCoreMLFolder(name: "Broken")
        try FileManager.default.removeItem(at: LocalDiffusion.directory.appendingPathComponent(id).appendingPathComponent("Unet.mlmodelc"))
        XCTAssertNil(diffusion.importedModels().first { $0.id == id })
    }

    func testAConversationsPictureModel() throws {
        let id = try importCoreMLFolder(name: "Cov Chosen")
        let chosen = try model(id)

        XCTAssertEqual(diffusion.pictureModel(forID: id), chosen)
        XCTAssertNil(diffusion.pictureModel(forID: nil))
        XCTAssertNil(diffusion.pictureModel(forID: "no-such-model"))
        let here = RemotePictureModel.tagPrefix + DeviceIdentification.deviceID + "\n" + id
        XCTAssertEqual(diffusion.pictureModel(forID: here), chosen, "a remote tag naming this device is local")
        XCTAssertNil(diffusion.pictureModel(forID: RemotePictureModel.tagPrefix + "other-device\n" + id))

        var conversation = Conversation()
        conversation.pictureModelID = id
        XCTAssertEqual(diffusion.pictureModel(for: conversation), chosen)
        conversation.pictureModelID = RemotePictureModel.tagPrefix + "other-device\n" + id
        XCTAssertNil(diffusion.pictureModel(for: conversation), "chosen on another device: nothing here")
        XCTAssertNil(diffusion.remotePictureModel(for: conversation), "that device isn't online")

        var picturesOnly = Conversation()
        picturesOnly.picturesOnlyModelID = "missing"
        XCTAssertNil(diffusion.pictureModel(for: picturesOnly), "never the default in its place")
        picturesOnly.picturesOnlyModelID = id
        XCTAssertEqual(diffusion.pictureModel(for: picturesOnly), chosen)
    }

    func testRemovingAModelForgetsItEverywhere() async throws {
        let id = try importCoreMLFolder(name: "Cov Removed")
        let doomed = try model(id)
        UserDefaults.standard.set(id, forKey: LocalDiffusion.preferredModelKey)
        CheckpointGenerationSettings(steps: 30, guidance: 5, size: 512, sampler: .euler, negativePrompt: "", eightBitUNet: nil)
            .save(modelID: id)
        let revision = diffusion.revision

        await diffusion.remove(doomed)

        XCTAssertFalse(FileManager.default.fileExists(atPath: diffusion.location(of: doomed).path))
        XCTAssertNil(UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey))
        XCTAssertNil(UserDefaults.standard.data(forKey: CheckpointGenerationSettings.key(for: id)))
        XCTAssertGreaterThan(diffusion.revision, revision)
        XCTAssertFalse(diffusion.isInstalled(doomed))
    }

    // MARK: Asking for a picture

    func testACoreMLFolderThatWontLoadFailsWithASentence() async throws {
        let id = try importCoreMLFolder(name: "Cov Unloadable")
        let unloadable = try model(id)
        do {
            _ = try await diffusion.generate(prompt: "a fox", model: unloadable, steps: 2)
            XCTFail("empty model folders can't make a picture")
        } catch LocalDiffusionError.pipelineFailed(let detail) {
            XCTAssertFalse(detail.isEmpty)
        }
        XCTAssertNil(diffusion.stage, "the run's state is cleared")
        XCTAssertNil(diffusion.progress)
        await diffusion.unload()
    }

    func testACheckpointIsRefusedOnTheSimulatorBeforeMLX() async throws {
        let id = try importCheckpoint(name: "Cov Checkpoint")
        let checkpoint = try model(id)
        XCTAssertNotNil(checkpoint.checkpoint)
        XCTAssertTrue(diffusion.isInstalled(checkpoint), "the file is in its folder")
        XCTAssertEqual(diffusion.checkpointFileURL(checkpoint)?.lastPathComponent, "model.safetensors")
        #if targetEnvironment(simulator)
        XCTAssertFalse(CheckpointSupport.hasRuntime)
        XCTAssertNotNil(LocalDiffusionCatalog.unsupportedReason(checkpoint))
        do {
            _ = try await diffusion.generate(prompt: "a fox", model: checkpoint)
            XCTFail("MLX can't run here")
        } catch LocalDiffusionError.unsupportedDevice(let reason) {
            XCTAssertFalse(reason.isEmpty)
        }
        // Reaching this line is the assertion that nothing touched MLX.
        XCTAssertFalse(diffusion.selectableModels().contains(checkpoint))
        #endif
    }

    func testAModelThatIsntHereIsNotInstalledOrGenerated() async throws {
        let missing = LocalDiffusionModel(
            id: "cov-missing-\(UUID().uuidString.prefix(6))", displayName: "Missing", summary: "", architecture: .stableDiffusion,
            repository: nil, resourcePath: "", resources: [], prefersNeuralEngine: true,
            approximateGigabytes: 1, nativeSize: 512, licence: "")
        do {
            _ = try await diffusion.generate(prompt: "x", model: missing)
            XCTFail()
        } catch LocalDiffusionError.notInstalled(let name) {
            XCTAssertEqual(name, "Missing")
        }
        do {
            try await diffusion.install(missing)
            XCTFail("nothing to download it from")
        } catch LocalDiffusionError.notInstalled(let name) {
            XCTAssertEqual(name, "Missing")
        }

        var tooBig = missing
        tooBig.minimumMemoryGigabytes = 100_000
        do {
            try await diffusion.install(tooBig)
            XCTFail("refused before any download")
        } catch LocalDiffusionError.unsupportedDevice(let reason) {
            XCTAssertTrue(reason.hasPrefix("Needs"), reason)
        }
        diffusion.cancelDownload(missing)
        diffusion.cancelDownload(id: missing.id)
        diffusion.cancelGeneration()
    }

    func testPNGFileGenerationNeedsAModel() async throws {
        diffusion.generationContext = LocalDiffusion.PictureContext(modelID: "no-such-model", overrides: nil)
        UserDefaults.standard.set("also-missing", forKey: LocalDiffusion.preferredModelKey)
        // With no runnable model anywhere the call is refused up front; with
        // one, it fails at the empty pipeline. Either way it says so.
        do {
            _ = try await diffusion.generatePNGFile(prompt: "x")
            XCTFail()
        } catch let error as LocalDiffusionError {
            XCTAssertNotNil(error.errorDescription)
        }
    }

    // MARK: Small parts

    func testEveryErrorHasASentence() {
        let errors: [LocalDiffusionError] = [.notInstalled("M"), .pipelineFailed("d"), .noImage, .cancelled,
                                             .unsupportedDevice("why"), .leftTheScreen]
        for error in errors { XCTAssertFalse(error.errorDescription?.isEmpty ?? true) }
        XCTAssertEqual(LocalDiffusionError.unsupportedDevice("why").errorDescription, "why")
        XCTAssertTrue(LocalDiffusionError.pipelineFailed("boom").errorDescription!.contains("boom"))

        XCTAssertTrue(CheckpointGenerationError.fileMissing("Pony").errorDescription!.contains("Pony"))
        XCTAssertNotNil(CheckpointGenerationError.differentModel.errorDescription)
        let memory = CheckpointGenerationError.notEnoughMemory(needed: 8 << 30, available: 2 << 30).errorDescription!
        XCTAssertTrue(memory.contains("GB"), memory)
    }

    func testTheCancelFlagRemembersWhy() {
        let flag = CancelFlag()
        XCTAssertFalse(flag.isSet)
        flag.set()
        XCTAssertTrue(flag.isSet)
        XCTAssertFalse(flag.leftTheScreen)
        flag.set(leftTheScreen: true)
        XCTAssertTrue(flag.leftTheScreen)
        flag.set()
        XCTAssertTrue(flag.leftTheScreen, "a later plain cancel doesn't forget the background")
    }

    func testPreviewsFromLatents() throws {
        XCTAssertNil(LocalDiffusion.previewImage(rgb: [1, 2], width: 1, height: 1), "wrong byte count")
        let image = try XCTUnwrap(LocalDiffusion.previewImage(rgb: [UInt8](repeating: 9, count: 12), width: 2, height: 2))
        XCTAssertEqual(image.width, 2)
        let png = try XCTUnwrap(LocalDiffusion.pngData(image))
        XCTAssertEqual(PhotoLoader.image(from: png)?.height, 2)

        let latent = MLShapedArray<Float32>(scalars: [Float32](repeating: 0.5, count: 4 * 3 * 5), shape: [1, 4, 3, 5])
        let preview = try XCTUnwrap(LocalDiffusion.preview(coreMLLatent: latent, family: .sd15))
        XCTAssertEqual([preview.width, preview.height], [5, 3])
        let wrong = MLShapedArray<Float32>(scalars: [Float32](repeating: 0, count: 6), shape: [1, 6])
        XCTAssertNil(LocalDiffusion.preview(coreMLLatent: wrong, family: .sd15))
    }

    func testTheFirstDecodeGuessScalesWithArea() {
        XCTAssertEqual(LocalDiffusion.guessDecodeSeconds(size: 1024), 3, accuracy: 0.001)
        XCTAssertEqual(LocalDiffusion.guessDecodeSeconds(size: 512), 0.75, accuracy: 0.001)
    }

    func testTheUITestStubIsOffAndStopsWhenAsked() async throws {
        XCTAssertFalse(UITestPictureStub.isActive, "only with -AriStubPictureGenerator")
        let picture = try UITestPictureStub.solid(size: 4)
        XCTAssertEqual(picture.width, 4)
        let reporter = DiffusionReporter(stage: { _ in }, progress: { _ in }, preview: { _ in }, shouldContinue: { false })
        do {
            _ = try await UITestPictureStub.run(steps: 3, report: reporter)
            XCTFail()
        } catch LocalDiffusionError.cancelled {}
    }

    func testAdvertisedModelsRoundTripThroughAHeartbeat() throws {
        let id = try importCoreMLFolder(name: "Cov Advertised")
        let advertised = RemotePictureModel.advertised([try model(id)])
        XCTAssertEqual(advertised, [id + String(RemotePictureModel.separator) + "Cov Advertised"])
        XCTAssertNil(RemotePictureModel.parse(tag: "remote:onlydevice"))
        XCTAssertNil(RemotePictureModel.parse(tag: id))
    }

    func testCheckpointRelocationRefusesAnotherKindOfModel() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cov-relocate-\(UUID().uuidString)")
        created.append(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sd15 = CheckpointInfo(family: .sd15, prediction: .epsilon, fileName: "x.safetensors", bookmark: nil,
                                  fileSize: 1, parameterCount: 1)
        let xlFile = folder.appendingPathComponent("xl.safetensors")
        try LocalDiffusion.syntheticSDXLCheckpoint().write(to: xlFile)
        XCTAssertThrowsError(try CheckpointFiles.relocate(sd15, in: folder, to: xlFile)) { error in
            guard case CheckpointGenerationError.differentModel = error else { return XCTFail("\(error)") }
        }
        let junk = folder.appendingPathComponent("junk.safetensors")
        try Data("junk".utf8).write(to: junk)
        XCTAssertThrowsError(try CheckpointFiles.relocate(sd15, in: folder, to: junk)) { error in
            guard case ModelImportError.checkpoint = error else { return XCTFail("\(error)") }
        }

        // A bookmark that no longer resolves finds nothing.
        var referenced = sd15
        referenced.bookmark = Data("not a bookmark".utf8)
        XCTAssertNil(CheckpointFiles.resolve(referenced, in: folder))
        // A compact copy that isn't there finds nothing either.
        var compact = sd15
        compact.compactCache = "missing.safetensors"
        XCTAssertNil(CheckpointFiles.resolve(compact, in: folder))
    }

    func testAvailableMemoryIsReported() {
        // The simulator reports no per-process limit (0); a device reports one.
        XCTAssertGreaterThanOrEqual(CheckpointSupport.availableBytes(), 0)
        XCTAssertGreaterThan(CheckpointSupport.footprintBytes(), 0)
        XCTAssertTrue(CheckpointSupport.memoryLine("cov", mlxActive: 0, mlxCache: 0).contains("cov"))
    }
}
