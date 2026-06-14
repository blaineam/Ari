//
//  CloudKitSignalServiceTests.swift
//  AriTests
//
//  Regression tests for the launch-crash fix (ari.crash.launch-cloudkit,
//  crash log Ari-2026-06-13-104249): CloudKitSignalService must degrade to a
//  safe, disabled, no-op state when the CloudKit container can't be acquired
//  (e.g. a Debug device build whose automatic-signed profile didn't provision
//  the iCloud container). It must NEVER SIGTRAP at launch.
//

import XCTest
import CloudKit
@testable import Ari

@MainActor
final class CloudKitSignalServiceTests: XCTestCase {

    // MARK: - Disabled-state (nil container) init

    /// Injecting a nil container simulates the unprovisioned / no-entitlement
    /// case. The service must initialize without trapping and stay disabled.
    func testInitWithNilContainerDoesNotCrashAndStaysDisabled() {
        let service = CloudKitSignalService(container: nil)
        XCTAssertFalse(service.isAvailable,
                       "Service must report unavailable when no container could be acquired")
    }

    /// `setup()` against a disabled service must return cleanly (no CloudKit
    /// dereference, no crash) and leave the service disabled.
    func testSetupOnDisabledServiceNoOps() async {
        let service = CloudKitSignalService(container: nil)
        await service.setup()
        XCTAssertFalse(service.isAvailable,
                       "setup() on a nil-container service must not flip isAvailable")
    }

    /// Sending signals while disabled must no-op safely (the file-polling path
    /// is the fallback) — never touch a nil database.
    func testSendSignalWhileDisabledNoOps() {
        let service = CloudKitSignalService(container: nil)
        // Each call would dereference privateDB if not guarded — must be a no-op.
        service.sendSignal(type: "queue", payloadJSON: Data("x".utf8))
        service.sendSignal(type: "approval", contextID: UUID().uuidString, payloadJSON: nil)
        service.sendSignal(type: "codeSession", contextID: "ctx", payloadJSON: Data())
        service.sendSignal(type: "heartbeat")
        XCTAssertFalse(service.isAvailable)
    }

    /// Handling an inbound remote notification while disabled must no-op safely.
    func testHandleNotificationWhileDisabledNoOps() async {
        let service = CloudKitSignalService(container: nil)
        await service.handleNotification(userInfo: ["ck": "fake" as NSString])
        XCTAssertFalse(service.isAvailable)
    }

    /// Callbacks must never fire while the service is disabled (nothing arrives
    /// because no CloudKit work runs).
    func testCallbacksNeverFireWhileDisabled() async {
        let service = CloudKitSignalService(container: nil)
        var fired = false
        service.onQueueSignal = { _ in fired = true }
        service.onApprovalSignal = { _ in fired = true }
        service.onCodeSessionSignal = { _, _ in fired = true }
        service.onHeartbeatSignal = { _ in fired = true }

        await service.setup()
        service.sendSignal(type: "queue")
        await service.handleNotification(userInfo: [:])

        XCTAssertFalse(fired, "No CloudKit callback should fire when the container is unavailable")
    }

    // MARK: - Shared singleton must construct without trapping

    /// The shared singleton — the exact thing AriApp.init() touches at launch —
    /// must be constructable without crashing regardless of CloudKit state.
    func testSharedSingletonInitializesWithoutTrapping() {
        XCTAssertNotNil(CloudKitSignalService.shared)
    }
}
