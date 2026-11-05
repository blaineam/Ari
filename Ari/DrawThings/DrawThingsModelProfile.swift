//
//  DrawThingsModelProfile.swift
//  Ari
//
//  What each model actually wants, so a generation doesn't depend on the user
//  knowing.
//
//  The settings a video model needs have almost nothing in common with the ones
//  a still model needs — different sampler family, a shift the image models
//  don't have at all, its own native resolution and frame count — and the
//  picker-driven values were simply whatever had last been chosen for an image.
//  A clip generated from those comes back as noise, and no amount of nudging
//  the sliders finds the right combination by accident.
//
//  A profile is the published configuration for a model, matched on the version
//  string the server reports. It supplies everything; the Advanced switch in
//  settings hands control back to the pickers for anyone who wants it.
//

import Foundation

/// The shape of a generation, independent of pixel dimensions.
enum DrawThingsAspect: String, Codable, Sendable, CaseIterable, Identifiable {
    case landscape
    case portrait
    case square

    var id: String { rawValue }

    var label: String {
        switch self {
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        case .square: return "Square"
        }
    }
}

/// Pixel dimensions a model was trained at.
struct DrawThingsSize: Sendable, Equatable {
    var width: Int
    var height: Int
}

/// How a model treats an image the user attached.
enum DrawThingsImageRole: Sendable, Equatable {
    /// The image seeds the whole clip through the denoising schedule — Draw
    /// Things' image-to-image path. Every frame stays anchored to it, so the
    /// prompt has only what `strength` leaves it.
    case imageToImage(defaultStrength: Float)
    /// The image is frame one and the model is free afterwards, which is what
    /// makes camera movement possible at all.
    case startFrame(guidance: Float, strength: Float)
    /// The model has no use for one.
    case unsupported
}

/// A second model that takes over partway through the schedule.
///
/// Wan 2.2 A14B is two experts, not one: a high-noise expert for the early
/// steps and a low-noise expert for the rest. Running only the first means the
/// entire back half of denoising is done by a model never trained for it.
struct DrawThingsRefinerPairing: Sendable, Equatable {
    /// Substring identifying this model in a file name…
    var replacing: String
    /// …and what the other expert has in its place.
    var with: String
    /// Fraction of the schedule after which the second expert takes over.
    var start: Float
    var stage2Steps: Int
    var stage2Guidance: Float
    var stage2Shift: Float

    func refinerFile(for file: String) -> String? {
        guard file.contains(replacing) else { return nil }
        return file.replacingOccurrences(of: replacing, with: with)
    }
}

/// Everything Ari needs to drive one model well.
struct DrawThingsModelProfile: Sendable, Equatable {

    /// Lower-cased fragments of the server's version string that select this
    /// profile, most specific first.
    var matches: [String]

    var displayName: String
    var isVideo: Bool

    var sampler: SamplerType
    var steps: Int
    var guidanceScale: Float
    /// nil leaves the server's own shift alone, which is right for a model that
    /// has no flow-matching schedule to shift.
    var shift: Float?
    /// The server scales `shift` by the latent token count unless told not to.
    /// Harmless for one frame; for a clip the frame count multiplies that count
    /// until the last steps never reach a clean latent.
    var resolutionDependentShift: Bool
    var clipSkip: Int

    /// Native pixel dimensions per aspect — the sizes the model was trained at.
    var sizes: [DrawThingsAspect: DrawThingsSize]
    var defaultAspect: DrawThingsAspect

    /// Frame counts the model accepts, shortest first. Empty for a still model.
    var frameChoices: [Int]
    var defaultFrames: Int
    var framesPerSecond: Int

    var imageRole: DrawThingsImageRole
    var refiner: DrawThingsRefinerPairing?

    /// Whether the model actually reads a negative prompt. A model with real
    /// classifier-free guidance does; a guidance-DISTILLED one (FLUX.1 takes a
    /// guidance value but runs a single pass) has nothing to subtract a
    /// negative prompt from, so offering one would be a field that does nothing.
    var usesNegativePrompt: Bool = true

    func size(for aspect: DrawThingsAspect) -> DrawThingsSize {
        sizes[aspect] ?? sizes[defaultAspect] ?? DrawThingsSize(width: 1024, height: 1024)
    }

    /// The nearest frame count the model accepts. Wan's schedule is built in
    /// blocks of four plus one, so an arbitrary number is not a valid clip.
    func nearestFrameCount(to requested: Int) -> Int {
        guard !frameChoices.isEmpty else { return 1 }
        return frameChoices.min {
            abs($0 - requested) < abs($1 - requested)
        } ?? defaultFrames
    }
}

// MARK: - The table

enum DrawThingsModelProfiles {

    /// Matched against the server's version string first, then the file name.
    /// Order matters: the first match wins, so put the specific ones first.
    static let all: [DrawThingsModelProfile] = [wan22_5b, wan22_a14b, wan21, flux, sdxl, sd15]

    /// Wan 2.2 TI2V 5B. Its VAE compresses 16× spatially and 4× in time, so a
    /// 1280×704 clip is a 80×44 latent and the frame count is 4n+1.
    static let wan22_5b = DrawThingsModelProfile(
        matches: ["wan_v2.2_5b", "wan_v2.2_5b_ti2v"],
        displayName: "Wan 2.2 TI2V 5B",
        isVideo: true,
        sampler: .euleratrailing,
        steps: 20,
        guidanceScale: 5,
        shift: 5,
        resolutionDependentShift: false,
        clipSkip: 1,
        sizes: [
            .landscape: DrawThingsSize(width: 1280, height: 704),
            .portrait: DrawThingsSize(width: 704, height: 1280),
            .square: DrawThingsSize(width: 960, height: 960)
        ],
        defaultAspect: .landscape,
        frameChoices: [17, 33, 49, 81, 121],
        defaultFrames: 49,
        framesPerSecond: 24,
        // Measured on this model: at 1.0 the server discards the attached frame
        // outright, at 0.65 the clip stays pinned to it and the prompt has no
        // room, and around 0.8 the prompt lands. It is image-to-image, not
        // first-frame conditioning — which is why camera movement is limited
        // here and the A14B I2V model is the one to reach for.
        imageRole: .imageToImage(defaultStrength: 0.8),
        refiner: nil
    )

