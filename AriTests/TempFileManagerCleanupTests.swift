//
//  TempFileManagerCleanupTests.swift
//  AriTests
//
//  The sweeps that keep generated images and video from filling the
//  container: age-based cleanup at launch, the aggressive teardown sweep, the
//  guard that refuses to delete files outside the temp directory, the plain
//  write fallbacks and the share-sheet cleanup list.
//
//  Files are created with unique names inside the real (simulator container)
//  temp directory because the manager only ever sweeps its own directory.
//  Every test removes what it made.
//

import XCTest
@testable import Ari

final class TempFileManagerCleanupTests: XCTestCase {

    private let manager = TempFileManager.shared
    private var made: [URL] = []

    override func tearDown() {
        for url in made { try? FileManager.default.removeItem(at: url) }
        made = []
        super.tearDown()
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Create a file at `url` aged `hours` hours.
    @discardableResult
    private func make(_ url: URL, ageHours hours: Double = 0) throws -> URL {
        try manager.write(Data("x".utf8), to: url)
        made.append(url)
        if hours > 0 {
            let date = Date().addingTimeInterval(-hours * 3600)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return url
    }

    private func tempURL(_ name: String, ext: String = "png") -> URL {
        manager.createTempURL(filename: "\(name)-\(UUID().uuidString)", ext: ext)
    }

    // MARK: - Age based sweep

    func testOurFilesOlderThanAnHourAreRemovedAndFreshOnesKept() throws {
        let stale = try make(tempURL("stale"), ageHours: 2)
        let fresh = try make(tempURL("fresh"), ageHours: 0.1)

        manager.cleanupOldTempFiles()

        XCTAssertFalse(exists(stale), "an ari_ file past the 1 hour limit is swept")
        XCTAssertTrue(exists(fresh), "a recent file is left alone")
    }

    func testForeignMediaIsOnlySweptAfterADay() throws {
        let dir = manager.createTempURL(ext: "png").deletingLastPathComponent()
        let name = "foreign-\(UUID().uuidString)"
        let twoHours = try make(dir.appendingPathComponent("\(name)-a.png"), ageHours: 2)
        let twoDays = try make(dir.appendingPathComponent("\(name)-b.png"), ageHours: 48)
        let oldNonMedia = try make(dir.appendingPathComponent("\(name)-c.dat"), ageHours: 48)

        manager.cleanupOldTempFiles()

        XCTAssertTrue(exists(twoHours), "not ours, not a day old: kept")
        XCTAssertFalse(exists(twoDays), "any media file older than 24 hours goes")
        XCTAssertTrue(exists(oldNonMedia), "an old file that is neither ours nor media is never touched")
    }

    func testLegacyUUIDNamedFilesAreRecognisedAsOurs() throws {
        let dir = manager.createTempURL(ext: "png").deletingLastPathComponent()
        let plain = try make(dir.appendingPathComponent("\(UUID().uuidString).jpg"), ageHours: 2)
        let suffixed = try make(dir.appendingPathComponent("\(UUID().uuidString)_generated_123.mov"), ageHours: 2)
        let notUUID = try make(dir.appendingPathComponent("holiday-\(UUID().uuidString).txt"), ageHours: 2)

        manager.cleanupOldTempFiles()

        XCTAssertFalse(exists(plain))
        XCTAssertFalse(exists(suffixed))
        XCTAssertTrue(exists(notUUID))
    }

    func testDirectoriesAreNeverSwept() throws {
        let dir = manager.createTempURL(ext: "png").deletingLastPathComponent()
            .appendingPathComponent("ari_dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        made.append(dir)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)],
                                              ofItemAtPath: dir.path)

        manager.cleanupOldTempFiles()

        XCTAssertTrue(exists(dir))
    }

    // MARK: - Aggressive sweep

    func testCleanupAllRemovesEveryKnownPrefixRegardlessOfAge() throws {
        let share = try make(manager.createShareTempURL(ext: "png"))
        let video = try make(manager.createVideoTempURL())
        let thumb = try make(manager.createThumbTempURL())
        let ours = try make(tempURL("ours"))
        let dir = share.deletingLastPathComponent()
        let preview = try make(dir.appendingPathComponent("preview_\(UUID().uuidString).png"))
        let bystander = try make(dir.appendingPathComponent("bystander-\(UUID().uuidString).txt"))

        manager.cleanupAllTempFiles()

        for url in [share, video, thumb, ours, preview] {
            XCTAssertFalse(exists(url), "\(url.lastPathComponent) carries a known prefix")
        }
        XCTAssertTrue(exists(bystander), "files that are not ours survive even the aggressive sweep")
    }

    // MARK: - Single file cleanup

    func testCleanupRefusesToDeleteAFileOutsideTheTempDirectory() throws {
        let outside = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tfm-outside-\(UUID().uuidString).txt")
        try Data("keep".utf8).write(to: outside)
        made.append(outside)

        manager.cleanup(outside)

        XCTAssertTrue(exists(outside), "only files under the temp directory may be deleted")
    }

    func testCleanupDeletesTempFilesAndToleratesOnesAlreadyGone() throws {
        let a = try make(tempURL("a"))
        let b = try make(tempURL("b"))
        let missing = tempURL("missing")

        manager.cleanup([a, b, missing])

        XCTAssertFalse(exists(a))
        XCTAssertFalse(exists(b))
    }

    // MARK: - Writing

    func testCreateTempURLSanitisesSlashesAndCarriesThePrefixAndExtension() {
        let url = manager.createTempURL(filename: "a/b", ext: "mp4")
        XCTAssertEqual(url.lastPathComponent, "ari_a_b.mp4")
    }

    func testWriteWithNonAtomicOptionsStillLandsTheBytes() throws {
        let url = tempURL("opts")
        let written = try manager.write(Data("hello".utf8), to: url, options: [])
        made.append(written)
        XCTAssertEqual(try Data(contentsOf: written), Data("hello".utf8))
    }

    func testWriteFallsBackToAFreshDirectoryWhenTheTargetCannotBeCreated() throws {
        // A path that has a regular FILE where its directory should be: the
        // directory can never be created, so the write must land elsewhere
        // under the same name instead of throwing.
        let blocker = try make(tempURL("blocker", ext: "dat"))
        let impossible = blocker.appendingPathComponent("nested.png")

        let written = try manager.write(Data("rescued".utf8), to: impossible)
        made.append(written)

        XCTAssertNotEqual(written, impossible)
        XCTAssertEqual(written.lastPathComponent, "nested.png")
        XCTAssertEqual(try Data(contentsOf: written), Data("rescued".utf8))
    }

    func testPrepareForWritingClearsAnExistingFileAndCreatesTheDirectory() throws {
        let existing = try make(tempURL("prep"))
        manager.prepareForWriting(existing)
        XCTAssertFalse(exists(existing), "nothing may already sit at the path a writer will open")

        let nestedDir = manager.createTempURL(ext: "png").deletingLastPathComponent()
            .appendingPathComponent("tfm-nest-\(UUID().uuidString)", isDirectory: true)
        made.append(nestedDir)
        manager.prepareForWriting(nestedDir.appendingPathComponent("out.mp4"))
        XCTAssertTrue(exists(nestedDir))
    }

    // MARK: - Share cleanup

    func testRegisteringShareFilesDeletesNothingImmediately() throws {
        let file = try make(manager.createShareTempURL(ext: "png"))
        manager.registerForShareCleanup([file])
        XCTAssertTrue(exists(file), "registration alone deletes nothing; the share sheet may still be open")
    }
}
