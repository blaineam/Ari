//
//  InvisibleWatermark.swift
//  Ari
//
//  A mark that says "this came out of a generator", carried by the pixels.
//
//  Metadata is the wrong place for this: a re-save strips it, and anything that
//  can be removed by accident cannot be relied on when it matters. So the mark
//  goes into the image itself, in the frequency domain, where a re-encode is
//  least likely to destroy it.
//
//  Three things decide the design, and all three were measured rather than
//  assumed:
//
//  1. Flat blocks are skipped ENTIRELY, not written to faintly. Every visible
//     artefact the earlier schemes produced lived in blocks that were flat
//     before marking — up to 52 levels of blotching on flat-fill art — and
//     those same blocks are the worst carriers, since nothing masks the change
//     and a re-encode quantises it away first. Spending budget there bought
//     visibility and no robustness. A block now carries a bit only if it has
//     the texture to hide one.
//
//  2. The amplitude is a fraction of JPEG's luminance quantisation table.
//     That table and visual sensitivity derive from the same contrast
//     sensitivity function, so one number serves both as a just-noticeable
//     difference estimate and as "what a JPEG of this quality preserves".
//     Invisibility and compression survival stop pulling in opposite
//     directions.
//
//  3. The carrier is quantisation index modulation — each coefficient is
//     snapped onto an even or odd lattice point — so the picture's own content
//     drops out of the decision entirely. Additive embedding cannot do that;
//     there the host image is the dominant interference, which is what forced
//     the earlier schemes to shout.
//
//  What it does NOT do is survive being resized, and that is a property of the
//  signal rather than a gap in the code. Surviving a resample needs energy at
//  coarse spatial scales, and coarse energy cannot be confined to textured
//  regions — which is precisely what made the previous resize layer the
//  visible one. Four approaches were measured and all failed; see
//  `docs` in the project memory. Cropping and re-compression are covered.
//
//  What this is not: a signature. It shows a picture carries Ari's mark; it
//  does not prove who made it, and anyone who knows the scheme can write one.
//  It answers "was this generated" honestly and claims nothing further.
//

import Foundation
import CoreGraphics
import ImageIO

/// The 64 bits a marked picture carries.
///
/// Current form is 16 bits of magic, 16 of identifier and a 32-bit CRC. The
/// checksum is the point: the previous payload was a magic word followed by 32
/// unchecked identifier bits, so a marginal reading returned a plausible WRONG
/// identifier at a confidence indistinguishable from a correct one — measured
/// at 0.86 against legitimate reads at 0.89. No threshold separates those. A
/// checksum does, and it rejects every single-bit corruption.
///
/// 48 of the 64 bits are validation, which is what lets the detector try
/// thousands of geometric hypotheses and still essentially never accept noise.
struct WatermarkPayload: Equatable, Sendable {
    /// Identifies the scheme and tells a detector it has found a real mark
    /// rather than noise that happened to correlate.
    static let magic: UInt16 = 0xA21C

    /// Distinguishes one marked image from another without identifying anyone.
    ///
    /// Only the low 16 bits travel in the current payload; the rest of the
    /// budget went to the checksum, which is worth more than a wider space of
    /// identifiers that could not be trusted. Two consequences worth stating
    /// rather than discovering: anything above 0xFFFF handed to this is
    /// dropped, and with 65,536 values two pictures start being likely to
    /// share one in the low hundreds. It identifies a picture, it does not
    /// count them.
    var identifier: UInt32

    /// The payload earlier builds wrote: a 32-bit magic word and 32 unchecked
    /// bits. Those identifiers really are 32 bits wide, which is why this
    /// property stays `UInt32` — the current payload spends the other 16 on a
    /// checksum and keeps only the low half.
    static let legacyMagic: UInt32 = 0x4152_4931  // "ARI1"

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    var bits: [Bool] {
        let head: [UInt8] = [
            UInt8(Self.magic >> 8), UInt8(Self.magic & 0xFF),
            UInt8((identifier >> 8) & 0xFF), UInt8(identifier & 0xFF),
        ]
        let crc = Self.crc32(head)
        var out = [Bool]()
        out.reserveCapacity(64)
        for byte in head { for i in (0..<8).reversed() { out.append((byte >> i) & 1 == 1) } }
        for i in (0..<32).reversed() { out.append((crc >> UInt32(i)) & 1 == 1) }
        return out
    }

