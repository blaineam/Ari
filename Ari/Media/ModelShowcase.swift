//
//  ModelShowcase.swift
//  Ari
//
//  What each photo and film model actually does, shown on real pictures.
//
//  The samples ship in the app — public-domain pictures from NASA and the
//  National Park Service, and two beach photographs from Luma Editor's own
//  samples — so the showcase works the same for everyone.
//
//  Where a sample has no fault of the kind a model fixes, the fault is added
//  here, deterministically, and the untouched original is shown beside the
//  result. That is the honest version of a before/after: the reader can see
//  how close the model got to the truth, not just that the picture changed.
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
        /// The colour taken out, so colourising can be judged against it.
        case grayscale
        /// Scratches, creases and dust, as on an old print.
        case damage
    }

    enum Work: Hashable, Sendable {
        /// One catalogued image model over the whole picture.
        case model(id: String)
        /// Repaint a marked region, in unit coordinates of the picture.
        case remove(region: CGRect)
        /// Heal exactly what the fault changed, as if it had been brushed over.
        case healMarked
        /// The film pipeline over a clip.
        case film(operations: [VideoOperation], modelIDs: [String])
    }

    let id: String
    let title: LocalizedStringResource
    let detail: LocalizedStringResource
    /// Bundled resource name, without extension.
    let sample: String
    let sampleExtension: String
    let credit: LocalizedStringResource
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
        case .remove, .healMarked: return [MediaModelCatalog.inpainter]
        case .film(_, let ids): return ids.compactMap(MediaModelCatalog.model(id:))
        }
    }

    /// A stable digest of the flaw, the work and the models' ids (FNV-1a;
    /// `hashValue` changes between launches).
    var fingerprint: String {
        let modelIDs = models.map { model in
            Self.modelRevisions[model.id].map { "\(model.id)@\($0)" } ?? model.id
        }
        let text = "\(Self.faultRevision)|\(fault)|\(work)|\(modelIDs.joined(separator: ","))"
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return String(hash, radix: 16)
    }

    /// Bump when the way a fault is drawn changes, so results made from the
    /// old drawing are not shown against the new one.
    static let faultRevision = 7

    /// Bump a model's entry when the way Ari runs it changes what it
    /// produces, so a saved result from the old way is made again. Only the
    /// demos using that model rerun. Colorize is at 3: at 2 an iPhone ran the
    /// colourizer on the Neural Engine and saved a grey result; 3 makes the
    /// grey picture on the CPU and refetches the model (revision 1).
    static let modelRevisions: [String: Int] = [MediaModelCatalog.colorizer.id: 3]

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
            title: "Heal scratches and dust",
            detail: "Scratches, a crease and dust over a sunset, brushed over and healed from what surrounds each one. Compare it with the original.",
            sample: "showcase-beach_sunset", sampleExtension: "jpg",
            credit: "Sunset beach — sample photograph.",
            fault: .damage,
            work: .healMarked
        ),
        ShowcaseDemo(
            id: "colorize",
            title: "Add color",
            detail: "A color photograph turned black and white, then given its color back by the model. The original is there to compare.",
            sample: "showcase-beach_rock", sampleExtension: "jpg",
            credit: "Beach rock — sample photograph.",
            fault: .grayscale,
            work: .model(id: MediaModelCatalog.colorizer.id)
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

extension ShowcaseDemo {
    // The text is a localized resource, which isn't Hashable; a demo is
    // identified by its id alone.
    static func == (lhs: ShowcaseDemo, rhs: ShowcaseDemo) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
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
            kCGImageSourceThumbnailMaxPixelSize: demo.workingSide,
            kCGImageSourceShouldCacheImmediately: true,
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
        case .grayscale:
            // Not Core Image's mono filter: the colorize demo's grey picture
            // is made on the CPU as DDColor expects it (Lab lightness, no a
            // or b), identically on every device.
            return Colorizer.greyscale(image)
        case .damage:
            return damaged(image)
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

    /// Where `damaged` differs from `original`, grown by two pixels — the mask a
    /// careful brush over the damage would leave.
    static func changedMask(from original: CGImage, to damaged: CGImage) -> [UInt8] {
        let width = damaged.width, height = damaged.height
        guard let before = FrameBytes.rgba(from: original), let after = FrameBytes.rgba(from: damaged),
              before.count == after.count else {
            return [UInt8](repeating: 0, count: width * height)
        }
        var marked = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            var delta = 0
            for channel in 0..<3 {
                delta = max(delta, abs(Int(before[index * 4 + channel]) - Int(after[index * 4 + channel])))
            }
            if delta > 24 { marked[index] = 255 }
        }
        var grown = marked
        for y in 0..<height {
            for x in 0..<width where marked[y * width + x] == 255 {
                for dy in -2...2 {
                    let ny = y + dy
                    guard ny >= 0, ny < height else { continue }
                    for dx in -2...2 {
                        let nx = x + dx
                        guard nx >= 0, nx < width else { continue }
                        grown[ny * width + nx] = 255
                    }
                }
            }
        }
        return grown
    }

    /// Pale scratches, a crease and dust spots, drawn with a fixed seed so every
    /// device shows the same damage.
    private static func damaged(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var generator = SeededGenerator(seed: 0xDA3A6E)
        let w = Double(width), h = Double(height)
        ctx.setLineCap(.round)
        // Hairline scratches, near white — as thin as real ones, which is also
        // what the damage detector's neighbourhood test is built to find.
        ctx.setShouldAntialias(false)
        // Long, gently bending strokes — the way a print gets scratched — rather
        // than zigzags, whose sharp corners crowd the detector's neighbourhood.
        for _ in 0..<7 {
            ctx.setStrokeColor(CGColor(gray: 0.96 + 0.04 * generator.next(), alpha: 1))
            ctx.setLineWidth(1 + generator.next())
            let start = CGPoint(x: generator.next() * w, y: generator.next() * h)
            let angle = generator.next() * .pi
            let length = (0.25 + 0.35 * generator.next()) * max(w, h)
            let end = CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
            let bend = CGPoint(x: (start.x + end.x) / 2 + (generator.next() - 0.5) * length * 0.2,
                               y: (start.y + end.y) / 2 + (generator.next() - 0.5) * length * 0.2)
            ctx.move(to: start)
            ctx.addQuadCurve(to: end, control: bend)
            ctx.strokePath()
        }
        // A crease across a corner.
        ctx.setStrokeColor(CGColor(gray: 0.97, alpha: 1))
        ctx.setLineWidth(2)
        ctx.move(to: CGPoint(x: w * 0.05, y: h * 0.72))
        ctx.addCurve(to: CGPoint(x: w * 0.42, y: h * 0.98),
                     control1: CGPoint(x: w * 0.18, y: h * 0.8), control2: CGPoint(x: w * 0.3, y: h * 0.93))
        ctx.strokePath()
        // Dust.
        for _ in 0..<80 {
            let radius = 0.8 + 1.4 * generator.next()
            let light = generator.next() > 0.3
            ctx.setFillColor(CGColor(gray: light ? 0.97 : 0.05, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: generator.next() * w, y: generator.next() * h,
                                       width: radius * 2, height: radius * 2))
        }
        return ctx.makeImage()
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

    /// How much colour a picture gained, in mean Lab chroma. A grey picture
    /// is 0; the colourised showcase sample is in the tens.
    static func colourGained(from input: CGImage, to output: CGImage) -> Float {
        Colorizer.meanChroma(of: output) - Colorizer.meanChroma(of: input)
    }

    /// Less than this and the colourised picture is still black and white.
    static let minimumColourGain: Float = 3

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Decoded here, on the caller's thread. Without asking, ImageIO hands back
    /// an image that decodes the first time it is drawn — on the main thread.
    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        )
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

    // MARK: The queue
    //
    // One demo at a time, in a queue this object owns rather than in whatever
    // task happened to start it. The sheet used to drain the queue from its
    // own `.task`, so closing it left nothing able to stop a model that was
    // mid-run, and opening it started every downloaded demo at once whether
    // its card was anywhere near the screen.

    /// Demos queued because their card came on screen, not because someone
    /// asked. Only these are dropped again when the card scrolls away.
    private var automatic: Set<String> = []
    private var worker: Task<Void, Never>?
    private var current: Task<Void, Never>?

    /// A card came on screen: run its demo if its models are already here and
    /// it has no result. Nothing is downloaded without being asked for.
    func cardAppeared(_ demo: ShowcaseDemo) {
        guard outcomes[demo.id] == nil, isReady(demo),
              running != demo.id, !queued.contains(demo.id) else { return }
        automatic.insert(demo.id)
        enqueue([demo])
    }

    /// A card left the screen: forget a demo it queued by itself, and stop it
    /// if it is the one running.
    func cardDisappeared(_ demo: ShowcaseDemo) {
        guard automatic.contains(demo.id) else { return }
        automatic.remove(demo.id)
        queued.removeAll { $0 == demo.id }
        if running == demo.id { stopCurrent() }
    }

    /// Kept for the screenshot rig and older callers: every ready demo.
    func runWhatIsReady() {
        let pending = ShowcaseDemo.all.filter { outcomes[$0.id] == nil && isReady($0) }
        enqueue(pending)
    }

    func runEverything() {
        let pending = ShowcaseDemo.all.filter { outcomes[$0.id] == nil || isFailure($0) }
        pending.forEach { automatic.remove($0.id) }
        enqueue(pending)
    }

    func run(_ demo: ShowcaseDemo) {
        automatic.remove(demo.id)
        enqueue([demo])
    }

    /// The sheet closed: stop the demo in flight and drop the rest.
    func cancelAll() {
        queued.removeAll()
        automatic.removeAll()
        stopCurrent()
        if running == nil { loadedInpainter = nil }
    }

    /// Cancels the demo in flight. The video pipeline's frame loop watches its
    /// own flag rather than the task, so a film demo is stopped there too —
    /// only a film demo: the pipeline is shared with Photo Studio's own
    /// "Process video…", which closing this sheet must not touch.
    private func stopCurrent() {
        guard let running else { return }
        current?.cancel()
        if ShowcaseDemo.all.first(where: { $0.id == running })?.isFilm == true {
            VideoPipeline.shared.cancel()
        }
    }

    private func isFailure(_ demo: ShowcaseDemo) -> Bool {
        if case .failed = outcomes[demo.id] { return true }
        return false
    }

    private func enqueue(_ demos: [ShowcaseDemo]) {
        let fresh = demos.map(\.id).filter { !queued.contains($0) && $0 != running }
        guard !fresh.isEmpty else { return }
        queued.append(contentsOf: fresh)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while let next = queued.first {
            queued.removeFirst()
            guard let demo = ShowcaseDemo.all.first(where: { $0.id == next }) else { continue }
            running = demo.id
            let item = Task { await self.perform(demo) }
            current = item
            await item.value
            current = nil
            running = nil
            automatic.remove(demo.id)
        }
        worker = nil
        loadedInpainter = nil
    }

    private func perform(_ demo: ShowcaseDemo) async {
        let started = Date()
        let destination = resultURL(for: demo)
        do {
            try await produce(demo, to: destination)
            try Task.checkCancellation()
            let seconds = Date().timeIntervalSince(started)
            UserDefaults.standard.set(seconds, forKey: "Showcase.seconds.\(demo.id)")
            outcomes[demo.id] = .done(destination, seconds: seconds)
            showcaseLog.notice("Showcase \(demo.id, privacy: .public) done in \(seconds, format: .fixed(precision: 1))s")
        } catch {
            if Task.isCancelled {
                // Stopped on purpose, not a failure: leave it to run next time.
                try? FileManager.default.removeItem(at: destination)
                showcaseLog.notice("Showcase \(demo.id, privacy: .public) cancelled")
                return
            }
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
            try Task.checkCancellation()
            let output = try await MediaEnhancementService.shared.run(model, on: input)
            // A colourised demo that is still grey is a failure, not a
            // result: saved, it would be shown as one for good.
            if model.role == .colorize {
                let gained = await Task.detached(priority: .userInitiated) {
                    ShowcaseMedia.colourGained(from: input, to: output)
                }.value
                guard gained >= ShowcaseMedia.minimumColourGain else {
                    throw MediaEnhancementError.processingFailed("the colorizer returned no color")
                }
            }
            try await Self.write(output, to: destination)

        case .healMarked:
            let input = try await Self.prepared(demo)
            // Decoding the sample and comparing it pixel by pixel with the
            // damaged copy is a million-pixel loop; it belongs off the main
            // actor like everything else this sheet runs.
            let mask = try await Task.detached(priority: .userInitiated) { () throws -> [UInt8] in
                guard let original = ShowcaseMedia.original(for: demo) else {
                    throw MediaEnhancementError.processingFailed("the sample picture couldn't be read")
                }
                return ShowcaseMedia.changedMask(from: original, to: input)
            }.value
            let restorer = try await inpainter()
            try Task.checkCancellation()
            let output = try await restorer.restore(input, mask: mask).image
            try await Self.write(output, to: destination)

        case .remove(let region):
            let input = try await Self.prepared(demo)
            let mask = await Task.detached(priority: .userInitiated) {
                ShowcaseMedia.mask(for: region, width: input.width, height: input.height)
            }.value
            let restorer = try await inpainter()
            try Task.checkCancellation()
            let output = try await restorer.restore(input, mask: mask).image
            try await Self.write(output, to: destination)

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

    /// The inpainter, loaded once for however many demos in a row need it —
    /// the first two both do — and let go when the queue empties or the
    /// sheet closes. The load is detached so it can never run on the main
    /// actor, whatever isolation `make` ends up inheriting.
    private var loadedInpainter: PhotoRestorer?

    private func inpainter() async throws -> PhotoRestorer {
        if let loadedInpainter { return loadedInpainter }
        let restorer = try await Task.detached(priority: .userInitiated) {
            try await PhotoRestorer.make()
        }.value
        loadedInpainter = restorer
        return restorer
    }

    private static func prepared(_ demo: ShowcaseDemo) async throws -> CGImage {
        let image = await Task.detached(priority: .userInitiated) { ShowcaseMedia.input(for: demo) }.value
        guard let image else {
            throw MediaEnhancementError.processingFailed("the sample picture couldn't be read")
        }
        return image
    }

    private static func write(_ image: CGImage, to url: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard let data = ShowcaseMedia.png(image) else {
                throw MediaEnhancementError.processingFailed("couldn't encode the result")
            }
            try data.write(to: url, options: .atomic)
        }.value
    }

    /// Forgets every result, so the showcase can be run again from scratch.
    func reset() {
        for demo in ShowcaseDemo.all {
            try? FileManager.default.removeItem(at: resultURL(for: demo))
        }
        outcomes = [:]
    }
}
