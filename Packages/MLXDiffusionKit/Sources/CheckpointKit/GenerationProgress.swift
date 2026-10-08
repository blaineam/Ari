//
//  GenerationProgress.swift
//  CheckpointKit
//
//  The cheap parts of watching a picture form: a preview from the latent
//  without running the VAE, an honest time estimate, and a throttle for
//  sending progress to another device.
//

import Foundation

/// A low-resolution colour preview straight from the latent.
///
/// Stable Diffusion's four latent channels are close to a linear function of
/// colour, so a 4×3 matrix (the factors ComfyUI and A1111 use for their fast
/// previews) turns the latent into a recognisable picture at one eighth of the
/// final size, for the cost of a few multiplies per pixel — the full VAE only
/// runs once, at the end.
public enum LatentPreview {

    public struct Factors: Equatable, Sendable {
        /// rows: latent channel 0…3; columns: R, G, B.
        public var weights: [[Float]]
        public var bias: [Float]
    }

    public static func factors(for family: CheckpointFamily) -> Factors {
        switch family {
        case .sdxl:
            return Factors(
                weights: [
                    [0.3651, 0.4232, 0.4341],
                    [-0.2533, -0.0042, 0.1068],
                    [0.1076, 0.1111, -0.0362],
                    [-0.3165, -0.2492, -0.2188],
                ],
                bias: [0.1084, -0.0175, -0.0011]
            )
        case .sd15, .sd2:
            return Factors(
                weights: [
                    [0.3512, 0.2297, 0.3227],
                    [0.3250, 0.4974, 0.2350],
                    [-0.2829, 0.1762, 0.2721],
                    [-0.2120, -0.2616, -0.7177],
                ],
                bias: [0, 0, 0]
            )
        }
    }

    /// RGB bytes (row-major, 3 per pixel) for a `width`×`height` latent.
    ///
    /// - Parameter channelsLast: true for MLX's [H, W, 4] layout, false for
    ///   Core ML's [4, H, W].
    public static func rgb(
        latent: [Float], width: Int, height: Int,
        family: CheckpointFamily, channelsLast: Bool = true
    ) -> [UInt8] {
        let pixels = width * height
        guard latent.count >= pixels * 4 else { return [] }
        let f = factors(for: family)
        var out = [UInt8](repeating: 0, count: pixels * 3)
        for p in 0..<pixels {
            var c: (Float, Float, Float, Float)
            if channelsLast {
                let i = p * 4
                c = (latent[i], latent[i + 1], latent[i + 2], latent[i + 3])
            } else {
                c = (latent[p], latent[pixels + p], latent[2 * pixels + p], latent[3 * pixels + p])
            }
            for k in 0..<3 {
                let v = c.0 * f.weights[0][k] + c.1 * f.weights[1][k]
                    + c.2 * f.weights[2][k] + c.3 * f.weights[3][k] + f.bias[k]
                // The projection lands roughly in −1…1.
                let byte = ((v + 1) * 127.5).rounded()
                out[p * 3 + k] = UInt8(max(0, min(255, byte)))
            }
        }
        return out
    }
}

/// "About N seconds left", from what the steps actually take.
///
/// The first step carries one-off work (text encoding, shader compilation,
/// warming caches), so it is left out of the average; the final VAE decode is
/// a cost no step shows, so it is added from what the last decode took.
public struct StepTimeEstimator: Sendable, Equatable {

    public let totalSteps: Int
    public var decodeEstimate: TimeInterval
    /// How many recent steps the average follows.
    public var window: Int

    public private(set) var completedSteps = 0
    private var durations: [TimeInterval] = []
    private var firstStep: TimeInterval?

    public init(totalSteps: Int, decodeEstimate: TimeInterval, window: Int = 8) {
        self.totalSteps = max(1, totalSteps)
        self.decodeEstimate = max(0, decodeEstimate)
        self.window = max(1, window)
    }

    /// Records one finished step that took `duration` seconds.
    public mutating func record(stepDuration duration: TimeInterval) {
        completedSteps += 1
        if completedSteps == 1 {
            firstStep = duration
            return
        }
        durations.append(duration)
        if durations.count > window { durations.removeFirst(durations.count - window) }
    }

    /// The average of the recent steps after the first; until there is one,
    /// the first step's own time (an overestimate, which is the safe side).
    public var averageStepDuration: TimeInterval? {
        if !durations.isEmpty { return durations.reduce(0, +) / Double(durations.count) }
        return firstStep
    }

    /// Seconds until the picture is done, decode included; nil before any
    /// step has finished.
    public var remaining: TimeInterval? {
        guard let average = averageStepDuration else { return nil }
        let steps = max(0, totalSteps - completedSteps)
        return Double(steps) * average + decodeEstimate
    }

    public var fraction: Double { Double(min(completedSteps, totalSteps)) / Double(totalSteps) }
}

/// Lets an event through at most once per `interval`, except the ones that
/// must not be dropped (the last step, a finish).
public struct ProgressThrottle: Sendable {
    public var interval: TimeInterval
    private var last: TimeInterval?

    public init(interval: TimeInterval) {
        self.interval = interval
    }

    public mutating func shouldEmit(at now: TimeInterval, force: Bool = false) -> Bool {
        if force || last == nil || now - (last ?? 0) >= interval {
            last = now
            return true
        }
        return false
    }

    public mutating func reset() { last = nil }
}
