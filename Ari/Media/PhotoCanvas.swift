//
//  PhotoCanvas.swift
//  Ari
//
//  An image, a selection, and a stack of things done to them.
//
//  Every model in Media/ already takes a picture and gives one back, and the
//  menu that ran them applied each one to the whole photograph and replaced it.
//  That is fine for "make this bigger" and useless for the work people actually
//  do to a photograph, which is local and iterative: heal this crease, sharpen
//  that face, leave the sky alone, undo the last thing because it went too far.
//
//  So the piece that was missing was never another model. It was these three:
//  a mask saying where, a history saying what happened, and a compositor that
//  puts a processed region back into a full-resolution picture without leaving
//  a seam where its edge was.
//

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// MARK: - Selection

/// An 8-bit coverage mask the size of the image: 0 keeps, 255 replaces.
struct PhotoMask: Equatable, Sendable {

    var width: Int
    var height: Int
    /// Readable anywhere — the compositor and the inpainter both need it — but
    /// only writable through the methods below, because `markedPixels` is only
    /// correct if every write goes past a `recount`.
    private(set) var bytes: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        self.bytes = [UInt8](repeating: 0, count: max(0, width * height))
    }

    /// How much is selected, measured when the mask changes rather than when
    /// somebody asks.
    ///
    /// These were computed properties, and the summary line in the inspector
    /// read both of them — so every SwiftUI body evaluation scanned the whole
    /// mask two or three times over. On a 24-megapixel photograph that is
    /// seventy million byte comparisons per frame, which is a beachball with a
    /// cause rather than a mystery.
    private(set) var markedPixels = 0

    var isEmpty: Bool { markedPixels == 0 }

    /// Fraction of the picture selected, for telling someone they have marked
    /// the whole thing when they meant to mark a crack.
    var coverage: Double {
        guard !bytes.isEmpty else { return 0 }
        return Double(markedPixels) / Double(bytes.count)
    }

    /// Recounts after a batch of edits. Callers change many pixels at a time —
    /// a whole brush stroke, a rectangle — so the count is brought up to date
    /// once at the end rather than maintained per pixel.
    /// Replaces every byte at once, for a mask that came from somewhere else —
    /// Vision's subject segmenter, say — rather than from a brush.
    mutating func replace(with newBytes: [UInt8]) {
        guard newBytes.count == width * height else { return }
        bytes = newBytes
        recount()
    }

    /// Merges another mask into this one, so subject selection can add to a
    /// hand-drawn selection rather than replacing it.
    mutating func union(_ other: PhotoMask) {
        guard other.width == width, other.height == height else { return }
        for index in bytes.indices { bytes[index] = max(bytes[index], other.bytes[index]) }
        recount()
    }

    /// Merges a patch of coverage computed elsewhere into this mask.
    mutating func apply(_ patch: [UInt8], in rect: CGRect, erasing: Bool) {
        let patchWidth = Int(rect.width), patchHeight = Int(rect.height)
        guard patch.count == patchWidth * patchHeight else { return }
        let originX = Int(rect.minX), originY = Int(rect.minY)

        for row in 0..<patchHeight {
            let y = originY + row
            guard y >= 0, y < height else { continue }
            for column in 0..<patchWidth {
                let x = originX + column
                guard x >= 0, x < width else { continue }
                let value = patch[row * patchWidth + column]
                guard value > 0 else { continue }
                let index = y * width + x
                if erasing {
                    bytes[index] = UInt8(max(0, Int(bytes[index]) - Int(value)))
                } else {
                    bytes[index] = max(bytes[index], value)
                }
            }
        }
        recount()
    }

    mutating func invert() {
        for index in bytes.indices { bytes[index] = 255 - bytes[index] }
        recount()
    }

    mutating func recount() {
        var marked = 0
        for value in bytes where value > 0 { marked += 1 }
        markedPixels = marked
    }

    mutating func clear() {
        bytes = [UInt8](repeating: 0, count: width * height)
        markedPixels = 0
    }

    mutating func fillAll() {
        bytes = [UInt8](repeating: 255, count: width * height)
        markedPixels = bytes.count
    }

    /// Paints a soft-edged disc. Soft because a hard-edged mask composites as a
    /// visible cut-out, and the alternative — feathering only at the end — can
    /// not tell a deliberate hard edge from a brush edge.
    mutating func stamp(at point: CGPoint, radius: Double, erasing: Bool) {
        let minX = max(0, Int(point.x - radius) - 1)
        let maxX = min(width - 1, Int(point.x + radius) + 1)
        let minY = max(0, Int(point.y - radius) - 1)
        let maxY = min(height - 1, Int(point.y + radius) + 1)
        guard minX <= maxX, minY <= maxY, radius > 0 else { return }

        let soft = max(1.0, radius * 0.35)
        for y in minY...maxY {
            for x in minX...maxX {
                let dx = Double(x) - point.x
                let dy = Double(y) - point.y
                let distance = (dx * dx + dy * dy).squareRoot()
                guard distance <= radius else { continue }
                // 1 in the middle, easing to 0 over the outer `soft` pixels.
                let falloff = min(1, max(0, (radius - distance) / soft))
                let value = UInt8(falloff * 255)
                let index = y * width + x
                if erasing {
                    bytes[index] = UInt8(max(0, Int(bytes[index]) - Int(value)))
                } else {
                    bytes[index] = max(bytes[index], value)
                }
            }
        }
    }

    /// Paints the segment between two points, so a fast drag doesn't come out
    /// as a row of unconnected dots.
    mutating func stroke(from start: CGPoint, to end: CGPoint, radius: Double, erasing: Bool) {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = (dx * dx + dy * dy).squareRoot()
        let steps = max(1, Int(length / max(1, radius * 0.3)))
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            stamp(
                at: CGPoint(x: start.x + dx * t, y: start.y + dy * t),
                radius: radius,
                erasing: erasing
            )
        }
    }

    /// A whole gesture, in one pass.
    ///
    /// Baking a stroke segment by segment meant one mask mutation — and one
    /// published change, and one overlay rebuild — per point the finger passed
    /// through. A two-hundred-point stroke did all of that two hundred times.
    mutating func stroke(along points: [CGPoint], radius: Double, erasing: Bool) {
        guard !points.isEmpty else { return }
        if points.count == 1 {
            stamp(at: points[0], radius: radius, erasing: erasing)
        } else {
            for index in 1..<points.count {
                stroke(from: points[index - 1], to: points[index], radius: radius, erasing: erasing)
            }
        }
        recount()
    }

    mutating func fill(rect: CGRect, erasing: Bool = false) {
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return }
        for y in Int(clamped.minY)..<Int(clamped.maxY) {
            for x in Int(clamped.minX)..<Int(clamped.maxX) {
                bytes[y * width + x] = erasing ? 0 : 255
            }
        }
        recount()
    }

    /// Fills a closed polygon, for the lasso. Even-odd crossing test, which is
    /// the right rule for a hand-drawn loop that crosses itself.
    mutating func fill(polygon points: [CGPoint], erasing: Bool = false) {
        guard points.count > 2 else { return }
        let minY = max(0, Int(points.map(\.y).min() ?? 0))
        let maxY = min(height - 1, Int(points.map(\.y).max() ?? 0))
        guard minY <= maxY else { return }

        for y in minY...maxY {
            let scanline = Double(y) + 0.5
            var crossings: [Double] = []
            for index in points.indices {
                let a = points[index]
                let b = points[(index + 1) % points.count]
                guard (a.y > scanline) != (b.y > scanline) else { continue }
                let t = (scanline - a.y) / (b.y - a.y)
                crossings.append(a.x + t * (b.x - a.x))
            }
            crossings.sort()
            var pair = 0
            while pair + 1 < crossings.count {
                let from = max(0, Int(crossings[pair].rounded()))
                let to = min(width - 1, Int(crossings[pair + 1].rounded()))
                if from <= to {
                    for x in from...to { bytes[y * width + x] = erasing ? 0 : 255 }
                }
                pair += 2
            }
        }
        recount()
    }

    /// The smallest rectangle containing everything selected, padded — a model
    /// given a crop that stops exactly at the mask has no context to work from
    /// on the side that matters.
    func bounds(padding: Int = 24) -> CGRect? {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where bytes[row + x] > 0 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let rect = CGRect(
            x: minX - padding, y: minY - padding,
            width: (maxX - minX + 1) + padding * 2,
            height: (maxY - minY + 1) + padding * 2
        )
        return rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// A red overlay for showing the selection.
    ///
    /// Built at a bounded size rather than the picture's own. This is stretched
    /// over the canvas either way, so a 24-megapixel overlay costs a hundred
    /// megabytes to allocate and fill and looks identical to a small one once
    /// it is scaled to fit — the resolution is spent entirely on the screen's
    /// behalf and the screen cannot use it.
    func overlayImage(maximumEdge: Int = 1400) -> CGImage? {
        let scale = max(1, (max(width, height) + maximumEdge - 1) / maximumEdge)
        let outWidth = max(1, width / scale)
        let outHeight = max(1, height / scale)

        var rgba = [UInt8](repeating: 0, count: outWidth * outHeight * 4)
        for y in 0..<outHeight {
            let sourceRow = min(height - 1, y * scale) * width
            for x in 0..<outWidth {
                let coverage = bytes[sourceRow + min(width - 1, x * scale)]
                guard coverage > 0 else { continue }
                let index = (y * outWidth + x) * 4
                rgba[index] = 255
                rgba[index + 1] = 60
                rgba[index + 2] = 70
                rgba[index + 3] = UInt8(Double(coverage) * 0.45)
            }
        }
        return FrameBytes.image(fromRGBA: rgba, width: outWidth, height: outHeight)
    }
}

