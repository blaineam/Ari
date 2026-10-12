//
//  LANPeerRoutingTests.swift
//  AriTests
//
//  What the app does with each kind of frame a LAN peer sends. The routing
//  table is the one the CloudKit signals feed too, so a frame that lands here
//  has to end up in exactly the handler for its type and nowhere else.
//  (Transport mechanics over real loopback sockets are in LANPeerTransportTests.)
//

import XCTest
@testable import Ari

@MainActor
final class LANPeerRoutingTests: XCTestCase {

    func testAConversationSyncPokeBecomesANotificationCarryingTheConversationID() {
        let id = UUID().uuidString
        let posted = expectation(forNotification: .cloudKitConversationSyncSignal, object: nil) {
            ($0.userInfo?["contextID"] as? String) == id
        }

        LANPeerTransport.routeIncoming(type: "conversationSync", payload: Data(id.utf8))

        wait(for: [posted], timeout: 10)
    }

    func testAConversationSyncWithNoReadablePayloadPostsNothing() {
        let notPosted = expectation(forNotification: .cloudKitConversationSyncSignal, object: nil)
        notPosted.isInverted = true

        LANPeerTransport.routeIncoming(type: "conversationSync", payload: nil)
        LANPeerTransport.routeIncoming(type: "conversationSync", payload: Data([0xFF, 0xFE, 0xFD]))

        wait(for: [notPosted], timeout: 0.5)
    }

    func testACodeSessionFrameBecomesANotificationWithItsPayload() {
        let data = Data("metrics".utf8)
        let posted = expectation(forNotification: .cloudKitCodeSessionSignal, object: nil) {
            ($0.userInfo?["payloadData"] as? Data) == data
        }

        LANPeerTransport.routeIncoming(type: "codeSession", payload: data)

        wait(for: [posted], timeout: 10)
    }

    func testACodeSessionFrameWithoutAPayloadStillPokesTheListener() {
        let posted = expectation(forNotification: .cloudKitCodeSessionSignal, object: nil) { $0.userInfo == nil }
        LANPeerTransport.routeIncoming(type: "codeSession", payload: nil)
        wait(for: [posted], timeout: 10)
    }

    func testUnknownFrameTypesAreIgnoredWithoutSideEffects() {
        let sync = expectation(forNotification: .cloudKitConversationSyncSignal, object: nil)
        sync.isInverted = true
        let code = expectation(forNotification: .cloudKitCodeSessionSignal, object: nil)
        code.isInverted = true

        LANPeerTransport.routeIncoming(type: "from-a-newer-build", payload: Data("x".utf8))

        wait(for: [sync, code], timeout: 0.5)
    }

    func testMalformedFramesForEveryHandlerAreDroppedRatherThanCrashing() async {
        for type in ["assistantDelta", "queue", "heartbeat", "imageProgress", "conversationPayload",
                     "attachmentManifest", "attachmentRequest", "attachmentChunk"] {
            LANPeerTransport.routeIncoming(type: type, payload: Data("{ not json".utf8))
            LANPeerTransport.routeIncoming(type: type, payload: nil)
        }
        // Let the main-actor hops land before the test ends.
        await Task.yield()
    }
}
