//
//  CloudKitSignalBackendTests.swift
//  AriTests
//
//  The CloudKit signal service end to end against a fake CloudKit: set-up
//  (account check, zone, subscription, liveness probe, hourly cleanup),
//  sending, and the push -> database changes -> zone changes -> routed
//  callbacks chain. A real container cannot exist in an unsigned test host and
//  `CKContainer(identifier:)` traps instead of throwing, so the service is
//  driven through `CloudKitSignalBackend`.
//

import XCTest
import CloudKit
@testable import Ari

/// Scriptable stand-in for the private database. Calls are recorded; hooks let a
/// test wait for work the service does on a detached task without sleeping.
final class FakeCloudKitBackend: CloudKitSignalBackend, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private var _calls: [String] = []
    private var _savedRecords: [CKRecord] = []
    private var _deletedIDs: [CKRecord.ID] = []

    var accountResult: Result<CKAccountStatus, Error> = .success(.available)
    var saveZoneError: Error?
    var saveSubscriptionError: Error?
    var saveRecordError: Error?
    var zoneIDsResult: Result<[CKRecordZone.ID], Error> = .success([])
    var recordsResult: Result<[CKRecord], Error> = .success([])
    var cleanupIDs: [CKRecord.ID] = []
    var deleteFailures = 0
    var cleanupError: Error?

    var onSaveRecord: ((CKRecord) -> Void)?
    var onDeleteRecord: ((CKRecord.ID) -> Void)?
    var onCleanupDelete: (([CKRecord.ID]) -> Void)?
    var onCleanupQuery: ((CKQuery) -> Void)?

    var calls: [String] { lock.withLock { _calls } }
    var savedRecords: [CKRecord] { lock.withLock { _savedRecords } }
    private func note(_ call: String) { lock.withLock { _calls.append(call) } }

    func accountStatus() async throws -> CKAccountStatus { note("account"); return try accountResult.get() }

    func save(zone: CKRecordZone) async throws {
        note("saveZone")
        if let saveZoneError { throw saveZoneError }
    }

    func save(subscription: CKSubscription) async throws {
        note("saveSubscription")
        if let saveSubscriptionError { throw saveSubscriptionError }
    }

    func save(record: CKRecord) async throws {
        note("saveRecord")
        lock.withLock { _savedRecords.append(record) }
        onSaveRecord?(record)
        if let saveRecordError { throw saveRecordError }
    }

    func deleteRecord(withID id: CKRecord.ID) async throws {
        note("deleteRecord")
        lock.withLock { _deletedIDs.append(id) }
        onDeleteRecord?(id)
    }

    func changedZoneIDs(since token: CKServerChangeToken?) async throws
        -> (zoneIDs: [CKRecordZone.ID], token: CKServerChangeToken?) {
        note("databaseChanges")
        return (try zoneIDsResult.get(), nil)
    }

    func changedRecords(in zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws
        -> (records: [CKRecord], token: CKServerChangeToken?) {
        note("zoneChanges")
        return (try recordsResult.get(), nil)
    }

    func recordIDs(matching query: CKQuery, in zoneID: CKRecordZone.ID, limit: Int) async throws -> [CKRecord.ID] {
        note("cleanupQuery")
        onCleanupQuery?(query)
        if let cleanupError { throw cleanupError }
        return cleanupIDs
    }

    func delete(recordIDs: [CKRecord.ID]) async throws -> Int {
        note("cleanupDelete")
        onCleanupDelete?(recordIDs)
        return deleteFailures
    }
}

@MainActor
final class CloudKitSignalBackendTests: XCTestCase {

    private let zoneID = CKRecordZone.ID(zoneName: "DispatchSignals", ownerName: CKCurrentUserDefaultName)
    private var backend: FakeCloudKitBackend!
    private var service: CloudKitSignalService!