// MARK: - Compositing

enum PhotoCompositor {

    /// Puts a processed region back into the full picture, weighted by the
    /// mask.
    ///
    /// The mask is what makes this a local edit rather than a paste: at 255 the
    /// result is entirely the processed pixel, at 0 entirely the original, and
    /// the soft edge the brush left does the blending. Anything that ignored it
    /// and pasted the rectangle would put a visible box around every repair.
    static func merge(
        original: CGImage,
        processed: CGImage,
        into rect: CGRect,
        mask: PhotoMask
    ) -> CGImage? {
        guard let base = FrameBytes.rgba(from: original) else { return nil }
        let width = original.width, height = original.height

        // The model may hand back a different size than it was given; scale it
        // to the region it is replacing rather than refusing the result.
        let target = Int(rect.width) * Int(rect.height) > 0
            ? FrameBytes.resized(processed, toWidth: Int(rect.width), height: Int(rect.height))
            : nil
        guard let target, let patch = FrameBytes.rgba(from: target) else { return nil }

        var merged = base
        let originX = Int(rect.minX), originY = Int(rect.minY)
        let patchWidth = target.width, patchHeight = target.height

        for row in 0..<patchHeight {
            let y = originY + row
            guard y >= 0, y < height else { continue }
            for column in 0..<patchWidth {
                let x = originX + column
                guard x >= 0, x < width else { continue }
                let coverage = Double(mask.bytes[y * width + x]) / 255
                guard coverage > 0 else { continue }
                for channel in 0..<3 {
                    let existing = Double(merged[(y * width + x) * 4 + channel])
                    let replacement = Double(patch[(row * patchWidth + column) * 4 + channel])
                    merged[(y * width + x) * 4 + channel] =
                        UInt8(existing + (replacement - existing) * coverage)
                }
            }
        }
        return FrameBytes.image(fromRGBA: merged, width: width, height: height)
    }

