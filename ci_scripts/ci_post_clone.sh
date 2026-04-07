#!/bin/sh
# Xcode Cloud post-clone script
#
# Downloads the bundled MLX model. Tries GitHub Releases cache first
# (single tar.gz, ~30s), falls back to HuggingFace (8 files, ~5 min).
#
# Set GITHUB_TOKEN as a secret env var in the Xcode Cloud workflow to
# enable the cache. The cache is populated by the GH Actions workflow
# .github/workflows/cache-mlx-model.yml

set -e

REPO="$CI_PRIMARY_REPOSITORY_PATH"
MODEL_NAME="gemma-4-e2b-it-4bit"
MODEL_DIR="$REPO/Ari/Local/$MODEL_NAME"
CACHE_REPO="blaineam/Ari"
CACHE_TAG="model-${MODEL_NAME}"

mkdir -p "$MODEL_DIR"

# ---------------------------------------------------------------------------
# Try GitHub Releases cache
# ---------------------------------------------------------------------------
CACHE_HIT=0

if [ -n "$GITHUB_TOKEN" ]; then
    echo "==> Checking model cache ($CACHE_TAG)..."
    ASSET_URL=$(curl -fsL \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/$CACHE_REPO/releases/tags/$CACHE_TAG" \
        2>/dev/null | awk '
        /\"url\": \"https:\/\/api\.github\.com\/repos\/[^\"]*\/releases\/assets\/[0-9]*\"/ {
            match($0, /https:\/\/api\.github\.com[^"]*/); url = substr($0, RSTART, RLENGTH)
        }
        /\"name\": \"'"$MODEL_NAME"'\.tar\.gz\"/ { print url; exit }
    ')

    if [ -n "$ASSET_URL" ]; then
        echo "==> Cache hit — downloading model archive..."
        curl -fL \
            -H "Authorization: Bearer $GITHUB_TOKEN" \
            -H "Accept: application/octet-stream" \
            "$ASSET_URL" \
            -o /tmp/${MODEL_NAME}.tar.gz
        tar -xzf /tmp/${MODEL_NAME}.tar.gz -C "$REPO/Ari/Local/"
        rm -f /tmp/${MODEL_NAME}.tar.gz
        CACHE_HIT=1
        echo "==> Model restored from cache ($(du -sh "$MODEL_DIR" | cut -f1))"
    else
        echo "==> No cache found — falling back to HuggingFace"
    fi
else
    echo "==> GITHUB_TOKEN not set — downloading from HuggingFace"
fi

# ---------------------------------------------------------------------------
# Fallback: download from HuggingFace
# ---------------------------------------------------------------------------
if [ "$CACHE_HIT" -eq 0 ]; then
    echo "==> Downloading model from HuggingFace..."
    HF_BASE="https://huggingface.co/mlx-community/$MODEL_NAME/resolve/main"
    for f in config.json generation_config.json model.safetensors model.safetensors.index.json \
             processor_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
        echo "  Downloading $f..."
        curl -L --fail --progress-bar "$HF_BASE/$f" -o "$MODEL_DIR/$f"
    done
    echo "==> Model downloaded from HuggingFace ($(du -sh "$MODEL_DIR" | cut -f1))"
fi

echo "==> CI setup complete."
