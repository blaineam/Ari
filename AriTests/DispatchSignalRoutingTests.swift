//
//  DispatchSignalRoutingTests.swift
//  AriTests
//
//  The signalling layer around remote dispatch, without a CloudKit container:
//  the signal record shape, how a fetched batch becomes per-record signals and
//  where each one is routed; the provisioning-profile gate that keeps an
//  unprovisioned build from trapping in CKContainer; the heartbeat registry on
//  a temp directory; and tool approval answered from a notification.
//

import XCTest
import CloudKit
import UserNotifications
@testable import Ari

// MARK: - CloudKit signals

@MainActor
final class CloudKitSignalRoutingTests: XCTestCase {

    private let zone = CKRecordZone.ID(zoneName: "DispatchSignals", ownerName: CKCurrentUserDefaultName)

    private func record(_ type: String?, from device: String, at seconds: TimeInterval,
                        context: String? = nil, payload: String? = nil) -> CKRecord {
        let record = CKRecord(recordType: "DispatchSignal",
                              recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone))
        if let type { record["signalType"] = type as CKRecordValue }
        record["sourceDeviceID"] = device as CKRecordValue
        record["timestamp"] = Date(timeIntervalSince1970: seconds) as CKRecordValue
        if let context { record["contextID"] = context as CKRecordValue }
        if let payload { record["payloadJSON"] = payload as CKRecordValue }
        return record
    }

    func testASignalRecordCarriesItsTypeSenderContextAndPayload() {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let record = CloudKitSignalService.makeSignalRecord(
            type: "queue", contextID: "conv-1", payloadJSON: Data("[1,2]".utf8),
            zoneID: zone, recordType: "DispatchSignal", sourceDeviceID: "phone", timestamp: when)

        XCTAssertEqual(record.recordType, "DispatchSignal")
        XCTAssertEqual(record.recordID.zoneID, zone)
        XCTAssertEqual(record["signalType"] as? String, "queue")
        XCTAssertEqual(record["sourceDeviceID"] as? String, "phone")
        XCTAssertEqual(record["contextID"] as? String, "conv-1")
        XCTAssertEqual(record["timestamp"] as? Date, when)
        XCTAssertEqual(record["payloadJSON"] as? String, "[1,2]")
    }

    func testAPayloadOverTheBudgetIsLeftOutOfTheRecord() {
        let big = Data(repeating: UInt8(ascii: "a"), count: CloudKitSignalService.maxPayloadSize)
        let record = CloudKitSignalService.makeSignalRecord(
            type: "queue", contextID: nil, payloadJSON: big,
            zoneID: zone, recordType: "DispatchSignal", sourceDeviceID: "phone", timestamp: Date())
        XCTAssertNil(record["payloadJSON"], "an oversized payload degrades to a payload-free poke")
        XCTAssertNil(record["contextID"])
        XCTAssertEqual(record["signalType"] as? String, "queue")
    }

    func testEveryRecordIsItsOwnSignalInSendOrderAndOwnSignalsAreDropped() {
        let records = [
            record("codeSession", from: "mac", at: 30, context: "conv-B", payload: "{\"b\":1}"),
            record("codeSession", from: "mac", at: 10, context: "conv-A", payload: "{\"a\":1}"),
            record("queue", from: "me", at: 5, payload: "[]"),
            record(nil, from: "mac", at: 1),
            record("codeSession", from: "mac", at: 20, context: "conv-C"),
        ]

        let signals = CloudKitSignalService.incomingSignals(from: records, ownDeviceID: "me")

        XCTAssertEqual(signals.map(\.contextID), ["conv-A", "conv-C", "conv-B"],
                       "three records of one type are three signals, ordered by timestamp — never one per type")
        XCTAssertEqual(signals.first?.payload, Data("{\"a\":1}".utf8))
        XCTAssertNil(signals[1].payload)
        XCTAssertFalse(signals.contains { $0.type == "queue" }, "this device's own signal is never processed")
    }

    func testARecordWithoutATimestampSortsFirst() {
        let undated = CKRecord(recordType: "DispatchSignal",
                               recordID: CKRecord.ID(recordName: "x", zoneID: zone))
        undated["signalType"] = "heartbeat" as CKRecordValue
        undated["sourceDeviceID"] = "mac" as CKRecordValue
        let signals = CloudKitSignalService.incomingSignals(
            from: [record("queue", from: "mac", at: 1), undated], ownDeviceID: "me")
        XCTAssertEqual(signals.map(\.type), ["heartbeat", "queue"])
        XCTAssertEqual(signals.first?.timestamp, .distantPast)
    }

    func testEachSignalTypeReachesItsOwnCallback() {
        let service = CloudKitSignalService(container: nil)
        var seen: [String] = []
        service.onQueueSignal = { seen.append("queue:\(String(data: $0 ?? Data(), encoding: .utf8) ?? "")") }
        service.onApprovalSignal = { _ in seen.append("approval") }
        service.onCodeSessionSignal = { context, _ in seen.append("codeSession:\(context ?? "-")") }
        service.onImageProgressSignal = { _ in seen.append("imageProgress") }
        service.onHeartbeatSignal = { _ in seen.append("heartbeat") }
        service.onAssistantDeltaSignal = { _ in seen.append("assistantDelta") }
        service.onConversationSyncSignal = { seen.append("conversationSync:\($0 ?? "-")") }

        let types = ["queue", "approval", "codeSession", "imageProgress", "heartbeat",
                     "assistantDelta", "conversationSync", "setup-test", "somethingNew"]
        let signals = types.enumerated().map { index, type in
            CloudKitSignalService.IncomingSignal(type: type, contextID: "ctx\(index)",
                                                 payload: Data("p\(index)".utf8),
                                                 timestamp: Date().addingTimeInterval(Double(index) - 60))   // round 11: an approval older than five minutes is dropped
        }
        service.route(signals)
        // Round 11: the same records delivered again (a zone re-fetch) act once; an old approval acts never.
        let before = seen.count
        service.route(signals)
        XCTAssertEqual(seen.count, before, "replayed signals are dropped")
        service.route([CloudKitSignalService.IncomingSignal(type: "approval", contextID: "old", payload: Data("x".utf8), timestamp: Date().addingTimeInterval(-3600))])
        XCTAssertEqual(seen.count, before, "an hour-old approval is never routed")
        seen = Array(seen.prefix(before))

        XCTAssertEqual(seen, ["queue:p0", "approval", "codeSession:ctx2", "imageProgress",
                              "heartbeat", "assistantDelta", "conversationSync:ctx6"],
                       "the liveness probe and unknown types route nowhere")
    }

    // MARK: Provisioning gate

    private func profile(_ entitlements: [String: Any]) throws -> Data {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["Name": "Test", "Entitlements": entitlements], format: .xml, options: 0)
        // A real profile is a CMS blob with the plist embedded in it.
        return Data("0\u{82}\u{01}garbage-cms-header".utf8) + plist + Data("trailing-signature\u{00}".utf8)
    }

    func testTheEntitlementsAreReadOutOfASignedProfile() throws {
        let data = try profile(["com.apple.developer.icloud-container-identifiers": ["iCloud.Ari", "iCloud.Other"]])
        let entitlements = try XCTUnwrap(CloudKitSignalService.provisioningEntitlements(fromProfile: data))
        XCTAssertEqual(entitlements["com.apple.developer.icloud-container-identifiers"] as? [String],
                       ["iCloud.Ari", "iCloud.Other"])
    }

    func testAProfileWithoutAPlistOrEntitlementsYieldsNothing() throws {
        XCTAssertNil(CloudKitSignalService.provisioningEntitlements(fromProfile: Data("no plist here".utf8)))
        let noEntitlements = try PropertyListSerialization.data(fromPropertyList: ["Name": "x"], format: .xml, options: 0)
        XCTAssertNil(CloudKitSignalService.provisioningEntitlements(fromProfile: noEntitlements))
    }

    func testTheContainerIsOnlyAllowedWhenTheProfileListsIt() {
        let id = "iCloud.Ari"
        XCTAssertTrue(CloudKitSignalService.entitlementsAllowContainer(id, entitlements: nil),
                      "no embedded profile is an App Store build, which is provisioned")
        XCTAssertFalse(CloudKitSignalService.entitlementsAllowContainer(id, entitlements: [:]),
                       "a dev profile with no iCloud containers is the build that traps")
        XCTAssertTrue(CloudKitSignalService.entitlementsAllowContainer(
            id, entitlements: ["com.apple.developer.icloud-container-identifiers": [id]]))
        XCTAssertFalse(CloudKitSignalService.entitlementsAllowContainer(
            id, entitlements: ["com.apple.developer.icloud-container-identifiers": ["iCloud.Else"]]))
        XCTAssertTrue(CloudKitSignalService.entitlementsAllowContainer(
            id, entitlements: ["com.apple.developer.icloud-container-identifiers": id]))
        XCTAssertFalse(CloudKitSignalService.entitlementsAllowContainer(
            id, entitlements: ["com.apple.developer.icloud-container-identifiers": 42]))
    }
}

