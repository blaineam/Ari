//
//  FilmStudioRenderTests.swift
//  AriTests
//
//  Film Studio hosted in a window with a film on disk: the library, the stage
//  with its timeline and the inspectors all build for films in every state a
//  shot can be in, and the studio follows the library when films come and go.
//  The library lives in a temp folder (StoryboardStore.directoryOverride).
//

#if os(iOS)
import XCTest
import SwiftUI
import Combine
@testable import Ari

@MainActor
final class FilmStudioRenderTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared

    override func setUp() async throws {
        try await super.setUp()
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmStudioRender-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
    }

    override func tearDown() async throws {
        store.directoryOverride = nil
        store.load()
        try? FileManager.default.removeItem(at: library)
        try await super.tearDown()
    }

    /// One film with a shot in each state; the ready one has a real clip.
    private func seedFilm(title: String = "Harbour Light") async throws -> Storyboard {
        var film = store.create(title: title, premise: "a lighthouse keeper at dusk")
        film.engine = .drawThings
        film.narrationMode = .spoken
        var ready = StoryboardSegment(description: "The beam sweeps the water", action: "slow pan",
                                      narration: "Every night, the same light.")
        let clip = "shot-ready.mp4"
        try await TestClip.writeVideo(to: store.folder(for: film).appendingPathComponent(clip), frames: 8)
        ready.clipFilename = clip
        ready.takes = [ShotTake(filename: clip, engine: "Draw Things", seed: 7, prompt: "beam")]
        ready.state = .ready
        var generating = StoryboardSegment(description: "Waves against rock")
        generating.state = .generating
        var failed = StoryboardSegment(description: "A gull takes off")
        failed.state = .failed
        failed.failureReason = "The engine ran out of memory."
        var queued = StoryboardSegment(description: "Dawn", narration: "")
        queued.state = .queued
        let draft = StoryboardSegment(description: "Credits")
        film.segments = [ready, generating, failed, queued, draft]
        store.update(film)
        return try XCTUnwrap(store.storyboards.first { $0.id == film.id })
    }

    func testAnEmptyLibraryStillBuildsTheStudio() async throws {
        let hosted = try await ViewHosting.host(FilmStudioView())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
        XCTAssertTrue(store.storyboards.isEmpty)
    }

    func testAFilmInEveryShotStateRendersItsStageAndInspector() async throws {
        let film = try await seedFilm()
        XCTAssertEqual(film.segments.map(\.state), [.ready, .generating, .failed, .queued, .draft])
        let hosted = try await ViewHosting.host(FilmStudioView())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
        XCTAssertEqual(store.storyboards.count, 1, "refresh on appearing keeps the library as it was")
    }

    func testThePhoneLayoutAndDarkModeAlsoBuild() async throws {
        _ = try await seedFilm()
        let compact = try await ViewHosting.host(FilmStudioView(), size: CGSize(width: 390, height: 844))
        XCTAssertTrue(compact.drewSomething)
        compact.teardown()
        let dark = try await ViewHosting.host(FilmStudioView(), dark: true)
        XCTAssertTrue(dark.drewSomething)
        dark.teardown()
    }

    func testAFilmAddedWhileOpenAppearsOnRefresh() async throws {
        let hosted = try await ViewHosting.host(FilmStudioView())
        defer { hosted.teardown() }
        _ = store.create(title: "Late arrival")
        await hosted.settle()
        XCTAssertEqual(store.storyboards.map(\.title), ["Late arrival"])
        XCTAssertTrue(hosted.drewSomething)
    }

    /// Holds the engine until the test lets it go, so a run can be looked at mid-flight.
    @MainActor
    private final class Gate {
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if released { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            released = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private func waitForRun(_ condition: @escaping (StoryboardStore.RenderRun?) -> Bool) async {
        let reached = expectation(description: "run state")
        reached.assertForOverFulfill = false
        let watcher = store.$run.sink { run in if condition(run) { reached.fulfill() } }
        await fulfillment(of: [reached], timeout: 60)
        watcher.cancel()
    }

    func testTheStudioShowsARunInFlightAndSettlesWhenItEnds() async throws {
        var film = store.create(title: "In flight")
        film.segments = [StoryboardSegment(description: "One"), StoryboardSegment(description: "Two")]
        store.update(film)
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("flight-\(UUID().uuidString).mp4")
        try await TestClip.writeVideo(to: clip, frames: 6)
        defer { try? FileManager.default.removeItem(at: clip) }
        let gate = Gate()
        // The store moves what the engine returns into the film, so each shot gets its own copy.
        store.engineOverride = { _, _, _ in
            await gate.wait()
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("flight-shot-\(UUID().uuidString).mp4")
            try FileManager.default.copyItem(at: clip, to: copy)
            return copy
        }
        defer { store.engineOverride = nil }

        let hosted = try await ViewHosting.host(FilmStudioView())
        defer { hosted.teardown() }
        let running = expectation(description: "a shot is rendering")
        running.assertForOverFulfill = false
        let watcher = store.$run.sink { run in if run?.current != nil { running.fulfill() } }
        store.beginGenerate(try XCTUnwrap(store.storyboards.first))
        await fulfillment(of: [running], timeout: 60)
        watcher.cancel()
        await hosted.settle()

        XCTAssertEqual(store.run?.total, 2)
        XCTAssertEqual(store.run?.completed, 0)
        XCTAssertEqual(store.runFraction, 0, accuracy: 1e-9)
        XCTAssertTrue(hosted.drewSomething, "the status bar is drawn while the run goes")

        gate.release()
        await waitForRun { $0 == nil }
        await hosted.settle()
        XCTAssertEqual(store.storyboards.first?.readyCount, 2)
        XCTAssertTrue(hosted.drewSomething)
    }

    func testAFailedShotAndTheErrorItLeavesAreShown() async throws {
        var film = store.create(title: "Failing")
        film.segments = [StoryboardSegment(description: "Doomed")]
        store.update(film)
        struct Broke: LocalizedError { var errorDescription: String? { "The engine fell over." } }
        store.engineOverride = { _, _, _ in throw Broke() }
        defer { store.engineOverride = nil; store.clearError() }

        let finished = expectation(description: "the run ends")
        finished.assertForOverFulfill = false
        let watcher = store.$run.dropFirst().sink { run in if run == nil { finished.fulfill() } }
        store.beginGenerate(try XCTUnwrap(store.storyboards.first))
        await fulfillment(of: [finished], timeout: 60)
        watcher.cancel()

        XCTAssertEqual(store.storyboards.first?.segments.first?.state, .failed)
        XCTAssertNotNil(store.lastError)
        let hosted = try await ViewHosting.host(FilmStudioView())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }
}
#endif