    /// nil unless the magic matches AND the checksum agrees.
    static func from(bits: [Bool]) -> WatermarkPayload? {
        guard bits.count >= 64 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        for i in 0..<32 where bits[i] { bytes[i / 8] |= UInt8(1 << (7 - (i % 8))) }
        guard (UInt16(bytes[0]) << 8) | UInt16(bytes[1]) == magic else { return nil }
        var crc: UInt32 = 0
        for i in 32..<64 { crc = (crc << 1) | (bits[i] ? 1 : 0) }
        guard crc == crc32(bytes) else { return nil }
        return WatermarkPayload(identifier: (UInt32(bytes[2]) << 8) | UInt32(bytes[3]))
    }

    /// How the mark was written up to 7.1.10 build 751, kept so pictures
    /// already in the wild keep verifying.
    var legacyBits: [Bool] {
        (0..<32).map { (Self.legacyMagic >> (31 - $0)) & 1 == 1 }
            + (0..<32).map { (identifier >> (31 - $0)) & 1 == 1 }
    }

    static func from(legacyBits bits: [Bool]) -> WatermarkPayload? {
        guard bits.count >= 64 else { return nil }
        var magic: UInt32 = 0
        for index in 0..<32 { magic = (magic << 1) | (bits[index] ? 1 : 0) }
        guard magic == legacyMagic else { return nil }
        var identifier: UInt32 = 0
        for index in 32..<64 { identifier = (identifier << 1) | (bits[index] ? 1 : 0) }
        return WatermarkPayload(identifier: identifier)
    }
}

/// What a detector found, and how.
///
/// Which reader answered is worth reporting rather than hiding: it says what
/// has been done to the picture since it was made, and which build made it.
struct WatermarkReading {
    enum Kind: String {
        /// The current scheme.
        case tiled = "tiled"
        /// The block mark of 7.1.10 builds up to 751, numbered by coordinates.
        case legacyBlock = "legacy-block"
        /// The 7.1.9 block mark, numbered by raster order.
        case legacyRaster = "legacy-raster"
        /// The resolution-normalised mark of 7.1.10 builds up to 751.
        case legacyScale = "legacy-scale"
    }

    var payload: WatermarkPayload
    /// 1 means every carrier agreed, 0.5 is a coin toss.
    var confidence: Float
    var kind: Kind
    /// True when the picture had to be re-aligned to read it, which is what a
    /// crop looks like from here.
    var wasRealigned: Bool
    /// Share of the 64 payload positions that had any carrier behind them. On
    /// a picture with very little texture this is what "best effort" means,
    /// and it is reported rather than hidden.
    var coverage: Float
}

enum InvisibleWatermark {

    static let bitCount = 64
    private static let block = 8

    /// Blocks per tile edge. Four rather than eight because coverage, not code
    /// rate, is what defeats sparse-texture art: with an eight-block tile a
    /// picture whose texture is clustered left 15 of 64 payload positions with
    /// no carrier at all, and no amount of amplitude fixes a bit with no
    /// evidence behind it. A region now has to span four blocks, not eight.
    private static let tile = 4

    /// Each eligible block carries four bits, one per group of carrier
    /// coefficients — so sixteen positions times four groups is the same 64
    /// chips, and every eligible block feeds four positions instead of one.
    private static let groups = 4

    /// The step as a fraction of the JND table. One means "about the
    /// quantisation step a JPEG at quality 50 would use", which is the point
    /// at which the mark survives that re-encode.
    private static let alpha: Float = 1.0

    /// Below this a block has nothing to hide a change behind, and is left
    /// untouched.
    private static let minTexture: Float = 6

    /// JPEG's luminance quantisation table, used as a just-noticeable
    /// difference proxy.
    private static let jnd: [Float] = [
        16, 11, 10, 16, 24, 40, 51, 61,
        12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56,
        14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77,
        24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101,
        72, 92, 95, 98, 112, 100, 103, 99,
    ]

