#!/bin/sh
# Xcode Cloud post-clone script
#
# Handles two resources that are git-ignored due to size:
#   1. gemma-3-4b-it-Q4_K_M.gguf  – downloaded from HuggingFace
#   2. llama.xcframework            – built from source (iOS + macOS,
#                                     with full vision/mtmd support + dSYMs)
#
# The xcframework is built here rather than committed because:
#   • The binary slices exceed GitHub's 100 MB file limit once dSYMs are included
#   • dSYMs are required by Xcode Cloud for crash symbolication during archive
#   • Building from source guarantees dSYMs match the exact binary in the archive
#
# Total added time: ~5 min (model download) + ~40-60 min (framework build)

set -e

REPO="$CI_PRIMARY_REPOSITORY_PATH"

# ── 1. Gemma GGUF model ───────────────────────────────────────────────────────
MODEL_URL="https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/gemma-3-4b-it-Q4_K_M.gguf?download=true"
MODEL_DEST="$REPO/Ari/Local/gemma-3-4b-it-Q4_K_M.gguf"

echo "==> [1/2] Downloading Gemma GGUF model..."
curl -L --fail --progress-bar "$MODEL_URL" -o "$MODEL_DEST"
echo "==> Model ready  ($(du -sh "$MODEL_DEST" | cut -f1))"

# ── 2. llama.xcframework (vision + audio + Metal + dSYMs) ────────────────────
echo ""
echo "==> [2/2] Building llama.xcframework from source..."

# cmake is not pre-installed on Xcode Cloud; Homebrew is.
echo "  Installing cmake..."
brew install cmake --quiet

# build-llama.sh installs to OUTPUT_DIR/llama.xcframework.
# The Xcode project (Ari.xcodeproj) references the framework relative to its
# containing folder, which on CI resolves to:
#   $CI_PRIMARY_REPOSITORY_PATH/Ari/llama.xcframework
# So set OUTPUT_DIR to the 'Ari' source folder one level in from the repo root.
export OUTPUT_DIR="$REPO/Ari"

BUILD_SCRIPT="$REPO/build-llama.sh"
chmod +x "$BUILD_SCRIPT"
"$BUILD_SCRIPT"

echo ""
echo "==> llama.xcframework installed to $OUTPUT_DIR/llama.xcframework"
echo "==> CI setup complete."
