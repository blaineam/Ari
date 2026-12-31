//
//  VisualMediaPersistenceTests.swift
//  AriTests
//
//  What the visual-media index keeps between launches and reads from disk:
//  the analysis cache round-trips through its JSON file, a purge is written
//  back, the loader reads only the regular (plaintext) image folders, and the
//  production Vision analyzer reads text out of a real picture and refuses
//  data that is not one.
//

import XCTest
import UIKit
@testable import Ari

@MainActor
final class ChatVisualMediaPersistenceTests: XCTestCase {

    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("VisualPersist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "VisualMediaPersistenceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private var cacheFile: URL { root.appendingPathComponent("VisualMediaIndex/analysis-cache.json") }

    private func makeIndex(analyzer: VisualMediaAnalyzing) -> VisualMediaIndex {
        VisualMediaIndex(analyzer: analyzer, defaults: defaults, persistenceURL: cacheFile,
                         mediaLoader: { $0.data(using: .utf8) })
    }

    private func conversation() -> Conversation {
        var convo = Conversation()
        var message = Message(content: "receipts", isCurrentUser: true)
        message.userImageFilenames = ["receipt.jpg", "cat.jpg"]
        convo.messages.append(message)
        return convo
    }

    private let canned: [String: VisualMediaAnalysis] = [
        "receipt.jpg": VisualMediaAnalysis(recognizedText: "TOTAL $42.17", labels: ["receipt"]),
        "cat.jpg": VisualMediaAnalysis(recognizedText: "", labels: ["cat", "animal"]),
    ]

    // MARK: Persistence

    func testAnalysesSurviveARelaunch() async throws {
        let convo = conversation()
        let first = makeIndex(analyzer: MockVisualAnalyzer(results: canned))
        first.scheduleAnalysis(for: convo)
        await first.inFlightAnalysisTask?.value
        XCTAssertEqual(first.analyses(for: convo).count, 2)

        let written = await spinUntil { FileManager.default.fileExists(atPath: self.cacheFile.path) }
        XCTAssertTrue(written, "the cache is written beside the analysis")

        let analyzer = MockVisualAnalyzer(results: canned)
        let relaunched = makeIndex(analyzer: analyzer)
        XCTAssertEqual(relaunched.analyses(for: convo).map(\.recognizedText), ["TOTAL $42.17", ""])
        relaunched.scheduleAnalysis(for: convo)
        XCTAssertNil(relaunched.inFlightAnalysisTask, "everything is cached, so nothing is analysed again")
        XCTAssertEqual(analyzer.totalCalls, 0)
    }

    func testAPurgeIsWrittenBackAndAnUnreadableCacheStartsEmpty() async throws {
        let convo = conversation()
        let index = makeIndex(analyzer: MockVisualAnalyzer(results: canned))
        index.scheduleAnalysis(for: convo)
        await index.inFlightAnalysisTask?.value
        _ = await spinUntil { FileManager.default.fileExists(atPath: self.cacheFile.path) }

        index.purge(conversationID: convo.id)
        let emptied = await spinUntil {
            guard let data = try? Data(contentsOf: self.cacheFile),
                  let snapshot = try? JSONDecoder().decode([String: [String: VisualMediaAnalysis]].self, from: data)
            else { return false }
            return snapshot.isEmpty
        }
        XCTAssertTrue(emptied, "a purge must not leave the analyses on disk")

        try Data("{ not json".utf8).write(to: cacheFile)
        let relaunched = makeIndex(analyzer: MockVisualAnalyzer())
        XCTAssertTrue(relaunched.analyses(for: convo).isEmpty)
    }

    func testPurgeAllIsWrittenBackToo() async throws {
        let convo = conversation()
        let index = makeIndex(analyzer: MockVisualAnalyzer(results: canned))
        index.scheduleAnalysis(for: convo)
        await index.inFlightAnalysisTask?.value
        _ = await spinUntil { FileManager.default.fileExists(atPath: self.cacheFile.path) }
        index.purgeAll()
        XCTAssertTrue(index.analyses(for: convo).isEmpty)
        let emptied = await spinUntil {
            guard let data = try? Data(contentsOf: self.cacheFile),
                  let snapshot = try? JSONDecoder().decode([String: [String: VisualMediaAnalysis]].self, from: data)
            else { return false }
            return snapshot.isEmpty
        }
        XCTAssertTrue(emptied)
    }

    func testTheDefaultCacheLivesInApplicationSupport() throws {
        let url = try XCTUnwrap(VisualMediaIndex.defaultPersistenceURL())
        XCTAssertTrue(url.path.hasSuffix("VisualMediaIndex/analysis-cache.json"), url.path)
        XCTAssertTrue(url.path.contains("Application Support"), url.path)
    }

    func testTheDefaultIndexInATestHostNeverRunsVisionOrTouchesDisk() async {
        let index = VisualMediaIndex.makeDefault()
        let none = await NoOpVisualMediaAnalyzer().analyze(imageData: Data([1, 2, 3]))
        XCTAssertNil(none)
        index.scheduleAnalysis(for: conversation())
        await index.inFlightAnalysisTask?.value
        XCTAssertTrue(index.analyses(for: conversation()).isEmpty)
    }

    // MARK: Loader

    func testTheLoaderReadsOnlyThePlaintextImageFolders() throws {
        iCloudManager.shared.documentsDirectoryOverride = root
        let fm = FileManager.default
        for folder in ["UserImages", "GeneratedImages", "PrivateUserImages", "PrivateGeneratedImages"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("mine".utf8).write(to: root.appendingPathComponent("UserImages/u.jpg"))
        try Data("made".utf8).write(to: root.appendingPathComponent("GeneratedImages/g.jpg"))
        try Data("secret".utf8).write(to: root.appendingPathComponent("PrivateUserImages/p.jpg"))
        try Data("secret".utf8).write(to: root.appendingPathComponent("PrivateGeneratedImages/q.jpg"))

        XCTAssertEqual(VisualMediaIndex.loadRegularMediaData(filename: "u.jpg"), Data("mine".utf8))
        XCTAssertEqual(VisualMediaIndex.loadRegularMediaData(filename: "g.jpg"), Data("made".utf8))
        XCTAssertNil(VisualMediaIndex.loadRegularMediaData(filename: "p.jpg"), "private pictures are never read for indexing")
        XCTAssertNil(VisualMediaIndex.loadRegularMediaData(filename: "q.jpg"))
        XCTAssertNil(VisualMediaIndex.loadRegularMediaData(filename: "missing.jpg"))
    }

    // MARK: Vision

    private func pictureWithText(_ text: String) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 600, height: 200)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            (text as NSString).draw(at: CGPoint(x: 30, y: 40), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 96), .foregroundColor: UIColor.black,
            ])
        }
    }

    func testVisionReadsTextOutOfARealPicture() async throws {
        let analysis = await VisionMediaAnalyzer().analyze(imageData: pictureWithText("HELLO OWL"))
        // On a device (and in a Simulator hosted on a Mac with a working Vision stack, like the QA guest) Vision reads
        // the text. Where the Simulator cannot create Vision's ML (espresso) context the request fails and the analyzer
        // must answer "no analysis" rather than crash or invent one.
        guard let found = analysis else {
            #if targetEnvironment(simulator)
            return
            #else
            XCTFail("Vision should read the picture on a device"); return
            #endif
        }
        XCTAssertTrue(found.recognizedText.uppercased().contains("HELLO"), found.recognizedText)
        XCTAssertLessThanOrEqual(found.recognizedText.count, VisionMediaAnalyzer.maxRecognizedTextLength)
        XCTAssertLessThanOrEqual(found.labels.count, VisionMediaAnalyzer.maxLabels)
    }

    func testVisionRefusesDataThatIsNotAPicture() async {
        let analysis = await VisionMediaAnalyzer().analyze(imageData: Data("not a picture".utf8))
        XCTAssertNil(analysis)
    }
}
