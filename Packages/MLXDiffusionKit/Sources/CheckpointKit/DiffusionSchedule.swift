//
//  DiffusionSchedule.swift
//  CheckpointKit
//
//  The noise schedule and the samplers, as plain arithmetic.
//
//  Every Stable Diffusion in this family was trained on the same thousand
//  steps of "scaled linear" noise. Sampling walks a short list of noise
//  levels (sigmas) down to zero; at each one the U-Net's prediction becomes
//  an estimate of the clean picture ("denoised"), and the sampler mixes the
//  current latent with that estimate. Written in k-diffusion's terms, which
//  is what the community means by "Euler" and "DPM++ 2M Karras".
//
//  Each step here reduces to `next = a·x + b·denoised + c·previousDenoised`,
//  so the GPU side is three multiplies and the numbers can be tested without
//  a GPU.
//

import Foundation

public enum DiffusionSampler: String, Codable, Sendable, CaseIterable {
    /// DPM++ 2M with Karras spacing: the usual choice for SDXL merges.
    case dpmPlusPlus2MKarras
    /// Plain Euler with evenly spaced steps.
    case euler
}

public struct NoiseSchedule: Sendable {

    /// Sigma at each of the training timesteps, increasing with t.
    public let sigmas: [Double]
    private let logSigmas: [Double]

    public init(betaStart: Double = 0.00085, betaEnd: Double = 0.012, trainingSteps: Int = 1000) {
        let start = betaStart.squareRoot()
        let end = betaEnd.squareRoot()
        var cumulative = 1.0
        var sigmas: [Double] = []
        sigmas.reserveCapacity(trainingSteps)
        for step in 0..<trainingSteps {
            let fraction = trainingSteps == 1 ? 0 : Double(step) / Double(trainingSteps - 1)
            let beta = pow(start + (end - start) * fraction, 2)
            cumulative *= 1 - beta
            sigmas.append(((1 - cumulative) / cumulative).squareRoot())
        }
        self.sigmas = sigmas
        self.logSigmas = sigmas.map { log($0) }
    }

    public var sigmaMin: Double { sigmas.first ?? 0 }
    public var sigmaMax: Double { sigmas.last ?? 0 }

    /// Karras et al.'s spacing: dense near zero, where detail is decided.
    /// `steps` noise levels from max to min, then a final zero.
    public func karrasSigmas(steps: Int, rho: Double = 7) -> [Double] {
        guard steps > 1 else { return [sigmaMax, 0] }
        let minInverse = pow(sigmaMin, 1 / rho)
        let maxInverse = pow(sigmaMax, 1 / rho)
        var result: [Double] = (0..<steps).map { index in
            let ramp = Double(index) / Double(steps - 1)
            return pow(maxInverse + ramp * (minInverse - maxInverse), rho)
        }
        result.append(0)
        return result
    }

    /// Timesteps evenly spaced from the last to the first, as noise levels,
    /// then a final zero.
    public func uniformSigmas(steps: Int) -> [Double] {
        guard steps > 1 else { return [sigmaMax, 0] }
        let last = Double(sigmas.count - 1)
        var result = (0..<steps).map { index in
            sigma(atTimestep: last - last * Double(index) / Double(steps - 1))
        }
        result.append(0)
        return result
    }

    public func sigmas(for sampler: DiffusionSampler, steps: Int) -> [Double] {
        switch sampler {
        case .dpmPlusPlus2MKarras: karrasSigmas(steps: steps)
        case .euler: uniformSigmas(steps: steps)
        }
    }

    /// Linear interpolation in timestep.
    public func sigma(atTimestep t: Double) -> Double {
        let clamped = min(max(t, 0), Double(sigmas.count - 1))
        let low = Int(clamped.rounded(.down))
        let high = min(low + 1, sigmas.count - 1)
        let weight = clamped - Double(low)
        return sigmas[low] * (1 - weight) + sigmas[high] * weight
    }

    /// The (fractional) training timestep at a noise level — what the U-Net
    /// is told. Interpolated in log sigma, as k-diffusion does.
    public func timestep(forSigma sigma: Double) -> Double {
        guard sigma > 0 else { return 0 }
        let target = log(sigma)
        if target <= logSigmas[0] { return 0 }
        if target >= logSigmas[logSigmas.count - 1] { return Double(logSigmas.count - 1) }
        var low = 0
        var high = logSigmas.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if logSigmas[middle] <= target { low = middle } else { high = middle }
        }
        let weight = (target - logSigmas[low]) / (logSigmas[high] - logSigmas[low])
        return Double(low) + weight
    }
}

/// The per-step scalars.
public enum DiffusionStep {

    /// What the latent is multiplied by before the U-Net sees it.
    public static func inputScale(sigma: Double) -> Double {
        1 / (sigma * sigma + 1).squareRoot()
    }

    /// `denoised = skip·x + out·prediction`.
    public static func denoisingCoefficients(sigma: Double, prediction: CheckpointPrediction) -> (skip: Double, out: Double) {
        switch prediction {
        case .epsilon:
            return (1, -sigma)
        case .velocity:
            let variance = sigma * sigma + 1
            return (1 / variance, -sigma / variance.squareRoot())
        }
    }

    /// `next = a·x + b·denoised + c·previousDenoised`.
    public static func update(
        sampler: DiffusionSampler,
        sigma: Double,
        nextSigma: Double,
        previousSigma: Double?
    ) -> (a: Double, b: Double, c: Double) {
        if nextSigma == 0 { return (0, 1, 0) }
        let ratio = nextSigma / sigma
        switch sampler {
        case .euler:
            return (ratio, 1 - ratio, 0)
        case .dpmPlusPlus2MKarras:
            // t = −log σ; h = t_next − t. −expm1(−h) = 1 − σ_next/σ.
            let h = log(sigma / nextSigma)
            let mix = -expm1(-h)
            guard let previousSigma, previousSigma > sigma else { return (ratio, mix, 0) }
            let r = log(previousSigma / sigma) / h
            return (ratio, mix * (1 + 1 / (2 * r)), -mix / (2 * r))
        }
    }
}
