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

# ── 2. MLX build cache (optional) ───────────────────────────────────────────
# If GITHUB_TOKEN is set, attempt to download pre-built MLX products from a
# GitHub Release created by the build-mlx-xcframeworks workflow.
# On cache miss this falls through gracefully and SPM compiles from source.

if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "==> [2/2] Checking for MLX build cache..."

    GH_REPO="blaineam/Ari"
    # Find the latest mlx-xcfw-* release tag
    CACHE_TAG=$(curl -sf -H "Authorization: token $GITHUB_TOKEN" \
        "https://api.github.com/repos/${GH_REPO}/releases" \
        | python3 -c "
import sys, json
releases = json.load(sys.stdin)
for r in releases:
    tag = r.get('tag_name', '')
    if tag.startswith('mlx-xcfw-'):
        print(tag)
        break
" 2>/dev/null || true)

    if [ -n "$CACHE_TAG" ]; then
        echo "  Found cache release: $CACHE_TAG"

        # Determine which platform tarball to download based on SDK
        # Xcode Cloud sets CI_XCODE_SCHEME, and the destination determines the SDK
        PLATFORM_SLUG=""
        case "${EFFECTIVE_PLATFORM_NAME:-}" in
            "")           PLATFORM_SLUG="macos" ;;
            -iphoneos)    PLATFORM_SLUG="ios" ;;
            -iphonesimulator) PLATFORM_SLUG="sim" ;;
        esac

        # If we can't detect platform from env, try to get all three
        if [ -z "$PLATFORM_SLUG" ]; then
            # In Xcode Cloud we can detect from the build settings
            if [ -n "${PLATFORM_NAME:-}" ]; then
                case "$PLATFORM_NAME" in
                    macosx)          PLATFORM_SLUG="macos" ;;
                    iphoneos)        PLATFORM_SLUG="ios" ;;
                    iphonesimulator) PLATFORM_SLUG="sim" ;;
                esac
            fi
        fi

        # Default to macos if still unset
        PLATFORM_SLUG="${PLATFORM_SLUG:-macos}"
        TARBALL="mlx-products-${PLATFORM_SLUG}.tar.gz"

        DOWNLOAD_URL=$(curl -sf -H "Authorization: token $GITHUB_TOKEN" \
            "https://api.github.com/repos/${GH_REPO}/releases/tags/${CACHE_TAG}" \
            | python3 -c "
import sys, json
release = json.load(sys.stdin)
for asset in release.get('assets', []):
    if asset['name'] == '${TARBALL}':
        print(asset['url'])
        break
" 2>/dev/null || true)

        if [ -n "$DOWNLOAD_URL" ]; then
            CACHE_DIR="${TMPDIR:-/tmp}/mlx-cache"
            mkdir -p "$CACHE_DIR"
            echo "  Downloading $TARBALL..."
            if curl -sfL -H "Authorization: token $GITHUB_TOKEN" \
                    -H "Accept: application/octet-stream" \
                    "$DOWNLOAD_URL" -o "$CACHE_DIR/$TARBALL"; then
                echo "  Downloaded ($(du -h "$CACHE_DIR/$TARBALL" | cut -f1))"

                # Extract into DerivedData SPM build cache
                # Xcode Cloud uses $CI_DERIVED_DATA_PATH; GitHub Actions uses $RUNNER_TEMP
                DD_PRODUCTS="${CI_DERIVED_DATA_PATH:-${RUNNER_TEMP:-/tmp}}/Build/Products"
                mkdir -p "$DD_PRODUCTS"
                tar -xzf "$CACHE_DIR/$TARBALL" -C "$DD_PRODUCTS"
                echo "  Extracted build products to $DD_PRODUCTS"
                rm -f "$CACHE_DIR/$TARBALL"
                echo "==> MLX build cache restored for $PLATFORM_SLUG"
            else
                echo "  WARNING: Failed to download $TARBALL, will compile from source."
            fi
        else
            echo "  No asset $TARBALL found in release $CACHE_TAG, will compile from source."
        fi
    else
        echo "  No mlx-xcfw-* release found, will compile from source."
    fi
else
    echo "==> [2/2] GITHUB_TOKEN not set, skipping MLX build cache check."
fi

echo "==> CI setup complete."
