//
//  ConversationPayloadWireTests.swift
//  AriTests
//
//  `ConversationPayloadSync` over a real loopback LAN link: what a publishing
//  device puts on the wire (full snapshot, trailing window, nothing when it can't
//  fit, ciphertext for private chats) and what a receiving device does with a
//  frame (applies, ignores, refuses) against a temp-directory conversation store.
//
//  The pure merge rules are in ConversationPayloadSyncTests; these cover the
//  glue around them.
//

import XCTest
import Network
@testable import Ari

@MainActor
final class ConversationPayloadWireTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var transports: [LANPeerTransport] = []
    private let key = Data((0..<32).map { UInt8($0) })
    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("payload-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        // An index marks the directory as a per-file store.
        let perFile = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: perFile, withIntermediateDirectories: true)
        try JSONEncoder().encode([ChatModel.ConversationIndexEntry]()).write(to: perFile.appendingPathComponent("index.json"))
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
        model.current = nil
    }

    override func tearDown() async throws {
        for transport in transports { transport.stop() }
        transports = []
        model.saveDebounceTask?.cancel()
        model.fileIOQueue.sync {}
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func message(_ text: String, user: Bool, at seconds: TimeInterval = 0) -> Message {
        var m = Message(content: text, isCurrentUser: user)
        m.timestamp = Date(timeIntervalSince1970: 1_000 + seconds)
        return m
    }

    /// Message ids are derived from the conversation id and position, so the
    /// "same" message in two versions of one conversation is the same message.
    private func conversation(id: UUID = UUID(), texts: [String], modified: TimeInterval = 5_000,
                              isPrivate: Bool = false, draft: String? = nil) -> Conversation {
        var c = Conversation(id: id, title: "wire", messages: texts.enumerated().map { index, text in
            var m = message(text, user: index % 2 == 0, at: Double(index))
            m.id = UUID(uuidString: String(id.uuidString.prefix(35)) + String(index)) ?? m.id
            return m
        }, isPrivate: isPrivate)
        c.lastModified = Date(timeIntervalSince1970: modified)
        c.draftPrompt = draft
        return c
    }

    /// A publisher wired to a receiving transport over loopback.
    private func linkedPublisher() throws -> (sync: ConversationPayloadSync, inbox: LANInbox) {
        let inbox = LANInbox()
        let sender = LANPeerTransport(deviceID: "aaa-\(UUID().uuidString)", psk: key) { _, _ in }
        let receiver = LANPeerTransport(deviceID: "bbb-\(UUID().uuidString)", psk: key) { inbox.record($0, $1) }
        transports += [sender, receiver]
        sender.start(); receiver.start()
        XCTAssertTrue(wait { receiver.listeningPort.map { $0 > 0 } ?? false })
        sender.connect(toHost: "127.0.0.1", port: try XCTUnwrap(receiver.listeningPort), peerName: "bbb")
        XCTAssertTrue(wait { sender.hasConnectedPeers && receiver.hasConnectedPeers }, "pair never connected")
        return (ConversationPayloadSync(transport: sender), inbox)
    }

    @discardableResult
    private func wait(timeout: TimeInterval = 15, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    /// Flush the sender so "nothing was sent" assertions are not racing the socket.
    private func settle(_ sync: ConversationPayloadSync) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    private func firstPayload(_ inbox: LANInbox) throws -> ConversationPayload {
        XCTAssertTrue(wait { !inbox.messages.isEmpty }, "no payload arrived")
        let frame = try XCTUnwrap(inbox.messages.first)
        XCTAssertEqual(frame.type, "conversationPayload")
        return try decoder.decode(ConversationPayload.self, from: try XCTUnwrap(frame.payload))
    }

    /// The payload as another device would have sent it.
    private func fromPeer(_ conversation: Conversation, partial: Bool = false, encrypted: Bool = false,
                          privateFlag: Bool? = nil, source: String = "peer-device") throws -> Data {
        var body = try encoder.encode(conversation)
        if encrypted { body = try EncryptionManager.shared.encrypt(body) }
        let payload = ConversationPayload(
            conversationID: conversation.id, sourceDeviceID: source, updatedAt: conversation.lastModified,
            isPrivate: privateFlag ?? conversation.isPrivate, isEncrypted: encrypted, isPartial: partial,
            totalMessageCount: conversation.messages.count, body: body)
        return try encoder.encode(payload)
    }

    // MARK: - Publishing

    func testAConversationIsBroadcastWhole() throws {
        let link = try linkedPublisher()
        let convo = conversation(texts: ["hello", "hi there"], draft: "half typed")

        link.sync.publish(convo)
        let payload = try firstPayload(link.inbox)

        XCTAssertEqual(payload.conversationID, convo.id)
        XCTAssertEqual(payload.sourceDeviceID, DeviceIdentification.deviceID)
        XCTAssertEqual(payload.updatedAt, convo.lastModified)
        XCTAssertFalse(payload.isPartial)
        XCTAssertFalse(payload.isEncrypted)
        XCTAssertEqual(payload.totalMessageCount, 2)
        let body = try decoder.decode(Conversation.self, from: payload.body)
        XCTAssertEqual(body.messages.map(\.content), ["hello", "hi there"])
        XCTAssertNil(body.draftPrompt, "unsent typing never leaves the device that typed it")
    }

    func testAConversationNobodyHasSpokenInIsNotBroadcast() throws {
        let link = try linkedPublisher()
        var placeholder = conversation(texts: ["only the assistant greeting"])
        placeholder.messages[0].isCurrentUser = false

        link.sync.publish(placeholder)
        link.sync.publish(conversation(texts: ["real", "chat"]), isFinal: true)

        let payload = try firstPayload(link.inbox)
        XCTAssertNotEqual(payload.conversationID, placeholder.id)
        XCTAssertEqual(link.inbox.messages.count, 1)
    }

    func testNothingIsBroadcastWithoutAPeer() throws {
        let lonely = LANPeerTransport(deviceID: "ccc-alone", psk: key) { _, _ in }
        transports.append(lonely)
        lonely.start()
        let sync = ConversationPayloadSync(transport: lonely)

        sync.publish(conversation(texts: ["a", "b"]))   // would crash or hang if it tried to send

        XCTAssertFalse(lonely.hasConnectedPeers)
    }

    func testRapidRepublishesAreThrottledUnlessFinal() throws {
        let link = try linkedPublisher()
        var convo = conversation(texts: ["one", "two"])

        link.sync.publish(convo)
        XCTAssertTrue(wait { link.inbox.messages.count == 1 })
        convo.messages.append(message("three", user: true, at: 3))
        link.sync.publish(convo)                       // inside the 1s interval
        settle(link.sync)
        XCTAssertEqual(link.inbox.messages.count, 1, "a second payload inside the interval is dropped")

        link.sync.publish(convo, isFinal: true)        // the end of a run always ships
        XCTAssertTrue(wait { link.inbox.messages.count == 2 })
        let last = try decoder.decode(ConversationPayload.self, from: try XCTUnwrap(link.inbox.messages.last?.payload))
        XCTAssertEqual(last.totalMessageCount, 3)
    }

    func testAnOversizedConversationShipsATrailingWindowWithoutHistory() throws {
        let link = try linkedPublisher()
        let chunk = String(repeating: "x", count: 4_000)
        var convo = conversation(texts: (0..<400).map { "\($0)-\(chunk)" })   // ~1.6 MB
        convo.history = [Ari.Chat(role: .user, content: "old context")]

        link.sync.publish(convo)
        let payload = try firstPayload(link.inbox)

        XCTAssertTrue(payload.isPartial)
        XCTAssertEqual(payload.totalMessageCount, 400, "the receiver is told how many exist, not how many arrived")
        let body = try decoder.decode(Conversation.self, from: payload.body)
        XCTAssertLessThan(body.messages.count, 400)
        XCTAssertTrue([64, 32, 16, 8, 4, 2, 1].contains(body.messages.count))
        XCTAssertTrue(body.messages.last?.content.hasPrefix("399-") ?? false, "the window is the NEWEST messages")
        XCTAssertTrue(body.history.isEmpty, "a trimmed snapshot carries no history")
        XCTAssertLessThanOrEqual(try XCTUnwrap(link.inbox.messages.first?.payload).count, ConversationPayloadSync.maxPayloadBytes)
    }

    func testASingleEnormousMessageSendsNothingAndLeavesItToTheFile() throws {
        let link = try linkedPublisher()
        let huge = String(repeating: "y", count: ConversationPayloadSync.maxPayloadBytes + 10_000)
        let convo = conversation(texts: ["hi", huge])
        let after = conversation(texts: ["small", "chat"])

        link.sync.publish(convo, isFinal: true)
        link.sync.publish(after, isFinal: true)

        let payload = try firstPayload(link.inbox)
        XCTAssertEqual(payload.conversationID, after.id, "the too-big conversation produced no frame at all")
    }

    func testAPrivateConversationLeavesTheDeviceAsCiphertext() throws {
        let link = try linkedPublisher()
        let secret = conversation(texts: ["top secret question", "top secret answer"], isPrivate: true)

        link.sync.publish(secret)
        let payload = try firstPayload(link.inbox)

        XCTAssertTrue(payload.isPrivate)
        XCTAssertTrue(payload.isEncrypted)
        XCTAssertNil(try? decoder.decode(Conversation.self, from: payload.body), "the body is not readable JSON")
        XCTAssertNil(payload.body.range(of: Data("top secret".utf8)), "no plaintext fragment on the wire")
        let plain = try EncryptionManager.shared.decrypt(payload.body)
        XCTAssertEqual(try decoder.decode(Conversation.self, from: plain).messages.count, 2)
    }

    // MARK: - Receiving

    private let receiver = ConversationPayloadSync.shared

    func testAPeersNewConversationIsAppliedAndPersisted() throws {
        let convo = conversation(texts: ["from the other device", "reply"])

        receiver.applyRemote(try fromPeer(convo))

        let applied = try XCTUnwrap(model.conversations.first { $0.id == convo.id })
        XCTAssertEqual(applied.messages.map(\.content), ["from the other device", "reply"])

        // Flush the save the apply queued: the conversation must reach this
        // device's own store, not live only in the LAN frame.
        model.saveDebounceTask?.cancel()
        model.performPerFileSave()
        model.fileIOQueue.sync {}
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("conversations/\(convo.id.uuidString).json").path),
            "applied content is persisted so it reaches iCloud from this device")
    }

    func testAPayloadFromThisDeviceIsIgnored() throws {
        let convo = conversation(texts: ["mine", "echo"])
        receiver.applyRemote(try fromPeer(convo, source: DeviceIdentification.deviceID))
        XCTAssertNil(model.conversations.first { $0.id == convo.id })
    }

    func testGarbageAndEmptyFramesAreIgnored() {
        receiver.applyRemote(nil)
        receiver.applyRemote(Data("{ not json".utf8))
        XCTAssertTrue(model.conversations.isEmpty)
    }

    func testAnUndecodableBodyIsIgnored() throws {
        let id = UUID()
        let payload = ConversationPayload(conversationID: id, sourceDeviceID: "peer", updatedAt: Date(), isPrivate: false,
                                          isEncrypted: false, isPartial: false, totalMessageCount: 1,
                                          body: Data("not a conversation".utf8))
        receiver.applyRemote(try encoder.encode(payload))
        XCTAssertNil(model.conversations.first { $0.id == id })
    }

    func testTheSameSnapshotTwiceAppliesOnce() throws {
        let convo = conversation(texts: ["a", "b"])
        let data = try fromPeer(convo)

        receiver.applyRemote(data)
        model.conversations.removeAll()      // if it re-applied, it would come back
        receiver.applyRemote(data)

        XCTAssertTrue(model.conversations.isEmpty, "an identical body is recognised and skipped")
    }

    func testANewerSnapshotUpdatesTheOpenConversationInPlace() throws {
        let id = UUID()
        let local = conversation(id: id, texts: ["q", "partial"], modified: 100)
        model.conversations = [local]
        model.current = local
        let newer = conversation(id: id, texts: ["q", "partial answer completed"], modified: 200)

        receiver.applyRemote(try fromPeer(newer))

        XCTAssertEqual(model.conversations.first { $0.id == id }?.messages.last?.content, "partial answer completed")
        XCTAssertEqual(model.current?.id, id)
    }

    func testAnOlderSnapshotCannotRewriteWhatThisDeviceHolds() throws {
        let id = UUID()
        let local = conversation(id: id, texts: ["q", "local newest"], modified: 500)
        model.conversations = [local]
        let older = conversation(id: id, texts: ["q", "stale text"], modified: 100)

        receiver.applyRemote(try fromPeer(older))

        XCTAssertEqual(model.conversations.first?.messages.last?.content, "local newest")
    }

    func testAConversationDeletedHereIsNotBroughtBackByAPeersSnapshot() throws {
        let convo = conversation(texts: ["gone", "soon"])
        model.add(convo)
        model.remove(convo)
        XCTAssertTrue(model.isTombstoned(convo.id))

        receiver.applyRemote(try fromPeer(conversation(id: convo.id, texts: ["gone", "soon", "back?"], modified: 9_999)))

        XCTAssertNil(model.conversations.first { $0.id == convo.id })
    }

    func testAPartialSnapshotCannotCreateAConversation() throws {
        let convo = conversation(texts: ["tail1", "tail2"])
        receiver.applyRemote(try fromPeer(convo, partial: true))
        XCTAssertNil(model.conversations.first { $0.id == convo.id })
    }

    func testAnEncryptedPrivateConversationLandsInThePrivateSection() throws {
        let secret = conversation(texts: ["secret q", "secret a"], isPrivate: true)

        receiver.applyRemote(try fromPeer(secret, encrypted: true))

        XCTAssertEqual(model.privateConversations.first { $0.id == secret.id }?.messages.count, 2)
        XCTAssertNil(model.conversations.first { $0.id == secret.id })
    }

    func testAPrivateConversationArrivingInThePlainIsRefused() throws {
        let secret = conversation(texts: ["secret q", "secret a"], isPrivate: true)
        receiver.applyRemote(try fromPeer(secret, encrypted: false))
        XCTAssertNil(model.privateConversations.first { $0.id == secret.id })
        XCTAssertNil(model.conversations.first { $0.id == secret.id })
    }

    func testCiphertextThisDeviceCannotOpenIsLeftToTheFile() throws {
        let id = UUID()
        let payload = ConversationPayload(conversationID: id, sourceDeviceID: "peer", updatedAt: Date(), isPrivate: true,
                                          isEncrypted: true, isPartial: false, totalMessageCount: 1,
                                          body: Data(repeating: 7, count: 64))
        receiver.applyRemote(try encoder.encode(payload))
        XCTAssertNil(model.privateConversations.first { $0.id == id })
    }
}