    /// Whole-image blend, for when a model returns a different size and the
    /// edit is meant to cover everything.
    static func blend(original: CGImage, processed: CGImage, mask: PhotoMask) -> CGImage? {
        merge(
            original: original,
            processed: processed,
            into: CGRect(x: 0, y: 0, width: original.width, height: original.height),
            mask: mask
        )
    }

    static func crop(_ image: CGImage, to rect: CGRect) -> CGImage? {
        image.cropping(to: rect)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// A mask as a PNG, for the generative path — white repaints, black keeps.
    static func maskPNG(_ mask: PhotoMask, cropped rect: CGRect) -> Data? {
        let width = Int(rect.width), height = Int(rect.height)
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            let y = Int(rect.minY) + row
            guard y >= 0, y < mask.height else { continue }
            for column in 0..<width {
                let x = Int(rect.minX) + column
                guard x >= 0, x < mask.width else { continue }
                let value = mask.bytes[y * mask.width + x]
                let index = (row * width + column) * 4
                rgba[index] = value
                rgba[index + 1] = value
                rgba[index + 2] = value
            }
        }
        guard let image = FrameBytes.image(fromRGBA: rgba, width: width, height: height) else {
            return nil
        }
        return png(image)
    }
}

// MARK: - The canvas

@MainActor
final class PhotoCanvas: ObservableObject {

