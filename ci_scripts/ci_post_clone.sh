#!/bin/sh
# Xcode Cloud post-clone script
# Downloads the Gemma GGUF model (git-ignored due to size) so the build can
# reference the bundled resource without manual intervention.

set -e

MODEL_URL="https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/gemma-3-4b-it-Q4_K_M.gguf?download=true"
DEST="$CI_PRIMARY_REPOSITORY_PATH/Ari/Local/gemma-3-4b-it-Q4_K_M.gguf"

echo "==> Downloading Gemma model to $DEST"
curl -L --fail --progress-bar "$MODEL_URL" -o "$DEST"
echo "==> Model downloaded ($(du -sh "$DEST" | cut -f1))"
