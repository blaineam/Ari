//
//  StoryboardGenerationTests.swift
//  AriTests
//
//  Film Studio's render run, with the engine and the narrator stubbed through
//  StoryboardStore's seams and the library in a temp folder: which shots a run
//  renders and in what order, that each shot opens on the last frame of the
//  one before it, what a failure, a cancel and a Stop leave behind, the
//  run's own progress and time estimate, narration, and assembling the cut.
//  Real (tiny) movies are written so the frame hand-off and the assembly go
//  through AVFoundation exactly as in the app.
//

import XCTest
import AVFoundation
import Combine
@testable import Ari

@MainActor
final class StoryboardGenerationTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared
    private static var fixtureMovie: URL?
    private var savedKeys: [String: String] = [:]
    private let credentialKeys = [
        KeychainManager.geminiAPIKey, KeychainManager.openAIAPIKey,
        KeychainManager.grokAPIKey, KeychainManager.grokOAuthAccessToken,
    ]

    override func setUp() async throws {
        try await super.setUp()
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoryboardGenerationTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
        for key in credentialKeys {
            if let value = KeychainManager.shared.getString(forKey: key) { savedKeys[key] = value }
            _ = KeychainManager.shared.delete(forKey: key)
        }
    }

    override func tearDown() async throws {
        store.engineOverride = nil
        store.narratorOverride = nil
        store.directoryOverride = nil
        store.clearError()
        store.load()
        try? FileManager.default.removeItem(at: library)
        for (key, value) in savedKeys { _ = KeychainManager.shared.setString(value, forKey: key) }
        savedKeys = [:]
        try await super.tearDown()
    }

    // MARK: Fixtures

    /// A four-frame 64×64 movie, made once with the app's own writer.
    private func movie() async throws -> URL {
        if Self.fixtureMovie == nil {
            let frames: [Data] = (0..<4).map { index in
                var rgba = [UInt8](repeating: 255, count: 64 * 64 * 4)
                for pixel in 0..<(64 * 64) {
                    rgba[pixel * 4] = UInt8(index * 60); rgba[pixel * 4 + 1] = 90; rgba[pixel * 4 + 2] = 160
                }
                return PhotoCompositor.png(FrameBytes.image(fromRGBA: rgba, width: 64, height: 64)!)!
            }
            let made = await DrawThingsVideoWriter.write(frames: frames, framesPerSecond: 8)
            let written = try XCTUnwrap(made)
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent("storyboard-fixture-\(UUID().uuidString).mp4")
            try FileManager.default.copyItem(at: written, to: kept)
            Self.fixtureMovie = kept
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: Self.fixtureMovie!, to: copy)
        return copy
    }

    private func film(shots: Int, ready: Set<Int> = [], engine: FilmEngine = .drawThings,
                      narration: FilmNarrationMode = .prompted, continuous: Bool = true) async throws -> Storyboard {
        var film = store.create(title: "Test film")
        film.engine = engine
        film.narrationMode = narration
        film.continuous = continuous
        let folder = store.folder(for: film)
        let segments = try await (0..<shots).asyncMap { index -> StoryboardSegment in
            var shot = StoryboardSegment(description: "Shot \(index)")
            if ready.contains(index) {
                let name = "existing-\(index).mp4"
                try FileManager.default.copyItem(at: try await movie(), to: folder.appendingPathComponent(name))
                shot.takes = [ShotTake(filename: name)]
                shot.clipFilename = name
                shot.state = .ready
            }
            return shot
        }
        film.segments = segments
        store.update(film)
        return current(film)
    }

    private func current(_ film: Storyboard) -> Storyboard {
        store.storyboards.first { $0.id == film.id }!
    }

    /// Records what the engine was asked for and returns a real movie.
    private final class EngineLog {
        var shots: [String] = []
        var startFrames: [Data?] = []
        var engines: [FilmEngine] = []
    }

    private func installEngine(_ log: EngineLog, failing: [String: Error] = [:],
                               during: ((Int) async -> Void)? = nil) {
        store.engineOverride = { [unowned self] segment, engine, startFrame in
            log.shots.append(segment.description)
            log.startFrames.append(startFrame)
            log.engines.append(engine)
            await during?(log.shots.count)
            if let error = failing[segment.description] { throw error }
            return try await self.movie()
        }
    }

    // MARK: Which shots, in which order

    func testARunRendersEveryShotThatIsNotReadyInOrder() async throws {
        var film = try await film(shots: 3, ready: [1])
        let log = EngineLog()
        installEngine(log)

        await store.generate(film)
        film = current(film)

        XCTAssertEqual(log.shots, ["Shot 0", "Shot 2"], "the ready shot is kept")
        XCTAssertEqual(log.engines, [.drawThings, .drawThings])
        XCTAssertTrue(film.segments.allSatisfy(\.isReady))
        for shot in [film.segments[0], film.segments[2]] {
            let take = try XCTUnwrap(shot.takes.last)
            XCTAssertEqual(shot.clipFilename, take.filename)
            XCTAssertEqual(take.engine, "Draw Things")
            XCTAssertTrue(take.filename.hasPrefix("shot-\(shot.id.uuidString)-"), "a name per take")
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(of: take, in: film).path))
        }
        XCTAssertNil(store.run, "the run is cleared when it ends")
        XCTAssertNil(store.generating)
        XCTAssertNil(store.lastError)
    }

    func testEachShotOpensOnTheLastFrameOfTheOneBefore() async throws {
        let film = try await film(shots: 3, ready: [0])
        let log = EngineLog()
        installEngine(log)

        await store.generate(film)

        XCTAssertEqual(log.shots, ["Shot 1", "Shot 2"])
        let first = try XCTUnwrap(log.startFrames[0], "shot 1 follows a ready shot")
        XCTAssertNotNil(PhotoLoader.image(from: first), "the hand-off is a picture")
        XCTAssertNotNil(log.startFrames[1], "shot 2 follows the shot this run just made")
        let handoff = store.folder(for: film).appendingPathComponent("handoff-\(film.segments[1].id.uuidString).png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: handoff.path))
    }

    func testWithoutContinuityNoShotIsGivenAStartingFrame() async throws {
        let film = try await film(shots: 2, ready: [0], continuous: false)
        let log = EngineLog()
        installEngine(log)
        await store.generate(film)
        XCTAssertEqual(log.shots, ["Shot 1"])
        XCTAssertNil(log.startFrames[0] ?? nil)
    }

    func testRegeneratingOneShotKeepsTheOthersAndAddsATake() async throws {
        var film = try await film(shots: 3, ready: [0, 1, 2])
        let target = film.segments[1].id
        let log = EngineLog()
        installEngine(log)

        await store.generate(film, only: target)
        film = current(film)

        XCTAssertEqual(log.shots, ["Shot 1"])
        XCTAssertEqual(film.segments[1].takes.count, 2, "the earlier take is kept")
        XCTAssertEqual(film.segments[1].clipFilename, film.segments[1].takes.last?.filename)
        XCTAssertEqual(film.segments[0].takes.count, 1)
        XCTAssertEqual(film.segments[2].takes.count, 1)
    }

    // MARK: Failure, cancel, stop

    func testAFailedShotSaysWhichEngineAndTheRestStillRender() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "the server said no" } }
        var film = try await film(shots: 3)
        let log = EngineLog()
        installEngine(log, failing: ["Shot 1": Refused()])

        await store.generate(film)
        film = current(film)

        XCTAssertEqual(log.shots, ["Shot 0", "Shot 1", "Shot 2"])
        XCTAssertEqual(film.segments.map(\.state), [.ready, .failed, .ready])
        XCTAssertEqual(film.segments[1].failureReason, "Draw Things: the server said no")
        XCTAssertEqual(store.lastError, "Draw Things: the server said no")
        store.clearError()
        XCTAssertNil(store.lastError)
    }

    func testAnUnlocalisedErrorIsDescribedRatherThanGeneric() async throws {
        struct Opaque: Error {}
        var film = try await film(shots: 1)
        installEngine(EngineLog(), failing: ["Shot 0": Opaque()])
        await store.generate(film)
        film = current(film)
        XCTAssertEqual(film.segments[0].failureReason, "Draw Things: Opaque()")
    }

    func testACancelledShotGoesBackToDraftAndSoDoesEverythingQueued() async throws {
        for error: Error in [CancellationError(), URLError(.cancelled)] {
            var film = try await film(shots: 3)
            let log = EngineLog()
            installEngine(log, failing: ["Shot 1": error])

            await store.generate(film)
            film = current(film)

            XCTAssertEqual(log.shots, ["Shot 0", "Shot 1"], "\(error): the run stops at the cancel")
            XCTAssertEqual(film.segments.map(\.state), [.ready, .draft, .draft],
                           "\(error): nothing is left marked queued, nothing reads as failed")
            XCTAssertNil(store.lastError)
        }
    }

    func testStopBetweenShotsLeavesTheRestUnrendered() async throws {
        var film = try await film(shots: 3)
        let log = EngineLog()
        installEngine(log, during: { [store] count in
            if count == 1 { await MainActor.run { store.cancel() } }
        })

        await store.generate(film)
        film = current(film)

        XCTAssertEqual(log.shots, ["Shot 0"], "the flag is read between shots")
        XCTAssertEqual(film.segments[0].state, .ready, "the shot in flight still lands")
        XCTAssertEqual(film.segments[1].state, .draft)
        XCTAssertEqual(film.segments[2].state, .draft)
    }

    func testShotsNotYetReachedAreMarkedQueuedWhileTheRunGoes() async throws {
        let film = try await film(shots: 3)
        var statesDuringFirst: [StoryboardSegment.State] = []
        let log = EngineLog()
        installEngine(log, during: { [store] count in
            if count == 1 {
                statesDuringFirst = await MainActor.run {
                    store.storyboards.first { $0.id == film.id }!.segments.map(\.state)
                }
            }
        })
        await store.generate(film)
        XCTAssertEqual(statesDuringFirst, [.generating, .queued, .queued])
    }

    // MARK: Hosted engines without credentials

    func testHostedEnginesWithoutCredentialsFailWithoutAnyNetwork() async throws {
        let expected: [(FilmEngine, String)] = [
            (.veo, "no Gemini API key"),
            (.grokImagine, "no xAI credentials"),
        ]
        for (engine, message) in expected {
            var film = try await film(shots: 1, engine: engine)
            await store.generate(film)
            film = current(film)
            XCTAssertEqual(film.segments[0].state, .failed, "\(engine)")
            let reason = film.segments[0].failureReason ?? ""
            XCTAssertTrue(reason.hasPrefix(engine.label + ": ") && reason.contains(message),
                          "\(engine): \(film.segments[0].failureReason ?? "nil")")
        }
    }

    /// OpenAI shut Sora down on 2026-09-24 and the engine is gone; a film saved
    /// with it must still load (StoryboardStore.load swallows decode failures,
    /// so an unknown engine would make the whole film vanish), following the
    /// chat selection like a film that never chose one.
    func testAFilmSavedWithTheRetiredSoraEngineStillDecodes() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(FilmEngine.self, from: Data("\"sora\"".utf8)), .followsChat)
        XCTAssertEqual(try decoder.decode(FilmEngine.self, from: Data("\"grokImagine\"".utf8)), .grokImagine)
        XCTAssertFalse(FilmEngine.allCases.map(\.rawValue).contains("sora"))
    }

    // MARK: Progress and estimates

    func testRunProgressAndEstimateFromFinishedShots() async throws {
        let film = try await film(shots: 3)
        var duringFirst: (fraction: Double, remaining: TimeInterval?, total: Int, current: UUID?)?
        var duringSecond: (fraction: Double, remaining: TimeInterval?, typical: TimeInterval?)?
        let log = EngineLog()
        installEngine(log, during: { [store] count in
            let snapshot = await MainActor.run {
                (store.runFraction, store.runRemaining, store.run?.total ?? 0, store.run?.current,
                 store.run?.typicalShotDuration)
            }
            if count == 1 {
                duringFirst = (snapshot.0, snapshot.1, snapshot.2, snapshot.3)
            } else if count == 2 {
                duringSecond = (snapshot.0, snapshot.1, snapshot.4)
            }
        })

        XCTAssertEqual(store.runFraction, 0, "no run")
        XCTAssertNil(store.runRemaining)
        await store.generate(film)

        let first = try XCTUnwrap(duringFirst)
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.current, film.segments[0].id)
        XCTAssertEqual(first.fraction, 0, accuracy: 0.0001)
        XCTAssertNil(first.remaining, "nothing measured yet and the server said nothing: no made-up number")
        XCTAssertNil(store.currentShotRemaining)

        let second = try XCTUnwrap(duringSecond)
        XCTAssertEqual(second.fraction, 1.0 / 3, accuracy: 0.0001)
        let typical = try XCTUnwrap(second.typical, "the first shot's time was measured")
        let remaining = try XCTUnwrap(second.remaining)
        XCTAssertEqual(remaining, 2 * typical, accuracy: 0.0001,
                       "the shot in flight plus one still queued, each at the measured pace")
    }

    func testRenderRunBookkeeping() {
        var run = StoryboardStore.RenderRun(storyboardID: UUID(), queue: [UUID(), UUID()])
        XCTAssertEqual(run.total, 2)
        XCTAssertEqual(run.completed, 0)
        XCTAssertNil(run.typicalShotDuration)
        run.finished.insert(run.queue[0])
        run.observed = [4, 6]
        XCTAssertEqual(run.completed, 1)
        XCTAssertEqual(run.typicalShotDuration, 5)
    }

    // MARK: Background run

    func testBeginGenerateRunsInTheBackgroundUntilDone() async throws {
        var film = try await film(shots: 2)
        let log = EngineLog()
        installEngine(log)

        let finished = expectation(description: "the run ends")
        let watcher = store.$run.dropFirst().sink { run in
            if run == nil { finished.fulfill() }
        }
        store.beginGenerate(film)
        await fulfillment(of: [finished], timeout: 60)
        watcher.cancel()
        film = current(film)
        XCTAssertEqual(log.shots, ["Shot 0", "Shot 1"])
        XCTAssertTrue(film.segments.allSatisfy(\.isReady))
    }

    // MARK: Narration

    func testSpokenNarrationIsWrittenBesideTheShotsAfterTheRun() async throws {
        var film = try await film(shots: 2, narration: .spoken)
        film.segments[0].narration = "  Four days from home.  "
        film.segments[1].narration = ""
        film.segments[1].narrationFilename = "stale.caf"
        let stale = store.folder(for: film).appendingPathComponent("stale.caf")
        try Data("old".utf8).write(to: stale)
        store.update(film)
        film = current(film)

        var spokenLines: [String] = []
        store.narratorOverride = { line, destination in
            spokenLines.append(line)
            try Data("voice".utf8).write(to: destination)
            return destination
        }
        installEngine(EngineLog())

        await store.generate(film)
        film = current(film)

        XCTAssertEqual(spokenLines, ["Four days from home."], "trimmed, and only shots with a line")
        let narrated = try XCTUnwrap(film.segments[0].narrationFilename)
        XCTAssertEqual(narrated, "narration-\(film.segments[0].id.uuidString).caf")
        XCTAssertNotNil(store.narrationURL(for: film.segments[0], in: film))
        XCTAssertNil(film.segments[1].narrationFilename, "a cleared line drops its old recording")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertNil(store.narrationURL(for: film.segments[1], in: film))
    }

    func testNarrationOnlyRunsForSpokenFilmsAndReportsFailures() async throws {
        struct Mute: LocalizedError { var errorDescription: String? { "no voice" } }
        var film = try await film(shots: 1, narration: .prompted)
        film.segments[0].narration = "hello"
        store.update(film)
        var calls = 0
        store.narratorOverride = { _, _ in calls += 1; return nil }
        let none = await store.narrate(current(film))
        XCTAssertEqual(none, 0)
        XCTAssertEqual(calls, 0, "a prompted film puts its lines in the prompt instead")

        film = current(film)
        film.narrationMode = .spoken
        store.update(film)
        store.narratorOverride = { _, _ in throw Mute() }
        let spoken = await store.narrate(current(film))
        XCTAssertEqual(spoken, 0)
        XCTAssertEqual(store.lastError, "Couldn't speak the narration: no voice")

        store.narratorOverride = { _, _ in nil }
        let silent = await store.narrate(current(film), only: film.segments[0].id)
        XCTAssertEqual(silent, 0, "a narrator that produced nothing records nothing")
        XCTAssertNil(current(film).segments[0].narrationFilename)
    }

    // MARK: Assembly

    func testAssembleJoinsTheReadyShotsInOrder() async throws {
        let film = try await film(shots: 3, ready: [0, 2])
        XCTAssertNil(store.clipURL(for: film.segments[1], in: film), "an unrendered shot has no clip")

        let output = try await store.assemble(film)
        XCTAssertEqual(output.lastPathComponent, "film.mp4")
        XCTAssertEqual(output.deletingLastPathComponent().standardizedFileURL,
                       store.folder(for: film).standardizedFileURL)

        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        let shot = try await AVURLAsset(url: Self.fixtureMovie!).load(.duration).seconds
        XCTAssertEqual(duration, 2 * shot, accuracy: 0.2, "two shots, the missing one skipped")
    }
}

private extension Sequence {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var values: [T] = []
        for element in self { values.append(try await transform(element)) }
        return values
    }
}
