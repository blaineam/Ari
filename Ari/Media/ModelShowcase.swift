//
//  ModelShowcase.swift
//  Ari
//
//  What each photo and film model actually does, shown on real pictures.
//
//  Every sample is public domain (NASA, the National Park Service, the Library
//  of Congress collections) and ships in the app, so the showcase works the
//  same for everyone and says nothing about anyone's own photographs.
//
//  Where a sample has no fault of the kind a model fixes — a crisp NASA
//  portrait has nothing for face restoration to do — the fault is added here,
//  deterministically, and the untouched original is shown beside the result.
//  That is the honest version of a before/after: the reader can see how close
//  the model got to the truth, not just that the picture changed. The two
//  archival scans are used exactly as they are.
//

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import os

private let showcaseLog = Logger(subsystem: "com.blaineam.Ari", category: "Showcase")

// MARK: - The demos

struct ShowcaseDemo: Identifiable, Hashable, Sendable {

    enum Fault: Hashable, Sendable {
        /// The sample as it is.
        case asIs
        /// Grain the size of a phone sensor's at night.
        case noise(amount: Double)
        /// A camera that moved during the exposure.
        case motionBlur(radius: Double)
        /// A small file: the longest side becomes this many pixels.
        case shrink(longestSide: Int)
        /// A face from an old phone: a quarter of the resolution, blown back
        /// up, with a little noise.
        case softFace
    }

    enum Work: Hashable, Sendable {
        /// One catalogued image model over the whole picture.
        case model(id: String)
        /// Repaint a marked region, in unit coordinates of the picture.
        case remove(region: CGRect)
        /// The film pipeline over a clip.
        case film(operations: [VideoOperation], modelIDs: [String])
    }

    let id: String
    let title: String
    let detail: String
    /// Bundled resource name, without extension.
    let sample: String
    let sampleExtension: String
    let credit: String
    let fault: Fault
    let work: Work
    /// The longest side the model is given, so every demo runs in seconds.
    var workingSide: Int = 1024

    var isFilm: Bool {
        if case .film = work { return true }
        return false
    }

    /// The models this demo needs, for download sizes and availability.
    var models: [MediaModel] {
        switch work {
        case .model(let id): return MediaModelCatalog.model(id: id).map { [$0] } ?? []
        case .remove: return [MediaModelCatalog.inpainter]
        case .film(_, let ids): return ids.compactMap(MediaModelCatalog.model(id:))
        }
    }

    /// A stable digest of the flaw, the work and the models' ids (FNV-1a;
    /// `hashValue` changes between launches).
    var fingerprint: String {
        let text = "\(fault)|\(work)|\(models.map(\.id).joined(separator: ","))"
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return String(hash, radix: 16)
    }

    var sampleURL: URL? {
        Bundle.main.url(forResource: sample, withExtension: sampleExtension)
    }

