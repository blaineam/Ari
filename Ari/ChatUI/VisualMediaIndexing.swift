//
//  VisualMediaIndexing.swift
//  Ari
//
//  Visual media analysis for conversation Spotlight indexing: OCR text and
//  scene/object labels extracted from a conversation's images so Spotlight
//  can find conversations by what is IN their pictures.
//
//  PRIVACY (mirrors ConversationSpotlight.swift's user policy):
//  1. Only REGULAR conversations are analyzed. Every analysis request flows
//     through ConversationSpotlightIndexer's `shouldIndex(_:)` gate (private /
//     Fortress Mode / screenshot mode all refuse) AND this engine re-checks
//     `conversation.isPrivate` as a structural backstop.
//  2. The media loader only ever reads the PLAINTEXT media directories
//     ("UserImages" / "GeneratedImages"). Private-conversation media lives in
//     the encrypted "Private…" directories, so private images are structurally
//     unreachable from this pipeline — even a future gate bug could not feed
//     them to Vision or persist plaintext analysis of them.
//  3. Marking a conversation private (or deleting it) purges its cached
//     analyses via ConversationSpotlightIndexer.purgeNow → VisualMediaIndex.purge.
//  4. The "Index image contents" setting (default ON) can disable the whole
//     pipeline; turning it off purges every cached analysis and the indexer
//     rebuilds Spotlight items without visual-derived fields.
//
//  Each image is analyzed ONCE (cache keyed by conversation + image filename,
//  which is a UUID/timestamp-unique id). Analysis runs sequentially at utility
//  QoS so it never competes with the UI or inference.
//

import Foundation
#if canImport(Vision)
import Vision
#endif
import ImageIO

// MARK: - Analysis result

/// What Vision extracted from a single image.
struct VisualMediaAnalysis: Codable, Equatable, Sendable {
    /// Text recognized in the image (OCR), newline-joined.
    var recognizedText: String
    /// Scene/object classification labels that passed the confidence filter.
    var labels: [String]

    var isEmpty: Bool { recognizedText.isEmpty && labels.isEmpty }
}

// MARK: - Analyzer abstraction (mockable for unit tests)

/// Thin protocol over the Vision requests so unit tests never run real
/// OCR/classification (or load CoreML models) — they inject a mock.
protocol VisualMediaAnalyzing: Sendable {
    func analyze(imageData: Data) async -> VisualMediaAnalysis?
}

/// Production analyzer: VNRecognizeTextRequest (OCR) + VNClassifyImageRequest
/// (scene/object labels, precision-filtered) on a background queue.
final class VisionMediaAnalyzer: VisualMediaAnalyzing {

    /// Per-image caps keep one text-dense screenshot from flooding the index.
    static let maxRecognizedTextLength = 4_000
    static let maxLabels = 25

    func analyze(imageData: Data) async -> VisualMediaAnalysis? {
        #if canImport(Vision)
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOpts),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let textRequest = VNRecognizeTextRequest()
                textRequest.recognitionLevel = .accurate
                textRequest.usesLanguageCorrection = true

                let classifyRequest = VNClassifyImageRequest()

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([textRequest, classifyRequest])
                } catch {
                    print("⚠️ [VisualIndex] Vision analysis failed: \(error)")
                    continuation.resume(returning: nil)
                    return
                }

                let text = (textRequest.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
                    .prefix(Self.maxRecognizedTextLength)

                // Confidence filter per Apple guidance: keep labels whose
                // precision is high at even minimal recall.
                let labels = (classifyRequest.results ?? [])
                    .filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
                    .prefix(Self.maxLabels)
                    .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }

                continuation.resume(returning: VisualMediaAnalysis(
                    recognizedText: String(text),
                    labels: labels
                ))
            }
        }
        #else
        return nil
        #endif
    }
}

/// Inert analyzer used under XCTest so app singletons exercised by unrelated
/// tests can never run real Vision work. Visual-indexing tests inject their
/// own mock.
final class NoOpVisualMediaAnalyzer: VisualMediaAnalyzing {
    func analyze(imageData: Data) async -> VisualMediaAnalysis? { nil }
}

