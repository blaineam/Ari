//
//  FilmNarratorTests.swift
//  AriTests
//
//  The narration modes' wording and the narrator's file-level behaviour that
//  needs no speech engine: a blank line produces nothing (no file, no
//  empty-frame audio), and a narration's length is read from the file.
//

import XCTest
import AVFoundation
@testable import Ari

final class FilmNarratorTests: XCTestCase {

    func testEveryNarrationModeHasADistinctLabelAndAnExplanation() {
        let modes = FilmNarrationMode.allCases
        XCTAssertEqual(modes, [.silent, .spoken, .prompted])
        XCTAssertEqual(Set(modes.map(\.label)).count, modes.count)
        XCTAssertEqual(Set(modes.map(\.explanation)).count, modes.count)
        for mode in modes {
            XCTAssertFalse(mode.label.isEmpty)
            XCTAssertFalse(mode.explanation.isEmpty)
            XCTAssertEqual(mode.id, mode.rawValue)
        }
    }

    func testNarrationModesRoundTripThroughJSONByRawValue() throws {
        let data = try JSONEncoder().encode(FilmNarrationMode.prompted)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"prompted\"")
        XCTAssertEqual(try JSONDecoder().decode(FilmNarrationMode.self, from: data), .prompted)
    }

    func testABlankLineIsNeverSpoken() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("blank-\(UUID().uuidString).caf")
        for blank in ["", "   ", "\n\t  \n"] {
            let result = try await FilmNarrator.speak(blank, to: destination, voiceIdentifier: nil)
            XCTAssertNil(result, "'\(blank.debugDescription)' has nothing to say")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "no file for a line that wasn't spoken")
    }

    func testDurationIsReadFromTheFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try TestClip.writeSilence(to: url, seconds: 1.5)
        let duration = await FilmNarrator.duration(of: url)
        XCTAssertEqual(duration.seconds, 1.5, accuracy: 0.1)
    }

    func testDurationOfAMissingFileIsZero() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nothing-\(UUID().uuidString).caf")
        let duration = await FilmNarrator.duration(of: missing)
        XCTAssertEqual(duration, .zero)
    }
}
