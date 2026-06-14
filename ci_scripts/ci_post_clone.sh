#!/bin/sh
# Xcode Cloud post-clone script
#
# Downloads the bundled MLX model from HuggingFace (~3.6 GB).
# MLX Swift libraries compile from source via normal SPM resolution.

set -e

# Trust SPM macros/plugins in Xcode Cloud's fresh env (MLX uses MLXHuggingFaceMacros)
defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES
defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES

REPO="$CI_PRIMARY_REPOSITORY_PATH"

# ── Gemma 4 E2B MLX model ────────────────────────────────────────────────────
MODEL_DIR="$REPO/Ari/Local/gemma-4-e2b-it-4bit"
mkdir -p "$MODEL_DIR"

echo "==> Downloading Gemma 4 E2B MLX model..."

HF_BASE="https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit/resolve/main"
for f in config.json generation_config.json model.safetensors model.safetensors.index.json \
         processor_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
    echo "  Downloading $f..."
    curl -L --fail --progress-bar "$HF_BASE/$f" -o "$MODEL_DIR/$f"
done

echo "==> Model ready ($(du -sh "$MODEL_DIR" | cut -f1))"
echo "==> CI setup complete. MLX will compile from source via SPM."
