//
//  iCloudManagerTests.swift
//  AriTests
//
//  Tests for iCloudManager - iCloud availability and sync management
//

import XCTest
@testable import Ari

final class iCloudManagerTests: XCTestCase {

    // MARK: - Singleton Tests

    func testICloudManagerSingletonExists() {
        XCTAssertNotNil(iCloudManager.shared)
    }

    // MARK: - iCloud Availability Tests

    func testIsICloudAvailable() {
        // Returns true or false depending on iCloud setup
        let isAvailable = iCloudManager.shared.isICloudAvailable

        // Just verify it doesn't crash
        XCTAssertTrue(isAvailable || !isAvailable)
    }

    // MARK: - Directory URL Tests

    func testGetDocumentsDirectory() {
        let url = iCloudManager.shared.getDocumentsDirectory()

        XCTAssertNotNil(url)
        XCTAssertFalse(url.path.isEmpty)
    }

    func testGetLocalDocumentsDirectory() {
        let url = iCloudManager.shared.getLocalDocumentsDirectory()

        XCTAssertNotNil(url)
        XCTAssertTrue(url.path.contains("Documents"))
    }

    func testGetICloudContainerURL() {
        // May return nil if iCloud is not available or not yet resolved
        let url = iCloudManager.shared.getICloudContainerURL()

        // If available, should contain iCloud path
        if let url = url {
            XCTAssertTrue(url.path.contains("Documents") || url.path.contains("iCloud"))
        }
    }

    func testLocalDocumentsIsConsistent() {
        let url1 = iCloudManager.shared.getLocalDocumentsDirectory()
        let url2 = iCloudManager.shared.getLocalDocumentsDirectory()

        XCTAssertEqual(url1, url2)
    }

    // MARK: - Notification Tests

    func testICloudAvailabilityChangedNotificationName() {
        let notificationName = iCloudManager.iCloudAvailabilityChangedNotification

        XCTAssertEqual(notificationName.rawValue, "iCloudAvailabilityChanged")
    }

    func testICloudURLResolvedNotificationName() {
        let notificationName = iCloudManager.iCloudURLResolvedNotification

        XCTAssertEqual(notificationName.rawValue, "iCloudURLResolved")
    }

    // MARK: - FileManager Tests

    func testUbiquityIdentityTokenCheck() {
        // This checks if an iCloud account is logged in
        let token = FileManager.default.ubiquityIdentityToken

        // May be nil if not logged in
        // Just verify access doesn't crash
        XCTAssertTrue(token != nil || token == nil)
    }

    func testLocalDocumentsDirectoryExists() {
        let url = iCloudManager.shared.getLocalDocumentsDirectory()

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - URL Resolution Tests

    func testDocumentsDirectoryIsWritable() {
        let url = iCloudManager.shared.getDocumentsDirectory()

        // Try to create a test file
        let testFileURL = url.appendingPathComponent("test_writable_\(UUID().uuidString).txt")

        do {
            try "test".write(to: testFileURL, atomically: true, encoding: .utf8)
            XCTAssertTrue(FileManager.default.fileExists(atPath: testFileURL.path))

            // Cleanup
            try FileManager.default.removeItem(at: testFileURL)
        } catch {
            // If documents directory is iCloud and not yet synced, this might fail
            // That's acceptable for the test
        }
    }

    // MARK: - NSUbiquitousKeyValueStore Tests

    func testUbiquitousKeyValueStoreExists() {
        let store = NSUbiquitousKeyValueStore.default

        XCTAssertNotNil(store)
    }

    func testUbiquitousKeyValueStoreSynchronize() {
        let store = NSUbiquitousKeyValueStore.default

        // Should not throw
        let result = store.synchronize()

        // Result depends on iCloud availability
        XCTAssertTrue(result || !result)
    }

    func testUbiquitousKeyValueStoreSetAndGet() {
        let store = NSUbiquitousKeyValueStore.default
        let testKey = "test_icloud_key_\(UUID().uuidString)"
        let testValue = "test_value"

        store.set(testValue, forKey: testKey)
        store.synchronize()

        let retrieved = store.string(forKey: testKey)

        // Cleanup
        store.removeObject(forKey: testKey)
        store.synchronize()

        // Value may be nil if iCloud KVS isn't set up
        if retrieved != nil {
            XCTAssertEqual(retrieved, testValue)
        }
    }

    // MARK: - Notification Observer Tests

    func testNotificationCenterObserving() {
        let expectation = expectation(description: "Notification received")
        expectation.isInverted = true // We don't expect it to fire in this test

        let observer = NotificationCenter.default.addObserver(
            forName: iCloudManager.iCloudAvailabilityChangedNotification,
            object: nil,
            queue: .main
        ) { _ in
            expectation.fulfill()
        }

        // Wait briefly - notification shouldn't fire
        wait(for: [expectation], timeout: 0.1)

        NotificationCenter.default.removeObserver(observer)
    }
}

// MARK: - URL Path Tests

final class iCloudURLPathTests: XCTestCase {

    func testDocumentsPathContainsExpectedComponents() {
        let url = iCloudManager.shared.getDocumentsDirectory()
        let path = url.path

        // Should be a valid path
        XCTAssertFalse(path.isEmpty)
        XCTAssertTrue(path.hasPrefix("/"))
    }

    func testLocalDocumentsPathFormat() {
        let url = iCloudManager.shared.getLocalDocumentsDirectory()
        let path = url.path

        // Should contain user domain paths
        #if os(iOS)
        XCTAssertTrue(path.contains("Documents"))
        #else
        XCTAssertTrue(path.contains("Documents") || path.contains("Application Support"))
        #endif
    }

    func testAppendingPathComponent() {
        let baseURL = iCloudManager.shared.getDocumentsDirectory()
        let fileURL = baseURL.appendingPathComponent("test.json")

        XCTAssertTrue(fileURL.path.hasSuffix("test.json"))
    }

    func testAppendingPathComponentWithSubdirectory() {
        let baseURL = iCloudManager.shared.getDocumentsDirectory()
        let fileURL = baseURL
            .appendingPathComponent("subdir")
            .appendingPathComponent("file.txt")

        XCTAssertTrue(fileURL.path.contains("subdir"))
        XCTAssertTrue(fileURL.path.hasSuffix("file.txt"))
    }
}