    static let all: [ShowcaseDemo] = [
        ShowcaseDemo(
            id: "remove-object",
            title: "Remove something",
            detail: "The photographer on the right is marked and painted out; the canyon behind is invented from what surrounds it.",
            sample: "showcase-grand_canyon", sampleExtension: "jpg",
            credit: "Mather Point, Grand Canyon — National Park Service. Public domain.",
            fault: .asIs,
            work: .remove(region: CGRect(x: 0.77, y: 0.16, width: 0.20, height: 0.62))
        ),
        ShowcaseDemo(
            id: "repair-damage",
            title: "Repair a damaged print",
            detail: "Scratches, dust and cracks in a 1936 scan are found and filled. Nothing was added to this picture — the damage is real.",
            sample: "showcase-migrant_mother", sampleExtension: "jpg",
            credit: "Migrant Mother — Dorothea Lange, 1936, Library of Congress. Public domain.",
            fault: .asIs,
            work: .model(id: "lama-inpaint")
        ),
        ShowcaseDemo(
            id: "colorize",
            title: "Add color",
            detail: "A glass-plate portrait from 1865, given plausible color. The model guesses — nobody knows the real colors.",
            sample: "showcase-lincoln", sampleExtension: "jpg",
            credit: "Abraham Lincoln — Alexander Gardner, 1865. Public domain.",
            fault: .asIs,
            work: .model(id: "siggraph17-colorizer")
        ),
        ShowcaseDemo(
            id: "upscale",
            title: "Make it bigger",
            detail: "Earthrise shrunk to 320 pixels, then enlarged four times.",
            sample: "showcase-earthrise", sampleExtension: "jpg",
            credit: "Earthrise — NASA, Apollo 8, 1968. Public domain.",
            fault: .shrink(longestSide: 320),
            work: .model(id: "realesrgan-x4plus")
        ),
        ShowcaseDemo(
            id: "denoise",
            title: "Remove noise",
            detail: "Heavy noise added to a clean photograph, then removed.",
            sample: "showcase-grand_canyon", sampleExtension: "jpg",
            credit: "Mather Point, Grand Canyon — National Park Service. Public domain.",
            fault: .noise(amount: 0.06),
            work: .model(id: MediaModelCatalog.nafnet.id)
        ),
        ShowcaseDemo(
            id: "deblur",
            title: "Undo camera shake",
            detail: "Slight camera shake added to a clean photograph, then sharpened. Heavy blur is beyond it.",
            sample: "showcase-grand_canyon", sampleExtension: "jpg",
            credit: "Mather Point, Grand Canyon — National Park Service. Public domain.",
            fault: .motionBlur(radius: 3),
            work: .model(id: MediaModelCatalog.nafnetDeblur.id)
        ),
        ShowcaseDemo(
            id: "film-cleanup",
            title: "Clean up old film",
            detail: "Ten seconds of the 1969 Moon landing broadcast, as NASA archived it, with the grain and noise taken out frame by frame.",
            sample: "showcase-apollo11", sampleExtension: "mp4",
            credit: "Apollo 11 television — NASA, 1969. Public domain.",
            fault: .asIs,
            work: .film(operations: [.degrain, .model(MediaModelCatalog.nafnet.id)],
                        modelIDs: [MediaModelCatalog.nafnet.id])
        ),
    ]
}

// MARK: - Pictures in, pictures out