    /// Wan 2.2 A14B — a two-expert model. Both halves are required.
    static let wan22_a14b = DrawThingsModelProfile(
        matches: ["wan_v2.2_a14b", "a14b"],
        displayName: "Wan 2.2 A14B",
        isVideo: true,
        sampler: .euleratrailing,
        steps: 20,
        guidanceScale: 3.5,
        shift: 5,
        resolutionDependentShift: false,
        clipSkip: 1,
        sizes: [
            .landscape: DrawThingsSize(width: 1280, height: 720),
            .portrait: DrawThingsSize(width: 720, height: 1280),
            .square: DrawThingsSize(width: 960, height: 960)
        ],
        defaultAspect: .landscape,
        frameChoices: [17, 33, 49, 81, 121],
        defaultFrames: 49,
        framesPerSecond: 16,
        imageRole: .startFrame(guidance: 1.0, strength: 1.0),
        refiner: DrawThingsRefinerPairing(
            replacing: "hne",
            with: "lne",
            start: 0.5,
            stage2Steps: 10,
            stage2Guidance: 3.5,
            stage2Shift: 5
        )
    )

    /// Wan 2.1, and the 2.2 A14B's 16-channel VAE lineage.
    static let wan21 = DrawThingsModelProfile(
        matches: ["wan_v2.1"],
        displayName: "Wan 2.1",
        isVideo: true,
        sampler: .euleratrailing,
        steps: 20,
        guidanceScale: 5,
        shift: 5,
        resolutionDependentShift: false,
        clipSkip: 1,
        sizes: [
            .landscape: DrawThingsSize(width: 832, height: 480),
            .portrait: DrawThingsSize(width: 480, height: 832),
            .square: DrawThingsSize(width: 624, height: 624)
        ],
        defaultAspect: .landscape,
        frameChoices: [17, 33, 49, 81],
        defaultFrames: 49,
        framesPerSecond: 16,
        imageRole: .startFrame(guidance: 1.0, strength: 1.0),
        refiner: nil
    )

    static let flux = DrawThingsModelProfile(
        matches: ["flux"],
        displayName: "FLUX.1",
        isVideo: false,
        sampler: .euleratrailing,
        steps: 20,
        guidanceScale: 3.5,
        shift: nil,
        resolutionDependentShift: true,
        clipSkip: 1,
        sizes: [
            .landscape: DrawThingsSize(width: 1344, height: 768),
            .portrait: DrawThingsSize(width: 768, height: 1344),
            .square: DrawThingsSize(width: 1024, height: 1024)
        ],
        defaultAspect: .square,
        frameChoices: [],
        defaultFrames: 1,
        framesPerSecond: 16,
        imageRole: .imageToImage(defaultStrength: 0.7),
        refiner: nil,
        usesNegativePrompt: false
    )

    static let sdxl = DrawThingsModelProfile(
        matches: ["sdxl", "_xl"],
        displayName: "SDXL",
        isVideo: false,
        sampler: .dpmpp2mkarras,
        steps: 20,
        guidanceScale: 7,
        shift: nil,
        resolutionDependentShift: true,
        clipSkip: 2,
        sizes: [
            .landscape: DrawThingsSize(width: 1216, height: 832),
            .portrait: DrawThingsSize(width: 832, height: 1216),
            .square: DrawThingsSize(width: 1024, height: 1024)
        ],
        defaultAspect: .square,
        frameChoices: [],
        defaultFrames: 1,
        framesPerSecond: 16,
        imageRole: .imageToImage(defaultStrength: 0.7),
        refiner: nil
    )

    static let sd15 = DrawThingsModelProfile(
        matches: ["v1", "sd1"],
        displayName: "Stable Diffusion 1.5",
        isVideo: false,
        sampler: .dpmpp2mkarras,
        steps: 20,
        guidanceScale: 7,
        shift: nil,
        resolutionDependentShift: true,
        clipSkip: 2,
        sizes: [
            .landscape: DrawThingsSize(width: 768, height: 512),
            .portrait: DrawThingsSize(width: 512, height: 768),
            .square: DrawThingsSize(width: 512, height: 512)
        ],
        defaultAspect: .square,
        frameChoices: [],
        defaultFrames: 1,
        framesPerSecond: 16,
        imageRole: .imageToImage(defaultStrength: 0.7),
        refiner: nil
    )

    /// The profile for a model, or nil when nothing in the table recognises it.
    ///
    /// The version string the server reports is the reliable identifier — a
    /// file can be renamed to anything — so it is tried first, and the file
    /// name is the fallback for a server that reports no metadata.
    static func profile(for model: DrawThingsModel?) -> DrawThingsModelProfile? {
        guard let model else { return nil }
        let version = (model.version ?? "").lowercased()
        let file = model.file.lowercased()

        for candidate in all where candidate.matches.contains(where: { version.contains($0) }) {
            return candidate
        }
        for candidate in all where candidate.matches.contains(where: { file.contains($0) }) {
            return candidate
        }
        return nil
    }
}
