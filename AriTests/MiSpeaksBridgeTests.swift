//
//  MiSpeaksBridgeTests.swift
//  AriTests
//
//  The bridge hands text to the Mi Speaks app through files in a shared App
//  Group container and a wake-up URL. These tests supply a temp container and
//  a fake "Mi Speaks" (the open callback) so the whole handoff — availability
//  ladder, voice list, job file, success / refusal / timeout — runs without
//  the other app.
//

import XCTest
@testable import Ari

@MainActor
final class MiSpeaksBridgeTests: XCTestCase {

    private var container: URL!
    private var installed = true
    private var hasContainer = true
    private var suite: UserDefaults!
    private var suiteName: String!
    private var opened: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = FileManager.default.temporaryDirectory.appendingPathComponent("MiSpeaks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        suiteName = "test.mispeaks.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        suite.set(true, forKey: "hasPremium")
        installed = true
        hasContainer = true
        opened = []
    }

    override func tearDownWithError() throws {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: container)
        try super.tearDownWithError()
    }

    /// `respond` plays the part of Mi Speaks: it is given the job and the inbox
    /// and may leave an answer file.
    private func makeBridge(respond: @escaping @MainActor (_ job: MiSpeaksBridge.Job, _ inbox: URL) -> Void = { _, _ in }) -> MiSpeaksBridge {
        MiSpeaksBridge(environment: .init(
            isInstalled: { [unowned self] in self.installed },
            sharedContainer: { [unowned self] in self.hasContainer ? self.container : nil },
            defaults: { [unowned self] in self.suite },
            open: { [unowned self] url in
                self.opened.append(url)
                guard let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "job" })?.value else { return }
                let inbox = self.container.appendingPathComponent("Ari/jobs")
                guard let data = try? Data(contentsOf: inbox.appendingPathComponent("\(id).json")),
                      let job = try? JSONDecoder().decode(MiSpeaksBridge.Job.self, from: data) else { return }
                respond(job, inbox)
            }))
    }

    private func answer(_ job: MiSpeaksBridge.Job, in inbox: URL, filename: String? = nil, failure: String? = nil) {
        var done = job
        done.resultFilename = filename
        done.failure = failure
        try? JSONEncoder().encode(done).write(to: inbox.appendingPathComponent("\(job.id).done.json"))
    }

    // MARK: Availability ladder

    func testAvailabilityLadderFollowsInstalledContainerAndSubscription() {
        installed = false
        let bridge = makeBridge()
        XCTAssertEqual(bridge.availability, .notInstalled)
        XCTAssertTrue(bridge.voices.isEmpty)

        installed = true; hasContainer = false
        bridge.refresh()
        XCTAssertEqual(bridge.availability, .noSharedContainer)

        hasContainer = true
        suite.set(false, forKey: "hasPremium")
        bridge.refresh()
        XCTAssertEqual(bridge.availability, .notSubscribed)

        suite.set(true, forKey: "hasPremium")
        bridge.refresh()
        XCTAssertEqual(bridge.availability, .ready)
        XCTAssertTrue(bridge.availability.isReady)
    }

    func testOnlyReadyIsReadyAndEveryStateExplainsItself() {
        let states: [MiSpeaksBridge.Availability] = [.ready, .notInstalled, .noSharedContainer, .notSubscribed]
        XCTAssertEqual(states.filter(\.isReady), [.ready])
        XCTAssertEqual(Set(states.map(\.explanation)).count, 4, "each state needs its own actionable explanation")
        XCTAssertTrue(MiSpeaksBridge.Availability.notSubscribed.explanation.contains("subscription"))
        XCTAssertTrue(MiSpeaksBridge.Availability.notInstalled.explanation.contains("isn't installed"))
    }

    func testReadyBridgePublishesTheVoicesMiSpeaksWrote() throws {
        let dir = container.appendingPathComponent("Ari")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let voices = [MiSpeaksBridge.Voice(id: "af_heart", name: "Heart", language: "en-US"),
                      MiSpeaksBridge.Voice(id: "bf_emma", name: "Emma", language: nil)]
        try JSONEncoder().encode(voices).write(to: dir.appendingPathComponent("voices.json"))

        XCTAssertEqual(makeBridge().voices, voices)
    }

    func testMissingOrCorruptVoiceListIsEmptyNotACrash() throws {
        XCTAssertEqual(makeBridge().voices, [])
        let dir = container.appendingPathComponent("Ari")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{nope".utf8).write(to: dir.appendingPathComponent("voices.json"))
        XCTAssertEqual(makeBridge().voices, [])
    }

    func testLiveEnvironmentDegradesGracefullyWithoutMiSpeaks() {
        // The test host has neither Mi Speaks nor its App Group, so the real
        // environment must land on a fallback state, never ready.
        let bridge = MiSpeaksBridge(environment: .live)
        XCTAssertFalse(bridge.availability.isReady)
        XCTAssertEqual(MiSpeaksBridge.appGroup, "group.com.blaineam.Mi-Speaks")
        XCTAssertEqual(MiSpeaksBridge.urlScheme, "mispeaks")
    }

    // MARK: Asking

    func testSpeakWhenUnavailableThrowsTheReason() async {
        installed = false
        let bridge = makeBridge()
        do {
            _ = try await bridge.speak("hi", voiceID: nil, rate: 0.5)
            XCTFail("must throw")
        } catch let MiSpeaksBridge.Failure.unavailable(why) {
            XCTAssertEqual(why, .notInstalled)
        } catch { XCTFail("wrong error \(error)") }
    }

    func testSuccessfulRenderReturnsAudioInsideTheContainerAndCleansUpJobFiles() async throws {
        let bridge = makeBridge { [unowned self] job, inbox in
            XCTAssertEqual(job.text, "Say this")
            XCTAssertEqual(job.voiceID, "af_heart")
            XCTAssertEqual(job.rate, 0.75)
            try? Data("audio".utf8).write(to: self.container.appendingPathComponent("out.caf"))
            self.answer(job, in: inbox, filename: "out.caf")
        }
        let url = try await bridge.speak("Say this", voiceID: "af_heart", rate: 0.75)

        XCTAssertEqual(url, container.appendingPathComponent("out.caf"))
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened[0].scheme, "mispeaks")
        XCTAssertEqual(opened[0].host, "render")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: container.appendingPathComponent("Ari/jobs").path)
        XCTAssertEqual(leftovers, [], "request and answer files are removed once consumed")
    }

    func testRefusalSurfacesMiSpeaksOwnReason() async {
        let bridge = makeBridge { [unowned self] job, inbox in self.answer(job, in: inbox, failure: "Voice not installed") }
        do {
            _ = try await bridge.speak("x", voiceID: nil, rate: 0.5)
            XCTFail("must throw")
        } catch let error as MiSpeaksBridge.Failure {
            XCTAssertEqual(error.errorDescription, "Voice not installed")
        } catch { XCTFail("wrong error \(error)") }
    }

    func testAnswerWithoutAudioIsARefusal() async {
        let bridge = makeBridge { [unowned self] job, inbox in self.answer(job, in: inbox) }
        do {
            _ = try await bridge.speak("x", voiceID: nil, rate: 0.5)
            XCTFail("must throw")
        } catch let error as MiSpeaksBridge.Failure {
            XCTAssertEqual(error.errorDescription, "Mi Speaks returned no audio.")
        } catch { XCTFail("wrong error \(error)") }
    }

    func testNoAnswerTimesOutAndRemovesTheRequest() async throws {
        let bridge = makeBridge()
        do {
            _ = try await bridge.speak("x", voiceID: nil, rate: 0.5, timeout: 0)
            XCTFail("must throw")
        } catch MiSpeaksBridge.Failure.timedOut {
            // expected
        } catch { XCTFail("wrong error \(error)") }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: container.appendingPathComponent("Ari/jobs").path)
        XCTAssertEqual(leftovers, [], "an abandoned request must not be left for Mi Speaks to render later")
        XCTAssertEqual(MiSpeaksBridge.Failure.timedOut.errorDescription, "Mi Speaks didn't answer in time.")
        XCTAssertEqual(MiSpeaksBridge.Failure.unavailable(.notSubscribed).errorDescription,
                       MiSpeaksBridge.Availability.notSubscribed.explanation)
    }

    func testCancelledCallerStopsWaiting() async {
        let bridge = makeBridge()
        let task = Task { try await bridge.speak("x", voiceID: nil, rate: 0.5, timeout: 30) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("must throw")
        } catch is CancellationError {
            // expected
        } catch { XCTFail("wrong error \(error)") }
    }

    func testJobCodableRoundTrip() throws {
        var job = MiSpeaksBridge.Job(id: "1", text: "t", voiceID: "v", rate: 0.4)
        job.resultFilename = "r.caf"
        let back = try JSONDecoder().decode(MiSpeaksBridge.Job.self, from: JSONEncoder().encode(job))
        XCTAssertEqual(back.id, "1"); XCTAssertEqual(back.text, "t"); XCTAssertEqual(back.voiceID, "v")
        XCTAssertEqual(back.rate, 0.4); XCTAssertEqual(back.resultFilename, "r.caf"); XCTAssertNil(back.failure)
    }
}