enum ShowcaseMedia {

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The sample at the demo's working size, without any fault.
    static func original(for demo: ShowcaseDemo) -> CGImage? {
        guard let url = demo.sampleURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: demo.workingSide
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// What the model is given: the original with the demo's fault applied.
    static func input(for demo: ShowcaseDemo) -> CGImage? {
        guard let original = original(for: demo) else { return nil }
        return applying(demo.fault, to: original)
    }

    static func applying(_ fault: ShowcaseDemo.Fault, to image: CGImage) -> CGImage? {
        let base = CIImage(cgImage: image)
        let extent = base.extent
        let result: CIImage
        switch fault {
        case .asIs:
            return image
        case .noise(let amount):
            result = noisy(base, amount: amount)
        case .motionBlur(let radius):
            result = base.clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: radius,
                                                             kCIInputAngleKey: 0.35])
                .cropped(to: extent)
        case .shrink(let side):
            let scale = Double(side) / Double(max(image.width, image.height))
            result = base.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0
            ])
        case .softFace:
            let down = base.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: 0.25, kCIInputAspectRatioKey: 1.0
            ])
            // Back to exactly the original's size. A single scale factor
            // loses a row to rounding, and a before/after that is a pixel
            // shorter than the original no longer lines up with it.
            let scaleY = extent.height / down.extent.height
            let scaleX = extent.width / down.extent.width
            let up = down.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scaleY, kCIInputAspectRatioKey: scaleX / scaleY
            ])
            let aligned = up.transformed(by: CGAffineTransform(
                translationX: extent.minX - up.extent.minX, y: extent.minY - up.extent.minY))
            result = noisy(aligned.clampedToExtent().cropped(to: extent), amount: 0.05)
            return context.createCGImage(result, from: extent)
        }
        return context.createCGImage(result, from: result.extent.integral)
    }

    /// Sensor-like noise, added to the picture's own 8-bit values.
    ///
    /// Core Image added its grain in linear light, which multiplied it several
    /// times over in the shadows. That produced a picture no camera takes,
    /// and no denoiser restores. This is Gaussian noise of the given strength
    /// (0…1 of full scale) in sRGB, with a fixed seed so every device shows
    /// the same noisy input.
    private static func noisy(_ image: CIImage, amount: Double) -> CIImage {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        context.render(image, toBitmap: &pixels, rowBytes: width * 4,
                       bounds: extent, format: .RGBA8, colorSpace: space)
        var generator = SeededGenerator(seed: 0x5EED)
        let sigma = amount * 255
        // Independent in each channel, as a camera's is before its own noise
        // reduction. Noise shared across channels (grey grain) is something
        // the denoiser, trained on phone sensor noise, only half removes.
        for index in 0..<(width * height) {
            for channel in 0..<3 {
                let offset = index * 4 + channel
                let value = Double(pixels[offset]) + generator.gaussian() * sigma
                pixels[offset] = UInt8(max(0, min(255, value.rounded())))
            }
        }
        let data = Data(pixels)
        return CIImage(bitmapData: data, bytesPerRow: width * 4,
                       size: CGSize(width: width, height: height),
                       format: .RGBA8, colorSpace: space)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// A small deterministic generator (SplitMix64), so the noise is the same
    /// on every run and every device.
    private struct SeededGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
        mutating func gaussian() -> Double {
            let u1 = max(next(), .leastNonzeroMagnitude), u2 = next()
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }
    }

    /// A coverage mask for a unit rectangle, rows top-down like the picture.
    static func mask(for region: CGRect, width: Int, height: Int) -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: width * height)
        let x0 = max(0, Int(region.minX * Double(width)))
        let x1 = min(width, Int(region.maxX * Double(width)))
        let y0 = max(0, Int(region.minY * Double(height)))
        let y1 = min(height, Int(region.maxY * Double(height)))
        guard x1 > x0, y1 > y0 else { return mask }
        for y in y0..<y1 {
            for x in x0..<x1 { mask[y * width + x] = 255 }
        }
        return mask
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

// MARK: - Running them

@MainActor
final class ModelShowcase: ObservableObject {

    static let shared = ModelShowcase()

    enum Outcome: Equatable {
        case done(URL, seconds: Double)
        case failed(String)
    }

    @Published private(set) var outcomes: [String: Outcome] = [:]
    @Published private(set) var running: String?
    @Published private(set) var queued: [String] = []

    private init() { loadSaved() }

    /// Results are kept, so the showcase fills in once and stays filled.
    private var directory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ari/Showcase", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Named for what produced it as well as which demo it is, so changing a
    /// demo's flaw or model is a fresh result rather than a stale one.
    private func resultURL(for demo: ShowcaseDemo) -> URL {
        directory.appendingPathComponent(
            "\(demo.id)-\(demo.fingerprint).\(demo.isFilm ? "mp4" : "png")"
        )
    }