// MARK: - Heartbeat registry

@MainActor
final class AriHelpersRegistryTests: XCTestCase {

    private var registry: AriHelpersRegistry { AriHelpersRegistry.shared }
    private var container: URL!
    private var savedDevices: [DeviceInfo] = []
    private var savedKnown: Any?
    private var savedOllama: Any?

    override func setUp() async throws {
        try await super.setUp()
        // The app started the registry's 10-second refresh timers when the test
        // host launched; a tick landing mid-test replaces `registeredDevices`
        // with whatever is on disk and fails any test that seeded it.
        AriHelpersRegistry.shared.stop()
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("helpers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        registry.stop()
        registry.containerOverride = container
        savedDevices = registry.registeredDevices
        registry.registeredDevices = []
        savedKnown = UserDefaults.standard.object(forKey: AriHelpersRegistry.knownDeviceIDsKey)
        savedOllama = UserDefaults.standard.object(forKey: "Ollama_Base_URL")
        // No network from a unit test: an empty URL skips the Ollama probe.
        UserDefaults.standard.set("", forKey: "Ollama_Base_URL")
    }

    override func tearDown() async throws {
        registry.stop()
        registry.containerOverride = nil
        registry.registeredDevices = savedDevices
        restore(savedKnown, AriHelpersRegistry.knownDeviceIDsKey)
        restore(savedOllama, "Ollama_Base_URL")
        try? FileManager.default.removeItem(at: container)
        try await super.tearDown()
    }

    private func restore(_ value: Any?, _ key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    private var directory: URL { container.appendingPathComponent("AriHelpers", isDirectory: true) }

    private func device(_ id: String, lastSeen: TimeInterval) -> DeviceInfo {
        DeviceInfo(id: id, name: "Device \(id)", platform: .macOS,
                   lastHeartbeat: Date().addingTimeInterval(-lastSeen),
                   capabilities: DeviceInfo.DeviceCapabilities(canExecuteCode: true))
    }

    private func writeHeartbeat(_ info: DeviceInfo) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(info).write(to: directory.appendingPathComponent("AriHelper_\(info.id).json"))
    }

    func testAHeartbeatIsWrittenToThisDevicesOwnFile() async throws {
        await registry.sendHeartbeat()

        let file = directory.appendingPathComponent("AriHelper_\(DeviceIdentification.deviceID).json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = try decoder.decode(DeviceInfo.self, from: Data(contentsOf: file))
        XCTAssertEqual(info.id, DeviceIdentification.deviceID)
        XCTAssertTrue(info.isOnline)
        XCTAssertEqual(info.platform, DeviceIdentification.platform)
        XCTAssertNil(info.capabilities.availableOllamaModels)
    }

    func testRefreshListsOnlineOthersRemembersThemAndReapsLongDeadFiles() async throws {
        let online = device("mac-online-\(UUID().uuidString.prefix(6))", lastSeen: 30)
        let quiet = device("ipad-quiet-\(UUID().uuidString.prefix(6))", lastSeen: 900)
        let dead = device("old-phone-\(UUID().uuidString.prefix(6))", lastSeen: 7200)
        let me = device(DeviceIdentification.deviceID, lastSeen: 0)
        for info in [online, quiet, dead, me] { try writeHeartbeat(info) }
        try Data("not a heartbeat".utf8).write(to: directory.appendingPathComponent("AriHelper_broken.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("notes.json"))

        await registry.refreshRegistry()

        XCTAssertEqual(registry.registeredDevices.map(\.id), [online.id],
                       "this device and anything quiet for over five minutes are not offered")
        XCTAssertTrue(registry.hasRemoteDevices)
        XCTAssertEqual(registry.onlineDevices.map(\.id), [online.id])
        XCTAssertTrue(AriHelpersRegistry.knownDeviceIDs.contains(online.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("AriHelper_\(dead.id).json").path),
                       "an hour of silence reaps the heartbeat file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("AriHelper_\(quiet.id).json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("AriHelper_\(me.id).json").path),
                      "never reap our own")
    }

    func testAHeartbeatSignalMergesTheDeviceWithoutReadingFiles() async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let mac = device("mac-push-\(UUID().uuidString.prefix(6))", lastSeen: 1)
        await registry.handleHeartbeatSignal(try encoder.encode(mac))
        XCTAssertEqual(registry.registeredDevices.map(\.id), [mac.id])
        XCTAssertTrue(AriHelpersRegistry.knownDeviceIDs.contains(mac.id))

        var updated = mac
        updated.name = "Renamed Mac"
        await registry.handleHeartbeatSignal(try encoder.encode(updated))
        XCTAssertEqual(registry.registeredDevices.map(\.name), ["Renamed Mac"], "one entry per device")

        await registry.handleHeartbeatSignal(try encoder.encode(device(DeviceIdentification.deviceID, lastSeen: 0)))
        await registry.handleHeartbeatSignal(try encoder.encode(device("stale-\(UUID().uuidString.prefix(6))", lastSeen: 600)))
        XCTAssertEqual(registry.registeredDevices.count, 1, "our own echo and a stale device are ignored")
    }

    func testAnUndecodableSignalFallsBackToAFullRefresh() async throws {
        let online = device("mac-file-\(UUID().uuidString.prefix(6))", lastSeen: 5)
        try writeHeartbeat(online)
        await registry.handleHeartbeatSignal(Data("garbage".utf8))
        XCTAssertEqual(registry.registeredDevices.map(\.id), [online.id])
    }

    func testRememberDeviceIgnoresEmptyIDsAndDuplicates() {
        let id = "remember-\(UUID().uuidString)"
        AriHelpersRegistry.rememberDevice("")
        AriHelpersRegistry.rememberDevice(id)
        AriHelpersRegistry.rememberDevice(id)
        XCTAssertFalse(AriHelpersRegistry.knownDeviceIDs.contains(""))
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AriHelpersRegistry.knownDeviceIDsKey)?.filter { $0 == id }.count, 1)
    }

