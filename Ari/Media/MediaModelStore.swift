//
//  MediaModelStore.swift
//  Ari
//
//  Core ML models Ari fetches when a feature first needs one.
//
//  Nothing ships in the app: the weights live on Hugging Face, come down on
//  first use, and sit in Application Support until the user removes them. That
//  keeps the binary small, keeps licensing where it belongs — with whoever
//  publishes the model — and means a model Ari can't reach is a feature that
//  says so rather than one that crashes.
//
//  The archives are zips, and neither platform can open one without help, so
//  there is a small reader here rather than a package dependency for the two
//  entry types Apple's own tooling produces.
//

import Foundation
import CoreML
import Compression
import CryptoKit
import Hub

// MARK: - Catalog

/// A model Ari knows how to fetch and what to use it for.
struct MediaModel: Identifiable, Sendable, Equatable {
    var id: String
    var displayName: String
    /// What it does, in the user's terms.
    var purpose: String
    var source: MediaModelSource
    /// Where the model came from, so its terms are findable.
    var sourcePage: URL
    var licence: String
    /// What the model is for, which decides where it appears in a menu.
    var role: MediaModelRole
    /// The SHA-256 of the zip as published, checked on arrival when known.
    var sha256: String? = nil
    /// Bumped to make every device fetch and compile the model again. A copy
    /// on disk whose install record carries a different revision — or none,
    /// which is every copy installed before records existed — is not
    /// installed. Zero means the model keeps no record and any copy is used.
    var revision: Int = 0

    var approximateMegabytes: Int { source.approximateBytes / 1_000_000 }

    /// Where to run this model, given how much memory the host can spare.
    ///
    /// The Photos extension is killed at well under a gigabyte, and the GPU is
    /// not always the frugal choice. Measured per prediction at each model's
    /// own input size (peak footprint, GPU vs CPU): LaMa 1.4 GB vs 540 MB,
    /// NAFNet 620 vs 315 MB, the colourizer 317 vs 192 MB — but
    /// Real-ESRGAN 381 MB vs 1.1 GB, the other way round. Unmeasured models
    /// take the CPU, which was the smaller peak everywhere but upscaling.
    ///
    /// The colourizer never gets the Neural Engine. It computes in float16,
    /// and DDColor's colour collapses to grey there: an iPhone given `.all`
    /// returned the picture black and white (7.1.0 build 733) where the Mac
    /// and the simulator's CPU gave colour. The GPU computes a float32 model in
    /// float32. See Colorizer.
    func computeUnits(memoryConstrained: Bool) -> MLComputeUnits {
        guard memoryConstrained else { return role == .colorize ? .cpuAndGPU : .all }
        return role == .upscale ? .all : .cpuOnly
    }
}

/// Where a model's files come from.
///
/// Two shapes, because the publishers disagree: most of these are a single zip
/// holding an `.mlpackage`, but some are the package's loose files sitting in a
/// repository. Pretending there is one shape means one of the two silently
/// downloads nothing.
enum MediaModelSource: Sendable, Equatable {
    /// A zip holding the package. `bytes` is checked exactly on arrival, so a
    /// figure rounded off a web page makes the model permanently uninstallable
    /// rather than merely imprecise — which is how four of these were wrong
    /// until a pipeline run tried to fetch one. Read it from the repository's
    /// blob listing, never from the displayed size.
    case zip(URL, bytes: Int)
    /// Loose files in a Hugging Face repository, pulled as a snapshot. No exact
    /// total is knowable up front, so this one is only an estimate for display.
    /// `commit` is the repository revision (a full commit hash, never a branch) that is fetched: the files are whatever that commit holds.
    case repositoryFolder(repository: String, commit: String, matching: String, approximateBytes: Int)

    var approximateBytes: Int {
        switch self {
        case .zip(_, let bytes): return bytes
        case .repositoryFolder(_, _, _, let bytes): return bytes
        }
    }
}

/// What a model is for. The shape and precision come from the model itself;
/// this is only about where it belongs in the interface.
enum MediaModelRole: String, Sendable, CaseIterable {
    case upscale
    case denoise
    case deblur
    case restoreFaces
    case colorize
    case repairDamage

