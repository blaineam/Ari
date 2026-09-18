//
//  PhotoRestorer.swift
//  Ari
//
//  Taking the scratches, tears and spots out of a scanned photograph.
//
//  Two halves, and the first is the harder one. Inpainting is a solved problem
//  given a mask; producing the mask is the actual work, because nobody wants to
//  paint over every speck on a hundred-year-old print by hand.
//
//  Damage is found by its shape rather than by its brightness, and the way
//  round that was arrived at is instructive. The first attempt compared each
//  pixel to the median of its neighbourhood and called anything far from it
//  damage. That found every scratch and also flagged a quarter of the
//  photograph: clouds, foliage and rock all differ from their local median,
//  because that is what texture IS. Measuring the difference against how
//  varied the neighbourhood already is fixed the texture, and left the other
//  half of the problem — a white scratch over a bright sky differs from the
//  sky by very little, so any test built on "how different is this pixel"
//  has to choose between missing it and repainting the clouds.
//
//  What separates a scratch from the sky is not its brightness but its width.
//  A greyscale opening over a small square removes every bright mark narrower
//  than the square and leaves everything wider exactly where it was, edges
//  included; a closing does the same for dark marks. What they take away is
//  therefore the thin marks themselves, at whatever contrast they happen to
//  have. Each colour channel is searched separately, because a white scratch
//  across a blue or orange sky stands far above it in the channels the sky
//  lacks even where its brightness nearly matches. Texture is thin too, so a
//  mark still has to beat the median response around it; and because scratches
//  run in a line where texture does not, a mark that holds a straight run is
//  allowed a lower threshold and can be followed into the sky where it fades.
//  A mark is then followed out of certainty into doubt: a pixel that only half
//  answers the test counts as damage where it continues damage and not at all
//  on its own, which is what carries a scratch through the places the search
//  cannot see it — above all where two scratches cross, since the crossing is
//  a blob wider than any window and survives every opening.
//
//  Measured against a scratched photograph, this finds 95% of the damage at
//  the normal setting where the old test found 77%, marking around one and a
//  half percent of an undamaged one where the old test marked one and a half.
//
//  The inpainter is fixed at 800×800, which would throw away most of a scan if
//  the result were used directly. So the repaired pixels are used ONLY inside
//  the mask, composited back over the original at full resolution. Everything
//  undamaged stays exactly as scanned. The picture is fitted into that square
//  rather than stretched to it — see fitBox, which is the difference between
//  repairing a long thin selection and smearing it.
//

import Foundation
import CoreML
import CoreGraphics
import CoreVideo
import Accelerate
import VideoToolbox

/// How aggressively to look for damage.
enum RestorationSensitivity: String, CaseIterable, Sendable {
    case light
    case normal
    case heavy

    var label: String {
        switch self {
        case .light: return "Light — obvious specks only"
        case .normal: return "Normal"
        case .heavy: return "Heavy — creases and scratches too"
        }
    }

    /// What the level looks for: thin marks, then wider spots with a
    /// stricter test, because a wide difference is more often the picture.
    var searches: [ThinDamageSearch] {
        switch self {
        case .light:
            return [ThinDamageSearch(side: 5, factor: 9, floor: 20, lineFactor: 6, lineFloor: 12),
                    ThinDamageSearch(side: 11, factor: 14, floor: 34, lineFactor: 0, lineFloor: 0, lineLength: 0)]
        case .normal:
            return [ThinDamageSearch(side: 5, factor: 7, floor: 15, lineFactor: 4, lineFloor: 9),
                    ThinDamageSearch(side: 11, factor: 12, floor: 30, lineFactor: 0, lineFloor: 0, lineLength: 0)]
        case .heavy:
            return [ThinDamageSearch(side: 5, factor: 4, floor: 10, lineFactor: 2, lineFloor: 6),
                    ThinDamageSearch(side: 11, factor: 7, floor: 18, lineFactor: 0, lineFloor: 0, lineLength: 0),
                    ThinDamageSearch(side: 19, factor: 8, floor: 22, lineFactor: 0, lineFloor: 0, lineLength: 0)]
        }
    }

}