    /// One thing that was done, kept so it can be undone by going back to the
    /// picture as it was — which is simpler and more honest than trying to
    /// invert a model's output.
    struct Step: Identifiable, Equatable {
        let id = UUID()
        let label: String
        let image: CGImage
        /// A small copy for the history strip.
        ///
        /// Made once, when the step is recorded. SwiftUI was being handed the
        /// full-resolution master for a 62×44 row and rescaling it on every
        /// pass — six steps into a session on a large photograph, that is the
        /// whole history being resampled for a filmstrip.
        let thumbnail: CGImage

        init(label: String, image: CGImage) {
            self.label = label
            self.image = image
            self.thumbnail = FrameBytes.resized(image, toWidth: 124, height: 88) ?? image
        }

        static func == (a: Step, b: Step) -> Bool { a.id == b.id }
    }

    enum Operation: Identifiable, Hashable {
        case heal
        case autoRepair
        case denoise
        case deblur
        case colorize
        case faceRestore
        case upscale
        case generative(String)

        var id: String {
            switch self {
            case .generative(let prompt): return "generative:\(prompt)"
            default: return label
            }
        }

        var label: String {
            switch self {
            case .heal: return "Heal"
            case .autoRepair: return "Repair damage"
            case .denoise: return "Denoise"
            case .deblur: return "Deblur"
            case .colorize: return "Colorize"
            case .faceRestore: return "Restore faces"
            case .upscale: return "Upscale"
            case .generative: return "Generate"
            }
        }

        var symbol: String {
            switch self {
            case .heal: return "bandage"
            case .autoRepair: return "wand.and.sparkles"
            case .denoise: return "circle.grid.3x3"
            case .deblur: return "camera.filters"
            case .colorize: return "paintpalette"
            case .faceRestore: return "person.crop.circle"
            case .upscale: return "arrow.up.left.and.arrow.down.right"
            case .generative: return "sparkles"
            }
        }

        /// Whether the operation reads the selection. Upscaling and colourising
        /// change the whole picture by definition; the rest are local edits and
        /// are confined to what is marked, if anything is.
        var respectsSelection: Bool {
            switch self {
            case .upscale, .colorize: return false
            default: return true
            }
        }

        /// Whether marking something is the point of the operation rather than
        /// an optional narrowing of it.
        var requiresSelection: Bool {
            switch self {
            case .heal, .generative: return true
            default: return false
            }
        }
    }

    @Published private(set) var history: [Step]
    @Published private(set) var cursor: Int
    @Published private(set) var mask: PhotoMask
    @Published private(set) var busy: String?
    @Published var note: String?
    /// Bumped whenever the selection changes.
    ///
    /// The mask is a megabyte of bytes; anything watching it with `onChange`
    /// would compare that array on every frame of every brush stroke. A counter
    /// says the same thing in a word.
    @Published private(set) var maskVersion = 0