    var label: String {
        switch self {
        case .upscale: return String(localized: "Upscale")
        case .denoise: return String(localized: "Reduce noise")
        case .deblur: return String(localized: "Sharpen motion blur")
        case .restoreFaces: return String(localized: "Restore faces")
        case .colorize: return String(localized: "Add color")
        case .repairDamage: return String(localized: "Repair damage")
        }
    }

    var symbol: String {
        switch self {
        case .upscale: return "arrow.up.left.and.arrow.down.right"
        case .denoise: return "wand.and.sparkles"
        case .deblur: return "camera.filters"
        case .restoreFaces: return "person.crop.square"
        case .colorize: return "paintpalette"
        case .repairDamage: return "bandage"
        }
    }
}

enum MediaModelCatalog {

    /// Upscaling. Apple's own super-resolution exists but its model asset isn't
    /// served on every build — see MediaEnhancement — so this is the path that
    /// actually runs today.
    static let realESRGANx4 = MediaModel(
        id: "realesrgan-x4plus",
        displayName: "Real-ESRGAN ×4",
        purpose: "Upscales photographs and rendered frames four times.",
        source: .zip(URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models/resolve/main/RealESRGAN-x4plus.mlmodel.zip")!, bytes: 31_030_120),
        sourcePage: URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models")!,
        licence: "BSD-3-Clause (Real-ESRGAN)",
        role: .upscale,
        sha256: "4274692712ceaaa6f82b88db759a1d15899c0d5b6bab898beae0aa45b8f9f4fd"
    )

    /// The same network trained on illustration, which keeps flat colour flat
    /// instead of inventing photographic texture in it.
    static let realESRGANAnime = MediaModel(
        id: "realesrgan-anime",
        displayName: "Real-ESRGAN ×4 (illustration)",
        purpose: "Upscales drawings and flat-shaded art four times.",
        source: .zip(URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models/resolve/main/RealESRGAN-anime.mlmodel.zip")!, bytes: 8_306_306),
        sourcePage: URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models")!,
        licence: "BSD-3-Clause (Real-ESRGAN)",
        role: .upscale,
        sha256: "53cf3c2033db9f1b9d815f9da957ea403d4d007d85cf8e207c01b55a3aa1e7fa"
    )

    /// Denoising that doesn't change the size. Small enough that the download
    /// is over before a progress bar is worth showing.
    static let dnCNNColor = MediaModel(
        id: "dncnn-color",
        displayName: "DnCNN",
        purpose: "Removes sensor noise and compression speckle.",
        source: .zip(URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models/resolve/main/DnCNN-color.mlmodel.zip")!, bytes: 1_224_755),
        sourcePage: URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models")!,
        licence: "GPL-3.0 (DnCNN)",
        role: .denoise,
        sha256: "4ff62befe4680423b121b62f20a0e5168a8c6bd511d69e9394101c60c56d56ef"
    )

    /// The restorer for real photographic noise.
    ///
    /// Converted for Ari from megvii-research's own SIDD weights, at float32
    /// and with a 512-pixel image in and out — the recipe is in the hosting
    /// repository. The id is new because the earlier half-precision
    /// conversion (`nafnet-sidd`) may still be compiled on disk, and it
    /// returns noise.
    static let nafnet = MediaModel(
        id: "nafnet-sidd-fp32",
        displayName: "NAFNet",
        purpose: "Cleans up heavy noise in photographs.",
        source: .zip(URL(string: "https://github.com/blaineam/ari-media-models/releases/download/nafnet-v1/NAFNet-Denoise.mlpackage.zip")!, bytes: 108_406_255),
        sourcePage: URL(string: "https://github.com/blaineam/ari-media-models")!,
        licence: "MIT (NAFNet)",
        role: .denoise,
        sha256: "999cf6517c3415c0eb06e3ace701d1005fce3ba6269277e2d74ccbe34b01559b"
    )

    /// The same network as the denoiser, trained on camera shake rather than
    /// sensor noise. Deblurring and denoising are the same shape of problem and
    /// a different shape of damage, which is why they are two models and not
    /// one setting.
    static let nafnetDeblur = MediaModel(
        id: "nafnet-gopro-fp32",
        displayName: "NAFNet (motion blur)",
        purpose: "Sharpens a photograph blurred by movement.",
        source: .zip(URL(string: "https://github.com/blaineam/ari-media-models/releases/download/nafnet-v1/NAFNet-Deblur.mlpackage.zip")!, bytes: 63_621_338),
        sourcePage: URL(string: "https://github.com/blaineam/ari-media-models")!,
        licence: "MIT (NAFNet)",
        role: .deblur,
        sha256: "d9103b4ce3608b1a8472a59ed897b5b08a72d3af64b7d2d33fd5cf619fc45db5"
    )

    /// Faces are where an upscaler's guesses are most obvious, so they get
    /// their own pass.
    static let faceRestore = MediaModel(
        id: "facerestore-lite",
        displayName: "Face restoration",
        purpose: "Rebuilds faces that came out soft or distorted.",
        source: .zip(URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models/resolve/main/FaceRestore-lite.mlmodel.zip")!, bytes: 3_565_183),
        sourcePage: URL(string: "https://huggingface.co/jasoncharnes/upscale-coreml-models")!,
        licence: "Apache-2.0 (GFPGAN lineage)",
        role: .restoreFaces,
        sha256: "b1bf3817d8cef0b282005819fa88ab3fd1d08c59f33b8431f8264a12b577c917"
    )

    /// Colour for a black-and-white picture: DDColor (2023), which sees the
    /// grey picture and predicts the two colour channels. Measured 2026-09-17
    /// on grey copies of real colour photos, it restores foliage, skin and sea
    /// where SIGGRAPH17 painted forests red and left everything else sepia.
    static let colorizer = MediaModel(
        id: "ddcolor-tiny",
        displayName: "Colorize",
        purpose: "Adds natural color to a black-and-white photograph or film.",
        source: .zip(URL(string: "https://huggingface.co/mlboydaisuke/coreml-zoo/resolve/main/ddcolor/DDColor_Tiny.mlpackage.zip")!, bytes: 212_344_570),
        sourcePage: URL(string: "https://huggingface.co/mlboydaisuke/coreml-zoo")!,
        licence: "Apache-2.0 (DDColor)",
        role: .colorize,
        sha256: "bfecea37d66005f602efe13978360b8e4707923234c3d1d00beeb4e36cb1b02c",
        // 1: the copies compiled since 7.0.1 are fetched and compiled again,
        // checked against the published hash. An iPhone's copy gave no
        // colour where a fresh one in the simulator gave plenty (7.1.0).
        revision: 1
    )

    /// The earlier colorizer, withheld: reads lightness and predicts the two
    /// colour channels, but timidly and often wrongly.
    static let siggraphColorizer = MediaModel(
        id: "siggraph17-colorizer",
        displayName: "Colorize",
        purpose: "Guesses color for a black-and-white photograph or film.",
        source: .zip(URL(string: "https://huggingface.co/c2p-cmd/bw_colorizer_coreml/resolve/main/SIGGraph17Colorizer.mlpackage.zip")!, bytes: 62_902_523),
        sourcePage: URL(string: "https://huggingface.co/c2p-cmd/bw_colorizer_coreml")!,
        licence: "MIT (Zhang et al. colorization)",
        role: .colorize,
        sha256: "691e7feb36a58ae9f8e5392a75eddaef56964ea237be86e1d53e8a2fdab96b9c"
    )

    /// Fills in scratches, tears, creases and spots on a scanned photograph.
    ///
    /// Published as the package's loose files rather than as a zip, which is
    /// why the store has to know two download shapes.
    static let inpainter = MediaModel(
        id: "lama-inpaint",
        displayName: "Damage repair",
        purpose: "Fills in scratches, tears and spots on a scanned photograph.",
        source: .repositoryFolder(
            repository: "mlboydaisuke/LaMa-CoreML",
            commit: "5ed76e3799ab4cad31381750d29880c267477e18",
            matching: "LaMa.mlpackage/*",
            approximateBytes: 216_000_000
        ),
        sourcePage: URL(string: "https://huggingface.co/mlboydaisuke/LaMa-CoreML")!,
        licence: "Apache-2.0 (LaMa)",
        role: .repairDamage
    )

    /// What the app offers.
    ///
    /// DnCNN and face restoration are withheld. Measured on 2026-09-16:
    /// DnCNN hands back the grain it is given. FaceRestore-lite, given a real
    /// degraded face, returns values near zero (a grey ghost), and GFPGAN
    /// returns a flat colour. MPRNet restores well, but its weights are
    /// licensed for non-commercial use only. The float32 NAFNet conversions
    /// take a noisy portrait from 20.6 to 29.5 dB and an 8-pixel motion blur
    /// from 26.6 to 28.9 dB, identically on CPU, GPU and Neural Engine.
    static let all: [MediaModel] = [
        realESRGANx4, realESRGANAnime, nafnet, nafnetDeblur,
        colorizer, inpainter
    ]

    static func models(for role: MediaModelRole) -> [MediaModel] {
        all.filter { $0.role == role }
    }

    /// The roles a menu can offer: those with at least one model behind them.
    /// A withheld model (face restoration, 2026-09-16) must not leave an empty
    /// submenu in the image context menu.
    static var offeredRoles: [MediaModelRole] {
        MediaModelRole.allCases.filter { !models(for: $0).isEmpty }
    }

    static func model(id: String) -> MediaModel? { all.first { $0.id == id } }
}

// MARK: - Store

enum MediaModelError: LocalizedError {
    case downloadFailed(String)
    case archiveUnreadable(String)
    case compileFailed(String)
    case notInstalled(String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let detail): return "Couldn't download the model: \(detail)"
        case .archiveUnreadable(let detail): return "The downloaded model was unreadable: \(detail)"
        case .compileFailed(let detail): return "Couldn't prepare the model: \(detail)"
        case .notInstalled(let name): return "\(name) isn't downloaded yet."
        }
    }
}

/// Downloads, unpacks, compiles and keeps track of the Core ML models.
@MainActor
final class MediaModelStore: ObservableObject {

    static let shared = MediaModelStore()

    /// Fraction downloaded per model while one is in flight.
    @Published private(set) var downloadProgress: [String: Double] = [:]
    /// Bumped whenever a model is installed or removed, so views refresh.
    @Published private(set) var installedRevision = 0

    private init() {}

    /// The container the app and the Photos editing extension share.
    private static let sharedGroup = "group.com.blainemiller.photostudio"
    private var didMigrate = false

    /// Where the restoration models live.
    ///
    /// The shared group rather than the app's own Application Support, because
    /// the Photos editing extension is a different process with a different
    /// container: left where they were, it would re-download every model the
    /// app already has — several hundred megabytes, on a first edit, looking
    /// for all the world like a hang. One copy, both hosts.
    ///
    /// Application Support stays the fallback for the case where the group is
    /// unavailable, and anything already downloaded there is moved across once
    /// rather than fetched again.
    /// Resolved once. The getter used to look the group container up and
    /// create the folder on every call, and `isInstalled` — which the
    /// showcase sheet asks about every model on every redraw — goes through
    /// it, so a download's progress ticks became thousands of container
    /// lookups on the main thread.
    private var cachedDirectory: URL?

    /// Test seam: a stand-in models folder. Always nil in the app.
    var directoryOverride: URL? {
        didSet {
            cachedDirectory = nil
            currentRecords = [:]
        }
    }

    /// Test seam: the session model archives are fetched with.
    var session: URLSession = .shared

    private var directory: URL {
        if let directoryOverride {
            try? FileManager.default.createDirectory(at: directoryOverride, withIntermediateDirectories: true)
            return directoryOverride
        }
        if let cachedDirectory { return cachedDirectory }
        let resolved = resolveDirectory()
        cachedDirectory = resolved
        return resolved
    }

    private func resolveDirectory() -> URL {
        let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ari/MediaModels", isDirectory: true)

        guard let shared = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.sharedGroup)?
            .appendingPathComponent("MediaModels", isDirectory: true)
        else {
            try? FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            return legacy
        }

        try? FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        if !didMigrate {
            didMigrate = true
            migrate(from: legacy, to: shared)
        }
        return shared
    }

    /// Moves an earlier install across, once.
    ///
    /// Moved rather than copied: these are hundreds of megabytes and there is
    /// no reason to hold two of each. A model that somehow exists in both
    /// places is left alone and the old copy removed — whichever is already at
    /// the destination is the one in use.
    func migrate(from legacy: URL, to shared: URL) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: legacy, includingPropertiesForKeys: nil
        ), !entries.isEmpty else { return }