// MARK: - Visual media index (cache + scheduler)

/// Owns the analyze-once cache and the background analysis scheduler.
/// Driven exclusively by ConversationSpotlightIndexer (which applies the
/// privacy gate before every call).
@MainActor
final class VisualMediaIndex {

    /// Settings toggle — "Index image contents", default ON.
    static let indexImageContentsDefaultsKey = "SpotlightIndexImageContents"

    private let analyzer: VisualMediaAnalyzing
    private let defaults: UserDefaults
    /// nil → memory-only (unit tests).
    private let persistenceURL: URL?
    /// Loads PLAINTEXT image data for a regular-conversation media filename.
    /// The default implementation only looks in the non-private directories.
    private let mediaLoader: @Sendable (String) -> Data?

    /// conversationID → (image filename → analysis). Filenames are
    /// UUID/timestamp-unique, so the filename is the image's stable id.
    private(set) var cache: [UUID: [String: VisualMediaAnalysis]] = [:]

    /// Filenames currently being analyzed (prevents duplicate work when the
    /// same conversation is flushed twice before analysis completes).
    private var claimedFilenames: Set<String> = []

    /// Called (on the main actor) when a conversation gained new analysis
    /// results — the indexer re-schedules that conversation's Spotlight item.
    var onConversationAnalyzed: ((Conversation) -> Void)?

    /// Most recent analysis task. Tests await this so nothing sleeps or polls.
    private(set) var inFlightAnalysisTask: Task<Void, Never>?

    static func makeDefault() -> VisualMediaIndex {
        // HERMETIC TEST GUARD: unit tests must never run Vision or write the
        // on-disk cache through app singletons (ChatModel.shared etc.).
        if NSClassFromString("XCTestCase") != nil {
            return VisualMediaIndex(analyzer: NoOpVisualMediaAnalyzer(),
                                    persistenceURL: nil,
                                    mediaLoader: { _ in nil })
        }
        return VisualMediaIndex(analyzer: VisionMediaAnalyzer(),
                                persistenceURL: Self.defaultPersistenceURL(),
                                mediaLoader: { Self.loadRegularMediaData(filename: $0) })
    }

    init(analyzer: VisualMediaAnalyzing,
         defaults: UserDefaults = .standard,
         persistenceURL: URL?,
         mediaLoader: @escaping @Sendable (String) -> Data?) {
        self.analyzer = analyzer
        self.defaults = defaults
        self.persistenceURL = persistenceURL
        self.mediaLoader = mediaLoader
        loadFromDisk()
    }

    // MARK: Enablement

