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

# Give every Xcode Cloud upload a UNIQUE, increasing build number so it never
# collides with an existing TestFlight build. The committed CURRENT_PROJECT_VERSION
# fell below ASC's max (builds already up to 578), which silently failed the upload
# after a successful archive. CI_BUILD_NUMBER is monotonic per workflow (~run number,
# currently >578) so it clears the existing builds and keeps climbing.
if [ -n "$CI_BUILD_NUMBER" ]; then
    echo "==> Setting CFBundleVersion to CI_BUILD_NUMBER=$CI_BUILD_NUMBER"
    ( cd "$REPO" && xcrun agvtool new-version -all "$CI_BUILD_NUMBER" ) \
        || echo "⚠️ agvtool new-version failed (continuing with committed version)"
fi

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
