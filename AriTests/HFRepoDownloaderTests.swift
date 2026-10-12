//
//  HFRepoDownloaderTests.swift
//  AriTests
//
//  The byte-accurate downloader that fetches a model repo's files one by one,
//  driven through ProviderStub so no request leaves the process.
//

import XCTest
@testable import Ari

final class HFRepoDownloaderTests: XCTestCase {

    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hfdl-\(UUID().uuidString)")
        ProviderStub.reset()
        ProviderStub.chunkSize = 1 << 16
        HFRepoDownloader.testProtocolClasses = [ProviderStub.self]
    }

    override func tearDown() {
        HFRepoDownloader.testProtocolClasses = nil
        ProviderStub.reset()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func file(_ name: String, size: Int, remote: String? = nil) -> HFRepoDownloader.File {
        HFRepoDownloader.File(
            remoteURL: URL(string: "https://hf.test/repo/resolve/main/\(remote ?? name)")!,
            destination: root.appendingPathComponent(name),
            expectedSize: Int64(size)
        )
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(done: Int64, total: Int64)] = []
        var calls: [(done: Int64, total: Int64)] { lock.withLock { _calls } }
        func record(_ done: Int64, _ total: Int64) { lock.withLock { _calls.append((done, total)) } }
    }

    func testEveryFileLandsWhereItWasPlannedAndProgressReachesTheTotal() async throws {
        let config = Data("{\"a\":1}".utf8)
        let weights = Data((0..<5000).map { UInt8($0 % 251) })
        ProviderStub.route("config.json") { _, _ in .data(config) }
        ProviderStub.route("shards/model.safetensors") { _, _ in .data(weights) }

        let progress = Progress()
        let downloader = HFRepoDownloader { done, total, _ in progress.record(done, total) }
        try await downloader.download(
            files: [file("config.json", size: config.count), file("nested/model.safetensors", size: weights.count, remote: "shards/model.safetensors")],
            hfToken: nil,
            cancellationCheck: { false }
        )

        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.json")), config)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("nested/model.safetensors")), weights)
        let calls = progress.calls
        let total = Int64(config.count + weights.count)
        XCTAssertEqual(calls.last?.done, total)
        XCTAssertTrue(calls.allSatisfy { $0.total == total })
        XCTAssertEqual(calls.map(\.done), calls.map(\.done).sorted(), "progress never goes backwards")
        XCTAssertTrue(calls.contains { $0.done == Int64(config.count) }, "the first file is banked once it lands")
    }

    func testTheTokenIsSentAsABearerHeaderOnlyWhenThereIsOne() async throws {
        ProviderStub.route("a.json") { _, _ in .data(Data("x".utf8)) }
        try await HFRepoDownloader { _, _, _ in }.download(files: [file("a.json", size: 1)], hfToken: "hf_secret", cancellationCheck: { false })
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer hf_secret")

        ProviderStub.reset()
        ProviderStub.route("a.json") { _, _ in .data(Data("x".utf8)) }
        try await HFRepoDownloader { _, _, _ in }.download(files: [file("a.json", size: 1)], hfToken: "", cancellationCheck: { false })
        XCTAssertNil(ProviderStub.last?.header("Authorization"))
    }

    func testAnExistingFileIsReplaced() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("a.json"))
        ProviderStub.route("a.json") { _, _ in .data(Data("new".utf8)) }
        try await HFRepoDownloader { _, _, _ in }.download(files: [file("a.json", size: 3)], hfToken: nil, cancellationCheck: { false })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.json"), encoding: .utf8), "new")
    }

    func testCancellationStopsBeforeTheNextFile() async throws {
        ProviderStub.route("first.json") { _, _ in .data(Data("1".utf8)) }
        var checks = 0
        do {
            try await HFRepoDownloader { _, _, _ in }.download(
                files: [file("first.json", size: 1), file("second.json", size: 1)],
                hfToken: nil,
                cancellationCheck: { checks += 1; return checks > 1 }
            )
            XCTFail("expected cancellation")
        } catch is CancellationError {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("first.json").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("second.json").path))
            XCTAssertEqual(ProviderStub.recorded.count, 1)
        }
    }

    func testAServerErrorIsNotSavedAsTheModelFile() async {
        ProviderStub.route("model.safetensors") { _, _ in .text("{\"error\":\"Access denied\"}", status: 403) }
        do {
            try await HFRepoDownloader { _, _, _ in }.download(
                files: [file("model.safetensors", size: 100)], hfToken: nil, cancellationCheck: { false })
            XCTFail("a 403 must not look like a finished download")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("model.safetensors").path),
                           "the error page must not be left behind as weights")
            XCTAssertTrue(error.localizedDescription.contains("403"), error.localizedDescription)
        }
    }

    func testAnUnreachableServerSurfacesTheError() async {
        ProviderStub.route("a.json") { _, _ in .failure(URLError(.timedOut)) }
        do {
            try await HFRepoDownloader { _, _, _ in }.download(files: [file("a.json", size: 1)], hfToken: nil, cancellationCheck: { false })
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
    }

    func testNoFilesIsANoOp() async throws {
        let progress = Progress()
        try await HFRepoDownloader { done, total, _ in progress.record(done, total) }
            .download(files: [], hfToken: nil, cancellationCheck: { false })
        XCTAssertTrue(progress.calls.isEmpty)
    }
}