    /// The mid band, split into four interleaved groups so each group samples
    /// the whole band rather than one corner of it. Low enough to survive a
    /// re-encode, high enough not to be where visible structure lives.
    private static let carrierGroups: [[Int]] = {
        var band: [Int] = []
        for v in 0..<8 {
            for u in 0..<8 where (u + v) >= 3 && (u + v) <= 6 { band.append(v * 8 + u) }
        }
        var g = [[Int]](repeating: [], count: groups)
        for (i, k) in band.enumerated() { g[i % groups].append(k) }
        return g
    }()

    /// Coefficients the step size is derived from — deliberately NOT the
    /// carriers.
    ///
    /// An earlier version scaled the step by local texture measured on the
    /// carriers themselves, and it desynchronised everything: embedding changes
    /// the texture, so the detector computed a different step and read the
    /// wrong lattice. The only content dependence that survives a crop or a
    /// re-encode is the binary in-or-out, and a block near that threshold
    /// flipping costs one carrier, which the vote absorbs.
    private static let gauges: [Int] = [1, 8, 2, 9, 16]

    /// The two mid-frequency coefficients the legacy readers compare.
    private static let legacyFirst = (u: 3, v: 1)
    private static let legacySecond = (u: 1, v: 3)
    private static let legacyStrength: Float = 16
    private static let canonicalShortSide = 256

    /// Agreement at which there is nothing left to look for, so the rest of
    /// the search is skipped. Not an accept/reject threshold — the checksum
    /// decides that — only about stopping early.
    private static let certainty: Float = 0.98

