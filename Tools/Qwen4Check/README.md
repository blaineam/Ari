# Qwen4Check

Parity harness for the Swift Qwen4 port in `Packages/mlx-swift-lm` (Qwen4.swift,
Qwen4NGramStore.swift, Qwen4Tokenizer.swift) against the Python reference (mlx-vlm).

1. `pip install mlx-vlm mlx-lm tiktoken` in a venv; download
   `mlx-community/Qwen4-35B-A3B-oQ4e-mtp` (35 GB).
2. `reference_tokenizer.py` prints the reference chat/encode token ids (and writes `long_ids.json`).
3. `reference_logits.py <out.json> [ids.json]` runs the Python model on a prompt, greedy-decodes 40 tokens.
4. `main.swift` is an executable target (`Qwen4Check`, depends on MLXLLM + MLXLMCommon) — add it to a
   scratch copy of the package, build with `xcodebuild -scheme Qwen4Check -destination 'platform=macOS'
   -skipPackagePluginValidation -skipMacroValidation`, and run `Qwen4Check <model-dir> [logits.json] [ids.json]`.

Verified 2026-12-04: tokenizer ids identical on 5 cases; 24-token prompt greedy-decodes the same 40 tokens as
Python (logit Pearson 0.964, bf16); 2.6k-token prompt (QSA indexer active) matches top-1 and the first 4
tokens, then diverges at near-ties. Peak footprint 21.4 GB on a short prompt, 23.2 GB at 2.6k tokens.