        for entry in entries {
            let destination = shared.appendingPathComponent(entry.lastPathComponent)
            if manager.fileExists(atPath: destination.path) {
                try? manager.removeItem(at: entry)
            } else {
                try? manager.moveItem(at: entry, to: destination)
            }
        }
        try? manager.removeItem(at: legacy)
    }

    /// Where the compiled model lands. Core ML wants a compiled `.mlmodelc`;
    /// the archive holds an `.mlpackage`, which is the uncompiled form.
    func compiledURL(for model: MediaModel) -> URL {
        directory.appendingPathComponent("\(model.id).mlmodelc", isDirectory: true)
    }

    func isInstalled(_ model: MediaModel) -> Bool {
        guard FileManager.default.fileExists(atPath: compiledURL(for: model).path) else { return false }
        return isCurrent(model)
    }

    // MARK: Install records
    //
    // A model's files say nothing about where they came from or when they
    // were compiled, so a copy left from an older release looks exactly like
    // a fresh one. A model with a `revision` gets a small record beside its
    // compiled folder; a copy without a matching record is fetched again.

    struct InstallRecord: Codable, Equatable, Sendable {
        var revision: Int
        /// SHA-256 of the archive this copy was compiled from.
        var archiveSHA256: String?
        /// The OS the copy was compiled under.
        var compiledOn: String
        var installedAt: Date
    }

    nonisolated static func recordURL(forCompiled compiled: URL) -> URL {
        compiled.deletingPathExtension().appendingPathExtension("install.json")
    }

    func recordURL(for model: MediaModel) -> URL {
        Self.recordURL(forCompiled: compiledURL(for: model))
    }

    /// The record beside a compiled model, if it has one.
    nonisolated static func installRecord(forCompiled compiled: URL) -> InstallRecord? {
        guard let data = try? Data(contentsOf: recordURL(forCompiled: compiled)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(InstallRecord.self, from: data)
    }

    /// Models whose record was found current this launch; `isInstalled` runs
    /// on every redraw of the showcase. Only a current answer is kept: the
    /// Photos extension can install the model while the app is running.
    private var currentRecords: [String: Bool] = [:]

    func isCurrent(_ model: MediaModel) -> Bool {
        guard model.revision > 0 else { return true }
        if currentRecords[model.id] == true { return true }
        let current = Self.installRecord(forCompiled: compiledURL(for: model))?.revision == model.revision
        if current { currentRecords[model.id] = true }
        return current
    }

    private func writeRecord(for model: MediaModel, archiveSHA256: String?) {
        guard model.revision > 0 else { return }
        let record = InstallRecord(
            revision: model.revision, archiveSHA256: archiveSHA256,
            compiledOn: ProcessInfo.processInfo.operatingSystemVersionString,
            installedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(record) {
            try? data.write(to: recordURL(for: model), options: .atomic)
        }
        currentRecords[model.id] = true
    }

    nonisolated static func isFullCommitHash(_ s: String) -> Bool {
        s.count == 40 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func installedModels() -> [MediaModel] {
        MediaModelCatalog.all.filter(isInstalled)
    }

    /// Bytes currently held on disk, so the user can see what removing one buys.
    func diskUsage(of model: MediaModel) -> Int {
        let url = compiledURL(for: model)
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total = 0
        for case let item as URL in enumerator {
            total += (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    func remove(_ model: MediaModel) {
        CoreMLImageProcessor.forgetCached()
        try? FileManager.default.removeItem(at: compiledURL(for: model))
        try? FileManager.default.removeItem(at: recordURL(for: model))
        currentRecords[model.id] = nil
        installedRevision += 1
    }

    /// Fetches the model if it isn't here, and returns the compiled URL.
    @discardableResult
    func install(_ model: MediaModel) async throws -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = compiledURL(for: model)
        if FileManager.default.fileExists(atPath: destination.path) {
            if isCurrent(model) { return destination }
            // Left by an older release: fetched and compiled again.
            DispatchDiagnosticLog.log("Media model \(model.id): the copy on disk has install record \(Self.installRecord(forCompiled: destination).map { "revision \($0.revision)" } ?? "none"), want revision \(model.revision) — fetching it again")
            CoreMLImageProcessor.forgetCached()
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: recordURL(for: model))
            currentRecords[model.id] = nil
        }

        downloadProgress[model.id] = 0
        defer { downloadProgress[model.id] = nil }

        if case .repositoryFolder(let repository, let commit, let matching, _) = model.source {
            try await installFromRepository(model, repository: repository, commit: commit, matching: matching)
            writeRecord(for: model, archiveSHA256: nil)
            installedRevision += 1
            return destination
        }

        let archive: Data
        do {
            archive = try await download(model)
        } catch {
            throw MediaModelError.downloadFailed(error.localizedDescription)
        }

        // A truncated download unpacks into a model that loads and produces
        // nonsense, so the size is checked before anything is written.
        if case .zip(_, let expected) = model.source, archive.count != expected {
            throw MediaModelError.downloadFailed(
                "expected \(expected) bytes, got \(archive.count)"
            )
        }

        // A copy that is the right size but not the published bytes is
        // refused too (round 20: every catalogue zip now carries a pinned
        // SHA-256, and a test keeps it that way).
        var archiveSHA256: String?
        if model.sha256 != nil || model.revision > 0 {
            let digest = await Task.detached(priority: .userInitiated) { Self.sha256Hex(archive) }.value
            archiveSHA256 = digest
            if let expected = model.sha256, digest != expected {
                throw MediaModelError.downloadFailed("the archive's hash is \(digest.prefix(12)), expected \(expected.prefix(12))")
            }
        }

        let staging = directory.appendingPathComponent("staging-\(model.id)", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        do {
            // Off the main actor: inflating a model archive is tens of
            // megabytes of decompression, and on the main actor it froze the
            // app between "downloaded" and "running".
            try await Task.detached(priority: .userInitiated) {
                try ZipArchive.extract(archive, to: staging)
            }.value
        } catch {
            throw MediaModelError.archiveUnreadable(error.localizedDescription)
        }

        guard let package = Self.findModelPackage(in: staging) else {
            throw MediaModelError.archiveUnreadable("no .mlpackage or .mlmodel inside")
        }

        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: package)
        } catch {
            throw MediaModelError.compileFailed(error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: compiled, to: destination)
        writeRecord(for: model, archiveSHA256: archiveSHA256)
        installedRevision += 1
        return destination
    }

    /// Pulls a package that is published as loose files.
    ///
    /// The snapshot lands under Hub's own `models/<owner>/<repo>` tree, so the
    /// package is moved up to where the compiler expects it and the wrapper is
    /// pruned — the same residue that made a diffusion model look installed
    /// twice until it was cleaned up.
    private func installFromRepository(
        _ model: MediaModel, repository: String, commit: String, matching: String
    ) async throws {
        // A branch name is a moving target: only a full commit hash is fetched.
        guard Self.isFullCommitHash(commit) else { throw MediaModelError.downloadFailed("\(repository) is not pinned to a commit") }
        let staging = directory.appendingPathComponent("staging-\(model.id)", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let hub = HubApi(downloadBase: staging)
        let modelID = model.id
        let reporter = ThrottledProgress { [weak self] fraction in
            Task { @MainActor in self?.downloadProgress[modelID] = fraction }
        }
        let downloaded: URL
        do {
            downloaded = try await hub.snapshot(
                from: Hub.Repo(id: repository), revision: commit, matching: [matching]
            ) { fraction in
                reporter.report(fraction.fractionCompleted)
            }
        } catch {
            throw MediaModelError.downloadFailed(error.localizedDescription)
        }

        guard let package = Self.findModelPackage(in: downloaded) else {
            throw MediaModelError.archiveUnreadable("no .mlpackage in \(repository)")
        }
        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: package)
        } catch {
            throw MediaModelError.compileFailed(error.localizedDescription)
        }
        let destination = compiledURL(for: model)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: compiled, to: destination)
    }

    private func download(_ model: MediaModel) async throws -> Data {
        guard case .zip(let url, let expectedBytes) = model.source else {
            throw MediaModelError.downloadFailed("not a zip source")
        }

        // `URLSession.bytes` yields ONE BYTE at a time. The previous version
        // appended each of them to a Data in an `await` loop, which for a
        // 53 MB model is fifty-three million suspensions — it is not a slow
        // download, it is an unusable one, and it looks exactly like a hang
        // because the bar only moves once per percent. A download task fetches
        // the whole file at network speed and reports progress from the
        // system's own accounting.
        let progress = Progress(totalUnitCount: Int64(max(expectedBytes, 1)))
        let modelID = model.id
        let reporter = ThrottledProgress { [weak self] fraction in
            Task { @MainActor in self?.downloadProgress[modelID] = fraction }
        }
        // One report per written chunk is thousands for a 200 MB model, and
        // each one redrew every view watching the store. Coalesced to about a
        // hundred.
        let observer = progress.observe(\.fractionCompleted) { progress, _ in
            reporter.report(progress.fractionCompleted)
        }
        defer { observer.invalidate() }

        var request = URLRequest(url: url)
        // A stalled connection has to fail rather than wait forever: the whole
        // pipeline is blocked behind this, and "preparing the model" with no
        // end is the worst thing it can say.
        request.timeoutInterval = 120

        let delegate = DownloadProgressDelegate(progress: progress)
        let (file, response) = try await session.download(for: request, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw MediaModelError.downloadFailed(
                "\(model.displayName): the server answered \(http.statusCode)"
            )
        }
        defer { try? FileManager.default.removeItem(at: file) }

        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        downloadProgress[model.id] = 1
        return data
    }

    /// Feeds a download task's byte count into a Progress the UI can watch.
    private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: Progress
        init(progress: Progress) { self.progress = progress }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            // The server's own figure when it gives one; the catalogue's
            // estimate otherwise, so the bar still moves for a chunked response.
            if totalBytesExpectedToWrite > 0 {
                progress.totalUnitCount = totalBytesExpectedToWrite
            }
            progress.completedUnitCount = totalBytesWritten
        }
    }

    private static func findModelPackage(in directory: URL) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return nil }
        if let package = entries.first(where: { $0.pathExtension == "mlpackage" || $0.pathExtension == "mlmodel" }) {
            return package
        }
        // Some archives wrap everything in a folder.
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            if let nested = findModelPackage(in: entry) { return nested }
        }
        return nil
    }
}