private extension UInt8 {
    /// Damage the search is sure of.
    static let certain: UInt8 = 255
    /// A mark that half answers the test: damage only if it continues damage.
    static let possible: UInt8 = 128
}

/// How the thin-mark search is run.
struct ThinDamageSearch: Sendable, Equatable {
    /// The opening's window, in pixels. Bright or dark marks narrower than
    /// this are what it takes away; anything wider is left as picture.
    var side: Int
    /// How many times the local background response a mark must exceed.
    var factor: Int
    /// The least response, in 8-bit levels, worth calling damage at all.
    var floor: Int
    /// The same two tests for marks that run in a line, which texture rarely
    /// does, so a scratch can be followed further into a bright sky than a
    /// speck can be trusted. Only worth its cost for the hairline pass: a
    /// mark wide enough for the later passes is not faint to begin with.
    var lineFactor: Int
    var lineFloor: Int
    /// How long a straight run a mark must hold to count as a line. Zero
    /// leaves the line test out altogether.
    var lineLength: Int = 11
}

actor PhotoRestorer {

    private let model: MLModel
    private let side: Int
    /// The square the model works at.
    nonisolated var inputSide: Int { side }
    private let imageInput: String
    private let maskInput: String
    private let outputName: String

    init?(model: MLModel) {
        let description = model.modelDescription
        guard let output = description.outputDescriptionsByName.first,
              let image = description.inputDescriptionsByName.first(where: {
                  $0.value.imageConstraint != nil && $0.key.lowercased().contains("image")
              }),
              let mask = description.inputDescriptionsByName.first(where: {
                  $0.value.imageConstraint != nil && $0.key.lowercased().contains("mask")
              }),
              let constraint = image.value.imageConstraint
        else { return nil }

        self.model = model
        self.imageInput = image.key
        self.maskInput = mask.key
        self.outputName = output.key
        self.side = constraint.pixelsWide
    }

    static func make(_ descriptor: MediaModel = MediaModelCatalog.inpainter) async throws -> PhotoRestorer {
        let url = try await MediaModelStore.shared.install(descriptor)
        let configuration = MLModelConfiguration()
        // See MediaModel.computeUnits: on the GPU this model peaked around
        // 1.4 GB per prediction, and the Photos extension was killed mid-heal
        // every time.
        configuration.computeUnits = descriptor.computeUnits(memoryConstrained: PhotoCanvas.memoryConstrained)
        let model = try MLModel(contentsOf: url, configuration: configuration)
        guard let restorer = PhotoRestorer(model: model) else {
            throw MediaModelError.compileFailed(
                "\(descriptor.displayName) isn't an image-and-mask inpainting model"
            )
        }
        return restorer
    }

    /// Repairs a photograph, and reports how much of it was judged damaged.
    ///
    /// The fraction is worth returning rather than hiding: if it comes back at
    /// half the picture, the sensitivity is wrong and the honest thing is to
    /// say so rather than hand back a smeared photograph.
    func restore(
        _ image: CGImage,
        sensitivity: RestorationSensitivity = .normal
    ) throws -> (image: CGImage, damagedFraction: Float) {
        guard let rgba = FrameBytes.rgba(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the photograph")
        }

        let mask = Self.damageMask(
            rgba: rgba, width: image.width, height: image.height, sensitivity: sensitivity
        )
        return try inpaint(image, rgba: rgba, mask: mask)
    }

    /// Repairs exactly what is marked, and nothing else.
    ///
    /// The automatic detector above is a guess about where the damage is; when
    /// someone has painted over the crack themselves there is nothing left to
    /// guess, and running the detector anyway would either miss what they
    /// marked or repair things they didn't ask about.
    func restore(_ image: CGImage, mask: [UInt8]) throws -> (image: CGImage, damagedFraction: Float) {
        guard let rgba = FrameBytes.rgba(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the photograph")
        }
        guard mask.count == image.width * image.height else {
            throw MediaEnhancementError.processingFailed("the mask is a different size to the image")
        }
        return try inpaint(image, rgba: rgba, mask: mask)
    }

    /// Where the picture sits inside the model's square input.
    ///
    /// The model takes 800×800 and the picture is whatever shape it is, so one
    /// of the two has to give. Stretching it to fit was the original answer and
    /// it survived as long as the only caller passed a whole photograph, where
    /// a 4:3 squash is mild enough that the repair still lands. Healing a
    /// brushed area crops to the selection first, and a selection drawn along
    /// something long and thin — a leash, a wire, a crease — is a 10:1 crop.
    /// Squashed into a square it is no longer a picture of anything, and what
    /// comes back, stretched out again, is a smear that still traces whatever
    /// was supposed to be gone.
    ///
    /// So it is fitted rather than stretched, and the margins are filled by
    /// repeating the edge pixels. The padding is marked undamaged, so the model
    /// reads it as context and never repaints it, and it is cropped off before
    /// anything is composited back.
    private func fitBox(width: Int, height: Int) -> CGRect {
        let scale = Double(side) / Double(max(width, height))
        let fitWidth = max(1, min(side, Int((Double(width) * scale).rounded())))
        let fitHeight = max(1, min(side, Int((Double(height) * scale).rounded())))
        return CGRect(
            x: (side - fitWidth) / 2, y: (side - fitHeight) / 2,
            width: fitWidth, height: fitHeight
        )
    }

    /// The mask in the model's geometry.
    ///
    /// Kept binary: a smooth resample turns a hard edge into a gradient, and
    /// the inpainter reads grey as "partly damaged", which leaves a halo
    /// exactly where the repair should be cleanest. But not sampled either — a
    /// target pixel is damaged if ANY source pixel under it is. Sampling one
    /// source pixel each skipped whole rows and columns, so a hairline scratch
    /// lost most of its mask; the inpainter took what was left of the scratch
    /// for real content and painted it straight back in. The margins stay
    /// zero — undamaged.
    static func paddedMask(_ mask: [UInt8], width: Int, height: Int, fit: CGRect, side: Int) -> [UInt8] {
        let fitWidth = Int(fit.width), fitHeight = Int(fit.height)
        let offsetX = Int(fit.minX), offsetY = Int(fit.minY)
        var padded = [UInt8](repeating: 0, count: side * side)
        for y in 0..<fitHeight {
            let rowStart = min(height - 1, y * height / fitHeight)
            // Rounded up: a source pixel only partly under this one counts.
            let rowEnd = max(rowStart + 1, min(height, ((y + 1) * height + fitHeight - 1) / fitHeight))
            for x in 0..<fitWidth {
                let columnStart = min(width - 1, x * width / fitWidth)
                let columnEnd = max(columnStart + 1, min(width, ((x + 1) * width + fitWidth - 1) / fitWidth))
                var damaged = false
                search: for sourceY in rowStart..<rowEnd {
                    for sourceX in columnStart..<columnEnd where mask[sourceY * width + sourceX] > 127 {
                        damaged = true
                        break search
                    }
                }
                if damaged { padded[(y + offsetY) * side + (x + offsetX)] = 255 }
            }
        }
        // Grown by a pixel at this scale too. Shrinking the picture smears a
        // thin scratch a pixel wider than its mask, and the inpainter, seeing
        // that faint edge on both sides of the hole, continues the scratch
        // straight through it.
        var grown = padded
        for y in 0..<side {
            for x in 0..<side where padded[y * side + x] == 255 {
                for dy in -1...1 {
                    let ny = y + dy
                    guard ny >= offsetY, ny < offsetY + fitHeight else { continue }
                    for dx in -1...1 {
                        let nx = x + dx
                        guard nx >= offsetX, nx < offsetX + fitWidth else { continue }
                        grown[ny * side + nx] = 255
                    }
                }
            }
        }
        return grown
    }

    private func inpaint(
        _ image: CGImage, rgba: [UInt8], mask: [UInt8]
    ) throws -> (image: CGImage, damagedFraction: Float) {
        let width = image.width, height = image.height
        let damaged = Float(mask.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }) / Float(width * height)
        guard damaged > 0.00001 else { return (image, 0) }

        let fit = fitBox(width: width, height: height)
        let fitWidth = Int(fit.width), fitHeight = Int(fit.height)
        let offsetX = Int(fit.minX), offsetY = Int(fit.minY)

        guard let fitted = FrameBytes.resized(image, toWidth: fitWidth, height: fitHeight),
              let fittedBytes = FrameBytes.rgba(from: fitted)
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the inpainter's inputs")
        }

        // The picture centred in the square, the margins holding the nearest
        // edge pixel repeated outwards.
        var padded = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            let sourceY = min(fitHeight - 1, max(0, y - offsetY))
            for x in 0..<side {
                let sourceX = min(fitWidth - 1, max(0, x - offsetX))
                let source = (sourceY * fitWidth + sourceX) * 4
                let destination = (y * side + x) * 4
                padded[destination] = fittedBytes[source]
                padded[destination + 1] = fittedBytes[source + 1]
                padded[destination + 2] = fittedBytes[source + 2]
                padded[destination + 3] = 255
            }
        }

        let paddedMask = Self.paddedMask(mask, width: width, height: height, fit: fit, side: side)

        guard let squared = FrameBytes.image(fromRGBA: padded, width: side, height: side),
              let imageBuffer = FrameBytes.bgraBuffer(from: squared, side: side),
              let maskBuffer = FrameBytes.grayBuffer(
                from: paddedMask, width: side, height: side, side: side
              )
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the inpainter's inputs")
        }

        let features = try MLDictionaryFeatureProvider(dictionary: [
            imageInput: MLFeatureValue(pixelBuffer: imageBuffer),
            maskInput: MLFeatureValue(pixelBuffer: maskBuffer)
        ])
        let prediction = try model.prediction(from: features)
        guard let repairedBuffer = prediction.featureValue(for: outputName)?.imageBufferValue,
              let repaired = FrameBytes.image(from: repairedBuffer),
              let trimmed = repaired.cropping(to: fit),
              let repairedFull = FrameBytes.resized(trimmed, toWidth: width, height: height),
              let repairedBytes = FrameBytes.rgba(from: repairedFull)
        else {
            throw MediaEnhancementError.processingFailed("the inpainter returned nothing usable")
        }

        // Only the damage is replaced. Everything else is the scan, untouched
        // at its own resolution — which is the difference between repairing a
        // photograph and re-rendering it at 800 pixels.
        var merged = rgba
        for index in 0..<(width * height) where mask[index] > 127 {
            for channel in 0..<3 {
                merged[index * 4 + channel] = repairedBytes[index * 4 + channel]
            }
        }
        guard let result = FrameBytes.image(fromRGBA: merged, width: width, height: height) else {
            throw MediaEnhancementError.processingFailed("couldn't assemble the repair")
        }
        return (result, damaged)
    }

    // MARK: Finding the damage

    /// Marks what the picture cannot account for: scratches, creases, hairs,
    /// dust and spots.
    ///
    /// Each level runs the search below at two or three window sizes, from
    /// hairline up to spots several pixels across, and marks anything any of
    /// them finds. The wider the mark, the stricter the test it has to pass:
    /// a broad difference from the surroundings is usually the photograph
    /// having something in it, and repairing that is worse than leaving it.
    static func damageMask(
        rgba: [UInt8], width: Int, height: Int, sensitivity: RestorationSensitivity
    ) -> [UInt8] {
        let count = width * height
        var mask = [UInt8](repeating: 0, count: count)
        for search in sensitivity.searches {
            let found = thinDamageMask(rgba: rgba, width: width, height: height, search: search)
            for index in 0..<count where found[index] > mask[index] { mask[index] = found[index] }
        }

        // Follow each mark out of certainty into doubt, but only a few pixels. Where two scratches cross, the crossing is a blob
        // wider than any window above and survives every opening, so the arms
        // are found and the junction between them is not; the same happens
        // wherever a scratch thickens or runs over something busy. A mark that
        // only half answers the test is damage if it continues damage, and
        // nothing at all on its own, which is what keeps this from spreading
        // into texture: every promoted pixel is reached from a certain one.
        hysteresis(&mask, width: width, height: height, reach: 8)

        // Close the short gaps left over. A crossing that fades below even the
        // weaker test leaves the two arms separately marked; a closing bridges
        // a few pixels between them without growing either.
        mask = close(mask, width: width, height: height, reach: 3)

        // Grow the mask by a pixel. An inpainter given a mask that stops exactly
        // at the scratch has to blend against the scratch's own soft edge, and
        // leaves a ghost of it behind.
        return dilate(mask, width: width, height: height)
    }

    /// Promotes `possible` pixels that are reachable from a `certain` one,
    /// within `reach` steps, and clears the rest.
    private static func hysteresis(_ mask: inout [UInt8], width: Int, height: Int, reach: Int) {
        var distance = [UInt8](repeating: 0, count: mask.count)
        var frontier: [Int] = []
        for index in 0..<mask.count where mask[index] == .certain { frontier.append(index) }

        var step = 0
        while step < reach, !frontier.isEmpty {
            step += 1
            var next: [Int] = []
            for index in frontier {
                let x = index % width, y = index / width
                for dy in -1...1 {
                    let sy = y + dy
                    guard sy >= 0, sy < height else { continue }
                    for dx in -1...1 {
                        let sx = x + dx
                        guard sx >= 0, sx < width else { continue }
                        let neighbour = sy * width + sx
                        guard mask[neighbour] == .possible, distance[neighbour] == 0 else { continue }
                        distance[neighbour] = UInt8(step)
                        next.append(neighbour)
                    }
                }
            }
            frontier = next
        }

        for index in 0..<mask.count where mask[index] == .possible {
            mask[index] = distance[index] == 0 ? 0 : .certain
        }
    }

    /// Fills gaps narrower than `reach` between marked pixels.
    private static func close(_ mask: [UInt8], width: Int, height: Int, reach: Int) -> [UInt8] {
        let grown = rankFilter(mask, width: width, height: height, reach: reach, keepMax: true)
        return rankFilter(grown, width: width, height: height, reach: reach, keepMax: false)
    }

    /// Marks bright and dark marks narrower than the search's window:
    /// scratches, hairlines, creases, dust and spots — `certain` where the
    /// mark answers the test outright, `possible` where it half does.
    ///
    /// A greyscale opening (erode, then dilate) over a small square removes
    /// every bright structure narrower than the square and leaves everything
    /// wider, edges included, where it was; a closing does the same for dark
    /// ones. What they take away is therefore exactly the thin marks, whatever
    /// their brightness relative to the neighbourhood's median, and a hairline
    /// does not need to stand out from the sky's luminance, only from its
    /// shape. Each colour channel is searched on its own, because a white
    /// scratch across a blue or orange sky is far brighter than the sky in the
    /// channels the sky lacks, even where its luminance nearly matches.
    ///
    /// Texture takes things away too: foliage and gravel are full of specks
    /// narrower than the square. So a mark is judged against the median
    /// response around it, which a line crossing the window cannot move,
    /// while dense texture raises it everywhere.
    static func thinDamageMask(
        rgba: [UInt8], width: Int, height: Int, search: ThinDamageSearch
    ) -> [UInt8] {
        let count = width * height
        guard count > 0, rgba.count >= count * 4 else { return [UInt8](repeating: 0, count: count) }
        let reach = max(1, search.side / 2)
        var response = [UInt8](repeating: 0, count: count)
        var channel = [UInt8](repeating: 0, count: count)

        for offset in 0..<3 {
            for index in 0..<count { channel[index] = rgba[index * 4 + offset] }
            let opened = rankFilter(rankFilter(channel, width: width, height: height, reach: reach, keepMax: false),
                                    width: width, height: height, reach: reach, keepMax: true)
            let closed = rankFilter(rankFilter(channel, width: width, height: height, reach: reach, keepMax: true),
                                    width: width, height: height, reach: reach, keepMax: false)
            for index in 0..<count {
                let value = Int(channel[index])
                // An opening never exceeds the picture and a closing never
                // falls below it, so both differences are non-negative.
                let bright = value - Int(opened[index])
                let dark = Int(closed[index]) - value
                let strongest = UInt8(clamping: max(bright, dark))
                if strongest > response[index] { response[index] = strongest }
            }
        }

        // Wide enough that a diagonal mark of this pass's width, soft edges
        // and all, still covers well under half of it — a mark that fills its
        // own window raises the very median that is meant to judge it.
        let traceFloor = max(4, search.lineFloor / 2)
        let groundReach = min(12, max(8, search.side))
        let background = medianFilter(response, width: width, height: height, reach: groundReach)
        let lines = search.lineLength > 0
            ? lineResponse(response, width: width, height: height, length: search.lineLength)
            : []
        // Ridged texture — sand ripples, bark, water — runs in lines too, but
        // everywhere at once; a scratch crosses a window and covers little of it.
        let lineGround = lines.isEmpty
            ? []
            : medianFilter(lines, width: width, height: height, reach: groundReach)
        var mask = [UInt8](repeating: 0, count: count)
        // Five eighths of the demand, for marks that only count if they turn
        // out to continue something already certain. See `damageMask`.
        let weakFloor = max(traceFloor, (search.floor * 5) / 8)
        let weakFactor = max(2, (search.factor * 5) / 8)
        for index in 0..<count {
            let value = Int(response[index])
            // A background of zero is a perfectly flat patch, where the floor
            // alone decides; one level of response is ordinary sensor noise.
            let ground = max(Int(background[index]), 2)
            if value >= search.floor, value > search.factor * ground {
                mask[index] = .certain
            } else if !lines.isEmpty, value >= traceFloor,
                      Int(lines[index]) >= search.lineFloor,
                      Int(lines[index]) > search.lineFactor * max(Int(lineGround[index]), ground) {
                mask[index] = .certain
            } else if value >= weakFloor, value > weakFactor * ground {
                mask[index] = .possible
            }
        }
        return mask
    }

    /// How strongly each point belongs to a straight run of response.
    ///
    /// An opening along a short line keeps what fills that whole line and
    /// drops everything shorter, so openings over a set of directions keep
    /// scratches, creases and hairs at any angle and drop the specks texture
    /// is made of. The response is thickened by a pixel
    /// first: a one-pixel scratch at an angle between two of the directions
    /// steps off a straight run of pixels, and would otherwise be dropped with
    /// the texture.
    private static func lineResponse(
        _ response: [UInt8], width: Int, height: Int, length: Int
    ) -> [UInt8] {
        let thick = rankFilter(response, width: width, height: height, reach: 1, keepMax: true)
        let reach = max(1, length / 2)
        var strongest = [UInt8](repeating: 0, count: response.count)
        let directions = 8
        func opening(_ step: Int) -> [UInt8] {
            let angle = Double(step) * .pi / Double(directions)
            var offsets: [(Int, Int)] = []
            for k in -reach...reach {
                let offset = (Int((Double(k) * cos(angle)).rounded()), Int((Double(k) * sin(angle)).rounded()))
                if offsets.last.map({ $0 != offset }) ?? true { offsets.append(offset) }
            }
            let eroded = lineFilter(thick, width: width, height: height, offsets: offsets, keepMax: false)
            return lineFilter(eroded, width: width, height: height, offsets: offsets, keepMax: true)
        }
        // Each direction is taken with the one across it: a line fills one
        // and not the other, where a blob or a patch of texture fills both.
        for step in 0..<(directions / 2) {
            let along = opening(step)
            let across = opening(step + directions / 2)
            for index in 0..<strongest.count {
                let difference = UInt8(abs(Int(along[index]) - Int(across[index])))
                if difference > strongest[index] { strongest[index] = difference }
            }
        }
        return strongest
    }

    /// Minimum or maximum along a set of offsets. Samples past the edge are
    /// left out, so a line running off the picture is judged on what is left.
    private static func lineFilter(
        _ source: [UInt8], width: Int, height: Int, offsets: [(Int, Int)], keepMax: Bool
    ) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: source.count)
        source.withUnsafeBufferPointer { src in
            result.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    for x in 0..<width {
                        var best: UInt8 = keepMax ? 0 : 255
                        for (dx, dy) in offsets {
                            let sx = x + dx, sy = y + dy
                            guard sx >= 0, sx < width, sy >= 0, sy < height else { continue }
                            let value = src[sy * width + sx]
                            if keepMax ? value > best : value < best { best = value }
                        }
                        out[y * width + x] = best
                    }
                }
            }
        }
        return result
    }

    /// Minimum or maximum over a square, run as two one-dimensional passes.
    private static func rankFilter(
        _ source: [UInt8], width: Int, height: Int, reach: Int, keepMax: Bool
    ) -> [UInt8] {
        var across = [UInt8](repeating: 0, count: source.count)
        source.withUnsafeBufferPointer { src in
            across.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let row = y * width
                    for x in 0..<width {
                        var best = src[row + x]
                        for sx in max(0, x - reach)...min(width - 1, x + reach) {
                            let value = src[row + sx]
                            if keepMax ? value > best : value < best { best = value }
                        }
                        out[row + x] = best
                    }
                }
            }
        }
        var result = [UInt8](repeating: 0, count: source.count)
        across.withUnsafeBufferPointer { src in
            result.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let low = max(0, y - reach), high = min(height - 1, y + reach)
                    for x in 0..<width {
                        var best = src[y * width + x]
                        for sy in low...high {
                            let value = src[sy * width + x]
                            if keepMax ? value > best : value < best { best = value }
                        }
                        out[y * width + x] = best
                    }
                }
            }
        }
        return result
    }

    /// Median over a square, from a histogram that slides along each row.
    private static func medianFilter(_ source: [UInt8], width: Int, height: Int, reach: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: source.count)
        var histogram = [Int](repeating: 0, count: 256)
        source.withUnsafeBufferPointer { src in
            result.withUnsafeMutableBufferPointer { out in
                histogram.withUnsafeMutableBufferPointer { bins in
                    for y in 0..<height {
                        for level in 0..<256 { bins[level] = 0 }
                        let low = max(0, y - reach), high = min(height - 1, y + reach)
                        var total = 0
                        for x in 0...min(width - 1, reach) {
                            for sy in low...high { bins[Int(src[sy * width + x])] += 1 }
                            total += high - low + 1
                        }
                        for x in 0..<width {
                            if x > 0 {
                                let entering = x + reach
                                if entering < width {
                                    for sy in low...high { bins[Int(src[sy * width + entering])] += 1 }
                                    total += high - low + 1
                                }
                                let leaving = x - reach - 1
                                if leaving >= 0 {
                                    for sy in low...high { bins[Int(src[sy * width + leaving])] -= 1 }
                                    total -= high - low + 1
                                }
                            }
                            // Responses sit near zero almost everywhere, so
                            // counting up from the bottom stops early.
                            let half = total / 2
                            var seen = 0, level = 0
                            while level < 255 {
                                seen += bins[level]
                                if seen > half { break }
                                level += 1
                            }
                            out[y * width + x] = UInt8(level)
                        }
                    }
                }
            }
        }
        return result
    }

    private static func dilate(_ mask: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = mask
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] > 127 {
                for dy in -1...1 {
                    let sy = y + dy
                    guard sy >= 0, sy < height else { continue }
                    for dx in -1...1 {
                        let sx = x + dx
                        guard sx >= 0, sx < width else { continue }
                        out[sy * width + sx] = 255
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Byte wrangling

enum FrameBytes {

    static func rgba(from image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    static func image(fromRGBA bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        var copy = bytes
        return CGContext(
            data: &copy, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }

    static func resized(_ image: CGImage, to side: Int) -> CGImage? {
        resized(image, toWidth: side, height: side)
    }

    static func resized(_ image: CGImage, toWidth width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func bgraBuffer(from image: CGImage, side: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return buffer
    }

    /// The mask at the model's size, kept binary.
    ///
    /// Nearest neighbour on purpose: a smooth resample turns a hard edge into a
    /// gradient, and the inpainter reads grey as "partly damaged", which leaves
    /// a halo exactly where the repair should be cleanest.
    static func grayBuffer(
        from mask: [UInt8], width: Int, height: Int, side: Int
    ) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, side, side, kCVPixelFormatType_OneComponent8, nil, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let pointer = base.bindMemory(to: UInt8.self, capacity: stride * side)

        for y in 0..<side {
            let sourceY = min(height - 1, y * height / side)
            for x in 0..<side {
                let sourceX = min(width - 1, x * width / side)
                pointer[y * stride + x] = mask[sourceY * width + sourceX]
            }
        }
        return buffer
    }

    static func image(from buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }
}
