//
//  PromptWindows.swift
//
//  Prompts longer than one CLIP window (Ari addition, not part of Apple's pipeline).
//
//  CLIP reads 77 positions: a start token, 75 prompt tokens, an end token. These
//  compiled Core ML U-Nets take exactly that — their `encoder_hidden_states`
//  input has ONE allowed shape, [2, channels, 1, 77] — so, unlike the
//  single-file checkpoints Ari runs through MLX (where a long prompt is encoded
//  window by window and the contexts joined into one longer one), the context
//  cannot simply be made longer. Everything past token 75 used to be dropped.
//
//  What can be done instead is to treat each window as its own conditioning and
//  AVERAGE what the U-Net predicts for them (composable diffusion): per step,
//  one U-Net pass per window, classifier-free guidance applied to each, and the
//  guided predictions averaged. Every part of the prompt then steers the
//  picture. It costs one U-Net pass per window and blends the windows rather
//  than letting them attend jointly, which is why `maximumWindows` is small.
//
//  A prompt that fits in one window never reaches any of this: it takes exactly
//  the code path it always did.
//

import Foundation
import CoreML

enum PromptWindows {

    /// Prompt tokens in one window: 77 positions less the start and end tokens.
    static let usable = 75

    /// The most windows one prompt is split into. Each costs a full U-Net pass
    /// per denoising step, so this bounds the slowdown (4 × 75 = 300 tokens).
    static let maximumWindows = 4

    /// Splits token ids into windows of at most `length`, preferring to end a
    /// window just after punctuation when one falls in its last `backtrack` ids,
    /// so a phrase isn't cut in two. A prompt that fits comes back as one
    /// window, unchanged; there is always at least one (possibly empty) window.
    ///
    /// The same rule as `CLIPTokenizer.split` in CheckpointKit, which feeds the
    /// MLX pipelines; this package does not depend on that one.
    static func split(
        _ ids: [Int], boundaries: Set<Int>,
        length: Int = usable, backtrack: Int = 20, limit: Int = maximumWindows
    ) -> [[Int]] {
        guard !ids.isEmpty else { return [[]] }
        var windows: [[Int]] = []
        var start = 0
        while start < ids.count, windows.count < limit {
            var end = min(start + length, ids.count)
            if end < ids.count {
                let lowest = max(start, end - backtrack)
                if let cut = (lowest..<end).last(where: { boundaries.contains(ids[$0]) }) {
                    end = cut + 1
                }
            }
            windows.append(Array(ids[start..<end]))
            start = end
        }
        return windows
    }

    /// Element-wise mean of several guided noise predictions (one array per
    /// image in each). With a single prediction it returns it untouched.
    static func average(_ predictions: [[MLShapedArray<Float32>]]) -> [MLShapedArray<Float32>] {
        guard predictions.count > 1 else { return predictions.first ?? [] }
        let count = Float(predictions.count)
        return (0..<predictions[0].count).map { image in
            let first = predictions[0][image]
            return MLShapedArray<Float32>(unsafeUninitializedShape: first.shape) { result, _ in
                var sums = [Float](repeating: 0, count: result.count)
                for prediction in predictions {
                    prediction[image].withUnsafeShapedBufferPointer { scalars, _, _ in
                        for i in 0 ..< sums.count { sums[i] += scalars[i] }
                    }
                }
                for i in 0 ..< sums.count { result.initializeElement(at: i, to: sums[i] / count) }
            }
        }
    }
}
