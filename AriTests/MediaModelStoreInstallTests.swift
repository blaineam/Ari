//
//  MediaModelStoreInstallTests.swift
//  AriTests
//
//  Fetching a Photo Studio model the way the app does — download, size and
//  hash checks, unzip, compile, install record — with the network replaced by
//  StubURLProtocol and the models folder by a temp directory
//  (MediaModelStore.session / directoryOverride). The archive holds a real,
//  tiny Core ML model (TinyCoreMLModels), so the compile step is real too.
//

import XCTest
import CoreML
@testable import Ari

@MainActor
final class MediaModelStoreInstallTests: XCTestCase {

    private var folder: URL!
    private let store = MediaModelStore.shared
    private let remote = URL(string: "https://models.test/tiny.zip")!

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaModelStoreInstallTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = folder
        store.session = URLSession(configuration: StubURLProtocol.configuration())
        StubURLProtocol.reset()
        CoreMLImageProcessor.forgetCached()
    }

    override func tearDown() async throws {
        StubURLProtocol.reset()
        CoreMLImageProcessor.forgetCached()
        store.session = .shared
        store.directoryOverride = nil
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func archive(_ spec: Data = TinyCoreMLModels.relu, path: String = "Tiny.mlmodel") -> Data {
        TinyCoreMLModels.zip([.init(name: path, data: spec)])
    }

    private func model(_ archive: Data, id: String = "tiny-\(UUID().uuidString.prefix(8))",
                       bytes: Int? = nil, sha256: String? = nil, revision: Int = 0,
                       role: MediaModelRole = .denoise) -> MediaModel {
        MediaModel(
            id: id, displayName: "Tiny", purpose: "test", source: .zip(remote, bytes: bytes ?? archive.count),
            sourcePage: URL(string: "https://models.test")!, licence: "test", role: role,
            sha256: sha256, revision: revision
        )
    }

    private func serve(_ data: Data, status: Int = 200) {
        StubURLProtocol.handler = { _, _ in (status, ["Content-Length": "\(data.count)"], data) }
    }

    private func installError(_ model: MediaModel) async -> MediaModelError? {
        do {
            try await store.install(model)
            return nil
        } catch {
            return error as? MediaModelError
        }
    }

    // MARK: Installing

    func testInstallDownloadsUnpacksCompilesAndRecords() async throws {
        let zip = archive()
        let descriptor = model(zip, revision: 2)
        serve(zip)
        XCTAssertFalse(store.isInstalled(descriptor))

        let compiled = try await store.install(descriptor)

        XCTAssertEqual(compiled, store.compiledURL(for: descriptor))
        XCTAssertEqual(compiled.pathExtension, "mlmodelc")
        XCTAssertTrue(store.isInstalled(descriptor))
        XCTAssertGreaterThan(store.diskUsage(of: descriptor), 0)
        XCTAssertNil(store.downloadProgress[descriptor.id], "progress is cleared when it's done")
        XCTAssertEqual(StubURLProtocol.recorded.map(\.request.url), [remote])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("staging-\(descriptor.id)").path),
                       "the staging folder is removed")

        let record = try XCTUnwrap(MediaModelStore.installRecord(forCompiled: compiled))
        XCTAssertEqual(record.revision, 2)
        XCTAssertEqual(record.archiveSHA256, MediaModelStore.sha256Hex(zip))
        XCTAssertEqual(store.recordURL(for: descriptor).lastPathComponent, "\(descriptor.id).install.json")

        // Loads as a model.
        XCTAssertNoThrow(try MLModel(contentsOf: compiled))
    }

    func testAModelWrappedInAFolderIsFound() async throws {
        let zip = archive(path: "Wrapper/Inner/Tiny.mlmodel")
        let descriptor = model(zip)
        serve(zip)
        try await store.install(descriptor)
        XCTAssertTrue(store.isInstalled(descriptor))
    }

    func testAnInstalledCurrentModelIsNotFetchedAgain() async throws {
        let zip = archive()
        let descriptor = model(zip, revision: 1)
        serve(zip)
        try await store.install(descriptor)
        StubURLProtocol.reset()   // any request now fails

        let again = try await store.install(descriptor)
        XCTAssertEqual(again, store.compiledURL(for: descriptor))
        XCTAssertTrue(StubURLProtocol.recorded.isEmpty)
    }

    func testACopyFromAnOlderRevisionIsFetchedAgain() async throws {
        let zip = archive()
        let old = model(zip, id: "tiny-revised", revision: 1)
        serve(zip)
        try await store.install(old)

        var bumped = old
        bumped.revision = 2
        // A fresh store state would not have the cached "current" answer.
        store.directoryOverride = folder
        XCTAssertFalse(store.isCurrent(bumped))
        XCTAssertFalse(store.isInstalled(bumped), "a copy with another revision isn't installed")

        try await store.install(bumped)
        XCTAssertEqual(StubURLProtocol.recorded.count, 2, "fetched a second time")
        XCTAssertEqual(MediaModelStore.installRecord(forCompiled: store.compiledURL(for: bumped))?.revision, 2)
        XCTAssertTrue(store.isInstalled(bumped))
    }

    func testAModelWithoutARevisionNeedsNoRecord() async throws {
        let zip = archive()
        let descriptor = model(zip, revision: 0)
        serve(zip)
        try await store.install(descriptor)
        XCTAssertNil(MediaModelStore.installRecord(forCompiled: store.compiledURL(for: descriptor)))
        XCTAssertTrue(store.isCurrent(descriptor))
        XCTAssertTrue(store.isInstalled(descriptor))
    }

    func testRemoveDeletesTheModelAndItsRecord() async throws {
        let zip = archive()
        let descriptor = model(zip, revision: 1)
        serve(zip)
        try await store.install(descriptor)
        let before = store.installedRevision

        store.remove(descriptor)

        XCTAssertFalse(store.isInstalled(descriptor))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.recordURL(for: descriptor).path))
        XCTAssertEqual(store.installedRevision, before + 1)
        XCTAssertEqual(store.diskUsage(of: descriptor), 0)
    }

    // MARK: Refusals

    func testATruncatedDownloadIsRefused() async {
        let zip = archive()
        let descriptor = model(zip, bytes: zip.count + 10)
        serve(zip)
        guard case .downloadFailed(let detail)? = await installError(descriptor) else {
            return XCTFail("expected downloadFailed")
        }
        XCTAssertEqual(detail, "expected \(zip.count + 10) bytes, got \(zip.count)")
        XCTAssertFalse(store.isInstalled(descriptor))
    }

    func testTheWrongBytesAreRefusedByTheirHash() async {
        let zip = archive()
        let descriptor = model(zip, sha256: String(repeating: "0", count: 64))
        serve(zip)
        guard case .downloadFailed(let detail)? = await installError(descriptor) else {
            return XCTFail("expected downloadFailed")
        }
        XCTAssertTrue(detail.contains("hash"), detail)
        XCTAssertTrue(detail.contains(String(MediaModelStore.sha256Hex(zip).prefix(12))), detail)
    }

    func testTheRightHashIsAccepted() async throws {
        let zip = archive()
        let descriptor = model(zip, sha256: MediaModelStore.sha256Hex(zip))
        serve(zip)
        try await store.install(descriptor)
        XCTAssertTrue(store.isInstalled(descriptor))
    }

    func testAServerErrorIsReported() async {
        let zip = archive()
        let descriptor = model(zip)
        serve(Data("missing".utf8), status: 404)
        guard case .downloadFailed(let detail)? = await installError(descriptor) else {
            return XCTFail("expected downloadFailed")
        }
        XCTAssertTrue(detail.contains("404"), detail)
    }

    func testNoNetworkIsReported() async {
        let descriptor = model(archive())
        // No handler: the stub fails the request as offline.
        guard case .downloadFailed? = await installError(descriptor) else {
            return XCTFail("expected downloadFailed")
        }
    }

    func testSomethingThatIsNotAZipIsUnreadable() async {
        let junk = Data(repeating: 7, count: 64)
        let descriptor = model(junk)
        serve(junk)
        guard case .archiveUnreadable? = await installError(descriptor) else {
            return XCTFail("expected archiveUnreadable")
        }
    }

    func testAZipWithoutAModelIsUnreadable() async {
        let zip = TinyCoreMLModels.zip([.init(name: "README.txt", data: Data("hi".utf8))])
        let descriptor = model(zip)
        serve(zip)
        guard case .archiveUnreadable(let detail)? = await installError(descriptor) else {
            return XCTFail("expected archiveUnreadable")
        }
        XCTAssertTrue(detail.contains("no .mlpackage"), detail)
    }

    func testAModelThatWontCompileIsReported() async {
        let zip = archive(Data("not a protobuf at all".utf8))
        let descriptor = model(zip)
        serve(zip)
        guard case .compileFailed? = await installError(descriptor) else {
            return XCTFail("expected compileFailed")
        }
        XCTAssertFalse(store.isInstalled(descriptor))
    }

    // MARK: Loading through the store

    func testTheTiledProcessorLoadsAnInstalledModelAndKeepsIt() async throws {
        let zip = archive()
        let descriptor = model(zip)
        serve(zip)
        let first = try await CoreMLImageProcessor.make(descriptor)
        let again = try await CoreMLImageProcessor.make(descriptor)
        XCTAssertTrue(first === again, "the most recent model is kept, not reloaded per frame")
        let scale = await first.scaleFactor
        XCTAssertEqual(scale, 1)

        CoreMLImageProcessor.forgetCached()
        let fresh = try await CoreMLImageProcessor.make(descriptor)
        XCTAssertFalse(first === fresh)
    }

    func testTheColorizerRefusesAModelThatDoesNotPredictColour() async throws {
        // Three channels out is a picture, not the a and b planes of a colour.
        let tile = archive()
        let tileShaped = model(tile, role: .colorize)
        serve(tile)
        do {
            _ = try await Colorizer.make(tileShaped)
            XCTFail("expected compileFailed")
        } catch MediaModelError.compileFailed(let detail) {
            XCTAssertTrue(detail.contains("lightness-to-color"), detail)
        }

        let chroma = archive(TinyCoreMLModels.lightnessToChroma)
        let colorizerShaped = model(chroma, role: .colorize)
        serve(chroma)
        let colorizer = try await Colorizer.make(colorizerShaped)
        let grey = try XCTUnwrap(FrameBytes.image(fromRGBA: [UInt8](repeating: 128, count: 4 * 4 * 4), width: 4, height: 4))
        let coloured = try await colorizer.colorize(grey, strength: 1)
        XCTAssertEqual(coloured.width, 4)
        XCTAssertGreaterThan(Colorizer.meanChroma(of: coloured), Colorizer.collapsedChroma,
                             "the stand-in predicts a = b = L, which is strongly coloured")
    }

    // MARK: Moving an older install

    func testMigrateMovesEverythingAcrossOnce() throws {
        let legacy = folder.appendingPathComponent("legacy", isDirectory: true)
        let shared = folder.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("a.mlmodelc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("b.mlmodelc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared.appendingPathComponent("b.mlmodelc"), withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: legacy.appendingPathComponent("b.mlmodelc/marker"))
        try Data("kept".utf8).write(to: shared.appendingPathComponent("b.mlmodelc/marker"))

        store.migrate(from: legacy, to: shared)

        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("a.mlmodelc").path))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("b.mlmodelc/marker")), Data("kept".utf8),
                       "the copy already in use wins")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "the old folder is gone")

        // Nothing to move: nothing happens.
        store.migrate(from: legacy, to: shared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("a.mlmodelc").path))
    }

    // MARK: Catalogue

    func testWhereEachModelRuns() {
        let denoise = MediaModelCatalog.nafnet
        XCTAssertEqual(denoise.computeUnits(memoryConstrained: false), .all)
        XCTAssertEqual(denoise.computeUnits(memoryConstrained: true), .cpuOnly)
        XCTAssertEqual(MediaModelCatalog.realESRGANx4.computeUnits(memoryConstrained: true), .all,
                       "upscaling is smaller on the GPU")
        XCTAssertEqual(MediaModelCatalog.colorizer.computeUnits(memoryConstrained: false), .cpuAndGPU,
                       "never the Neural Engine for colour")
        XCTAssertEqual(MediaModelCatalog.colorizer.computeUnits(memoryConstrained: true), .cpuOnly)
    }

    func testTheCatalogueOffersOnlyRolesWithModels() {
        XCTAssertFalse(MediaModelCatalog.offeredRoles.contains(.restoreFaces), "face restoration is withheld")
        XCTAssertTrue(MediaModelCatalog.offeredRoles.contains(.upscale))
        XCTAssertEqual(MediaModelCatalog.models(for: .upscale).map(\.id), ["realesrgan-x4plus", "realesrgan-anime"])
        XCTAssertEqual(MediaModelCatalog.model(id: "lama-inpaint"), MediaModelCatalog.inpainter)
        XCTAssertNil(MediaModelCatalog.model(id: "dncnn-color"), "withheld models aren't offered")
        for role in MediaModelRole.allCases {
            XCTAssertFalse(role.label.isEmpty)
            XCTAssertFalse(role.symbol.isEmpty)
        }
        XCTAssertEqual(MediaModelCatalog.nafnet.approximateMegabytes, 108)
        XCTAssertEqual(MediaModelSource.repositoryFolder(repository: "r", commit: String(repeating: "a", count: 40), matching: "*", approximateBytes: 5).approximateBytes, 5)
    }

    func testErrorsSayWhatHappened() {
        XCTAssertEqual(MediaModelError.downloadFailed("x").errorDescription, "Couldn't download the model: x")
        XCTAssertEqual(MediaModelError.archiveUnreadable("x").errorDescription, "The downloaded model was unreadable: x")
        XCTAssertEqual(MediaModelError.compileFailed("x").errorDescription, "Couldn't prepare the model: x")
        XCTAssertEqual(MediaModelError.notInstalled("Colorize").errorDescription, "Colorize isn't downloaded yet.")
    }

    func testThrottledProgressPublishesFromAnyThread() {
        let published = PublishedValues()
        let throttle = ThrottledProgress { published.append($0) }
        DispatchQueue.concurrentPerform(iterations: 1000) { step in
            throttle.report(Double(step) / 2000)
        }
        throttle.report(1)
        XCTAssertTrue(published.values.contains(1), "the end always lands")
        XCTAssertLessThan(published.values.count, 1001, "not every tick")
    }

    private final class PublishedValues: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func append(_ value: Double) { lock.withLock { stored.append(value) } }
    }
}
