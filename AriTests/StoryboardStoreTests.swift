//
//  StoryboardStoreTests.swift
//  AriTests
//
//  Film Studio's library: films persist as per-film folders, survive a reload,
//  pick up other devices' newer edits without rolling back local ones, and
//  shot takes can be kept, chosen, imported and thrown away. Runs in a temp
//  library folder (StoryboardStore.directoryOverride).
//

import XCTest
@testable import Ari

@MainActor
final class StoryboardStoreTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared

    override func setUp() async throws {
        try await super.setUp()
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoryboardStoreTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
    }

    override func tearDown() async throws {
        store.directoryOverride = nil
        store.load()
        try? FileManager.default.removeItem(at: library)
        try await super.tearDown()
    }

    private func filmWithShot(takes: [String] = []) -> (Storyboard, UUID) {
        var film = store.create(title: "Storm", premise: "a storm at sea")
        var shot = StoryboardSegment(description: "Waves")
        if !takes.isEmpty {
            shot.takes = takes.map { ShotTake(filename: $0) }
            shot.clipFilename = takes.last
            shot.state = .ready
            for name in takes {
                FileManager.default.createFile(atPath: store.folder(for: film).appendingPathComponent(name).path,
                                               contents: Data(name.utf8))
            }
        }
        film.segments = [shot]
        store.update(film)
        return (store.storyboards.first { $0.id == film.id }!, shot.id)
    }

    func testCreatedFilmIsPersistedAndReloads() {
        XCTAssertTrue(store.storyboards.isEmpty, "the override library starts empty")
        let (film, shotID) = filmWithShot()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.folder(for: film).path), "one folder per film")

        store.load()
        let reloaded = store.storyboards.first { $0.id == film.id }
        XCTAssertEqual(reloaded?.title, "Storm")
        XCTAssertEqual(reloaded?.premise, "a storm at sea")
        XCTAssertEqual(reloaded?.segments.map(\.id), [shotID])
    }

    func testRefreshAdoptsANewerCopyFromAnotherDeviceButNeverAnOlderOne() throws {
        let (film, _) = filmWithShot()

        var newer = film
        newer.title = "Storm (edited on iPad)"
        newer.modifiedAt = film.modifiedAt.addingTimeInterval(60)
        try FilmLibraryStorage.write(newer, in: library)
        store.refresh()
        XCTAssertEqual(store.storyboards.first { $0.id == film.id }?.title, "Storm (edited on iPad)")

        var older = film
        older.title = "Stale copy"
        older.modifiedAt = film.modifiedAt.addingTimeInterval(-600)
        try FilmLibraryStorage.write(older, in: library)
        store.refresh()
        XCTAssertEqual(store.storyboards.first { $0.id == film.id }?.title, "Storm (edited on iPad)",
                       "an older copy arriving must not roll back the newer one")
    }

    func testRefreshDropsAFilmDeletedOnAnotherDevice() throws {
        let (film, _) = filmWithShot()
        try FileManager.default.removeItem(at: store.folder(for: film))
        // folder(for:) recreates the folder, so remove it again through the path.
        try? FileManager.default.removeItem(at: library.appendingPathComponent(film.id.uuidString))
        store.refresh()
        XCTAssertNil(store.storyboards.first { $0.id == film.id })
    }

    func testDeleteRemovesTheFilmAndItsFolder() {
        let (film, _) = filmWithShot(takes: ["a.mp4"])
        store.delete(film)
        XCTAssertNil(store.storyboards.first { $0.id == film.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent(film.id.uuidString).path))
    }

    func testSelectTakePutsItInTheCut() throws {
        let (film, shotID) = filmWithShot(takes: ["take1.mp4", "take2.mp4"])
        let take1 = try XCTUnwrap(film.segments.first?.takes.first)
        store.select(take: take1, of: shotID, in: film)
        let shot = store.storyboards.first { $0.id == film.id }?.segments.first
        XCTAssertEqual(shot?.clipFilename, "take1.mp4")
        XCTAssertEqual(shot?.state, .ready)
    }

    func testDiscardRemovesFileAndFallsBackButNeverDeletesTheLastTake() throws {
        let (film, shotID) = filmWithShot(takes: ["take1.mp4", "take2.mp4"])
        let current = try XCTUnwrap(film.segments.first?.takes.last)
        store.discard(take: current, of: shotID, in: film)

        var updated = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(updated.segments.first?.takes.map(\.filename), ["take1.mp4"])
        XCTAssertEqual(updated.segments.first?.clipFilename, "take1.mp4", "the cut falls back to a remaining take")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(for: film).appendingPathComponent("take2.mp4").path))

        let last = try XCTUnwrap(updated.segments.first?.takes.first)
        store.discard(take: last, of: shotID, in: updated)
        updated = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(updated.segments.first?.takes.count, 1, "discarding the only take would silently un-render the shot")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.folder(for: film).appendingPathComponent("take1.mp4").path))
    }

    func testImportTakeCopiesTheClipAndSelectsIt() throws {
        let (film, shotID) = filmWithShot()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("exported-\(UUID().uuidString).mov")
        try Data("clip".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        XCTAssertTrue(store.importTake(from: source, into: shotID, of: film))
        let shot = try XCTUnwrap(store.storyboards.first { $0.id == film.id }?.segments.first)
        let take = try XCTUnwrap(shot.takes.last)
        XCTAssertEqual(take.engine, "Imported")
        XCTAssertTrue(take.filename.hasSuffix(".mov"))
        XCTAssertEqual(shot.clipFilename, take.filename)
        XCTAssertEqual(try Data(contentsOf: store.url(of: take, in: film)), Data("clip".utf8))

        XCTAssertFalse(store.importTake(from: source, into: UUID(), of: film), "unknown shot")
    }

    func testUpdateBumpsModifiedAtAndKeepsNewestFirst() {
        let a = store.create(title: "A")
        let b = store.create(title: "B")
        var older = a
        older.title = "A edited"
        store.update(older)
        XCTAssertEqual(store.storyboards.first?.id, a.id, "the film just edited sorts first")
        XCTAssertGreaterThan(store.storyboards.first!.modifiedAt, a.modifiedAt)
        XCTAssertTrue(store.storyboards.contains { $0.id == b.id })
    }
}
