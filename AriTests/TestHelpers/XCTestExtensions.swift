//
//  XCTestExtensions.swift
//  AriTests
//
//  XCTest extensions and utilities for testing
//

import XCTest
import Foundation

// MARK: - Async Test Helpers

extension XCTestCase {
    /// Helper to run async tests with a timeout
    func runAsyncTest(
        timeout: TimeInterval = 10,
        file: StaticString = #file,
        line: UInt = #line,
        test: @escaping () async throws -> Void
    ) {
        let expectation = expectation(description: "Async test")

        Task {
            do {
                try await test()
                expectation.fulfill()
            } catch {
                XCTFail("Async test failed with error: \(error)", file: file, line: line)
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: timeout)
    }

    /// Helper to run MainActor async tests
    @MainActor
    func runMainActorTest(
        timeout: TimeInterval = 10,
        file: StaticString = #file,
        line: UInt = #line,
        test: @escaping @MainActor () async throws -> Void
    ) {
        let expectation = expectation(description: "MainActor test")

        Task { @MainActor in
            do {
                try await test()
                expectation.fulfill()
            } catch {
                XCTFail("MainActor test failed with error: \(error)", file: file, line: line)
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: timeout)
    }
}

// MARK: - JSON Assertions

extension XCTestCase {
    /// Assert that two JSON-encodable objects produce the same JSON
    func assertJSONEqual<T: Codable & Equatable>(
        _ lhs: T,
        _ rhs: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        do {
            let lhsData = try encoder.encode(lhs)
            let rhsData = try encoder.encode(rhs)

            XCTAssertEqual(lhsData, rhsData, file: file, line: line)
        } catch {
            XCTFail("Failed to encode objects for comparison: \(error)", file: file, line: line)
        }
    }

    /// Assert that an object can be encoded and decoded back to the same value
    func assertRoundTrip<T: Codable & Equatable>(
        _ value: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        do {
            let data = try encoder.encode(value)
            let decoded = try decoder.decode(T.self, from: data)
            XCTAssertEqual(value, decoded, "Round trip failed for \(T.self)", file: file, line: line)
        } catch {
            XCTFail("Round trip encoding failed: \(error)", file: file, line: line)
        }
    }
}

// MARK: - File System Test Helpers

extension XCTestCase {
    /// Create a temporary directory for testing
    func createTempDirectory() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AriTests")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    /// Clean up a temporary directory after testing
    func cleanupTempDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Create a temporary file with content
    func createTempFile(in directory: URL, name: String, content: Data) throws -> URL {
        let fileURL = directory.appendingPathComponent(name)
        try content.write(to: fileURL)
        return fileURL
    }
}

// MARK: - Assertion Helpers

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (_ error: Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail(message(), file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

func XCTAssertNoThrowAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
    } catch {
        XCTFail("\(message()): \(error)", file: file, line: line)
    }
}

// MARK: - Timing Assertions

extension XCTestCase {
    /// Assert that an operation completes within a time limit
    func assertCompletesWithin<T>(
        seconds: TimeInterval,
        file: StaticString = #file,
        line: UInt = #line,
        operation: () async throws -> T
    ) async throws -> T {
        let start = Date()
        let result = try await operation()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(
            elapsed,
            seconds,
            "Operation took \(elapsed) seconds, expected less than \(seconds)",
            file: file,
            line: line
        )

        return result
    }
}
