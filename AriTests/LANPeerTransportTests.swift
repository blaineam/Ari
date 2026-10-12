//
//  LANPeerTransportTests.swift
//  AriTests
//
//  The direct device-to-device link, exercised for real: two transports in one
//  process, each with its own identity, listening on loopback and dialling
//  each other by address instead of through Bonjour. Real TLS-PSK, real
//  length-prefixed frames — only discovery is bypassed.
//
//  No sleeps. Waits are condition polls bounded by a deadline: the transport
//  runs on its own queue, so the test yields until the state it is waiting
//  for appears.
//

import XCTest
import Network
@testable import Ari

/// Collects what a transport delivers, from whatever queue it arrives on.
final class LANInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(type: String, payload: Data?)] = []

    func record(_ type: String, _ payload: Data?) {
        lock.lock(); items.append((type, payload)); lock.unlock()
    }

    var messages: [(type: String, payload: Data?)] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

final class LANPeerTransportTests: XCTestCase {

    private var transports: [LANPeerTransport] = []
    private let sharedKey = Data((0..<32).map { UInt8($0) })

    override func tearDown() {
        for transport in transports { transport.stop() }
        transports.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func make(_ id: String, key: Data? = nil) -> (LANPeerTransport, LANInbox) {
        let inbox = LANInbox()
        let transport = LANPeerTransport(deviceID: id, psk: key ?? sharedKey) { type, payload in
            inbox.record(type, payload)
        }
        transports.append(transport)
        return (transport, inbox)
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func port(of transport: LANPeerTransport) throws -> UInt16 {
        XCTAssertTrue(waitUntil { transport.listeningPort.map { $0 > 0 } ?? false }, "listener never became ready")
        return try XCTUnwrap(transport.listeningPort)
    }

    /// Start two transports and connect the smaller id to the larger.
    private func connectedPair() throws -> (a: LANPeerTransport, aInbox: LANInbox, b: LANPeerTransport, bInbox: LANInbox) {
        let (a, aInbox) = make("aaa-\(UUID().uuidString)")
        let (b, bInbox) = make("bbb-\(UUID().uuidString)")
        a.start(); b.start()
        let bPort = try port(of: b)
        a.connect(toHost: "127.0.0.1", port: bPort, peerName: "bbb-peer")
        XCTAssertTrue(waitUntil { a.hasConnectedPeers && b.hasConnectedPeers }, "the pair never connected")
        return (a, aInbox, b, bInbox)
    }

    // MARK: - Tie-break and dial rules

    func testOnlyTheLexicographicallySmallerIDDials() {
        XCTAssertTrue(LANPeerTransport.shouldDial(localID: "A1", peerName: "B2"))
        XCTAssertFalse(LANPeerTransport.shouldDial(localID: "B2", peerName: "A1"))
        XCTAssertFalse(LANPeerTransport.shouldDial(localID: "same", peerName: "same"))
    }

    func testTheLargerSideNeverDialsAndNobodyDialsThemselves() throws {
        let (a, _) = make("zzz-larger")
        a.start()
        _ = try port(of: a)

        a.connect(toHost: "127.0.0.1", port: 9, peerName: "aaa-smaller")
        a.connect(toHost: "127.0.0.1", port: 9, peerName: "zzz-larger")

        XCTAssertFalse(a.hasDialed("aaa-smaller"), "the larger id listens; it must not dial")
        XCTAssertFalse(a.hasDialed("zzz-larger"), "a device must never dial itself")
    }

    func testOneConnectionPerPeerName() throws {
        let (a, _) = make("aaa-one")
        let (b, _) = make("bbb-one")
        a.start(); b.start()
        let bPort = try port(of: b)

        a.connect(toHost: "127.0.0.1", port: bPort, peerName: "bbb-one")
        a.connect(toHost: "127.0.0.1", port: bPort, peerName: "bbb-one")
        XCTAssertTrue(waitUntil { a.hasConnectedPeers && b.hasConnectedPeers })
        a.connect(toHost: "127.0.0.1", port: bPort, peerName: "bbb-one")

        // Round-trip a frame so anything a duplicate dial would have opened
        // has had every chance to register before counting.
        let sent = expectation(description: "sent")
        a.broadcast(type: "queue", payload: Data("probe".utf8)) { sent.fulfill() }
        wait(for: [sent], timeout: 10)
        XCTAssertEqual(a.connectedPeerCount, 1, "repeated dials to one peer must not stack sockets")
        XCTAssertEqual(b.connectedPeerCount, 1)
    }

    // MARK: - Frames

    func testFramesRoundTripInBothDirections() throws {
        let pair = try connectedPair()
        let payload = Data("{\"hello\":\"from a\"}".utf8)

        let sent = expectation(description: "a's send processed")
        pair.a.broadcast(type: "queue", payload: payload) { sent.fulfill() }
        wait(for: [sent], timeout: 10)
        XCTAssertTrue(waitUntil { pair.bInbox.messages.count == 1 })
        XCTAssertEqual(pair.bInbox.messages.first?.type, "queue")
        XCTAssertEqual(pair.bInbox.messages.first?.payload, payload)

        pair.b.broadcast(type: "conversationSync", payload: nil)
        XCTAssertTrue(waitUntil { pair.aInbox.messages.count == 1 })
        XCTAssertEqual(pair.aInbox.messages.first?.type, "conversationSync")
        XCTAssertNil(pair.aInbox.messages.first?.payload, "a payload-free poke stays payload-free")
    }

    func testFramesArriveInOrderAndLargePayloadsSurvive() throws {
        let pair = try connectedPair()
        let big = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

        for index in 0..<5 {
            pair.a.broadcast(type: "assistantDelta", payload: Data("\(index)".utf8))
        }
        pair.a.broadcast(type: "attachmentChunk", payload: big)

        XCTAssertTrue(waitUntil { pair.bInbox.messages.count == 6 })
        let messages = pair.bInbox.messages
        XCTAssertEqual(messages.prefix(5).compactMap { $0.payload.flatMap { String(data: $0, encoding: .utf8) } },
                       ["0", "1", "2", "3", "4"])
        XCTAssertEqual(messages.last?.payload, big, "a frame well over one TCP segment reassembles exactly")
    }

    func testBroadcastWithNoPeersCompletesImmediatelyAndSendsNothing() {
        let (a, _) = make("aaa-alone")
        let notStarted = expectation(description: "completion before start")
        a.broadcast(type: "queue", payload: Data("x".utf8)) { notStarted.fulfill() }
        wait(for: [notStarted], timeout: 5)
        XCTAssertFalse(a.hasConnectedPeers)

        a.start()
        let started = expectation(description: "completion with no peers")
        a.broadcast(type: "queue", payload: Data("x".utf8)) { started.fulfill() }
        wait(for: [started], timeout: 5)
    }

    // MARK: - Security

    func testADeviceWithADifferentKeyNeverReachesTheMessageLayer() throws {
        let (a, aInbox) = make("aaa-keyed")
        let (stranger, strangerInbox) = make("bbb-stranger", key: Data(repeating: 0xEE, count: 32))
        a.start(); stranger.start()
        let strangerPort = try port(of: stranger)

        a.connect(toHost: "127.0.0.1", port: strangerPort, peerName: "bbb-stranger")

        // The handshake fails and the dial is forgotten so it can be retried
        // once the keys converge.
        XCTAssertTrue(waitUntil { !a.hasDialed("bbb-stranger") }, "a failed handshake must release the dial")
        XCTAssertFalse(a.hasConnectedPeers)
        XCTAssertFalse(stranger.hasConnectedPeers)
        a.broadcast(type: "queue", payload: Data("secret".utf8))
        XCTAssertTrue(strangerInbox.messages.isEmpty)
        XCTAssertTrue(aInbox.messages.isEmpty)
    }

    // MARK: - Lifecycle

    func testStopDropsEveryConnectionAndTheRemotePeerNotices() throws {
        let pair = try connectedPair()

        pair.a.stop()

        XCTAssertTrue(waitUntil { !pair.a.hasConnectedPeers })
        XCTAssertTrue(waitUntil { !pair.b.hasConnectedPeers }, "the far side must drop a closed connection")
        XCTAssertNil(pair.a.listeningPort)
        XCTAssertFalse(pair.a.hasDialed("bbb-peer"))
    }

    func testRestartRebuildsTheListenerAndThePairCanReconnect() throws {
        let pair = try connectedPair()

        pair.b.restart()

        XCTAssertTrue(waitUntil { !pair.a.hasConnectedPeers && !pair.a.hasDialed("bbb-peer") },
                      "a restart tears down live connections")
        let newPort = try port(of: pair.b)
        pair.a.connect(toHost: "127.0.0.1", port: newPort, peerName: "bbb-peer")
        XCTAssertTrue(waitUntil { pair.a.hasConnectedPeers && pair.b.hasConnectedPeers })

        pair.a.broadcast(type: "heartbeat", payload: Data("back".utf8))
        XCTAssertTrue(waitUntil { pair.bInbox.messages.contains { $0.type == "heartbeat" } })
    }

    func testRestartBeforeStartDoesNothing() {
        let (a, _) = make("aaa-idle")
        a.restart()
        XCTAssertNil(a.listeningPort)
    }

    func testStartIsIdempotent() throws {
        let (a, _) = make("aaa-twice")
        a.start()
        let first = try port(of: a)
        a.start()
        XCTAssertEqual(a.listeningPort, first, "a second start must not replace a working listener")
    }

    func testTheUserPreferenceKeepsTheTransportOff() {
        let key = LANPeerTransport.enabledDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.set(false, forKey: key)

        let (a, _) = make("aaa-disabled")
        a.start()
        let done = expectation(description: "queue drained")
        a.broadcast(type: "queue", payload: nil) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertNil(a.listeningPort, "disabled means no listener at all")
    }

    func testRefreshKeyStartsATransportThatIsNotRunning() throws {
        let (a, _) = make("aaa-refresh")
        a.refreshKey()
        XCTAssertGreaterThan(try port(of: a), 0)
    }

    func testRefreshKeyWithAnUnchangedKeyKeepsTheConnection() throws {
        let pair = try connectedPair()
        pair.a.refreshKey()
        let done = expectation(description: "drained")
        pair.a.broadcast(type: "queue", payload: Data("still here".utf8)) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(pair.a.hasConnectedPeers)
        XCTAssertTrue(waitUntil { pair.bInbox.messages.contains { $0.payload == Data("still here".utf8) } })
    }
}