    func testStartWritesAHeartbeatRemovesTheLegacySharedFileAndStopStops() async throws {
        let legacy = container.appendingPathComponent("AriHelpers.json")
        try Data("[]".utf8).write(to: legacy)

        registry.start()
        XCTAssertTrue(registry.isRunning)
        let mine = directory.appendingPathComponent("AriHelper_\(DeviceIdentification.deviceID).json")
        let deadline = Date().addingTimeInterval(10)
        while (!FileManager.default.fileExists(atPath: mine.path) || FileManager.default.fileExists(atPath: legacy.path)),
              Date() < deadline {
            await Task.yield()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "the old shared registry file is retired")

        registry.stop()
        XCTAssertFalse(registry.isRunning)
    }
}

// MARK: - Approval from a notification

@MainActor
final class RemoteApprovalNotificationTests: XCTestCase {

    private var manager: RemoteApprovalManager { RemoteApprovalManager.shared }
    private var created: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        // The app started the registry's 10-second refresh timers when the test
        // host launched; a tick landing mid-test replaces `registeredDevices`
        // with whatever is on disk and fails any test that seeded it.
        AriHelpersRegistry.shared.stop()
        // Never reach the system notification center from the test host.
        manager.notificationSink = { _ in }
    }

    override func tearDown() async throws {
        manager.notificationSink = nil
        for id in created { manager.removeRequest(id) }
        manager.pendingRequests.removeAll { created.contains($0.id) }
        manager.stopMonitoring()
        try await super.tearDown()
    }

    private func fileURL(_ id: UUID) -> URL {
        Storage.getCloudURL().appendingPathComponent("ApprovalRequest_\(id.uuidString).json")
    }

    private func request(source: String = DeviceIdentification.deviceID,
                         executor: String = "mac-executor",
                         created date: Date = Date(),
                         response: RemoteApprovalRequest.ApprovalResponse? = nil,
                         calls: Int = 1) -> RemoteApprovalRequest {
        var r = RemoteApprovalRequest(
            conversationID: UUID(), sourceDeviceID: source, executorDeviceID: executor,
            executorDeviceName: "Studio Mac", createdAt: date,
            toolCalls: (0..<calls).map {
                RemoteApprovalRequest.RemoteToolCall(tool: "run_command", description: "Run step \($0)", command: "make \($0)")
            })
        r.response = response
        r.signForTest()
        created.append(r.id)
        return r
    }

    private func write(_ r: RemoteApprovalRequest) throws {
        try JSONEncoder().encode(r).write(to: fileURL(r.id))
    }

    private func onDisk(_ id: UUID) -> RemoteApprovalRequest? {
        (try? Data(contentsOf: fileURL(id))).flatMap { try? JSONDecoder().decode(RemoteApprovalRequest.self, from: $0) }
    }

    func testEachNotificationActionWritesItsResponse() throws {
        let actions: [(String, RemoteApprovalRequest.ApprovalResponse)] = [
            ("REMOTE_APPROVE", .approved), ("REMOTE_ALWAYS_APPROVE", .approvedAlways), ("REMOTE_REJECT", .rejected),
        ]
        for (action, expected) in actions {
            let r = request()
            try write(r)
            manager.pendingRequests.append(r)

            let handled = manager.handleNotificationAction(
                categoryIdentifier: "REMOTE_TOOL_APPROVAL",
                userInfo: ["requestID": r.id.uuidString],
                actionIdentifier: action)

            XCTAssertTrue(handled)
            XCTAssertEqual(onDisk(r.id)?.response, expected, action)
            XCTAssertFalse(manager.pendingRequests.contains { $0.id == r.id }, "answered requests leave the list")
        }
    }

    func testATapThatIsNotAnActionOpensTheAppWithoutAnswering() throws {
        let r = request()
        try write(r)
        XCTAssertTrue(manager.handleNotificationAction(
            categoryIdentifier: "REMOTE_TOOL_APPROVAL", userInfo: ["requestID": r.id.uuidString],
            actionIdentifier: UNNotificationDefaultActionIdentifier))
        XCTAssertNil(onDisk(r.id)?.response)
    }

    func testOtherNotificationsAndMalformedOnesAreNotOurs() {
        XCTAssertFalse(manager.handleNotificationAction(
            categoryIdentifier: "SOMETHING_ELSE", userInfo: ["requestID": UUID().uuidString], actionIdentifier: "REMOTE_APPROVE"))
        XCTAssertFalse(manager.handleNotificationAction(
            categoryIdentifier: "REMOTE_TOOL_APPROVAL", userInfo: ["requestID": "not-a-uuid"], actionIdentifier: "REMOTE_APPROVE"))
        XCTAssertFalse(manager.handleNotificationAction(
            categoryIdentifier: "REMOTE_TOOL_APPROVAL", userInfo: [:], actionIdentifier: "REMOTE_APPROVE"))
    }

    func testASignalCarryingARequestForThisDeviceIsQueuedOnce() async throws {
        var posted: [UNNotificationRequest] = []
        manager.notificationSink = { posted.append($0) }

        let r = request(calls: 3)
        let data = try JSONEncoder().encode(r)
        await manager.handleApprovalSignal(data)
        await manager.handleApprovalSignal(data)

        XCTAssertEqual(manager.pendingRequests.filter { $0.id == r.id }.count, 1)
        XCTAssertEqual(posted.count, 1, "the second delivery of the same request must not buzz again")
        XCTAssertEqual(posted.first?.identifier, "remote-approval-\(r.id.uuidString)")
        XCTAssertEqual(posted.first?.content.categoryIdentifier, "REMOTE_TOOL_APPROVAL")
        XCTAssertEqual(posted.first?.content.userInfo["requestID"] as? String, r.id.uuidString)
    }

    func testTheNotificationNamesTheToolCallsAndWhoIsAsking() {
        XCTAssertEqual(RemoteApprovalManager.notificationContent(for: request(calls: 0)).body,
                       "Studio Mac: tool calls pending approval")
        XCTAssertEqual(RemoteApprovalManager.notificationContent(for: request(calls: 1)).body,
                       "Studio Mac: Run step 0")
        let several = RemoteApprovalManager.notificationContent(for: request(calls: 3))
        XCTAssertEqual(several.body, "Studio Mac:\nRun step 0\nRun step 1\nRun step 2")
        XCTAssertEqual(several.title, "Ari — Approval Needed")
    }

    func testAStaleSignalledRequestIsIgnored() async throws {
        let r = request(created: Date().addingTimeInterval(-600), calls: 0)
        await manager.handleApprovalSignal(try JSONEncoder().encode(r))
        XCTAssertFalse(manager.pendingRequests.contains { $0.id == r.id })
    }

    /// A real executor-side flow: this Mac POSTS the request (which is what makes it a request it is waiting on), the dispatcher answers it, and the
    /// answer arrives by signal. `acceptsResponse` (round 8) refuses an answer for a request this Mac never posted, so the test posts one.
    func testTheExecutorStoresAResponseThatArrivesBySignal() async throws {
        let call = ToolCall(tool: "run_command", parameters: ["command": "make"])
        let id = manager.postApprovalRequest(conversationID: UUID(), sourceDeviceID: "phone", toolCalls: [call])
        created.append(id)
        var answered = try XCTUnwrap(onDisk(id), "the Mac wrote the request it is waiting on")
        answered.response = .approvedAlways
        answered.signForTest()   // the dispatcher ("phone") signs the answer
        await manager.handleApprovalSignal(try JSONEncoder().encode(answered))
        XCTAssertEqual(manager.checkForResponse(requestID: id), .approvedAlways)
        XCTAssertNil(onDisk(id), "the executor cleans up once it has the answer")
    }

    /// The other half of the same rule: an answer for a request this Mac never posted is not stored.
    func testAnAnswerForARequestThisMacNeverPostedIsNotStored() async throws {
        let r = request(source: "phone", executor: DeviceIdentification.deviceID, response: .approvedAlways)
        await manager.handleApprovalSignal(try JSONEncoder().encode(r))
        XCTAssertNil(onDisk(r.id), "nothing is written for an unposted request")
        XCTAssertNil(manager.checkForResponse(requestID: r.id))
    }

    func testASignalForSomeoneElseFallsBackToScanningFiles() async throws {
        let mine = request()
        try write(mine)
        let theirs = request(source: "another-phone", executor: "another-mac")
        await manager.handleApprovalSignal(try JSONEncoder().encode(theirs))
        XCTAssertTrue(manager.pendingRequests.contains { $0.id == mine.id }, "the fallback scan found the file")
        XCTAssertFalse(manager.pendingRequests.contains { $0.id == theirs.id })
    }

    func testTheApprovalCategoryCarriesItsTwoActions() {
        // The shape, not the registration: the system notification center is
        // slow to answer from a test host and adds nothing to this check.
        let category = RemoteApprovalManager.approvalCategory()
        XCTAssertEqual(category.identifier, "REMOTE_TOOL_APPROVAL")
        XCTAssertEqual(category.actions.map(\.identifier),
                       ["REMOTE_APPROVE", "REMOTE_REJECT"])
        XCTAssertFalse(category.actions.contains { $0.identifier == "REMOTE_ALWAYS_APPROVE" }, "a standing approval is never one tap on a notification")
        XCTAssertEqual(category.actions.map(\.title), ["Approve", "Reject"])
        XCTAssertEqual(category.actions.last?.options.contains(.destructive), true)
        // Approving a Mac command from the lock screen must need Face ID / passcode.
        for action in category.actions.prefix(1) {
            XCTAssertTrue(action.options.contains(.authenticationRequired), action.identifier)
        }
    }
}
