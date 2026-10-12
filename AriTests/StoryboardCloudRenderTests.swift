//
//  StoryboardCloudRenderTests.swift
//  AriTests
//
//  Film Studio's shots on the hosted video engines, end to end through the
//  store with no engine override: the credential is read, the job is created,
//  polled and downloaded against sequenced stub responses (no sleeping), the
//  finished file becomes the shot's take, and the request carries the shot's
//  prompt, its length in whole seconds and the previous shot's last frame.
//

import XCTest
import AVFoundation
@testable import Ari

@MainActor
final class StoryboardCloudRenderTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared
    private var savedKeys: [String: String] = [:]
    private let credentialKeys = [
        KeychainManager.geminiAPIKey, KeychainManager.openAIAPIKey,
        KeychainManager.grokAPIKey, KeychainManager.grokOAuthAccessToken,
    ]
    private static var fixtureMovie: Data?

    override func setUp() async throws {
        try await super.setUp()
        ProviderStub.install()
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoryboardCloudRenderTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
        for key in credentialKeys {
            if let value = KeychainManager.shared.getString(forKey: key) { savedKeys[key] = value }
            _ = KeychainManager.shared.delete(forKey: key)
        }
    }

    override func tearDown() async throws {
        store.engineOverride = nil
        store.directoryOverride = nil
        store.clearError()
        store.load()
        try? FileManager.default.removeItem(at: library)
        for key in credentialKeys { _ = KeychainManager.shared.delete(forKey: key) }
        for (key, value) in savedKeys { _ = KeychainManager.shared.setString(value, forKey: key) }
        savedKeys = [:]
        ProviderStub.uninstall()
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func movieBytes() async throws -> Data {
        if Self.fixtureMovie == nil {
            let frames: [Data] = (0..<4).map { index in
                var rgba = [UInt8](repeating: 255, count: 32 * 32 * 4)
                for pixel in 0..<(32 * 32) { rgba[pixel * 4] = UInt8(index * 60) }
                return PhotoCompositor.png(FrameBytes.image(fromRGBA: rgba, width: 32, height: 32)!)!
            }
            let written = await DrawThingsVideoWriter.write(frames: frames, framesPerSecond: 8)
            let url = try XCTUnwrap(written)
            Self.fixtureMovie = try Data(contentsOf: url)
            try? FileManager.default.removeItem(at: url)
        }
        return Self.fixtureMovie!
    }

    private func oneShotFilm(engine: FilmEngine, frames: Int = 81, fps: Int = 16, model: String? = nil) -> Storyboard {
        var film = store.create(title: "Hosted")
        film.engine = engine
        film.engineModel = model
        film.narrationMode = .prompted
        var shot = StoryboardSegment(description: "A kite over the sea")
        shot.frames = frames
        shot.framesPerSecond = fps
        film.segments = [shot]
        store.update(film)
        return store.storyboards.first { $0.id == film.id }!
    }

    private func assertRendered(_ film: Storyboard, bytes: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id }, file: file, line: line)
        let shot = done.segments[0]
        XCTAssertEqual(shot.state, .ready, shot.failureReason ?? "", file: file, line: line)
        XCTAssertEqual(shot.takes.count, 1, file: file, line: line)
        let clip = try XCTUnwrap(store.clipURL(for: shot, in: done), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: clip), bytes, "the downloaded file is the take", file: file, line: line)
        XCTAssertNil(store.run, file: file, line: line)
        XCTAssertNil(store.cloudStage, file: file, line: line)
    }

    // MARK: Engines

    func testASoraShotIsCreatedPolledDownloadedAndKept() async throws {
        let bytes = try await movieBytes()
        _ = KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        func job(_ status: String) -> ProviderStub.Reply {
            .json(["id": "video_9", "object": "video", "created_at": 1, "status": status, "model": "sora-2"])
        }
        ProviderStub.enqueue(job("queued"), job("in_progress"), job("completed"), .data(bytes), .text("", status: 404))
        let film = oneShotFilm(engine: .sora, frames: 81, fps: 16)
        await store.generate(film)

        try assertRendered(film, bytes: bytes)
        let create = try XCTUnwrap(ProviderStub.recorded.first?.json)
        XCTAssertEqual(create["seconds"] as? String, "5", "81 frames at 16 fps is five seconds")
        XCTAssertTrue((create["prompt"] as? String ?? "").contains("A kite over the sea"))
        XCTAssertEqual(ProviderStub.recorded.first?.header("Authorization"), "Bearer sk-test")
        XCTAssertEqual(store.storyboards.first { $0.id == film.id }?.segments[0].takes.first?.engine, FilmEngine.sora.label)
    }

    func testAVeoShotIsPolledUntilDoneThenDownloaded() async throws {
        let bytes = try await movieBytes()
        _ = KeychainManager.shared.setString("AIza-test", forKey: KeychainManager.geminiAPIKey)
        ProviderStub.enqueue(
            .json(["name": "operations/film"]),
            .json(["name": "operations/film", "done": false]),
            .json(["done": true, "response": ["generateVideoResponse": ["generatedSamples": [
                ["video": ["uri": "https://generativelanguage.googleapis.com/v1beta/files/f:download?alt=media"]],
            ]]]]),
            .data(bytes)
        )
        let film = oneShotFilm(engine: .veo, frames: 128, fps: 16, model: "veo-3.1-fast-generate-preview")
        await store.generate(film)

        try assertRendered(film, bytes: bytes)
        let first = try XCTUnwrap(ProviderStub.recorded.first)
        XCTAssertTrue(first.url.contains("veo-3.1-fast-generate-preview"), "the film's own model wins: \(first.url)")
        let parameters = try XCTUnwrap(first.json?["parameters"] as? [String: Any])
        XCTAssertEqual(parameters["durationSeconds"] as? Int, 8)
        XCTAssertEqual(ProviderStub.recorded.last?.header("x-goog-api-key"), "AIza-test")
    }

    func testAGrokShotUsesTheConsoleKey() async throws {
        let bytes = try await movieBytes()
        _ = KeychainManager.shared.setString("xai-test", forKey: KeychainManager.grokAPIKey)
        ProviderStub.enqueue(
            .json(["request_id": "req_1"]),
            .json(["status": "pending"]),
            .json(["video": ["url": "https://vidgen.x.ai/out.mp4", "duration": 5, "aspect_ratio": "16:9", "resolution": "720p"]]),
            .data(bytes)
        )
        let film = oneShotFilm(engine: .grokImagine)
        await store.generate(film)

        try assertRendered(film, bytes: bytes)
        XCTAssertEqual(ProviderStub.recorded.first?.header("Authorization"), "Bearer xai-test")
        XCTAssertEqual(ProviderStub.recorded.first?.json?["duration"] as? Int, 5)
    }

    func testAHostedFailureIsReportedAgainstTheEngineAndLeavesTheShotFailed() async throws {
        _ = KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(.json(["error": ["message": "Invalid size"]], status: 400))
        let film = oneShotFilm(engine: .sora)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments[0].state, .failed)
        XCTAssertTrue(done.segments[0].failureReason?.hasPrefix(FilmEngine.sora.label + ": ") ?? false)
        XCTAssertTrue(done.segments[0].takes.isEmpty)
        XCTAssertEqual(store.lastError, done.segments[0].failureReason)
    }

    func testTheNextShotOpensOnTheLastFrameOfTheOneBefore() async throws {
        let bytes = try await movieBytes()
        _ = KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        func job(_ status: String) -> ProviderStub.Reply {
            .json(["id": "video_9", "object": "video", "created_at": 1, "status": status, "model": "sora-2"])
        }
        // Two shots: the second's create call is multipart and carries the frame.
        ProviderStub.enqueue(job("queued"), job("completed"), .data(bytes), .text("", status: 404),
                             job("queued"), job("completed"), .data(bytes), .text("", status: 404))
        var film = store.create(title: "Two")
        film.engine = .sora
        film.continuous = true
        film.segments = [StoryboardSegment(description: "One"), StoryboardSegment(description: "Two")]
        store.update(film)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments.map(\.state), [.ready, .ready])
        let creates = ProviderStub.recorded.filter { $0.request.httpMethod == "POST" }
        XCTAssertEqual(creates.count, 2)
        XCTAssertGreaterThan(creates[1].body.count, creates[0].body.count, "the second request carries the handed-over frame")
        let handoffs = (try? FileManager.default.contentsOfDirectory(atPath: store.folder(for: done).path))?
            .filter { $0.hasPrefix("handoff-") } ?? []
        XCTAssertEqual(handoffs.count, 1, "only the second shot needed a starting frame")
    }

    // MARK: Draw Things

    func testADrawThingsShotBecomesAMovieFromTheServersFrames() async throws {
        let saved = SavedDefaults(["DrawThings_Server_URL", "SelectedDrawThingsModel"])
        defer { saved.restore() }
        ProviderStub.chunkSize = 1 << 16
        ProviderStub.enqueue(try DrawThingsStubStream.reply(frames: 5))
        var film = oneShotFilm(engine: .drawThings, frames: 33, fps: 8, model: "wan_v2.2_a14b_hn_t2v_q8p.ckpt")
        var shot = film.segments[0]
        shot.seed = 1234
        film.segments = [shot]
        store.update(film)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments[0].state, .ready, done.segments[0].failureReason ?? "")
        XCTAssertEqual(done.segments[0].takes.count, 1)
        XCTAssertEqual(done.segments[0].takes[0].engine, FilmEngine.drawThings.label)
        let clip = try XCTUnwrap(store.clipURL(for: done.segments[0], in: done))
        let asset = AVURLAsset(url: clip)
        let duration = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(duration, 0.4, "five frames at eight a second")
        XCTAssertNil(store.progress, "the run's progress is cleared when it ends")

        let sent = try DrawThingsStubStream.request(of: try XCTUnwrap(ProviderStub.last))
        XCTAssertTrue(sent.prompt.contains("A kite over the sea"))
        XCTAssertFalse(sent.configuration.isEmpty)
    }

    func testADrawThingsServerThatReturnsOneFrameIsNotAShot() async throws {
        ProviderStub.enqueue(try DrawThingsStubStream.reply(frames: 1))
        let film = oneShotFilm(engine: .drawThings)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments[0].state, .failed)
        XCTAssertTrue(done.segments[0].takes.isEmpty)
        XCTAssertTrue(done.segments[0].failureReason?.hasPrefix(FilmEngine.drawThings.label + ": ") ?? false,
                      done.segments[0].failureReason ?? "nil")
    }

    func testADrawThingsServerThatIsDownFailsTheShotWithoutHangingTheRun() async throws {
        ProviderStub.enqueue(.data(Data(), status: 500))
        let film = oneShotFilm(engine: .drawThings)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments[0].state, .failed)
        XCTAssertNotNil(store.lastError)
        XCTAssertNil(store.run)
    }
}
