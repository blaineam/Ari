//
//  RemoteApprovalManagerTests.swift
//  AriTests
//
//  Remote approval of agent tool calls: the executor (Mac) posts a request
//  file into the shared folder, the dispatcher (iPhone) finds the ones aimed
//  at it, and its answer travels back in the same file. Runs against the test
//  host's documents folder (never a real iCloud container under XCTest) and
//  removes every file it creates.
//

import XCTest
@testable import Ari

@MainActor
final class RemoteApprovalManagerTests: XCTestCase {

    private var created: [URL] = []
    private var cloud: URL { Storage.getCloudURL() }
    private let manager = RemoteApprovalManager.shared

    override func setUp() async throws {
        try await super.setUp()
        manager.stopMonitoring()
        manager.pendingRequests = []
    }

    override func tearDown() async throws {
        for url in created { try? FileManager.default.removeItem(at: url) }
        manager.pendingRequests = []
        try await super.tearDown()
    }

    private func fileURL(_ id: UUID) -> URL {
        cloud.appendingPathComponent("ApprovalRequest_\(id.uuidString).json")
    }

    private func write(_ request: RemoteApprovalRequest) throws {
        let url = fileURL(request.id)
        try JSONEncoder().encode(request).write(to: url)
        created.append(url)
    }

    private func request(source: String = DeviceIdentification.deviceID,
                         age: TimeInterval = 0,
                         response: RemoteApprovalRequest.ApprovalResponse? = nil) -> RemoteApprovalRequest {
        var r = RemoteApprovalRequest(
            conversationID: UUID(), sourceDeviceID: source,
            executorDeviceID: "mac", executorDeviceName: "Studio",
            toolCalls: [.init(tool: "run_command", description: "Run tests", command: "swift test")])
        r.createdAt = Date().addingTimeInterval(-age)
        r.response = response
        r.signForTest()
        return r
    }

    /// Finds the request file that `postApprovalRequest` wrote for a conversation.
    private func postedRequest(for conversationID: UUID) throws -> (URL, RemoteApprovalRequest)? {
        let files = try FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("ApprovalRequest_") }
        for url in files {
            guard let data = try? Data(contentsOf: url),
                  let r = try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data),
                  r.conversationID == conversationID else { continue }
            created.append(url)
            return (url, r)
        }
        return nil
    }

    // MARK: - Executor side

    func testPostApprovalRequestWritesTruncatedPreviewsForTheDispatcher() throws {
        let conversation = UUID()
        let longContent = String(repeating: "x", count: 5_000)
        let call = ToolCall(tool: "write_file", parameters: ["path": "Sources/App.swift", "content": longContent])
        manager.postApprovalRequest(conversationID: conversation, sourceDeviceID: "iphone-1", toolCalls: [call])

        let (url, posted) = try XCTUnwrap(try postedRequest(for: conversation), "no request file was written")
        XCTAssertTrue(url.lastPathComponent.hasSuffix("\(posted.id.uuidString).json"))
        XCTAssertEqual(posted.sourceDeviceID, "iphone-1")
        XCTAssertEqual(posted.executorDeviceID, DeviceIdentification.deviceID)
        XCTAssertNil(posted.response)
        XCTAssertEqual(posted.toolCalls.first?.tool, "write_file")
        XCTAssertEqual(posted.toolCalls.first?.path, "Sources/App.swift")
        let preview = try XCTUnwrap(posted.toolCalls.first?.content)
        XCTAssertEqual(preview.count, 603, "600 characters plus an ellipsis keeps the sync file small")
        XCTAssertTrue(preview.hasSuffix("..."))
    }

    func testResponseRoundTripAndCleanup() throws {
        let r = request()
        try write(r)
        XCTAssertNil(manager.checkForResponse(requestID: r.id), "no response yet")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(r.id).path), "unanswered request must stay")

        manager.pendingRequests = [r]
        manager.respondToRequest(r.id, response: .approvedAlways)
        XCTAssertTrue(manager.pendingRequests.isEmpty, "answered request leaves the pending list")

        XCTAssertEqual(manager.checkForResponse(requestID: r.id), .approvedAlways)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(r.id).path),
                       "the executor deletes the file once it has read the answer")
    }

    func testRespondingToAMissingRequestCreatesNothing() {
        let id = UUID()
        manager.respondToRequest(id, response: .approved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(id).path))
        XCTAssertNil(manager.checkForResponse(requestID: id))
    }

    func testRemoveRequestDeletesTheFile() throws {
        let r = request()
        try write(r)
        manager.removeRequest(r.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(r.id).path))
    }

    // MARK: - Dispatcher side

    func testPendingScanKeepsOnlyFreshUnansweredRequestsForThisDevice() async throws {
        let mine = request()
        let otherDevice = request(source: "someone-else")
        let answered = request(response: .rejected)
        let stale = request(age: 600)
        for r in [mine, otherDevice, answered, stale] { try write(r) }
        let garbage = cloud.appendingPathComponent("ApprovalRequest_\(UUID().uuidString).json")
        try Data("{ not json".utf8).write(to: garbage)
        created.append(garbage)

        await manager.checkForPendingRequests()

        let ids = Set(manager.pendingRequests.map(\.id))
        XCTAssertTrue(ids.contains(mine.id))
        XCTAssertFalse(ids.contains(otherDevice.id), "another dispatcher's request must not prompt here")
        XCTAssertFalse(ids.contains(answered.id))
        XCTAssertFalse(ids.contains(stale.id), "requests older than 5 minutes are stale")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(stale.id).path), "stale request is cleaned up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(otherDevice.id).path),
                      "requests for other devices are left alone")
    }

    func testApprovalRequestCodableIsStable() throws {
        let r = request(response: .approved)
        let back = try JSONDecoder().decode(RemoteApprovalRequest.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.id, r.id)
        XCTAssertEqual(back.response, .approved)
        XCTAssertEqual(back.toolCalls.first?.command, "swift test")
        XCTAssertEqual(RemoteApprovalRequest.ApprovalResponse.approvedAlways.rawValue, "approvedAlways",
                       "the raw value is the wire format the other device decodes")
    }
}
