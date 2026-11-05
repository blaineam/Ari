//
//  AutoExportTests.swift
//  AriTests
//
//  Per-conversation auto-export of generated pictures: where the pieces go,
//  and above all that a deleted destination is simply made again.
//

import XCTest
@testable import Ari

final class AutoExportTests: XCTestCase {

    private var root: URL!
    private var defaults: UserDefaults!
    private var store: AutoExportStore!
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoExportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "AutoExportTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        store = AutoExportStore(defaults: defaults)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - Subpath

    func testSubfolderComponentsSplitOnSlashAndCannotClimbOut() {
        XCTAssertEqual(AutoExporter.subfolderComponents("Pictures/Ari"), ["Pictures", "Ari"])
        XCTAssertEqual(AutoExporter.subfolderComponents("/a//b/"), ["a", "b"])
        XCTAssertEqual(AutoExporter.subfolderComponents("../../etc/./passwd"), ["etc", "passwd"],
                       "a subpath can never leave the folder the user picked")
        XCTAssertEqual(AutoExporter.subfolderComponents(""), [])
        XCTAssertEqual(AutoExporter.subfolderComponents("  /  "), [])
    }

    func testSubfolderComponentsReplaceCharactersFilesDislike() {
        XCTAssertEqual(AutoExporter.subfolderComponents("a:b\\c"), ["a-b-c"])
    }

    // MARK: - Naming

    func testFileExtensionComesFromTheBytes() {
        XCTAssertEqual(AutoExporter.fileExtension(for: png), "png")
        XCTAssertEqual(AutoExporter.fileExtension(for: Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0])), "jpg")
        XCTAssertEqual(AutoExporter.fileExtension(for: Data("GIF89a".utf8) + Data(count: 8)), "gif")
        let webp = Data("RIFF".utf8) + Data(count: 4) + Data("WEBP".utf8)
        XCTAssertEqual(AutoExporter.fileExtension(for: webp), "webp")
        XCTAssertEqual(AutoExporter.fileExtension(for: Data([1, 2, 3]), fallback: "bin"), "bin",
                       "unrecognised bytes fall back to the generator's hint")
    }

    func testFileNameIsReadableAndSortable() {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 11; parts.day = 5; parts.hour = 9; parts.minute = 48; parts.second = 12
        let date = Calendar.current.date(from: parts)!
        XCTAssertEqual(AutoExporter.fileName(at: date, ext: "png"), "Ari 2026-11-05 09.48.12.png")
    }

    func testTwoPicturesInTheSameSecondBothSurvive() throws {
        let first = try AutoExporter.write(png, named: "Ari x.png", base: root, subpath: [])
        let second = try AutoExporter.write(png, named: "Ari x.png", base: root, subpath: [])
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(second.lastPathComponent, "Ari x 2.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    // MARK: - Recursive creation

    func testMissingSubfoldersAreCreatedRecursively() throws {
        let written = try AutoExporter.write(png, named: "a.png", base: root, subpath: ["Pictures", "Ari", "Tigers"])
        XCTAssertEqual(written.deletingLastPathComponent().path,
                       root.appendingPathComponent("Pictures/Ari/Tigers").path)
        XCTAssertEqual(try Data(contentsOf: written), png)
    }

    func testADeletedSubfolderIsMadeAgainOnTheNextExport() throws {
        try AutoExporter.write(png, named: "1.png", base: root, subpath: ["Pictures", "Ari"])
        // The user deletes the whole export folder…
        try FileManager.default.removeItem(at: root.appendingPathComponent("Pictures"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Pictures").path))
        // …and the next picture simply recreates it, every level.
        let again = try AutoExporter.write(png, named: "2.png", base: root, subpath: ["Pictures", "Ari"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: again.path))
    }

    func testAMissingBaseIsReportedRatherThanSilentlyDropped() {
        let gone = root.appendingPathComponent("not-there", isDirectory: true)
        XCTAssertThrowsError(try AutoExporter.write(png, named: "a.png", base: gone, subpath: [])) { error in
            XCTAssertEqual(error as? AutoExportError, .folderUnavailable(gone.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), "must not create the base unless asked")
    }

    func testAMissingBaseIsRecreatedWhenTheProcessMayWriteThere() throws {
        let gone = root.appendingPathComponent("deep/base", isDirectory: true)
        let written = try AutoExporter.write(png, named: "a.png", base: gone, subpath: ["sub"], recreateBase: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
    }

    func testABaseThatIsAFileIsNotAFolder() throws {
        let file = root.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertThrowsError(try AutoExporter.write(png, named: "a.png", base: file, subpath: []))
    }

    // MARK: - Configuration

    func testConfigIsPerConversationAndRemovable() throws {
        let a = UUID(), b = UUID()
        let config = try AutoExporter.makeConfig(pickedFolder: root, subpath: "Pics")
        store.set(config, for: a)
        XCTAssertEqual(store.config(for: a)?.subpath, "Pics")
        XCTAssertNil(store.config(for: b), "another conversation is unaffected")
        store.update(for: a) { $0.isEnabled = false }
        XCTAssertEqual(store.config(for: a)?.isEnabled, false)
        store.set(nil, for: a)
        XCTAssertNil(store.config(for: a))
    }

    // MARK: - End to end

    func testExportIfConfiguredWritesIntoTheChosenFolder() throws {
        let id = UUID()
        store.set(try AutoExporter.makeConfig(pickedFolder: root, subpath: "Ari/Out"), for: id)
        let written = try XCTUnwrap(AutoExporter.exportIfConfigured(png, conversationID: id, store: store))
        XCTAssertEqual(written.pathExtension, "png")
        XCTAssertEqual(written.deletingLastPathComponent().lastPathComponent, "Out")
        XCTAssertEqual(try Data(contentsOf: written), png, "the exported file is the picture, byte for byte")
    }

    func testExportRecreatesAFolderDeletedAfterConfiguring() throws {
        let id = UUID()
        store.set(try AutoExporter.makeConfig(pickedFolder: root, subpath: "Ari/Out"), for: id)
        _ = AutoExporter.exportIfConfigured(png, conversationID: id, store: store)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Ari"))
        let written = try XCTUnwrap(AutoExporter.exportIfConfigured(png, conversationID: id, store: store))
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
    }

    func testNothingIsExportedWithoutAConfigOrWhenTurnedOff() throws {
        let id = UUID()
        XCTAssertNil(AutoExporter.exportIfConfigured(png, conversationID: id, store: store))
        var config = try AutoExporter.makeConfig(pickedFolder: root)
        config.isEnabled = false
        store.set(config, for: id)
        XCTAssertNil(AutoExporter.exportIfConfigured(png, conversationID: id, store: store))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}
