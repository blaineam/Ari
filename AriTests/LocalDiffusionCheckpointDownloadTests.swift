//
//  LocalDiffusionCheckpointDownloadTests.swift
//  AriTests
//
//  Downloading a single-file checkpoint from the picture-model directory,
//  with the network stubbed: the file lands in a hidden staging folder, its
//  header is checked, and only then is it moved to the model's own folder
//  with a manifest, where it lists like an imported checkpoint. A download
//  that isn't a checkpoint is refused and leaves nothing behind, and a model
//  already on disk isn't fetched again. Folders use unique ids in the
//  simulator's own model folder and are removed afterwards. MLX is never
//  touched.
//

import XCTest
import CheckpointKit
@testable import Ari

@MainActor
final class LocalDiffusionCheckpointDownloadTests: XCTestCase {

    private let diffusion = LocalDiffusion.shared
    private var id: String!
    private var savedPreferred: String?

    override func setUp() async throws {
        try await super.setUp()
        id = "cov-dl-\(UUID().uuidString.prefix(8))"
        ProviderStub.reset()
        ProviderStub.chunkSize = 1 << 16
        HFRepoDownloader.testProtocolClasses = [ProviderStub.self]
        savedPreferred = UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey)
        UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey)
    }

    override func tearDown() async throws {
        HFRepoDownloader.testProtocolClasses = nil
        ProviderStub.reset()
        let manager = FileManager.default
        try? manager.removeItem(at: LocalDiffusion.directory.appendingPathComponent(id))
        try? manager.removeItem(at: LocalDiffusion.directory.appendingPathComponent(".downloading-\(id!)"))
        if let savedPreferred { UserDefaults.standard.set(savedPreferred, forKey: LocalDiffusion.preferredModelKey) }
        else { UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey) }
        diffusion.didImport()
        try await super.tearDown()
    }

    private func entry(bytes: Int64) throws -> PictureModelDirectory.Entry {
        let json = """
        {"version": 1, "models": [{
          "id": "\(id!)", "kind": "checkpoint", "name": "Cov Checkpoint",
          "summary": {"en": "A test checkpoint."}, "family": "sdxl",
          "repository": "test/cov-checkpoint", "file": "cov.safetensors",
          "bytes": \(bytes), "minimumMemoryGB": 8, "platforms": ["ios", "macos"],
          "nativeSize": 1024, "licence": "MIT", "licenceKind": "mit",
          "licenceURL": "https://example.com/licence"
        }]}
        """
        return try XCTUnwrap(try PictureModelDirectory.parse(Data(json.utf8)).models.first)
    }

    private var folder: URL { LocalDiffusion.directory.appendingPathComponent(id) }
    private var staging: URL { LocalDiffusion.directory.appendingPathComponent(".downloading-\(id!)") }

    func testACheckpointIsDownloadedCheckedAndListedLikeAnImportedOne() async throws {
        let checkpoint = LocalDiffusion.syntheticSDXLCheckpoint()
        ProviderStub.enqueue(.data(checkpoint))
        let entry = try entry(bytes: Int64(checkpoint.count))

        try await diffusion.downloadCheckpoint(entry)

        XCTAssertEqual(ProviderStub.recorded.first?.url, "https://huggingface.co/test/cov-checkpoint/resolve/main/cov.safetensors")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("cov.safetensors")), checkpoint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "staging is gone once it is installed")
        let listed = try XCTUnwrap(diffusion.importedModels().first { $0.id == id })
        XCTAssertEqual(listed.displayName, "Cov Checkpoint")
        XCTAssertTrue(diffusion.isInstalled(listed))
        XCTAssertNil(diffusion.downloadProgress[id], "progress is cleared when it's done")
        XCTAssertEqual(UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey), id,
                       "the first model downloaded becomes the preferred one")

        // Already on disk: nothing more is fetched.
        let requests = ProviderStub.recorded.count
        try await diffusion.downloadCheckpoint(entry)
        XCTAssertEqual(ProviderStub.recorded.count, requests)
    }

    func testSomethingThatIsNotACheckpointIsRefusedAndLeavesNothing() async throws {
        ProviderStub.enqueue(.text("<html>Sign in to continue</html>"))
        let entry = try entry(bytes: 1_000)
        do {
            try await diffusion.downloadCheckpoint(entry)
            XCTFail("a web page is not a checkpoint")
        } catch ModelImportError.checkpoint {
            // refused with the reason
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "the partial download is removed")
        XCTAssertNil(diffusion.downloadProgress[id])
        XCTAssertNil(UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey))
    }

    func testAFailedConnectionIsReportedAndCleanedUp() async throws {
        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        let entry = try entry(bytes: 1_000)
        do {
            try await diffusion.downloadCheckpoint(entry)
            XCTFail("no network, no model")
        } catch {
            XCTAssertNotNil(error)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testNotEnoughRoomIsSaidBeforeAnythingIsFetched() async throws {
        let entry = try entry(bytes: Int64.max / 4)
        do {
            try await diffusion.downloadCheckpoint(entry)
            XCTFail("a checkpoint bigger than the disk can't start")
        } catch ModelImportError.notEnoughSpace {
            // said up front
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testCoreMLEntriesAreLeftToTheHubDownload() async throws {
        let json = """
        {"version": 1, "models": [{
          "id": "\(id!)", "kind": "coreML", "name": "Core ML", "summary": {"en": "x"}, "family": "sd15",
          "repository": "apple/x", "resourcePath": "compiled", "resources": ["Unet.mlmodelc"],
          "bytes": 10, "minimumMemoryGB": 4, "platforms": ["ios"], "nativeSize": 512,
          "licence": "MIT", "licenceKind": "mit", "licenceURL": "https://example.com"
        }]}
        """
        let entry = try XCTUnwrap(try PictureModelDirectory.parse(Data(json.utf8)).models.first)
        try await diffusion.downloadCheckpoint(entry)
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }
}
