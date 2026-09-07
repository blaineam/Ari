//
//  TempFileManagerTests.swift
//  AriTests
//
//  The temp directory must survive being reclaimed underneath us. A container's
//  `tmp` is purgeable — the system takes it back while the Mac is idle or
//  asleep — and a windowless dispatch host runs for days across many such
//  sweeps. Caching the first answer for the life of the process is what made
//  image generation fail to write "not every time, and it recovers on its own".
//

import XCTest
@testable import Ari

final class TempFileManagerTests: XCTestCase {

    private var manager: TempFileManager { TempFileManager.shared }

    /// The URL a temp file is handed must always live in a directory that
    /// exists and accepts writes — including right after that directory has
    /// been deleted out from under the app.
    func testTempURLStillWritableAfterItsDirectoryIsReclaimed() throws {
        let first = manager.createTempURL(ext: "png")
        try Data([0x1]).write(to: first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        try? FileManager.default.removeItem(at: first)

        // Simulate the system reclaiming the whole directory.
        let directory = first.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path),
                       "precondition: the temp directory should be gone")

        // The next URL must be usable without any restart or manual repair.
        let second = manager.createTempURL(ext: "png")
        XCTAssertNoThrow(try Data([0x2]).write(to: second),
                         "temp directory did not recover after being reclaimed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        try? FileManager.default.removeItem(at: second)
    }

    /// Every flavour of temp URL goes through the same resolution, so none of
    /// them may be left pointing at a directory that no longer exists.
    func testEveryTempURLFlavourRecovers() throws {
        let probe = manager.createTempURL(ext: "png")
        try? FileManager.default.removeItem(at: probe.deletingLastPathComponent())

        let urls = [
            manager.createTempURL(ext: "png"),
            manager.createShareTempURL(ext: "jpg"),
            manager.createVideoTempURL(),
            manager.createThumbTempURL()
        ]
        for url in urls {
            XCTAssertNoThrow(try Data([0x3]).write(to: url),
                             "\(url.lastPathComponent) landed in a directory that does not exist")
            try? FileManager.default.removeItem(at: url)
        }
    }
}
