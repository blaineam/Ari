import XCTest
@testable import Ari

/// Pause is a toggle that two devices edit; the newer edit must win in BOTH directions.
final class QueuedPromptPauseTests: XCTestCase {
    private func prompt(paused: Bool, at: Date?) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: "x")
        p.pauseRequested = paused
        p.pauseChangedAt = at
        return p
    }

    func testNewerResumeClearsOlderPause() {
        let local = prompt(paused: true, at: Date(timeIntervalSince1970: 100))
        let incoming = prompt(paused: false, at: Date(timeIntervalSince1970: 200))
        XCTAssertFalse(QueuedPrompt.newerPause(local, incoming).requested)
    }

    func testOlderSnapshotCannotResumeNewerPause() {
        let local = prompt(paused: true, at: Date(timeIntervalSince1970: 300))
        let incoming = prompt(paused: false, at: Date(timeIntervalSince1970: 200))
        XCTAssertTrue(QueuedPrompt.newerPause(local, incoming).requested)
    }

    func testOlderSnapshotCannotRePauseNewerResume() {
        let local = prompt(paused: false, at: Date(timeIntervalSince1970: 300))
        let incoming = prompt(paused: true, at: Date(timeIntervalSince1970: 200))
        XCTAssertFalse(QueuedPrompt.newerPause(local, incoming).requested)
    }

    func testUntimedLocalPauseKeepsLegacyBehaviourOnTies() {
        // Both written by a build without the timestamp: the local copy wins, as before.
        let local = prompt(paused: true, at: nil)
        let incoming = prompt(paused: false, at: nil)
        XCTAssertTrue(QueuedPrompt.newerPause(local, incoming).requested)
    }

    func testTimedResumeBeatsUntimedPause() {
        // A resume from this build clears a pause written by an older build.
        let local = prompt(paused: true, at: nil)
        let incoming = prompt(paused: false, at: Date())
        XCTAssertFalse(QueuedPrompt.newerPause(local, incoming).requested)
    }

    func testLegacyFileWithoutTimestampDecodes() throws {
        // A prompt file written by a build that predates `pauseChangedAt` has no such key.
        // Round-trip through the real encoder, drop the key, and decode: nil, not an error.
        var legacy = QueuedPrompt(prompt: "hi")
        legacy.pauseRequested = true
        legacy.pauseChangedAt = Date()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "pauseChangedAt"), "the fixture must have carried the key before stripping it")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(QueuedPrompt.self, from: data)
        XCTAssertTrue(decoded.pauseRequested)
        XCTAssertNil(decoded.pauseChangedAt)
    }
}
