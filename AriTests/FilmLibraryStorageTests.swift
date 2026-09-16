//
//  FilmLibraryStorageTests.swift
//  AriTests
//
//  Films as per-film files in a shared folder, and the move out of the
//  device-only library.
//

import XCTest
@testable import Ari

final class FilmLibraryStorageTests: XCTestCase {

    private var root: URL!
    private var local: URL { root.appendingPathComponent("Local", isDirectory: true) }
    private var shared: URL { root.appendingPathComponent("Shared", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("films-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func film(_ title: String, modified: TimeInterval) -> Storyboard {
        var film = Storyboard(title: title, premise: "")
        film.modifiedAt = Date(timeIntervalSince1970: modified)
        return film
    }

    private let move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

    func testAnOldIndexBecomesOneFilePerFilm() throws {
        let a = film("A", modified: 10), b = film("B", modified: 20)
        try JSONEncoder().encode([a, b]).write(to: local.appendingPathComponent("index.json"))

        FilmLibraryStorage.splitLegacyIndex(in: local)

        XCTAssertEqual(FilmLibraryStorage.films(in: local).map(\.title), ["B", "A"], "newest first")
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.appendingPathComponent("index.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent("index.json.migrated").path),
                      "the old index is kept, renamed")
    }

    func testTheDeviceLibraryMovesIntoTheSharedOneWithItsClips() throws {
        let a = film("A", modified: 10)
        try FilmLibraryStorage.write(a, in: local)
        try Data("clip".utf8).write(to: local.appendingPathComponent(a.id.uuidString).appendingPathComponent("shot.mp4"))

        FilmLibraryStorage.migrate(from: local, to: shared, move: move)

        XCTAssertEqual(FilmLibraryStorage.films(in: shared).map(\.id), [a.id])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: shared.appendingPathComponent(a.id.uuidString).appendingPathComponent("shot.mp4").path))
        XCTAssertTrue(FilmLibraryStorage.films(in: local).isEmpty, "moved, not copied")
    }

    func testAFilmInBothPlacesKeepsTheNewerTextAndEveryRender() throws {
        var older = film("Old title", modified: 10)
        try FilmLibraryStorage.write(older, in: shared)
        try Data("remote".utf8).write(to: shared.appendingPathComponent(older.id.uuidString).appendingPathComponent("take-1.mp4"))

        older.title = "New title"
        older.modifiedAt = Date(timeIntervalSince1970: 20)
        try FilmLibraryStorage.write(older, in: local)
        try Data("local".utf8).write(to: local.appendingPathComponent(older.id.uuidString).appendingPathComponent("take-2.mp4"))

        FilmLibraryStorage.migrate(from: local, to: shared, move: move)

        let folder = shared.appendingPathComponent(older.id.uuidString)
        XCTAssertEqual(FilmLibraryStorage.films(in: shared).first?.title, "New title")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("take-1.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("take-2.mp4").path),
                      "a render made only here is not lost")
    }

    func testTheNewestConflictCopyWins() throws {
        let a = film("Mine", modified: 10)
        try FilmLibraryStorage.write(a, in: shared)
        var theirs = a
        theirs.title = "Theirs"
        theirs.modifiedAt = Date(timeIntervalSince1970: 30)
        try FilmLibraryStorage.encode(theirs)
            .write(to: shared.appendingPathComponent(a.id.uuidString).appendingPathComponent("film 2.json"))

        XCTAssertEqual(FilmLibraryStorage.films(in: shared).first?.title, "Theirs")
        XCTAssertTrue(FilmLibraryStorage.isConflictCopy("film 2.json"))
        XCTAssertFalse(FilmLibraryStorage.isConflictCopy("film.json"))
    }

    func testAClipStillInTheCloudCountsAsThere() throws {
        let clip = local.appendingPathComponent("shot.mp4")
        try Data().write(to: local.appendingPathComponent(".shot.mp4.icloud"))
        XCTAssertTrue(FilmLibraryStorage.existsHereOrInCloud(clip))
        XCTAssertFalse(FilmLibraryStorage.existsHereOrInCloud(local.appendingPathComponent("other.mp4")))
    }

    func testAFileThatNeverExistedIsNotWaitedFor() async {
        let started = Date()
        let arrived = await FilmLibraryStorage.downloaded(root.appendingPathComponent("nothing.mp4"), timeout: 30)
        XCTAssertFalse(arrived)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }
}