    var isEnabled: Bool {
        if defaults.object(forKey: Self.indexImageContentsDefaultsKey) == nil { return true }
        return defaults.bool(forKey: Self.indexImageContentsDefaultsKey)
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.indexImageContentsDefaultsKey)
    }

    // MARK: Filename extraction

    /// Every locally-stored image referenced by the conversation (attached
    /// user images + AI-generated images), in message order, deduplicated.
    /// Screenshot demo assets (asset-catalog scheme) are excluded.
    static func imageFilenames(in conversation: Conversation) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for message in conversation.messages {
            var candidates: [String] = []
            if let f = message.userImageFilename { candidates.append(f) }
            if let fs = message.userImageFilenames { candidates.append(contentsOf: fs) }
            if let f = message.imageFilename { candidates.append(f) }
            for name in candidates where !name.hasPrefix("\(ariScreenshotAssetScheme)://") {
                if seen.insert(name).inserted { names.append(name) }
            }
        }
        return names
    }

    // MARK: Reading (used at Spotlight item construction)

    /// Cached analyses for the conversation's images, in message order.
    /// Empty when the feature is toggled off.
    func analyses(for conversation: Conversation) -> [VisualMediaAnalysis] {
        guard isEnabled, let byFile = cache[conversation.id], !byFile.isEmpty else { return [] }
        return Self.imageFilenames(in: conversation).compactMap { byFile[$0] }
    }

    // MARK: Scheduling

    /// Analyze any not-yet-cached images of a conversation that already passed
    /// the indexer's privacy gate. Each image is analyzed once; results are
    /// cached and `onConversationAnalyzed` fires so the conversation's
    /// Spotlight item is rebuilt with the new visual data.
    func scheduleAnalysis(for conversation: Conversation) {
        guard isEnabled else { return }
        // STRUCTURAL BACKSTOP: the indexer's shouldIndex gate already refused
        // private/fortress conversations; never analyze private media even if
        // a future caller forgets the gate.
        guard !conversation.isPrivate else { return }

        let filenames = Self.imageFilenames(in: conversation)
        let cached = cache[conversation.id] ?? [:]
        let pending = filenames.filter { cached[$0] == nil && !claimedFilenames.contains($0) }
        guard !pending.isEmpty else { return }

        claimedFilenames.formUnion(pending)
        let analyzer = self.analyzer
        let loader = self.mediaLoader
        let previous = inFlightAnalysisTask

        // Throttled: sequential, utility priority, chained behind any prior
        // batch so at most one image is in Vision at a time.
        inFlightAnalysisTask = Task(priority: .utility) { [weak self] in
            await previous?.value
            var produced: [String: VisualMediaAnalysis] = [:]
            for filename in pending {
                await Task.yield()
                // Disk + Vision work happens off the main actor.
                let analysis = await Task.detached(priority: .utility) { () -> VisualMediaAnalysis? in
                    guard let data = loader(filename) else { return nil }
                    return await analyzer.analyze(imageData: data)
                }.value
                if let analysis, !analysis.isEmpty {
                    produced[filename] = analysis
                }
            }
            guard let self else { return }
            self.claimedFilenames.subtract(pending)
            guard !produced.isEmpty else { return }
            self.cache[conversation.id, default: [:]].merge(produced) { _, new in new }
            self.persist()
            self.onConversationAnalyzed?(conversation)
        }
    }

    // MARK: Purging

    /// Remove all cached analyses for a conversation (mark-as-private,
    /// delete). Called from ConversationSpotlightIndexer.purgeNow so the
    /// existing purge policy covers visual data too.
    func purge(conversationID: UUID) {
        guard cache.removeValue(forKey: conversationID) != nil else { return }
        persist()
    }

    /// Drop every cached analysis (Fortress Mode purge-all, toggle off).
    func purgeAll() {
        guard !cache.isEmpty else { return }
        cache.removeAll()
        persist()
    }

    // MARK: Persistence (regular-conversation analyses only — see header)

    private static func defaultPersistenceURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("VisualMediaIndex", isDirectory: true)
            .appendingPathComponent("analysis-cache.json")
    }

    private func loadFromDisk() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode([String: [String: VisualMediaAnalysis]].self, from: data)
        else { return }
        cache = snapshot.reduce(into: [:]) { result, entry in
            if let id = UUID(uuidString: entry.key) { result[id] = entry.value }
        }
    }

    private func persist() {
        guard let url = persistenceURL else { return }
        let snapshot = cache.reduce(into: [String: [String: VisualMediaAnalysis]]()) {
            $0[$1.key.uuidString] = $1.value
        }
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                print("⚠️ [VisualIndex] Failed to persist analysis cache: \(error)")
            }
        }
    }

    /// Default production loader: PLAINTEXT (regular-conversation) media
    /// directories ONLY. Private media lives in the encrypted "Private…"
    /// directories which this loader never touches. `nonisolated` so it can
    /// be handed to the @Sendable mediaLoader without hopping actors.
    private nonisolated static func loadRegularMediaData(filename: String) -> Data? {
        let docs = iCloudManager.shared.getDocumentsDirectory()
        for subdirectory in ["UserImages", "GeneratedImages"] {
            let url = docs.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: url.path) {
                return try? Data(contentsOf: url)
            }
        }
        return nil
    }
}