    /// Which image model repaints a selection. Follows the app's own selection
    /// unless deliberately pinned.
    @Published var infillEngine: PhotoInfillEngine = .followsChat

    var image: CGImage { history[cursor].image }
    var canUndo: Bool { cursor > 0 }
    var canRedo: Bool { cursor < history.count - 1 }

    init(image: CGImage) {
        history = [Step(label: "Original", image: image)]
        cursor = 0
        mask = PhotoMask(width: image.width, height: image.height)
    }

    // MARK: Selection

    func paint(along points: [CGPoint], radius: Double, erasing: Bool) {
        mask.stroke(along: points, radius: radius, erasing: erasing)
        maskVersion += 1
    }

    func select(rect: CGRect, erasing: Bool) {
        mask.fill(rect: rect, erasing: erasing)
        maskVersion += 1
    }

    func select(polygon: [CGPoint], erasing: Bool) {
        mask.fill(polygon: polygon, erasing: erasing)
        maskVersion += 1
    }

    func selectAll() {
        mask.fillAll()
        maskVersion += 1
    }

    /// Selects every foreground subject Vision can find.
    func selectSubjects() async {
        guard busy == nil else { return }
        busy = "Finding subjects"
        defer { busy = nil }
        let picture = image
        do {
            let found = try await Self.offMainThrowing { try await PhotoSelection.subjects(in: picture) }
            mask.replace(with: found.bytes)
            maskVersion += 1
        } catch {
            note = error.localizedDescription
        }
    }

    /// Selects the one subject under a point, added to whatever is already
    /// selected — clicking three things in turn should select three things.
    func selectSubject(at point: CGPoint) async {
        guard busy == nil else { return }
        busy = "Finding the subject"
        defer { busy = nil }
        let picture = image
        do {
            let found = try await Self.offMainThrowing {
                try await PhotoSelection.subject(in: picture, at: point)
            }
            mask.union(found)
            maskVersion += 1
        } catch {
            note = error.localizedDescription
        }
    }

    /// Paints a stroke that stops at the edges it runs alongside.
    func paint(alongSnapped points: [CGPoint], radius: Double, erasing: Bool) async {
        let picture = image
        let grown = await Self.offMain {
            PhotoSelection.edgeLimitedCoverage(points: points, radius: radius, in: picture)
        }
        guard let grown else {
            // No usable region — a single tap at the very edge of the frame,
            // say. Fall back to the ordinary brush rather than doing nothing,
            // which is what "snapping is on" should never mean.
            paint(along: points, radius: radius, erasing: erasing)
            return
        }
        mask.apply(grown.coverage, in: grown.rect, erasing: erasing)
        maskVersion += 1
    }

    func selectNone() {
        mask.clear()
        maskVersion += 1
    }

    func invertSelection() {
        mask.invert()
        maskVersion += 1
    }

    // MARK: History

    func undo() {
        guard canUndo else { return }
        cursor -= 1
        resizeMaskIfNeeded()
    }

    func redo() {
        guard canRedo else { return }
        cursor += 1
        resizeMaskIfNeeded()
    }

    func revert(to step: Step) {
        guard let index = history.firstIndex(of: step) else { return }
        cursor = index
        resizeMaskIfNeeded()
    }

    private func commit(_ image: CGImage, label: String) {
        // A new edit after an undo replaces the branch that was undone, which
        // is what every editor does and what people expect.
        if cursor < history.count - 1 {
            history.removeSubrange((cursor + 1)...)
        }
        history.append(Step(label: label, image: image))
        cursor = history.count - 1
        resizeMaskIfNeeded()
    }