    override func setUp() async throws {
        try await super.setUp()
        backend = FakeCloudKitBackend()
        service = CloudKitSignalService(backend: backend)
        // The service persists change tokens in UserDefaults.
        UserDefaults.standard.removeObject(forKey: "CloudKitSignal_DatabaseChangeToken")
        UserDefaults.standard.removeObject(forKey: "CloudKitSignal_ZoneChangeToken")
    }

    /// A signal record as another device would have saved it.
    private func signal(_ type: String, context: String? = nil, payload: String? = nil,
                        from device: String = "other-device", at seconds: TimeInterval = 0) -> CKRecord {
        CloudKitSignalService.makeSignalRecord(
            type: type, contextID: context, payloadJSON: payload.map { Data($0.utf8) },
            zoneID: zoneID, recordType: "DispatchSignal",
            sourceDeviceID: device, timestamp: Date(timeIntervalSince1970: seconds))
    }

    /// A push the way CloudKit delivers it for our database subscription.
    private var ourPush: [String: Any] {
        ["ck": ["ckuserid": "u", "nid": UUID().uuidString,
                "met": ["sid": "dispatch-signal-changes", "dbs": 1]] as [String: Any]]
    }

    private func setupAndWaitForBackgroundWork() async {
        let probeDeleted = expectation(description: "liveness probe cleaned up")
        let cleanupRan = expectation(description: "initial cleanup queried")
        backend.onDeleteRecord = { _ in probeDeleted.fulfill() }
        backend.onCleanupQuery = { _ in cleanupRan.fulfill() }
        await service.setup()
        await fulfillment(of: [probeDeleted, cleanupRan], timeout: 10)
    }

    // MARK: - setup()

    func testSetupCreatesTheZoneAndSubscriptionThenBecomesAvailable() async {
        await setupAndWaitForBackgroundWork()

        XCTAssertTrue(service.isAvailable)
        XCTAssertEqual(Array(backend.calls.prefix(3)), ["account", "saveZone", "saveSubscription"])
    }

    func testSetupProbesTheZoneWithATestRecordThatIsRemovedAgain() async throws {
        await setupAndWaitForBackgroundWork()

        let probe = try XCTUnwrap(backend.savedRecords.first)
        XCTAssertEqual(probe["signalType"] as? String, "setup-test")
        XCTAssertEqual(probe["sourceDeviceID"] as? String, DeviceIdentification.deviceID)
        XCTAssertEqual(probe.recordID.zoneID, zoneID)
    }

    func testSetupRunsAnInitialCleanupOfStaleSignals() async {
        let stale = [CKRecord.ID(recordName: "a", zoneID: zoneID), CKRecord.ID(recordName: "b", zoneID: zoneID)]
        backend.cleanupIDs = stale
        let deleted = expectation(description: "stale signals deleted")
        var deletedIDs: [CKRecord.ID] = []
        backend.onCleanupDelete = { deletedIDs = $0; deleted.fulfill() }
        let probeDeleted = expectation(description: "probe removed")
        backend.onDeleteRecord = { _ in probeDeleted.fulfill() }
        var predicate: String?
        backend.onCleanupQuery = { predicate = $0.predicate.predicateFormat }

        await service.setup()
        await fulfillment(of: [deleted, probeDeleted], timeout: 10)

        XCTAssertEqual(deletedIDs, stale)
        XCTAssertEqual(predicate?.contains("timestamp <"), true, "only signals older than the cutoff are swept")
    }

    func testSetupStaysDisabledWhenNoICloudAccountIsSignedIn() async {
        backend.accountResult = .success(.noAccount)

        await service.setup()

        XCTAssertFalse(service.isAvailable)
        XCTAssertEqual(backend.calls, ["account"], "nothing is created without an account")
    }

    func testSetupStaysDisabledWhenTheAccountCheckFails() async {
        backend.accountResult = .failure(FakeCloudKitBackend.Failure())

        await service.setup()

        XCTAssertFalse(service.isAvailable)
        XCTAssertEqual(backend.calls, ["account"])
    }