    /// Whether newly generated pictures are marked. On by default: a mark
    /// nobody remembers to enable is a mark that isn't there when it matters.
    static let settingsKey = "Watermark_GeneratedImages"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: settingsKey) as? Bool ?? true
    }

    // MARK: Entry points

    /// Marks encoded image data on its way to disk, or hands it back unchanged.
    ///
    /// Never fails a generation: an image that couldn't be marked — one smaller
    /// than a block, an encoder that declined, a picture with no texture at all
    /// — is still the image the user asked for, and losing it to a provenance
    /// feature would be the wrong trade entirely.
    static func markIfEnabled(_ encoded: Data, identifier: UInt32? = nil) -> Data {
        guard isEnabled,
              let source = CGImageSourceCreateWithData(encoded as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return encoded }
        // Idempotent, so every path that produces a picture can call this
        // without knowing whether an earlier one already did.
        guard detect(in: image) == nil else { return encoded }
        guard let marked = embed(
                WatermarkPayload(identifier: identifier ?? UInt32.random(in: 1...0xFFFF)),
                into: image
              ),
              let data = marked.drawThingsPNGData()
        else { return encoded }
        return data
    }

    /// Whether `encoded` is PNG, by its signature.
    static func isPNG(_ encoded: Data) -> Bool {
        encoded.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    /// A marked copy of a stored picture, in the temporary directory, for an
    /// export path that would otherwise hand out the stored file itself.
    ///
    /// The stored file is never rewritten: a conversation's copy is the record
    /// of what the model produced. Marking each copy as it leaves is also the
    /// only thing that can give provenance to pictures made before any of this
    /// existed.
    static func markedCopyForExport(of url: URL) -> URL? {
        guard isEnabled, let original = try? Data(contentsOf: url) else { return nil }
        let marked = markIfEnabled(original)
        guard marked != original else { return nil }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString)_\(url.lastPathComponent)")
        guard (try? marked.write(to: copy, options: [.atomic])) != nil else { return nil }
        return copy
    }

    // MARK: Embedding

    static func embed(_ payload: WatermarkPayload, into image: CGImage) -> CGImage? {
        guard var pixels = Pixels(image) else { return nil }

        // Decline before touching anything if the picture cannot carry a mark
        // the detector would accept. A picture of almost entirely flat colour
        // has a handful of eligible blocks scattered across far fewer than the
        // 64 payload positions, and writing into them would alter the picture
        // for a mark that can never be read. Best effort has to include
        // admitting when the effort is futile.
        guard coverage(pixels.lumaPlane(), pixels.width, pixels.height) > minimumCoverage else {
            return nil
        }

        let bits = payload.bits
        pixels.forEachBlock { blockX, blockY, luma in
            var coefficients = dct(luma)
            guard eligible(coefficients) else { return luma }
            for group in 0..<groups {
                let bit = bits[slot(blockX, blockY, group)]
                for k in carrierGroups[group] {
                    coefficients[k] = quantise(
                        coefficients[k], step: step(k), bit: chip(k) ? bit : !bit
                    )
                }
            }
            return inverseDCT(coefficients)
        }
        return pixels.image()
    }

    /// Payload positions that have at least one eligible block behind them.
    private static func coverage(_ plane: [Float], _ width: Int, _ height: Int) -> Int {
        var seen = [Bool](repeating: false, count: bitCount)
        var blockY = 0
        while blockY + block <= height {
            var blockX = 0
            while blockX + block <= width {
                if eligible(plane, width, atX: blockX, y: blockY) {
                    for group in 0..<groups {
                        seen[slot(blockX / block, blockY / block, group)] = true
                    }
                }
                blockX += block
            }
            blockY += block
        }
        return seen.filter { $0 }.count
    }

    /// A reading needs evidence behind most of the payload; below this the
    /// remaining bits are guesses and the checksum would only reject them
    /// after the work.
    private static let minimumCoverage = 48

    /// Which of the 64 chips a block at these block coordinates carries for a
    /// given coefficient group.
    private static func slot(_ x: Int, _ y: Int, _ group: Int) -> Int {
        (((y % tile) * tile) + (x % tile)) * groups + group
    }

    private static func eligible(_ coefficients: [Float]) -> Bool {
        var energy: Float = 0
        for k in gauges { energy += abs(coefficients[k]) }
        return energy / Float(gauges.count) >= minTexture
    }

    /// The gauge coefficients computed straight from pixels, so a block can be
    /// rejected without paying for a full transform. On flat art most blocks
    /// are rejected, and the whole-DCT cost was dominating detection.
    private static let gaugeKernels: [[Float]] = gauges.map { k in
        let u = k % 8, v = k / 8
        var kernel = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for column in 0..<8 {
                kernel[row * 8 + column] = basis[v * 8 + row] * basis[u * 8 + column]
            }
        }
        return kernel
    }

    private static func eligible(_ plane: [Float], _ width: Int, atX x: Int, y: Int) -> Bool {
        var energy: Float = 0
        for kernel in gaugeKernels {
            var sum: Float = 0
            for row in 0..<8 {
                let start = (y + row) * width + x
                for column in 0..<8 { sum += plane[start + column] * kernel[row * 8 + column] }
            }
            energy += abs(sum)
        }
        return energy / Float(gauges.count) >= minTexture
    }

    private static func step(_ k: Int) -> Float { max(1, alpha * jnd[k]) }

    /// Keyed by the coefficient ALONE, never by the payload position.
    ///
    /// The detector does not know which position a block carries until it has
    /// resolved the crop phase, so a position-keyed chip is unrecoverable: it
    /// reads perfectly on an untouched picture, where the two happen to agree,
    /// and turns to noise the moment anything shifts.
    /// Deliberately 32-bit, with no operation a browser cannot reproduce
    /// exactly. The website runs the same detector, and a hash that differed
    /// in one bit between the two would flip chip signs and make every reading
    /// disagree — silently, since both sides would look internally consistent.
    private static func chip(_ k: Int) -> Bool {
        var h = UInt32(truncatingIfNeeded: k &* 0x1656_67B1 &+ 0x9E37_79B9)
        h ^= h >> 15
        h = h &* 0x2545_F491
        h ^= h >> 13
        return (h & 1) == 0
    }

    private static func quantise(_ value: Float, step: Float, bit: Bool) -> Float {
        let offset: Float = bit ? step / 2 : 0
        return (((value - offset) / step).rounded()) * step + offset
    }

    /// Positive means the coefficient sits nearer the "1" lattice.
    private static func soft(_ value: Float, step: Float) -> Float {
        let r = value / step
        let frac = r - r.rounded(.down)
        return min(frac, 1 - frac) - abs(frac - 0.5)
    }

    // MARK: Detection

    /// Agreement at which a magic-only reader may answer on its own.
    ///
    /// The legacy payloads have no checksum, so letting one of them short-
    /// circuit means trusting a 32-bit magic word alone — and two of those
    /// readers try four thousand alignments apiece, so the exposure is about
    /// 10^-6 a picture rather than the 2^-32 a single pass would give. A
    /// genuine legacy mark reads between 0.94 and 1.00; requiring that as well
    /// as the magic word puts it back out of reach. A degraded one that falls
    /// short is not lost, it simply goes on to be weighed against the others.
    private static let legacyCertainty: Float = 0.9

    /// The payload if a mark is there, plus how clearly and by which reader.
    ///
    /// Cheapest reader first, which is also the opposite of the obvious order.
    /// The tiled reader is the current scheme, but it is the expensive one:
    /// when it finds nothing it has exhausted all 64 grid alignments at a full
    /// transform per block, and it was running first, so every picture made by
    /// an older build paid that bill in full before the reader that could
    /// actually read it got a turn — eight seconds in the browser to recognise
    /// a mark that was plainly there. The legacy readers together cost about
    /// 33 ms, against 438 ms for one failing tiled pass.
    static func detect(in image: CGImage) -> WatermarkReading? {
        guard let pixels = Pixels(image) else { return nil }
        let plane = pixels.lumaPlane()
        let width = pixels.width, height = pixels.height

        // One raster-order pass, no search at all.
        let raster = readLegacyRasterMark(plane, width, height)
        if let raster, raster.confidence >= legacyCertainty { return raster }
        // A full-size search, but on one cheap kernel per block. It comes
        // before the scale reader despite costing ten times as much, because
        // builds 750 and 751 wrote BOTH marks: a picture carrying both is
        // read correctly by either, but answering with the scale one would
        // tell the reader it had been resized when it has not.
        let block = readLegacyBlockMark(plane, width, height)
        if let block, block.confidence >= legacyCertainty { return block }
        // A search, but over a plane normalised to 256 on its short side —
        // which is the only one of these that survives an actual resize.
        let scale = readLegacyScaleMark(plane, width, height)
        if let scale, scale.confidence >= legacyCertainty { return scale }

        // Computed once. It used to be evaluated twice — once to test for an
        // early answer and again to be weighed with the rest — which doubled
        // the cost of every picture it could not resolve outright.
        let tiled = readTiled(plane, width, height)
        return [tiled, raster, scale, block]
            .compactMap { $0 }
            .max { $0.confidence < $1.confidence }
    }

    /// Soft evidence per payload position, for one block-grid alignment.
    private static func gather(
        _ plane: [Float], _ width: Int, _ height: Int, offsetX: Int, offsetY: Int
    ) -> (soft: [Float], count: [Int]) {
        var softs = [Float](repeating: 0, count: bitCount)
        var counts = [Int](repeating: 0, count: bitCount)
        var blockY = offsetY
        var y = 0
        while blockY + block <= height {
            var blockX = offsetX
            var x = 0
            while blockX + block <= width {
                if eligible(plane, width, atX: blockX, y: blockY) {
                    let coefficients = dct(patch(plane, width, blockX, blockY))
                    for group in 0..<groups {
                        var accumulated: Float = 0
                        for k in carrierGroups[group] {
                            let s = soft(coefficients[k], step: step(k))
                            accumulated += chip(k) ? s : -s
                        }
                        let index = slot(x, y, group)
                        softs[index] += accumulated / Float(carrierGroups[group].count)
                        counts[index] += 1
                    }
                }
                blockX += block
                x += 1
            }
            blockY += block
            y += 1
        }
        return (softs, counts)
    }

    private static func readTiled(
        _ plane: [Float], _ width: Int, _ height: Int
    ) -> WatermarkReading? {
        for offsetY in 0..<block {
            for offsetX in 0..<block {
                let (softs, counts) = gather(
                    plane, width, height, offsetX: offsetX, offsetY: offsetY
                )
                let covered = counts.filter { $0 > 0 }.count
                guard covered > minimumCoverage else { continue }

                // A crop also rotates which tile position the payload starts at.
                for phaseY in 0..<tile {
                    for phaseX in 0..<tile {
                        var bits = [Bool](repeating: false, count: bitCount)
                        var margin: Float = 0
                        for y in 0..<tile {
                            for x in 0..<tile {
                                for group in 0..<groups {
                                    let read = slot(x, y, group)
                                    let written = slot(x + phaseX, y + phaseY, group)
                                    bits[written] = softs[read] > 0
                                    if counts[read] > 0 {
                                        margin += abs(softs[read]) / Float(counts[read])
                                    }
                                }
                            }
                        }
                        guard let payload = WatermarkPayload.from(bits: bits) else { continue }
                        // The first reading whose checksum agrees is already
                        // trustworthy, so there is nothing to gain by trying
                        // the remaining alignments. Comparing every one of
                        // them was necessary when a magic word was the only
                        // validation and a grid off by a row could still spell
                        // it; a 32-bit CRC does not need the help, and the
                        // search was costing most of the detector's time.
                        //
                        // A clean reading sits near half a step from the wrong
                        // lattice, so twice the mean margin lands near one.
                        return WatermarkReading(
                            payload: payload,
                            confidence: min(1, 2 * margin / Float(bitCount)), kind: .tiled,
                            wasRealigned: offsetX != 0 || offsetY != 0
                                || phaseX != 0 || phaseY != 0,
                            coverage: Float(covered) / Float(bitCount)
                        )
                    }
                }
            }
        }
        return nil
    }

    // MARK: Readers for marks already in the wild

    /// Votes per slot for one grid alignment, for the sign-based legacy marks.
    private struct Tally {
        var votes: [Int]
        var counts: [Int]
        func agreement(at slot: Int) -> Float {
            guard counts[slot] > 0 else { return 0 }
            return Float((abs(votes[slot]) + counts[slot]) / 2) / Float(counts[slot])
        }
    }

    private static func legacyDifference(
        _ plane: [Float], _ width: Int, atX x: Int, y: Int
    ) -> Float {
        var sum: Float = 0
        for row in 0..<8 {
            let start = (y + row) * width + x
            for column in 0..<8 {
                sum += plane[start + column] * legacyKernel[row * 8 + column]
            }
        }
        return sum
    }

    /// The one kernel whose inner product with a block is C(3,1) − C(1,3), so
    /// reading the legacy marks costs 64 multiplies a block rather than 1024.
    private static let legacyKernel: [Float] = {
        var kernel = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for column in 0..<8 {
                kernel[row * 8 + column] =
                    basis[legacyFirst.v * 8 + row] * basis[legacyFirst.u * 8 + column]
                    - basis[legacySecond.v * 8 + row] * basis[legacySecond.u * 8 + column]
            }
        }
        return kernel
    }()

    private static func legacyTally(
        _ plane: [Float], _ width: Int, _ height: Int, offsetX: Int, offsetY: Int
    ) -> Tally? {
        var votes = [Int](repeating: 0, count: bitCount)
        var counts = [Int](repeating: 0, count: bitCount)
        var blockY = offsetY
        var y = 0
        while blockY + block <= height {
            var blockX = offsetX
            var x = 0
            while blockX + block <= width {
                let index = (y % 8) * 8 + (x % 8)
                counts[index] += 1
                votes[index] += legacyDifference(plane, width, atX: blockX, y: blockY) > 0 ? 1 : -1
                blockX += block
                x += 1
            }
            blockY += block
            y += 1
        }
        guard counts.allSatisfy({ $0 > 0 }) else { return nil }
        return Tally(votes: votes, counts: counts)
    }

    /// The block mark of 7.1.10 builds up to 751: an 8x8 tile of positions,
    /// numbered by coordinates.
    private static func readLegacyBlockMark(
        _ plane: [Float], _ width: Int, _ height: Int, kind: WatermarkReading.Kind = .legacyBlock
    ) -> WatermarkReading? {
        var best: WatermarkReading?
        for offsetY in 0..<block {
            for offsetX in 0..<block {
                if let best, best.confidence >= certainty { return best }
                guard let tally = legacyTally(
                    plane, width, height, offsetX: offsetX, offsetY: offsetY
                ) else { continue }
                for phaseY in 0..<8 {
                    for phaseX in 0..<8 {
                        var bits = [Bool](repeating: false, count: bitCount)
                        var agreement: Float = 0
                        for y in 0..<8 {
                            for x in 0..<8 {
                                let read = y * 8 + x
                                let written = ((y + phaseY) % 8) * 8 + ((x + phaseX) % 8)
                                bits[written] = tally.votes[read] >= 0
                                agreement += tally.agreement(at: read)
                            }
                        }
                        guard let payload = WatermarkPayload.from(legacyBits: bits) else { continue }
                        let reading = WatermarkReading(
                            payload: payload, confidence: agreement / Float(bitCount),
                            kind: kind,
                            wasRealigned: offsetX != 0 || offsetY != 0
                                || phaseX != 0 || phaseY != 0,
                            coverage: 1
                        )
                        if best == nil || reading.confidence > best!.confidence { best = reading }
                    }
                }
            }
        }
        return best
    }

    /// The 7.1.9 mark, where a block's bit came from its position in raster
    /// order.
    private static func readLegacyRasterMark(
        _ plane: [Float], _ width: Int, _ height: Int
    ) -> WatermarkReading? {
        var votes = [Int](repeating: 0, count: bitCount)
        var counts = [Int](repeating: 0, count: bitCount)
        var index = 0
        var blockY = 0
        while blockY + block <= height {
            var blockX = 0
            while blockX + block <= width {
                let slot = index % bitCount
                counts[slot] += 1
                votes[slot] += legacyDifference(plane, width, atX: blockX, y: blockY) > 0 ? 1 : -1
                index += 1
                blockX += block
            }
            blockY += block
        }
        guard index >= bitCount, counts.allSatisfy({ $0 > 0 }) else { return nil }
        let tally = Tally(votes: votes, counts: counts)
        var bits = [Bool](repeating: false, count: bitCount)
        var agreement: Float = 0
        for slot in 0..<bitCount {
            bits[slot] = votes[slot] >= 0
            agreement += tally.agreement(at: slot)
        }
        guard let payload = WatermarkPayload.from(legacyBits: bits) else { return nil }
        return WatermarkReading(
            payload: payload, confidence: agreement / Float(bitCount),
            kind: .legacyRaster, wasRealigned: false, coverage: 1
        )
    }

    /// The resolution-normalised mark of 7.1.10 builds up to 751 — the one
    /// that was visible on flat art. Still read, never written.
    private static func readLegacyScaleMark(
        _ plane: [Float], _ width: Int, _ height: Int
    ) -> WatermarkReading? {
        guard min(width, height) >= block * 8 else { return nil }
        let (canvasWidth, canvasHeight) = canonicalSize(width, height)
        let canvas = resample(plane, width, height, canvasWidth, canvasHeight)
        guard var reading = readLegacyBlockMark(
            canvas, canvasWidth, canvasHeight, kind: .legacyScale
        ) else { return nil }
        reading.wasRealigned = false
        return reading
    }

    static func canonicalSize(_ width: Int, _ height: Int) -> (Int, Int) {
        let scale = Double(canonicalShortSide) / Double(min(width, height))
        func wholeBlocks(_ value: Int) -> Int {
            max(block * 8, Int((Double(value) * scale / Double(block)).rounded()) * block)
        }
        return (wholeBlocks(width), wholeBlocks(height))
    }

    /// Area average down, matching how the legacy scale mark was written.
    static func resample(
        _ source: [Float], _ sourceWidth: Int, _ sourceHeight: Int,
        _ width: Int, _ height: Int
    ) -> [Float] {
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let top = Double(y) * Double(sourceHeight) / Double(height)
            let bottom = Double(y + 1) * Double(sourceHeight) / Double(height)
            let firstRow = max(0, min(sourceHeight - 1, Int(top)))
            let lastRow = max(firstRow, min(sourceHeight - 1, Int(ceil(bottom)) - 1))
            for x in 0..<width {
                let left = Double(x) * Double(sourceWidth) / Double(width)
                let right = Double(x + 1) * Double(sourceWidth) / Double(width)
                let firstColumn = max(0, min(sourceWidth - 1, Int(left)))
                let lastColumn = max(firstColumn, min(sourceWidth - 1, Int(ceil(right)) - 1))
                var sum: Float = 0
                var count: Float = 0
                for row in firstRow...lastRow {
                    let start = row * sourceWidth
                    for column in firstColumn...lastColumn {
                        sum += source[start + column]
                        count += 1
                    }
                }
                out[y * width + x] = count > 0 ? sum / count : 0
            }
        }
        return out
    }

    // MARK: DCT

    private static func patch(_ plane: [Float], _ width: Int, _ x: Int, _ y: Int) -> [Float] {
        var out = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            let start = (y + row) * width + x
            for column in 0..<8 { out[row * 8 + column] = plane[start + column] }
        }
        return out
    }

    /// Separable 8-point DCT-II, the one JPEG uses.
    private static let basis: [Float] = {
        var table = [Float](repeating: 0, count: 64)
        for frequency in 0..<8 {
            let scale: Float = frequency == 0 ? sqrtf(1.0 / 8) : sqrtf(2.0 / 8)
            for position in 0..<8 {
                table[frequency * 8 + position] = scale * cosf(
                    Float.pi * Float(frequency) * (2 * Float(position) + 1) / 16
                )
            }
        }
        return table
    }()

    static func dct(_ samples: [Float]) -> [Float] {
        var rows = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for frequency in 0..<8 {
                var sum: Float = 0
                for position in 0..<8 {
                    sum += samples[row * 8 + position] * basis[frequency * 8 + position]
                }
                rows[row * 8 + frequency] = sum
            }
        }
        var result = [Float](repeating: 0, count: 64)
        for column in 0..<8 {
            for frequency in 0..<8 {
                var sum: Float = 0
                for position in 0..<8 {
                    sum += rows[position * 8 + column] * basis[frequency * 8 + position]
                }
                result[frequency * 8 + column] = sum
            }
        }
        return result
    }

    static func inverseDCT(_ coefficients: [Float]) -> [Float] {
        var columns = [Float](repeating: 0, count: 64)
        for column in 0..<8 {
            for position in 0..<8 {
                var sum: Float = 0
                for frequency in 0..<8 {
                    sum += coefficients[frequency * 8 + column] * basis[frequency * 8 + position]
                }
                columns[position * 8 + column] = sum
            }
        }
        var result = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for position in 0..<8 {
                var sum: Float = 0
                for frequency in 0..<8 {
                    sum += columns[row * 8 + frequency] * basis[frequency * 8 + position]
                }
                result[row * 8 + position] = sum
            }
        }
        return result
    }
}

