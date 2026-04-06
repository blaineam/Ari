#!/bin/sh
# Xcode Cloud post-clone script
#
# Downloads the bundled MLX model from HuggingFace.
# The model directory is git-ignored due to size (~3.6 GB).
#
# Total added time: ~5 min (model download)

set -e

REPO="$CI_PRIMARY_REPOSITORY_PATH"

# ── 1. Gemma 4 E2B MLX model ─────────────────────────────────────────────────
MODEL_DIR="$REPO/Ari/Local/gemma-4-e2b-it-4bit"
mkdir -p "$MODEL_DIR"

echo "==> [1/1] Downloading Gemma 4 E2B MLX model..."

# Download each required file from mlx-community/gemma-4-e2b-it-4bit
HF_BASE="https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit/resolve/main"
for f in config.json generation_config.json model.safetensors model.safetensors.index.json \
         processor_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
    echo "  Downloading $f..."
    curl -L --fail --progress-bar "$HF_BASE/$f" -o "$MODEL_DIR/$f"
done

echo "==> Model ready  ($(du -sh "$MODEL_DIR" | cut -f1))"
echo "==> CI setup complete."
