//
//  VisualMediaIndexingTests.swift
//  AriTests
//
//  Hermetic tests for visual media Spotlight indexing (OCR text / scene
//  labels merged into conversation searchable items):
//  - privacy gate enforcement (private conversations never analyzed; the
//    VisualMediaIndex backstop refuses private even when called directly)
//  - analyze-once cache (each image hits the analyzer exactly one time)
//  - purge on mark-private / purge-all (toggle off, Fortress)
//  - "Index image contents" toggle (default ON; OFF → no analysis, no
//    visual fields)
//  - merge format (OCR text appended to textContent, labels → keywords)
//
//  Vision is mocked behind VisualMediaAnalyzing — these tests never run real
//  OCR/classification and never touch disk (persistenceURL nil). All async
//  work is awaited through deterministic task handles (no sleeps/polling).
//

import XCTest
import CoreSpotlight
@testable import Ari

// MARK: - Mock analyzer

/// Counts calls per payload so the analyze-once cache is verifiable.
final class MockVisualAnalyzer: VisualMediaAnalyzing, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCounts: [String: Int] = [:]
    /// payload string (the fake image data) → analysis to return
    var results: [String: VisualMediaAnalysis]

    init(results: [String: VisualMediaAnalysis] = [:]) {
        self.results = results
    }

    var callCounts: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return _callCounts
    }

    var totalCalls: Int { callCounts.values.reduce(0, +) }

    func analyze(imageData: Data) async -> VisualMediaAnalysis? {
        let payload = String(data: imageData, encoding: .utf8) ?? "?"
        lock.withLock { _callCounts[payload, default: 0] += 1 }
        return results[payload]
    }
}

// MARK: - Tests

@MainActor
final class VisualMediaIndexingTests: XCTestCase {

    private var analyzer: MockVisualAnalyzer!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var loadedFilenames: [String] = []
    private var visualIndex: VisualMediaIndex!