    func testSetupTreatsZoneAndSubscriptionErrorsAsAlreadyExisting() async {
        backend.saveZoneError = FakeCloudKitBackend.Failure()
        backend.saveSubscriptionError = FakeCloudKitBackend.Failure()

        await setupAndWaitForBackgroundWork()

        XCTAssertTrue(service.isAvailable, "a re-run finds both already there; that is not a failure")
    }

    // MARK: - sendSignal

    func testSendSignalSavesARecordCarryingTheTypeContextAndPayload() async throws {
        await setupAndWaitForBackgroundWork()
        let sent = expectation(description: "signal saved")
        var record: CKRecord?
        backend.onSaveRecord = { record = $0; sent.fulfill() }

        service.sendSignal(type: "conversationSync", contextID: "ctx-1", payloadJSON: Data(#"{"a":1}"#.utf8))
        await fulfillment(of: [sent], timeout: 10)

        let saved = try XCTUnwrap(record)
        XCTAssertEqual(saved["signalType"] as? String, "conversationSync")
        XCTAssertEqual(saved["contextID"] as? String, "ctx-1")
        XCTAssertEqual(saved["payloadJSON"] as? String, #"{"a":1}"#)
        XCTAssertEqual(saved["sourceDeviceID"] as? String, DeviceIdentification.deviceID)
    }

    func testASendFailureIsSwallowedBecauseTheFileAlreadyCarriesTheChange() async {
        await setupAndWaitForBackgroundWork()
        backend.saveRecordError = FakeCloudKitBackend.Failure()
        let attempted = expectation(description: "save attempted")
        backend.onSaveRecord = { _ in attempted.fulfill() }

        service.sendSignal(type: "queue")
        await fulfillment(of: [attempted], timeout: 10)
        XCTAssertTrue(service.isAvailable, "a failed fire-and-forget send leaves the service up")
    }

    func testSendSignalBeforeSetupSendsNothing() {
        service.sendSignal(type: "queue")
        XCTAssertEqual(backend.calls, [])
    }

    // MARK: - Push -> fetch -> route

    private func becomeAvailable() async {
        await setupAndWaitForBackgroundWork()
        backend.onSaveRecord = nil
        backend.onDeleteRecord = nil
        backend.onCleanupQuery = nil
    }

    func testAPushForOurSubscriptionFetchesAndRoutesEveryRecordInSendOrder() async {
        await becomeAvailable()
        var queue: [String] = []
        var assistant: [String] = []
        var codeSession: [String] = []
        service.onQueueSignal = { queue.append($0.flatMap { String(data: $0, encoding: .utf8) } ?? "nil") }
        service.onAssistantDeltaSignal = { assistant.append($0.flatMap { String(data: $0, encoding: .utf8) } ?? "nil") }
        service.onCodeSessionSignal = { ctx, _ in codeSession.append(ctx ?? "nil") }
        backend.zoneIDsResult = .success([zoneID])
        backend.recordsResult = .success([
            signal("assistantDelta", payload: "d2", at: 20),
            signal("queue", payload: "q1", at: 10),
            signal("assistantDelta", payload: "d1", at: 15),
            signal("codeSession", context: "convA", at: 30),
            signal("codeSession", context: "convB", at: 31),
            signal("queue", payload: "mine", from: DeviceIdentification.deviceID, at: 5),
        ])

        await service.handleNotification(userInfo: ourPush)

        XCTAssertEqual(queue, ["q1"], "this device's own signal is ignored")
        XCTAssertEqual(assistant, ["d1", "d2"], "same-type records all arrive, oldest first")
        XCTAssertEqual(codeSession, ["convA", "convB"], "two conversations dispatched at once both get their signal")
    }

    func testEveryKnownSignalTypeReachesItsOwnCallback() async {
        await becomeAvailable()
        var seen: [String] = []
        service.onApprovalSignal = { _ in seen.append("approval") }
        service.onImageProgressSignal = { _ in seen.append("imageProgress") }
        service.onHeartbeatSignal = { _ in seen.append("heartbeat") }
        service.onConversationSyncSignal = { seen.append("conversationSync:\($0 ?? "-")") }
        // An approval older than approvalSignalMaxAge is never acted on, so the signals are stamped just now.
        let t0 = Date().timeIntervalSince1970 - 100
        backend.zoneIDsResult = .success([zoneID])
        backend.recordsResult = .success([
            signal("approval", at: t0 + 1), signal("imageProgress", at: t0 + 2), signal("heartbeat", at: t0 + 3),
            signal("conversationSync", context: "c9", at: t0 + 4),
            signal("setup-test", at: t0 + 5), signal("something-new", at: t0 + 6),
        ])

        await service.handleNotification(userInfo: ourPush)

        XCTAssertEqual(seen, ["approval", "imageProgress", "heartbeat", "conversationSync:c9"],
                       "probe and unknown types are dropped without disturbing the rest")
    }

    func testChangesInOtherZonesDoNotTriggerARecordFetch() async {
        await becomeAvailable()
        backend.zoneIDsResult = .success([CKRecordZone.ID(zoneName: "SomethingElse", ownerName: CKCurrentUserDefaultName)])

        await service.handleNotification(userInfo: ourPush)

        XCTAssertTrue(backend.calls.contains("databaseChanges"))
        XCTAssertFalse(backend.calls.contains("zoneChanges"))
    }

    func testAPushThatIsNotACloudKitNotificationIsIgnored() async {
        await becomeAvailable()
        // An ordinary alert push, e.g. a different feature sharing the app delegate hook.
        await service.handleNotification(userInfo: ["aps": ["alert": "hello"] as [String: Any]])
        XCTAssertFalse(backend.calls.contains("databaseChanges"))
    }

    func testAPushWithAnUnreadableUserInfoIsIgnored() async {
        await becomeAvailable()
        struct NotAnObject {}   // not bridgeable to NSObject, so the userInfo cannot be a CloudKit payload
        await service.handleNotification(userInfo: ["ck": NotAnObject()])
        XCTAssertFalse(backend.calls.contains("databaseChanges"))
    }

    func testDatabaseFetchFailuresDoNotCrashOrRouteAnything() async {
        await becomeAvailable()
        var fired = false
        service.onQueueSignal = { _ in fired = true }
        backend.zoneIDsResult = .failure(CKError(.changeTokenExpired))

        await service.handleNotification(userInfo: ourPush)
        backend.zoneIDsResult = .failure(FakeCloudKitBackend.Failure())
        await service.handleNotification(userInfo: ourPush)

        XCTAssertFalse(fired)
        XCTAssertFalse(backend.calls.contains("zoneChanges"))
    }

    func testZoneFetchFailuresDoNotCrashOrRouteAnything() async {
        await becomeAvailable()
        var fired = false
        service.onQueueSignal = { _ in fired = true }
        backend.zoneIDsResult = .success([zoneID])
        backend.recordsResult = .failure(CKError(.changeTokenExpired))

        await service.handleNotification(userInfo: ourPush)
        backend.recordsResult = .failure(FakeCloudKitBackend.Failure())
        await service.handleNotification(userInfo: ourPush)

        XCTAssertFalse(fired)
        XCTAssertEqual(backend.calls.filter { $0 == "zoneChanges" }.count, 2)
    }

    // MARK: - Cleanup edge cases

    func testCleanupWithNothingStaleDeletesNothing() async {
        backend.cleanupIDs = []
        await setupAndWaitForBackgroundWork()
        XCTAssertFalse(backend.calls.contains("cleanupDelete"))
    }

    func testACleanupFailureIsNonFatal() async {
        backend.cleanupError = FakeCloudKitBackend.Failure()
        await setupAndWaitForBackgroundWork()
        XCTAssertTrue(service.isAvailable)
    }
}
