//
//  ModelStorageTests.swift
//  Ari
//
//  Model data location + the one-time move out of ~/Documents. Temp folders only.
//

import XCTest
@testable import Ari

final class ModelStorageTests: XCTestCase {
    private var temp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent("ModelStorageTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ModelStorage.rootOverride = nil
        try? fm.removeItem(at: temp)
    }

    private var docs: URL { temp.appendingPathComponent("Documents", isDirectory: true) }
    private var newRoot: URL { temp.appendingPathComponent("Support/Ari/Models", isDirectory: true) }

    /// Builds the layout an old version left behind and returns the snapshot folder.
    @discardableResult
    private func makeLegacyModel(org: String = "mlx-community", repo: String = "Tiny-4bit", link: Bool = true) throws -> URL {
        let snap = docs.appendingPathComponent("huggingface/models/\(org)/\(repo)", isDirectory: true)
        try fm.createDirectory(at: snap, withIntermediateDirectories: true)
        try Data(#"{"model_type":"llama"}"#.utf8).write(to: snap.appendingPathComponent("config.json"))
        try Data("w".utf8).write(to: snap.appendingPathComponent("model.safetensors"))
        try Data("done".utf8).write(to: snap.appendingPathComponent(MLXModelDownloader.completeMarkerFilename))
        if link {
            let farm = docs.appendingPathComponent("mlx-models", isDirectory: true)
            try fm.createDirectory(at: farm, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: farm.appendingPathComponent(repo), withDestinationURL: snap)
        }
        return snap
    }

    func testPathsFollowRootOverride() {
        ModelStorage.rootOverride = newRoot
        XCTAssertEqual(MLXModelDownloader.modelsDirectory.path, newRoot.appendingPathComponent("mlx-models").path)
        XCTAssertEqual(MLXModelDownloader.hubCacheDirectory.path, newRoot.appendingPathComponent("huggingface/models").path)
        XCTAssertEqual(ModelStorage.hubDownloadBase.path, newRoot.appendingPathComponent("huggingface").path)
        XCTAssertTrue(fm.fileExists(atPath: newRoot.appendingPathComponent("mlx-models").path), "models folder is created")
    }

    #if os(macOS)
    func testMacRootIsApplicationSupportNeverDocuments() {
        let root = ModelStorage.platformRoot().path
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        XCTAssertTrue(root.contains("/Library/Application Support/Ari/Models"))
        XCTAssertFalse(root.hasPrefix(documents))
    }
    #endif

    func testMigrationMovesModelAndRelinksSymlink() throws {
        let snap = try makeLegacyModel()
        let report = ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)

        XCTAssertTrue(report.leftInPlace.isEmpty)
        XCTAssertEqual(report.relinkedSymlinks, 1)
        let moved = newRoot.appendingPathComponent("huggingface/models/mlx-community/Tiny-4bit")
        XCTAssertTrue(fm.fileExists(atPath: moved.appendingPathComponent("model.safetensors").path))
        XCTAssertFalse(fm.fileExists(atPath: snap.path))

        // Old folders are gone; Documents is clean.
        XCTAssertFalse(fm.fileExists(atPath: docs.appendingPathComponent("huggingface").path))
        XCTAssertFalse(fm.fileExists(atPath: docs.appendingPathComponent("mlx-models").path))

        // The model still resolves through the symlink farm and the resolver.
        ModelStorage.rootOverride = newRoot
        let link = MLXModelDownloader.modelsDirectory.appendingPathComponent("Tiny-4bit")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), moved.path)
        let resolved = MLXModelDownloader.resolveModelDirectory("Tiny-4bit")
        XCTAssertEqual(resolved?.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
    }

    func testMigrationIsIdempotentAndNoOpWithoutLegacyFolders() throws {
        XCTAssertEqual(ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot), .init())
        try makeLegacyModel()
        ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)
        let second = ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)
        XCTAssertEqual(second, .init())
        XCTAssertTrue(fm.fileExists(atPath: newRoot.appendingPathComponent("huggingface/models/mlx-community/Tiny-4bit/config.json").path))
    }

    func testMigrationMergesIntoExistingNewHubWithoutOverwriting() throws {
        try makeLegacyModel(repo: "Old-Model")
        // A model downloaded by the new build, plus a name clash with the legacy one.
        let fresh = newRoot.appendingPathComponent("huggingface/models/mlx-community/Fresh", isDirectory: true)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: fresh.appendingPathComponent("keep.txt"))
        let clash = newRoot.appendingPathComponent("huggingface/models/mlx-community/Old-Model", isDirectory: true)
        try fm.createDirectory(at: clash, withIntermediateDirectories: true)
        try Data("newer".utf8).write(to: clash.appendingPathComponent("keep.txt"))

        let report = ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)

        // Clashing model stays in the old place, untouched; nothing is deleted.
        XCTAssertEqual(report.leftInPlace.count, 2, "clashing snapshot and its symlink stay")
        XCTAssertTrue(fm.fileExists(atPath: docs.appendingPathComponent("huggingface/models/mlx-community/Old-Model/model.safetensors").path))
        XCTAssertEqual(try String(contentsOf: clash.appendingPathComponent("keep.txt"), encoding: .utf8), "newer")
        XCTAssertTrue(fm.fileExists(atPath: fresh.appendingPathComponent("keep.txt").path))
    }

    func testRealFoldersInModelFarmAreMoved() throws {
        let farm = docs.appendingPathComponent("mlx-models/Direct", isDirectory: true)
        try fm.createDirectory(at: farm, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: farm.appendingPathComponent("config.json"))
        let report = ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)
        XCTAssertEqual(report.movedModelEntries, 1)
        XCTAssertTrue(fm.fileExists(atPath: newRoot.appendingPathComponent("mlx-models/Direct/config.json").path))
        XCTAssertFalse(fm.fileExists(atPath: docs.appendingPathComponent("mlx-models").path))
    }

    func testNonEmptyLegacyFolderIsNeverRemoved() throws {
        try makeLegacyModel()
        try Data("mine".utf8).write(to: docs.appendingPathComponent("huggingface/notes.txt"))
        ModelStorage.migrateLegacyLayout(legacyRoot: docs, newRoot: newRoot)
        XCTAssertTrue(fm.fileExists(atPath: docs.appendingPathComponent("huggingface/notes.txt").path))
    }

    func testExcludeFromBackupSetsFlag() throws {
        let dir = temp.appendingPathComponent("Flagged", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        ModelStorage.excludeFromBackup(dir)
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
}
