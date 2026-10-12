//
//  VisualMediaPersistenceTests.swift
//  AriTests
//
//  The on-disk half of the visual media index: the analysis cache survives a
//  relaunch, a damaged or foreign cache file is ignored rather than fatal,
//  purges are persisted, and the production Vision analyzer returns nothing
//  for bytes that are not an image.
//

import XCTest
import UIKit
@testable import Ari

@MainActor
final class VisualMediaPersistenceTests: XCTestCase {

    private var directory: URL!
    private var cacheURL: URL { directory.appendingPathComponent("VisualMediaIndex/analysis-cache.json") }
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("visual-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "VisualMediaPersistenceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeIndex(analyzer: VisualMediaAnalyzing = NoOpVisualMediaAnalyzer()) -> VisualMediaIndex {
        VisualMediaIndex(analyzer: analyzer, defaults: defaults, persistenceURL: cacheURL,
                         mediaLoader: { $0.data(using: .utf8) })
    }

    private func conversation(images: [String], id: UUID = UUID()) -> Conversation {
        var message = Message(content: "look", isCurrentUser: true)
        message.userImageFilenames = images
        return Conversation(id: id, title: "pics", messages: [message])
    }

    private func writeCache(_ json: String) throws {
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: cacheURL)
    }

    /// The write is handed to a detached utility task; wait for the file the
    /// predicate describes without sleeping a fixed time.
    private func waitFor(_ description: String, _ predicate: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 10), .completed, description)
    }

    // MARK: - Loading

    func testACachePersistedByAPreviousLaunchIsLoaded() throws {
        let id = UUID()
        try writeCache("""
        {"\(id.uuidString)": {"a.jpg": {"recognizedText": "TOTAL 9", "labels": ["receipt"]}}}
        """)

        let index = makeIndex()

        XCTAssertEqual(index.cache[id]?["a.jpg"], VisualMediaAnalysis(recognizedText: "TOTAL 9", labels: ["receipt"]))
        XCTAssertEqual(index.analyses(for: conversation(images: ["a.jpg"], id: id)).map(\.recognizedText), ["TOTAL 9"])
    }

    func testEntriesWithAnInvalidConversationIDAreDropped() throws {
        let id = UUID()
        try writeCache("""
        {"not-a-uuid": {"x.jpg": {"recognizedText": "", "labels": ["x"]}},
         "\(id.uuidString)": {"y.jpg": {"recognizedText": "", "labels": ["y"]}}}
        """)

        let index = makeIndex()

        XCTAssertEqual(Set(index.cache.keys), [id])
    }

    func testACorruptCacheFileStartsEmptyInsteadOfFailing() throws {
        try writeCache("{ this is not json")
        XCTAssertTrue(makeIndex().cache.isEmpty)
    }

    func testAMissingCacheFileStartsEmpty() {
        XCTAssertTrue(makeIndex().cache.isEmpty)
    }

    // MARK: - Persisting

    func testAnalysisResultsAreWrittenToDiskAndSurviveARelaunch() async throws {
        let analyzer = MockVisualAnalyzer(results: [
            "receipt.jpg": VisualMediaAnalysis(recognizedText: "TOTAL 3", labels: ["receipt"]),
        ])
        let index = makeIndex(analyzer: analyzer)
        let convo = conversation(images: ["receipt.jpg"])

        index.scheduleAnalysis(for: convo)
        await index.inFlightAnalysisTask?.value
        waitFor("cache file written") { FileManager.default.fileExists(atPath: self.cacheURL.path) }

        let relaunched = makeIndex()
        XCTAssertEqual(relaunched.cache[convo.id]?["receipt.jpg"]?.recognizedText, "TOTAL 3")
        XCTAssertEqual(analyzer.totalCalls, 1)
    }

    func testPurgeRemovesAConversationFromTheCacheAndOnDisk() async throws {
        let keep = UUID(), drop = UUID()
        try writeCache("""
        {"\(keep.uuidString)": {"k.jpg": {"recognizedText": "", "labels": ["k"]}},
         "\(drop.uuidString)": {"d.jpg": {"recognizedText": "", "labels": ["d"]}}}
        """)
        let index = makeIndex()

        index.purge(conversationID: drop)
        XCTAssertNil(index.cache[drop])
        waitFor("purge persisted") { self.makeIndex().cache[drop] == nil }

        XCTAssertNotNil(makeIndex().cache[keep], "other conversations' analyses are untouched")
    }

    func testPurgingAnUnknownConversationIsANoOp() throws {
        let id = UUID()
        try writeCache("""
        {"\(id.uuidString)": {"k.jpg": {"recognizedText": "", "labels": ["k"]}}}
        """)
        let index = makeIndex()
        index.purge(conversationID: UUID())
        XCTAssertNotNil(index.cache[id])
    }

    func testPurgeAllEmptiesTheCacheAndTheFile() throws {
        let id = UUID()
        try writeCache("""
        {"\(id.uuidString)": {"k.jpg": {"recognizedText": "", "labels": ["k"]}}}
        """)
        let index = makeIndex()

        index.purgeAll()

        XCTAssertTrue(index.cache.isEmpty)
        waitFor("purge-all persisted") { self.makeIndex().cache.isEmpty }
    }

    func testPurgeAllOnAnEmptyCacheDoesNotTouchTheDisk() {
        let index = makeIndex()
        index.purgeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    // MARK: - Production analyzer

    func testVisionAnalyzerReturnsNilForBytesThatAreNotAnImage() async {
        let result = await VisionMediaAnalyzer().analyze(imageData: Data("not an image".utf8))
        XCTAssertNil(result)
    }

    func testVisionAnalyzerHandlesARealImageWithoutInventingText() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let png = renderer.pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }

        // Vision may be unavailable in a given simulator runtime, in which
        // case the analyzer degrades to nil; when it does answer, a blank
        // image has no recognised text.
        let result = await VisionMediaAnalyzer().analyze(imageData: png)
        if let result {
            XCTAssertEqual(result.recognizedText, "")
            XCTAssertLessThanOrEqual(result.labels.count, VisionMediaAnalyzer.maxLabels)
        }
    }
}