// MARK: - Pixel access

/// RGBA pixels with luma read and written in place.
///
/// The mark rides on brightness rather than on a colour channel: chroma is
/// subsampled by most encoders before anything else happens, so a mark in blue
/// is gone at the first JPEG.
private struct Pixels {
    var rgba: [UInt8]
    let width: Int
    let height: Int

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        guard width >= 8, height >= 8 else { return nil }
        rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func luma(_ index: Int) -> Float {
        0.299 * Float(rgba[index * 4])
            + 0.587 * Float(rgba[index * 4 + 1])
            + 0.114 * Float(rgba[index * 4 + 2])
    }

    /// Brightness as a bare plane, which is what the readers work on.
    func lumaPlane() -> [Float] {
        var plane = [Float](repeating: 0, count: width * height)
        for index in 0..<(width * height) { plane[index] = luma(index) }
        return plane
    }

    private mutating func shiftLuma(_ index: Int, by delta: Float) {
        for channel in 0..<3 {
            let value = Float(rgba[index * 4 + channel]) + delta
            rgba[index * 4 + channel] = UInt8(max(0, min(255, value.rounded())))
        }
    }

    /// Runs `body` over every whole block, passing its block coordinates, and
    /// shifts the pixels by whatever it changed. A body that returns its input
    /// unchanged leaves those pixels byte for byte alone.
    mutating func forEachBlock(_ body: (Int, Int, [Float]) -> [Float]) {
        for blockY in stride(from: 0, to: height - 7, by: 8) {
            for blockX in stride(from: 0, to: width - 7, by: 8) {
                var patch = [Float](repeating: 0, count: 64)
                for row in 0..<8 {
                    for column in 0..<8 {
                        patch[row * 8 + column] = luma((blockY + row) * width + blockX + column)
                    }
                }
                let updated = body(blockX / 8, blockY / 8, patch)
                for row in 0..<8 {
                    for column in 0..<8 {
                        let index = (blockY + row) * width + blockX + column
                        let change = updated[row * 8 + column] - patch[row * 8 + column]
                        guard change != 0 else { continue }
                        shiftLuma(index, by: change)
                    }
                }
            }
        }
    }

    func image() -> CGImage? {
        var copy = rgba
        return CGContext(
            data: &copy, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }
}