    private func loadSaved() {
        for demo in ShowcaseDemo.all {
            let url = resultURL(for: demo)
            if FileManager.default.fileExists(atPath: url.path) {
                let seconds = UserDefaults.standard.double(forKey: "Showcase.seconds.\(demo.id)")
                outcomes[demo.id] = .done(url, seconds: seconds)
            }
        }
        // Results from demos that have since changed or gone.
        let current = Set(ShowcaseDemo.all.map { resultURL(for: $0).lastPathComponent })
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in saved where !current.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func isReady(_ demo: ShowcaseDemo) -> Bool {
        demo.models.allSatisfy { MediaModelStore.shared.isInstalled($0) }
    }

    /// Megabytes still to download for these demos.
    func downloadMegabytes(for demos: [ShowcaseDemo]) -> Int {
        var seen = Set<String>()
        return demos.flatMap(\.models)
            .filter { seen.insert($0.id).inserted && !MediaModelStore.shared.isInstalled($0) }
            .reduce(0) { $0 + $1.approximateMegabytes }
    }

    /// The part that happens by itself: every demo whose models are already
    /// on the device and that has no result yet. Nothing is downloaded
    /// without being asked for.
    func runWhatIsReady() async {
        let pending = ShowcaseDemo.all.filter { outcomes[$0.id] == nil && isReady($0) }
        await runInOrder(pending)
    }

    func runEverything() async {
        await runInOrder(ShowcaseDemo.all.filter { outcomes[$0.id] == nil || isFailure($0) })
    }

    func run(_ demo: ShowcaseDemo) async {
        await runInOrder([demo])
    }

    private func isFailure(_ demo: ShowcaseDemo) -> Bool {
        if case .failed = outcomes[demo.id] { return true }
        return false
    }

    private func runInOrder(_ demos: [ShowcaseDemo]) async {
        let fresh = demos.map(\.id).filter { !queued.contains($0) && $0 != running }
        guard !fresh.isEmpty else { return }
        queued.append(contentsOf: fresh)
        // Only one run at a time: whoever started the queue drains it.
        guard running == nil else { return }
        while let next = queued.first {
            queued.removeFirst()
            guard let demo = ShowcaseDemo.all.first(where: { $0.id == next }) else { continue }
            running = demo.id
            await perform(demo)
            running = nil
        }
    }

    private func perform(_ demo: ShowcaseDemo) async {
        let started = Date()
        let destination = resultURL(for: demo)
        do {
            try await produce(demo, to: destination)
            let seconds = Date().timeIntervalSince(started)
            UserDefaults.standard.set(seconds, forKey: "Showcase.seconds.\(demo.id)")
            outcomes[demo.id] = .done(destination, seconds: seconds)
            showcaseLog.notice("Showcase \(demo.id, privacy: .public) done in \(seconds, format: .fixed(precision: 1))s")
        } catch {
            outcomes[demo.id] = .failed(error.localizedDescription)
            showcaseLog.error("Showcase \(demo.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func produce(_ demo: ShowcaseDemo, to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        switch demo.work {
        case .model(let id):
            guard let model = MediaModelCatalog.model(id: id) else {
                throw MediaEnhancementError.processingFailed("the \(id) model isn't in the catalog")
            }
            let input = try await Self.prepared(demo)
            let output = try await MediaEnhancementService.shared.run(model, on: input)
            try Self.write(output, to: destination)

        case .remove(let region):
            let input = try await Self.prepared(demo)
            let mask = ShowcaseMedia.mask(for: region, width: input.width, height: input.height)
            let restorer = try await PhotoRestorer.make()
            let output = try await restorer.restore(input, mask: mask).image
            try Self.write(output, to: destination)

        case .film(let operations, _):
            guard let source = demo.sampleURL else {
                throw MediaEnhancementError.processingFailed("the sample clip is missing")
            }
            let finished = try await VideoPipeline.shared.run(
                source: source,
                destination: FileManager.default.temporaryDirectory
                    .appendingPathComponent("showcase-\(UUID().uuidString).mp4"),
                operations: operations
            )
            try FileManager.default.moveItem(at: finished, to: destination)
        }
    }

    private static func prepared(_ demo: ShowcaseDemo) async throws -> CGImage {
        let image = await Task.detached(priority: .userInitiated) { ShowcaseMedia.input(for: demo) }.value
        guard let image else {
            throw MediaEnhancementError.processingFailed("the sample picture couldn't be read")
        }
        return image
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        guard let data = ShowcaseMedia.png(image) else {
            throw MediaEnhancementError.processingFailed("couldn't encode the result")
        }
        try data.write(to: url, options: .atomic)
    }

    /// Forgets every result, so the showcase can be run again from scratch.
    func reset() {
        for demo in ShowcaseDemo.all {
            try? FileManager.default.removeItem(at: resultURL(for: demo))
        }
        outcomes = [:]
    }
}