    /// An upscale changes the canvas size, and a mask from before it would
    /// address the wrong pixels. Rather than try to scale a selection nobody
    /// asked to keep, it is dropped and said so.
    private func resizeMaskIfNeeded() {
        guard mask.width != image.width || mask.height != image.height else { return }
        mask = PhotoMask(width: image.width, height: image.height)
        maskVersion += 1
    }

    // MARK: Applying

    /// Pixel work, off the main actor.
    ///
    /// `PhotoCanvas` is `@MainActor` because it publishes to SwiftUI, and every
    /// static helper it called therefore ran on the main thread too: the crop,
    /// the mask slice, and a composite that walks tens of millions of pixels
    /// blending two buffers. That is the beachball during a heal — the model
    /// itself is an actor and was never the problem, the arithmetic around it
    /// was. Everything heavy goes through here.
    private nonisolated static func offMain<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await Task.detached(priority: .userInitiated, operation: work).value
    }

    private nonisolated static func offMainThrowing<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    func apply(_ operation: Operation) async {
        guard busy == nil else { return }

        if operation.requiresSelection, mask.isEmpty {
            note = operation == .heal
                ? "Brush over what you want repaired first."
                : "Mark the area you want changed first."
            return
        }

        busy = operation.label
        note = nil
        defer { busy = nil }

        let source = image
        do {
            let result = try await produce(operation, from: source)
            commit(result, label: operation.label)
        } catch {
            note = error.localizedDescription
        }
    }

    /// Runs the operation and returns the whole picture as it should now be.
    private func produce(_ operation: Operation, from source: CGImage) async throws -> CGImage {
        // Local edits work on a crop around the selection. This is not only for
        // speed: these models have fixed input sizes, and giving one the whole
        // photograph to repair a thumbnail-sized crease resamples the crease
        // down to nothing before it is ever seen.
        let snapshotForBounds = mask
        let region = operation.respectsSelection && !mask.isEmpty
            ? await Self.offMain({ snapshotForBounds.bounds() })
            : nil

        switch operation {
        case .heal:
            let restorer = try await PhotoRestorer.make()
            // Widened to a square first. An inpainter fills a hole from what
            // surrounds it, and a selection drawn along something long and thin
            // has almost nothing alongside it — 24 pixels of padding on a
            // ten-to-one sliver is not enough of the picture to invent a
            // plausible background from. Squaring the crop costs nothing (the
            // merge still writes only the brushed pixels) and hands the model
            // the actual surroundings.
            let healRegion = region.map {
                Self.squared($0, within: CGSize(width: source.width, height: source.height))
            }
            if let region = healRegion, let crop = PhotoCompositor.crop(source, to: region) {
                let snapshot = mask
                let localMask = await Self.offMain { Self.croppedMaskBytes(snapshot, region: region) }
                let repaired = try await restorer.restore(crop, mask: localMask).image
                guard let merged = await Self.offMain({
                    PhotoCompositor.merge(
                        original: source, processed: repaired, into: region, mask: snapshot
                    )
                }) else { throw MediaEnhancementError.processingFailed("couldn't composite the repair") }
                return merged
            }
            return try await restorer.restore(source, mask: mask.bytes).image

        case .autoRepair:
            let restorer = try await PhotoRestorer.make()
            let (repaired, fraction) = try await restorer.restore(source)
            if fraction > 0.3 {
                note = "That marked \(Int(fraction * 100))% of the picture as damaged — worth checking."
            } else if fraction == 0 {
                note = "Nothing looked damaged enough to repair."
            }
            return repaired

        case .denoise:
            return try await runModel(MediaModelCatalog.dnCNNColor, on: source, region: region)

        case .deblur:
            return try await runModel(MediaModelCatalog.nafnetDeblur, on: source, region: region)

        case .faceRestore:
            return try await runModel(MediaModelCatalog.faceRestore, on: source, region: region)

        case .colorize:
            let colorizer = try await Colorizer.make(MediaModelCatalog.colorizer)
            return try await colorizer.colorize(source)

        case .upscale:
            return try await MediaEnhancementService.shared.upscale(image: source)

        case .generative(let prompt):
            return try await generate(prompt: prompt, from: source, region: region)
        }
    }

    private func runModel(
        _ descriptor: MediaModel, on source: CGImage, region: CGRect?
    ) async throws -> CGImage {
        let service = MediaEnhancementService.shared
        guard let region, let crop = PhotoCompositor.crop(source, to: region) else {
            let whole = try await service.run(descriptor, on: source)
            // A model that returns a different size than it was given has
            // effectively resampled the picture; accept that for a whole-image
            // pass rather than refusing a usable result.
            return whole
        }
        let processed = try await service.run(descriptor, on: crop)
        let snapshot = mask
        guard let merged = await Self.offMain({
            PhotoCompositor.merge(
                original: source, processed: processed, into: region, mask: snapshot
            )
        }) else {
            throw MediaEnhancementError.processingFailed("couldn't composite the result")
        }
        return merged
    }

    /// The generative edit: repaint what is marked, from a description.
    ///
    /// Whichever image model is selected, local or hosted. Draw Things is sent
    /// the mask and repaints inside it; the hosted editors that take no mask are
    /// sent the marked region on its own and their answer is composited back
    /// through the brush's soft edge, so the change still lands only where it
    /// was asked for.
    private func generate(prompt: String, from source: CGImage, region: CGRect?) async throws -> CGImage {
        let area = region ?? CGRect(x: 0, y: 0, width: source.width, height: source.height)
        guard let crop = PhotoCompositor.crop(source, to: area),
              let cropPNG = PhotoCompositor.png(crop)
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the region")
        }

        let resolved = PhotoInfillResolver.resolve(infillEngine)
        if let reason = PhotoInfillResolver.unavailableReason(for: resolved) {
            throw MediaEnhancementError.unsupported(reason)
        }

        let produced: Data
        if resolved == .drawThings {
            guard let maskPNG = PhotoCompositor.maskPNG(mask, cropped: area) else {
                throw MediaEnhancementError.processingFailed("couldn't prepare the mask")
            }
            var request = CloudModelClient.drawThingsRequest(
                prompt: prompt,
                model: PhotoModelCatalog.selected(for: infillEngine),
                inputImage: cropPNG
            )
            request.maskImage = maskPNG
            request.maskBlur = 4
            request.numFrames = nil
            // Diffusion models work in multiples of 64; asking for the crop's
            // exact size gets it rounded anyway, and the composite rescales.
            request.width = max(384, (Int(area.width) / 64) * 64)
            request.height = max(384, (Int(area.height) / 64) * 64)

            let client = CloudModelClient.drawThingsClient()
            var frame: Data?
            for try await event in client.generate(request) {
                if case .completed(let result) = event { frame = result.frames.first }
            }
            guard let frame else {
                throw MediaEnhancementError.processingFailed("the generator returned nothing usable")
            }
            produced = frame
        } else {
            guard let provider = resolved.provider,
                  let key = PhotoInfillResolver.credential(for: resolved), !key.isEmpty else {
                throw MediaEnhancementError.unsupported("No credentials for \(resolved.label).")
            }
            let client = CloudModelClient()
            // `generateImage` reads the app's global selection for its model, so
            // the studio's own choice is written there for the call and put back
            // afterwards. Not elegant; the alternative is a second copy of four
            // providers' request-building, which is the thing that drifts.
            let restore = Self.overrideSelection(for: resolved)
            defer { restore() }
            guard let url = await client.generateImage(
                from: prompt, apiKey: key, provider: provider, inputImageDataArray: [cropPNG]
            ), let data = try? Data(contentsOf: url) else {
                throw MediaEnhancementError.processingFailed(
                    client.lastImageGenerationError ?? "\(resolved.label) returned nothing usable."
                )
            }
            produced = data
        }

        guard let decoded = Self.decode(produced) else {
            throw MediaEnhancementError.processingFailed("couldn't read what the generator returned")
        }

        let snapshot = mask
        guard let merged = await Self.offMain({
            PhotoCompositor.merge(
                original: source, processed: decoded, into: area, mask: snapshot
            )
        }) else {
            throw MediaEnhancementError.processingFailed("couldn't composite the result")
        }
        return merged
    }

    /// Points the app's global model default at the studio's choice for the
    /// duration of one call, and hands back the undo.
    private nonisolated static func overrideSelection(
        for engine: PhotoInfillEngine
    ) -> @Sendable () -> Void {
        let key: String
        switch engine {
        case .openAI: key = "SelectedOpenAIModel"
        case .grok: key = "SelectedGrokModel"
        case .gemini: key = "SelectedGeminiModel"
        case .drawThings, .followsChat: return {}
        }
        guard let wanted = PhotoModelCatalog.selected(for: engine) else { return {} }
        let previous = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(wanted, forKey: key)
        // `UserDefaults` is not Sendable, so the closure reaches for the shared
        // instance again rather than capturing it.
        return {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    /// Whatever the server sent back. It says PNG and usually means it, but a
    /// decoder that only speaks one format turns a working generation into an
    /// error message for no reason.
    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The selection, cut down to a region and addressed from its own origin.
    /// Grows a rectangle to a square without leaving the picture.
    ///
    /// Centres where it can and slides inwards where it cannot, so a selection
    /// against an edge still gets a square — just one that reaches further the
    /// other way. If the picture is itself narrower than the square wanted, the
    /// result is the whole of that dimension, which is the most there is.
    private nonisolated static func squared(_ rect: CGRect, within size: CGSize) -> CGRect {
        let side = min(max(rect.width, rect.height), min(size.width, size.height))
        var x = rect.midX - side / 2
        var y = rect.midY - side / 2
        x = min(max(0, x), size.width - side)
        y = min(max(0, y), size.height - side)
        return CGRect(x: x.rounded(.down), y: y.rounded(.down),
                      width: side.rounded(.down), height: side.rounded(.down))
            .intersection(CGRect(origin: .zero, size: size))
    }

    private nonisolated static func croppedMaskBytes(
        _ mask: PhotoMask, region: CGRect
    ) -> [UInt8] {
        let width = Int(region.width), height = Int(region.height)
        var bytes = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let y = Int(region.minY) + row
            guard y >= 0, y < mask.height else { continue }
            for column in 0..<width {
                let x = Int(region.minX) + column
                guard x >= 0, x < mask.width else { continue }
                bytes[row * width + column] = mask.bytes[y * mask.width + x]
            }
        }
        return bytes
    }
}