// MARK: - Progress

/// Decides which progress values are worth publishing: a whole percent of
/// movement, a quarter of a second since the last one, or the end.
struct DownloadProgressThrottle {
    private var lastValue = -1.0
    private var lastTime = Date.distantPast

    mutating func shouldPublish(_ value: Double, now: Date = Date()) -> Bool {
        let publish = value >= 1
            || lastValue < 0
            || value - lastValue >= 0.01
            || (value != lastValue && now.timeIntervalSince(lastTime) >= 0.25)
        if publish {
            lastValue = value
            lastTime = now
        }
        return publish
    }
}

/// A throttle that progress callbacks on any thread can share.
final class ThrottledProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var throttle = DownloadProgressThrottle()
    private let publish: @Sendable (Double) -> Void

    init(_ publish: @escaping @Sendable (Double) -> Void) { self.publish = publish }

    func report(_ value: Double) {
        let should = lock.withLock { throttle.shouldPublish(value) }
        if should { publish(value) }
    }
}

// MARK: - Zip

/// Just enough of the zip format to unpack an `.mlpackage`.
///
/// Neither platform will open a zip for you, and pulling in a package for two
/// entry types — stored and deflated, which is all Apple's tooling emits —
/// is more dependency than it is worth. Deflate comes from `Compression`.
enum ZipArchive {

