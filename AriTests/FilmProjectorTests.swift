//
//  FilmProjectorTests.swift
//  AriTests
//
//  Film Studio's player state (volume, mute, transport, the cut it builds from
//  the shots on disk), its time formatting and the narration helpers, with real
//  tiny clips written by AVAssetWriter into a temporary library.
//

import XCTest
import AVFoundation
@testable import Ari

@MainActor
final class FilmProjectorTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared
    private var saved: SavedDefaults!

    override func setUp() async throws {
        try await super.setUp()
        saved = SavedDefaults(["FilmStudio_Volume"])
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmProjectorTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
    }

    override func tearDown() async throws {
        saved.restore()
        store.directoryOverride = nil
        store.load()
        try? FileManager.default.removeItem(at: library)
        try await super.tearDown()
    }

    // MARK: Time

    func testShortDurationsReadAtAGlance() {
        XCTAssertEqual(FilmTime.short(0), "0s")
        XCTAssertEqual(FilmTime.short(-3), "0s")
        XCTAssertEqual(FilmTime.short(.nan), "0s")
        XCTAssertEqual(FilmTime.short(.infinity), "0s")
        XCTAssertEqual(FilmTime.short(4.24), "4.2s")
        XCTAssertEqual(FilmTime.short(59.94), "59.9s")
        XCTAssertEqual(FilmTime.short(60), "1m 00s")
        XCTAssertEqual(FilmTime.short(64.9), "1m 04s")
        XCTAssertEqual(FilmTime.short(3725), "62m 05s")
    }

    func testThePlayheadClockKeepsItsDigitsSteady() {
        XCTAssertEqual(FilmTime.clock(0), "0:00")
        XCTAssertEqual(FilmTime.clock(-1), "0:00")
        XCTAssertEqual(FilmTime.clock(.nan), "0:00")
        XCTAssertEqual(FilmTime.clock(4.4), "0:04")
        XCTAssertEqual(FilmTime.clock(4.6), "0:05")
        XCTAssertEqual(FilmTime.clock(65), "1:05")
        XCTAssertEqual(FilmTime.clock(600), "10:00")
    }

    // MARK: Volume

    func testVolumeIsClampedRememberedAndUnmutes() {
        let projector = FilmProjector()
        projector.toggleMute()
        XCTAssertTrue(projector.isMuted)
        XCTAssertEqual(projector.player.volume, 0)
        XCTAssertTrue(projector.player.isMuted)

        projector.setVolume(0.5)
        XCTAssertFalse(projector.isMuted, "dragging the slider off zero is an unmute")
        XCTAssertEqual(projector.volume, 0.5)
        XCTAssertEqual(projector.player.volume, 0.5)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "FilmStudio_Volume") as? Float, 0.5)

        projector.setVolume(7)
        XCTAssertEqual(projector.volume, 1)
        projector.setVolume(-3)
        XCTAssertEqual(projector.volume, 0)
        XCTAssertFalse(projector.isMuted)
        XCTAssertEqual(projector.player.volume, 0)

        XCTAssertEqual(FilmProjector().volume, 0, "a new projector comes back at the remembered level")
    }

    func testTheSpeakerIconFollowsTheLevel() {
        let projector = FilmProjector()
        projector.setVolume(1)
        XCTAssertEqual(projector.volumeSymbol, "speaker.wave.2.fill")
        projector.setVolume(0.5)
        XCTAssertEqual(projector.volumeSymbol, "speaker.wave.1.fill")
        projector.setVolume(0.2)
        XCTAssertEqual(projector.volumeSymbol, "speaker.fill")
        projector.setVolume(0)
        XCTAssertEqual(projector.volumeSymbol, "speaker.slash.fill")
        projector.setVolume(1)
        projector.toggleMute()
        XCTAssertEqual(projector.volumeSymbol, "speaker.slash.fill")
        projector.toggleMute()
        XCTAssertEqual(projector.volumeSymbol, "speaker.wave.2.fill")
    }

    // MARK: Transport without a cut

    func testTransportDoesNothingUntilThereIsACut() {
        let projector = FilmProjector()
        XCTAssertFalse(projector.hasCut)
        projector.togglePlay()
        XCTAssertFalse(projector.isPlaying)
        projector.scrub(to: 3)
        XCTAssertEqual(projector.playhead, 0)
        projector.seek(toShot: UUID())
        XCTAssertEqual(projector.playhead, 0)
        projector.reset()
        XCTAssertEqual(projector.duration, 0)
        XCTAssertNil(projector.shotUnderPlayhead)
    }

    func testAFilmWithNoRenderedShotsHasNoCut() async {
        let film = store.create(title: "Empty")
        let projector = FilmProjector()
        await projector.load(film)
        XCTAssertFalse(projector.hasCut)
        XCTAssertEqual(projector.duration, 0)
    }

    // MARK: A real cut

    private func filmWithTwoRenderedShots() async throws -> (Storyboard, [UUID]) {
        var film = store.create(title: "Cut")
        var shots: [StoryboardSegment] = []
        for (index, frames) in [12, 24].enumerated() {
            var shot = StoryboardSegment(description: "Shot \(index)")
            let name = "shot-\(index).mp4"
            try await TestClip.writeVideo(to: store.folder(for: film).appendingPathComponent(name), frames: frames)
            shot.clipFilename = name
            shot.state = .ready
            shots.append(shot)
        }
        shots.append(StoryboardSegment(description: "Not rendered yet"))
        film.segments = shots
        store.update(film)
        return (store.storyboards.first { $0.id == film.id }!, shots.map(\.id))
    }

    func testTheCutJoinsRenderedShotsInOrderAndTheTransportMovesAcrossThem() async throws {
        let (film, ids) = try await filmWithTwoRenderedShots()
        let projector = FilmProjector()
        await projector.load(film)

        XCTAssertTrue(projector.hasCut)
        XCTAssertEqual(projector.duration, 1.5, accuracy: 0.1, "0.5s + 1s; the unrendered shot adds nothing")

        projector.seek(toShot: ids[1])
        XCTAssertEqual(projector.playhead, 0.5, accuracy: 0.1, "the second shot starts where the first ends")
        projector.seek(toShot: ids[2])
        XCTAssertEqual(projector.playhead, 0.5, accuracy: 0.1, "a shot with no clip is not in the cut, so the playhead stays")

        projector.scrub(to: 0.25)
        XCTAssertEqual(projector.playhead, 0.25)

        projector.togglePlay()
        XCTAssertTrue(projector.isPlaying)
        projector.togglePlay()
        XCTAssertFalse(projector.isPlaying)

        projector.scrub(to: projector.duration)
        projector.togglePlay()
        XCTAssertTrue(projector.isPlaying, "playing from the end starts over rather than doing nothing")
        projector.reset()
        XCTAssertFalse(projector.hasCut)
        XCTAssertFalse(projector.isPlaying)
        XCTAssertEqual(projector.playhead, 0)
    }

    func testRebuildingTheCutKeepsThePlayheadPlace() async throws {
        let (film, _) = try await filmWithTwoRenderedShots()
        let projector = FilmProjector()
        await projector.load(film)
        projector.scrub(to: 1.0)
        await projector.load(film)
        XCTAssertEqual(projector.playhead, 1.0, accuracy: 0.001, "re-rendering a shot must not throw you back to the top")
    }

    // MARK: Narration

    func testNarrationModesExplainThemselves() {
        XCTAssertEqual(FilmNarrationMode.allCases, [.silent, .spoken, .prompted])
        for mode in FilmNarrationMode.allCases {
            XCTAssertFalse(mode.label.isEmpty)
            XCTAssertFalse(mode.explanation.isEmpty)
            XCTAssertEqual(mode.id, mode.rawValue)
        }
        XCTAssertEqual(FilmNarrationMode(rawValue: "spoken"), .spoken)
        XCTAssertNotEqual(FilmNarrationMode.silent.label, FilmNarrationMode.spoken.label)
    }

    func testSpeakingNothingProducesNoFile() async throws {
        let target = library.appendingPathComponent("line.caf")
        let result = try await FilmNarrator.speak("  \n ", to: target, voiceIdentifier: nil)
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testNarrationLengthIsReadFromTheFile() async throws {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let url = library.appendingPathComponent("tone.caf")
        try TestClip.writeSilence(to: url, seconds: 1)
        let length = await FilmNarrator.duration(of: url)
        XCTAssertEqual(length.seconds, 1.0, accuracy: 0.05)

        let missing = await FilmNarrator.duration(of: library.appendingPathComponent("nothing.caf"))
        XCTAssertEqual(missing, .zero)
    }
}
