//
//  ShellWatchChatViewTests.swift
//  AriTests
//
//  The watch app's chat screen (compiled into this bundle alongside its
//  session client) hosted against a client driven through a fake transport:
//  the empty state, a streamed exchange, a timed-out question with its Retry
//  button, and the picker sheet's model list.
//

import XCTest
import SwiftUI
import WatchConnectivity
@preconcurrency @testable import Ari

@MainActor
private final class ShellFakeTransport: WatchTransport {
    var isReachable = true
    var isActivated = true
    private(set) var sent: [[String: Any]] = []
    private(set) var transferred: [[String: Any]] = []
    func activate(delegate: WCSessionDelegate) {}
    func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?, errorHandler: ((Error) -> Void)?) {
        sent.append(message)
    }
    func transferUserInfo(_ userInfo: [String: Any]) { transferred.append(userInfo) }
}

@MainActor
private final class ShellFakeSpeaker: WatchSpeaking {
    func setEnabled(_ enabled: Bool) {}
    func speak(_ text: String) {}
    func stop() {}
}

@MainActor
final class ShellWatchChatViewTests: XCTestCase {

    private var transport: ShellFakeTransport!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        try await super.setUp()
        transport = ShellFakeTransport()
        suite = "test.shellwatchchat.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeClient(screenshot: Bool = false) -> WatchSessionClient {
        WatchSessionClient(transport: transport, speaker: ShellFakeSpeaker(), defaults: defaults, screenshotMode: screenshot)
    }

    private func host(_ client: WatchSessionClient) async throws -> ShellHostedView {
        let hosted = try ShellViewHost.host(NavigationStack { WatchChatView().environmentObject(client) },
                                            size: CGSize(width: 205, height: 1200))
        await hosted.settle()
        return hosted
    }

    func testEmptyTranscriptRenders() async throws {
        let client = makeClient()
        let hosted = try await host(client)
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 20)
    }

    func testEachExchangeAddsBubblesToTheTranscript() async throws {
        transport.isReachable = false
        let client = makeClient()
        client.send(prompt: "hello")
        XCTAssertEqual(client.messages.map(\.kind), [.user, .status], "queued while the phone is away, and says so")
        let one = try await host(client)
        let oneExtent = one.contentExtent
        one.tearDown()
        client.send(prompt: "and again")
        let two = try await host(client)
        defer { two.tearDown() }
        XCTAssertGreaterThan(two.contentExtent, oneExtent)
    }

    func testCannedTranscriptRendersBothSides() async throws {
        let client = makeClient(screenshot: true)
        XCTAssertEqual(client.messages.map(\.kind), [.user, .assistant])
        let hosted = try await host(client)
        defer { hosted.tearDown() }
        let empty = try await host(makeClient())
        defer { empty.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, empty.contentExtent)
    }

    func testTimedOutQuestionOffersRetryThatResends() async throws {
        let client = makeClient()
        client.send(prompt: "What owl is that?")
        let requestID = UUID(uuidString: transport.sent[0][WatchRelayKey.requestID] as! String)!
        client.replyTimedOut(requestID: requestID, prompt: "What owl is that?")
        let bubble = try XCTUnwrap(client.messages.last)
        XCTAssertTrue(bubble.isError)
        XCTAssertEqual(bubble.retryPrompt, "What owl is that?")
        XCTAssertFalse(client.isAwaitingReply)
        let timedOut = try await host(client)
        defer { timedOut.tearDown() }
        XCTAssertGreaterThan(timedOut.contentExtent, 50)

        client.retry(messageID: bubble.id)
        XCTAssertEqual(transport.sent.count, 2, "retry sends the question again")
        XCTAssertFalse(client.messages.contains { $0.id == bubble.id }, "the error bubble is replaced")
        XCTAssertTrue(client.isAwaitingReply)
    }

    func testModelListIsAppliedAndAStaleSelectionFallsBackToAutomatic() async throws {
        let client = makeClient()
        client.selectedModelID = "gone"
        client.applyModelList([WatchRelayModelInfo(id: "m1", displayName: "Model One")], defaultModelID: "m1")
        XCTAssertNil(client.selectedModelID)
        XCTAssertEqual(client.selectedModelDisplayName, "Model One")
        client.selectedModelID = "m1"
        client.applyModelList([WatchRelayModelInfo(id: "m1", displayName: "Model One"),
                               WatchRelayModelInfo(id: "m2", displayName: "Model Two")], defaultModelID: nil)
        XCTAssertEqual(client.selectedModelID, "m1", "a model that is still offered stays pinned")
        let hosted = try await host(client)
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 20)
    }
}