// MARK: - Reading a picture the way it was taken

enum PhotoLoader {

    /// Decodes an image file with its orientation already applied.
    ///
    /// `CGImageSourceCreateImageAtIndex` hands back the sensor's pixels and
    /// leaves the EXIF orientation tag in the metadata for someone else to
    /// honour — which is why a raw file from a camera held upright opens on its
    /// side. Every consumer downstream of this (the mask, the compositor, the
    /// models, the saved PNG) works in pixels and has no metadata to consult, so
    /// the rotation has to be baked in here, once, or it is wrong everywhere.
    static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = (properties?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        guard let orientation = CGImagePropertyOrientation(rawValue: raw), orientation != .up else {
            return decoded
        }
        return rotated(decoded, to: orientation)
    }

    static func image(at url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return image(from: data)
    }

    /// Redraws an image with an EXIF orientation applied.
    ///
    /// Core Image rather than a hand-rolled CGContext transform: `oriented` knows
    /// all eight cases including the four mirrored ones, which are the ones
    /// hand-rolled versions get wrong because they are rare enough never to be
    /// tested against.
    static func rotated(_ image: CGImage, to orientation: CGImagePropertyOrientation) -> CGImage {
        let oriented = CIImage(cgImage: image).oriented(orientation)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(oriented, from: oriented.extent) ?? image
    }
}