    override func setUp() async throws {
        try await super.setUp()
        defaultsSuiteName = "VisualMediaIndexingTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        analyzer = MockVisualAnalyzer(results: [
            "receipt.jpg": VisualMediaAnalysis(recognizedText: "TOTAL $42.17", labels: ["receipt", "document"]),
            "cat.jpg": VisualMediaAnalysis(recognizedText: "", labels: ["cat", "animal"]),
        ])
        loadedFilenames = []
        visualIndex = makeVisualIndex()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        visualIndex = nil
        try await super.tearDown()
    }

    /// Media loader echoes the filename back as the "image data" so the mock
    /// analyzer can key its canned results off it. Also records every load so
    /// tests can prove private media was never read.
    private func makeVisualIndex() -> VisualMediaIndex {
        VisualMediaIndex(
            analyzer: analyzer,
            defaults: defaults,
            persistenceURL: nil,
            mediaLoader: { filename in filename.data(using: .utf8) }
        )
    }

    private func makeIndexer(mock: MockSearchableIndex,
                             fortressEnabled: @escaping @MainActor () -> Bool = { false }) -> ConversationSpotlightIndexer {
        ConversationSpotlightIndexer(
            index: mock,
            isFortressModeEnabled: fortressEnabled,
            debounceNanoseconds: 1,
            defaults: defaults,
            visualIndex: visualIndex
        )
    }

    private func makeConversation(isPrivate: Bool = false,
                                  userImages: [String] = [],
                                  generatedImage: String? = nil,
                                  text: String = "Hello Spotlight") -> Conversation {
        var convo = Conversation()
        convo.title = "Visual Test"
        convo.isPrivate = isPrivate
        var message = Message(content: text, isCurrentUser: true)
        if !userImages.isEmpty { message.userImageFilenames = userImages }
        convo.messages.append(message)
        if let generatedImage {
            var reply = Message(content: "Here you go", isCurrentUser: false)
            reply.imageFilename = generatedImage
            convo.messages.append(reply)
        }
        return convo
    }

    /// Drives a conversation through the indexer and waits for BOTH the
    /// initial flush and the post-analysis re-index, deterministically.
    private func indexAndAwaitAnalysis(_ convo: Conversation,
                                       indexer: ConversationSpotlightIndexer) async {
        indexer.scheduleIndex(convo)
        await indexer.awaitDebouncedFlush()
        await visualIndex.inFlightAnalysisTask?.value
        await indexer.awaitDebouncedFlush()   // re-index scheduled by onConversationAnalyzed
    }

    // MARK: Toggle default

    func testIndexImageContentsDefaultsToOn() {
        XCTAssertTrue(visualIndex.isEnabled, "\"Index image contents\" must default ON")
    }

    // MARK: Gate enforcement

    func testPrivateConversationIsNeverAnalyzed() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(isPrivate: true, userImages: ["receipt.jpg"])

        indexer.scheduleIndex(convo)
        await indexer.inFlightPurgeTask?.value
        await indexer.awaitDebouncedFlush()
        await visualIndex.inFlightAnalysisTask?.value

        XCTAssertEqual(analyzer.totalCalls, 0,
                       "USER POLICY: private conversations' media must never reach Vision")
        XCTAssertTrue(visualIndex.analyses(for: convo).isEmpty)
    }

    func testVisualIndexBackstopRefusesPrivateEvenWhenCalledDirectly() async {
        let convo = makeConversation(isPrivate: true, userImages: ["receipt.jpg"])

        visualIndex.scheduleAnalysis(for: convo)   // simulate a gate bug upstream
        await visualIndex.inFlightAnalysisTask?.value

        XCTAssertEqual(analyzer.totalCalls, 0,
                       "VisualMediaIndex must re-check isPrivate as a structural backstop")
    }

    func testFortressModeBlocksAnalysis() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock, fortressEnabled: { true })
        let convo = makeConversation(userImages: ["receipt.jpg"])

        indexer.scheduleIndex(convo)
        await indexer.inFlightPurgeTask?.value
        await indexer.awaitDebouncedFlush()
        await visualIndex.inFlightAnalysisTask?.value

        XCTAssertEqual(analyzer.totalCalls, 0,
                       "Fortress Mode suspends ALL Spotlight work, including visual analysis")
    }

    func testScreenshotDemoAssetsAreSkipped() async {
        let convo = makeConversation(userImages: ["\(ariScreenshotAssetScheme)://demo-image"])

        visualIndex.scheduleAnalysis(for: convo)
        await visualIndex.inFlightAnalysisTask?.value

        XCTAssertEqual(analyzer.totalCalls, 0, "Asset-scheme demo images must not be analyzed")
    }

    // MARK: Analyze-once cache

    func testEachImageIsAnalyzedExactlyOnceAcrossRepeatedIndexing() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(userImages: ["receipt.jpg", "cat.jpg"])

        await indexAndAwaitAnalysis(convo, indexer: indexer)
        // Re-index the same conversation twice more (e.g. new text messages).
        await indexAndAwaitAnalysis(convo, indexer: indexer)
        await indexAndAwaitAnalysis(convo, indexer: indexer)

        XCTAssertEqual(analyzer.callCounts["receipt.jpg"], 1, "Analyze-once cache violated")
        XCTAssertEqual(analyzer.callCounts["cat.jpg"], 1, "Analyze-once cache violated")
    }

    func testAnalysisResultsAreMergedIntoReindexedSpotlightItem() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(userImages: ["receipt.jpg"], generatedImage: "cat.jpg")

        await indexAndAwaitAnalysis(convo, indexer: indexer)

        guard let lastBatch = mock.indexedBatches.last, let item = lastBatch.first else {
            return XCTFail("Conversation was never re-indexed after analysis")
        }
        XCTAssertEqual(item.textContent?.contains("TOTAL $42.17"), true,
                       "OCR text must be merged into the indexed textContent")
        XCTAssertEqual(item.textContent?.contains("Hello Spotlight"), true,
                       "Transcript must be preserved alongside visual text")
    }

    // MARK: Purging

    func testPurgeOnMarkPrivateDropsCachedAnalyses() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(userImages: ["receipt.jpg"])

        await indexAndAwaitAnalysis(convo, indexer: indexer)
        XCTAssertFalse(visualIndex.analyses(for: convo).isEmpty, "Precondition: analysis cached")

        await indexer.purgeNow(conversationID: convo.id)   // mark-private / delete path

        XCTAssertTrue(visualIndex.analyses(for: convo).isEmpty,
                      "USER POLICY: purging a conversation must drop its visual analysis cache")
    }

    func testPurgeAllDropsEverything() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(userImages: ["receipt.jpg"])

        await indexAndAwaitAnalysis(convo, indexer: indexer)
        await indexer.purgeAllNow()   // Fortress Mode enable path

        XCTAssertTrue(visualIndex.analyses(for: convo).isEmpty)
        XCTAssertTrue(visualIndex.cache.isEmpty)
    }

    // MARK: Settings toggle

    func testDisablingToggleStopsAnalysisAndHidesCachedResults() async {
        let mock = MockSearchableIndex()
        let indexer = makeIndexer(mock: mock)
        let convo = makeConversation(userImages: ["receipt.jpg"])

        await indexAndAwaitAnalysis(convo, indexer: indexer)
        XCTAssertFalse(visualIndex.analyses(for: convo).isEmpty)

        visualIndex.setEnabled(false)
        visualIndex.purgeAll()   // what setVisualIndexingEnabled(false) does

        XCTAssertTrue(visualIndex.analyses(for: convo).isEmpty,
                      "OFF must remove every visual-derived field from item construction")

        let fresh = makeConversation(userImages: ["cat.jpg"])
        visualIndex.scheduleAnalysis(for: fresh)
        await visualIndex.inFlightAnalysisTask?.value
        XCTAssertNil(analyzer.callCounts["cat.jpg"],
                     "OFF must stop new analysis entirely")
    }

    // MARK: Merge format

    func testSearchableItemMergesVisualTextAndKeywords() {
        let convo = makeConversation(text: "Look at this")
        let analyses = [
            VisualMediaAnalysis(recognizedText: "TOTAL $42.17", labels: ["receipt", "document"]),
            VisualMediaAnalysis(recognizedText: "", labels: ["document", "cat"]),
        ]

        let item = ConversationSpotlightIndexer.searchableItem(for: convo, visualAnalyses: analyses)

        // (Conversation() seeds a default greeting message, hence suffix.)
        XCTAssertEqual(item.attributeSet.textContent?.hasSuffix("Look at this\nTOTAL $42.17"), true,
                       "OCR text is appended to the transcript, newline-separated; empty OCR is skipped")
        XCTAssertEqual(item.attributeSet.keywords, ["receipt", "document", "cat"],
                       "Labels become keywords, order-preserving and deduplicated")
    }

    func testSearchableItemWithoutAnalysesHasNoVisualFields() {
        let convo = makeConversation(text: "Plain text only")
        let item = ConversationSpotlightIndexer.searchableItem(for: convo)

        XCTAssertEqual(item.attributeSet.textContent?.hasSuffix("Plain text only"), true)
        XCTAssertNil(item.attributeSet.keywords)
    }

    // MARK: Filename extraction

    func testImageFilenamesCoverAttachedAndGeneratedImagesInOrder() {
        var convo = makeConversation(userImages: ["a.jpg", "b.jpg"], generatedImage: "gen.jpg")
        var legacy = Message(content: "old", isCurrentUser: true)
        legacy.userImageFilename = "a.jpg"   // duplicate of a.jpg → deduped
        convo.messages.append(legacy)

        XCTAssertEqual(VisualMediaIndex.imageFilenames(in: convo), ["a.jpg", "b.jpg", "gen.jpg"])
    }
}
