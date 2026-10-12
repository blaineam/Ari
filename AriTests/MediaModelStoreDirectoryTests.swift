//
//  MediaModelStoreDirectoryTests.swift
//  AriTests
//
//  Where the restoration models live when nothing overrides it (the shared
//  group, or Application Support when the group is unavailable), what the
//  store lists as installed, and what removing a model gives back. Uses the
//  simulator's own container, never a real library.
//

import XCTest
@testable import Ari

@MainActor
final class MediaModelStoreDirectoryTests: XCTestCase {

    private let store = MediaModelStore.shared

    override func tearDown() async throws {
        store.directoryOverride = nil
        try await super.tearDown()
    }

    func testWithoutAnOverrideModelsLiveInAMediaModelsFolderThatExists() throws {
        store.directoryOverride = nil
        let model = MediaModelCatalog.dnCNNColor
        let url = store.compiledURL(for: model)
        XCTAssertEqual(url.lastPathComponent, "\(model.id).mlmodelc")
        let parent = url.deletingLastPathComponent()
        XCTAssertEqual(parent.lastPathComponent, "MediaModels")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(store.compiledURL(for: model), url, "the folder is resolved once and kept")
    }

    func testOnlyModelsWithFilesAreListedAndRemovingOneFreesItsSpace() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaModelStoreDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.directoryOverride = folder

        let revisionless = MediaModelCatalog.all.first { $0.revision == 0 }
        let versioned = MediaModelCatalog.all.first { $0.revision > 0 }
        XCTAssertTrue(store.installedModels().isEmpty)

        if let revisionless {
            let compiled = store.compiledURL(for: revisionless)
            try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 1_000).write(to: compiled.appendingPathComponent("weights.bin"))
            try Data(repeating: 7, count: 500).write(to: compiled.appendingPathComponent("model.mil"))
            XCTAssertTrue(store.isInstalled(revisionless), "a model without a revision needs no record")
            XCTAssertEqual(store.installedModels().map(\.id), [revisionless.id])
            XCTAssertEqual(store.diskUsage(of: revisionless), 1_500)
            let before = store.installedRevision

            store.remove(revisionless)
            XCTAssertFalse(store.isInstalled(revisionless))
            XCTAssertEqual(store.diskUsage(of: revisionless), 0)
            XCTAssertEqual(store.installedRevision, before + 1)
        }

        if let versioned {
            let compiled = store.compiledURL(for: versioned)
            try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
            XCTAssertFalse(store.isInstalled(versioned), "files without a matching install record are stale")
            XCTAssertFalse(store.isCurrent(versioned))
        }
    }
}
