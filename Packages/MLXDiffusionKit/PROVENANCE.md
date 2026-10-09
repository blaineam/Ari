# Provenance

## MLXDiffusionKit — adapted from ml-explore/mlx-swift-examples

Source: https://github.com/ml-explore/mlx-swift-examples (MIT, see
`LICENSE-mlx-swift-examples.txt`)
Revision: 378f2449c257788c5067b9f8b086731d76b39b33 (2026-06-15)
Taken from: `Libraries/StableDiffusion/{UNet,VAE,Clip,Configuration,Load}.swift`

Changes:

- No Hugging Face download or `config.json` loading: the network shapes for
  SDXL, SD 1.x and SD 2.x are written out in `Configuration.swift`, because a
  single-file checkpoint carries no configuration.
- `WeightRemap.swift` is the original `Load.swift` key-mapping section,
  unchanged. It turns diffusers names into this network's; `CheckpointKit`'s
  `CheckpointKeyMap` gets from Stability's original names to diffusers ones.
- `CLIPTextModel` takes the end-token positions explicitly (CLIP ViT-L pads
  with the end token, so `argMax` of the ids is ambiguous).
- The VAE's mid-block attention uses `MLXFast.scaledDotProductAttention`
  (the unfused score matrix is a gigabyte at 1024 pixels).
- `TiledDecode.swift` is new: the VAE decode over a grid of tiles with the
  whole map's GroupNorm statistics, matching the whole-picture decode.
- The pipeline (`CheckpointPipeline.swift`), the k-diffusion samplers and the
  SDXL size conditioning are new. The original hard-coded SDXL's size ids to
  512 (it targeted SDXL Turbo) and used a timestep-space Euler sampler.

## CheckpointKit — tokenizer data

`Resources/clip-merges.txt` is CLIP's byte-pair merge list, from OpenAI CLIP
(https://github.com/openai/CLIP, MIT), in the Hugging Face `merges.txt`
layout. The 49,408-entry vocabulary is derived from it at runtime exactly as
OpenAI's `SimpleTokenizer` does; the tests check the derivation against the
published `vocab.json` token ids.

The tokenizer code is adapted from mlx-swift-examples' `Tokenizer.swift` (MIT)
with byte-level encoding added (the original dropped non-ASCII text).