    enum Failure: LocalizedError {
        case notAZip
        case unsupportedCompression(UInt16)
        case inflateFailed(String)

        var errorDescription: String? {
            switch self {
            case .notAZip: return "not a zip archive"
            case .unsupportedCompression(let method): return "unsupported compression method \(method)"
            case .inflateFailed(let name): return "couldn't inflate \(name)"
            }
        }
    }

    /// Whether an entry may be written at all.
    ///
    /// Checked on the name rather than on the resulting path. Comparing paths
    /// looked right and rejected every entry in the archive, because appending
    /// a component resolved `/tmp` to `/private/tmp` while the bare directory
    /// URL did not — a guard whose answer depends on which side of a symlink
    /// each path was built from is not a guard.
    static func isSafeEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.hasPrefix("~") else { return false }
        let components = name.split(separator: "/", omittingEmptySubsequences: true)
        return !components.contains("..")
    }

    /// Largest single entry accepted, and the best ratio deflate can reach
    /// (about 1032:1). A header claiming more is a zip bomb: the declared size
    /// is allocated up front, so an unchecked one is a one-line memory DoS.
    static let maxEntryBytes = 4 * 1024 * 1024 * 1024
    static func isPlausibleExpansion(compressed: Int, uncompressed: Int, method: UInt16) -> Bool {
        guard uncompressed >= 0, uncompressed <= maxEntryBytes else { return false }
        if method == 8 { return uncompressed <= compressed * 1100 + 1024 }
        return true
    }

    /// Round 12: one entry is capped, but a padded archive of the same byte count could still write about 1100 times its size across many entries.
    /// Total expansion over every entry, and the entry count, are capped as well.
    static let maxTotalExpandedBytes = 8 * 1024 * 1024 * 1024
    static let maxEntries = 20_000

    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4b50
    private static let centralFileHeaderSignature: UInt32 = 0x0201_4b50

    static func extract(_ data: Data, to directory: URL) throws {
        guard let end = locateEndOfCentralDirectory(data) else { throw Failure.notAZip }
        let entryCount = Int(data.u16(end + 10))
        var offset = Int(data.u32(end + 16))
        guard entryCount <= maxEntries else { throw Failure.notAZip }
        var totalExpanded = 0

        for _ in 0..<entryCount {
            guard offset + 46 <= data.count, data.u32(offset) == centralFileHeaderSignature else {
                throw Failure.notAZip
            }
            let method = data.u16(offset + 10)
            let compressedSize = Int(data.u32(offset + 20))
            let uncompressedSize = Int(data.u32(offset + 24))
            let nameLength = Int(data.u16(offset + 28))
            let extraLength = Int(data.u16(offset + 30))
            let commentLength = Int(data.u16(offset + 32))
            let localOffset = Int(data.u32(offset + 42))
            // A hostile archive can name a length past the end of the data; slicing
            // it would trap, so an out-of-range header is a malformed zip instead.
            guard offset + 46 + nameLength <= data.count else { throw Failure.notAZip }
            let name = String(
                decoding: data[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self
            )
            offset += 46 + nameLength + extraLength + commentLength

            // The central directory's sizes are authoritative; the local header
            // may defer them to a trailing descriptor.
            guard localOffset + 30 <= data.count else { throw Failure.notAZip }
            let localNameLength = Int(data.u16(localOffset + 26))
            let localExtraLength = Int(data.u16(localOffset + 28))
            let start = localOffset + 30 + localNameLength + localExtraLength
            guard start + compressedSize <= data.count else { throw Failure.notAZip }
            guard isPlausibleExpansion(compressed: compressedSize, uncompressed: uncompressedSize, method: method) else {
                throw Failure.inflateFailed(name)
            }
            totalExpanded += uncompressedSize
            guard totalExpanded <= maxTotalExpandedBytes else { throw Failure.inflateFailed(name) }

            guard isSafeEntryName(name) else { continue }
            let destination = directory.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )

            let payload = data[start..<(start + compressedSize)]
            switch method {
            case 0:
                try Data(payload).write(to: destination)
            case 8:
                guard let inflated = inflate(Data(payload), expecting: uncompressedSize) else {
                    throw Failure.inflateFailed(name)
                }
                try inflated.write(to: destination)
            default:
                throw Failure.unsupportedCompression(method)
            }
        }
    }

    /// The end record sits at the tail, after a comment of unknown length.
    private static func locateEndOfCentralDirectory(_ data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        let lowest = max(0, data.count - 22 - 0xFFFF)
        var index = data.count - 22
        while index >= lowest {
            if data.u32(index) == endOfCentralDirectorySignature { return index }
            index -= 1
        }
        return nil
    }

    private static func inflate(_ data: Data, expecting size: Int) -> Data? {
        guard size > 0 else { return Data() }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { destination -> Int in
            data.withUnsafeBytes { source -> Int in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, size,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        return written == size ? output : nil
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian }
    }
    func u32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    }
}
