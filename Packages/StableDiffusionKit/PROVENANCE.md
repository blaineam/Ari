# Vendored: Apple's Stable Diffusion pipeline

Source: https://github.com/apple/ml-stable-diffusion (MIT, see LICENSE.md)
Revision: ea2805d
Taken from: swift/StableDiffusion/{pipeline,tokenizer}

## Why vendored rather than depended on

The package pins `swift-transformers` at `exact: "0.1.8"`. Ari already
resolves 1.0.0 through mlx-swift-lm, and an exact pin against a version the
tree already requires elsewhere is an unsatisfiable graph — SwiftPM refuses to
resolve it, so adding the package is not possible without downgrading the
language-model stack.

The pin turns out to be unnecessary for the part Ari needs. Nothing in the
Stable Diffusion 1.5 or SDXL path imports it: the CLIP tokenizer here is
Apple's own `BPETokenizer`. Only the Stable Diffusion 3 path uses
`Tokenizers`, for T5.

## What was left out, and what that costs

Omitted, because they are the only files that need `Tokenizers`:

- StableDiffusion3Pipeline.swift, StableDiffusion3Pipeline+Resources.swift
- MultiModalDiffusionTransformer.swift
- TextEncoderT5.swift
- T5Tokenizer.swift

So Stable Diffusion 3 is not available. 1.5, 2.x, SDXL and ControlNet are.

## Updating

Re-copy the two directories from a newer revision, delete the five files above,
and check that the module still builds with no package dependencies — that is
the property this arrangement rests on.
