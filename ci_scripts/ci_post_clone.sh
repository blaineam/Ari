#!/bin/sh
# Xcode Cloud post-clone script
#
# Downloads the bundled MLX model from HuggingFace (~3.6 GB).
# MLX Swift libraries compile from source via normal SPM resolution.

set -e

# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

# ---- docs-only guard ------------------------------------------------------
# Mirrors the workflow's Files-and-Folders start condition in App Store Connect
# (that filter is the real gate; this is belt-and-braces for what it misses).
# If EVERY file changed in this commit is docs / screenshots / store metadata,
# there is nothing to build.
#
# NOTE: exiting non-zero is the ONLY way to stop an Xcode Cloud run early. A run
# that ends with the banner below is a DELIBERATE SKIP, not a broken build.
__REPO="${CI_PRIMARY_REPOSITORY_PATH:-$(pwd)}"
if ( cd "$__REPO" && git rev-parse HEAD~1 >/dev/null 2>&1 ); then
    __CHANGED="$(cd "$__REPO" && git diff --name-only HEAD~1 HEAD || true)"
    __RELEVANT="$(printf '%s\n' "$__CHANGED" | grep -vE '(^|/)(docs|screenshots|appstore|AppStore|Documentation|\.claude)/|\.(md|monkr)$|(^|/)(\.local-ci\.conf|\.local-screenshots\.conf|knox\.config\.mjs|soren\.config\.mjs|changelog\.txt|build\.log)$' || true)"
    if [ -n "$__CHANGED" ] && [ -z "$__RELEVANT" ]; then
        echo "=============================================================="
        echo "  BUILD SKIPPED — this is NOT a failure."
        echo "  Every file in this commit is docs/screenshots/metadata:"
        printf '%s\n' "$__CHANGED" | sed 's/^/    /'
        echo "  Nothing here affects the app binary, so the run stops now"
        echo "  instead of burning compute minutes and uploading a build."
        echo "=============================================================="
        exit 1
    fi
fi
# ---- end docs-only guard --------------------------------------------------

# Trust SPM macros/plugins in Xcode Cloud's fresh env (MLX uses MLXHuggingFaceMacros)
defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES
defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES

REPO="$CI_PRIMARY_REPOSITORY_PATH"

# BUILD NUMBERS: Xcode Cloud stamps CFBundleVersion with ITS OWN build number at
# xcodebuild time, overriding anything this script writes (proven on run #639:
# agvtool stamped 641 into every plist + pbxproj, the exported IPA still carried
# 639 = the run number). So: run # IS the build number, the only knob is the
# workflow's "next build number" (Xcode workflow editor — not in the public API),
# and the counter self-heals past a squatted number by just running again (#640
# cleared the 638/639 numbers two local rocket uploads had taken). The agvtool
# stamp below is kept ONLY so non-XCC checkouts of this script's flow get a sane
# number; on XCC it is decorative.
if [ -n "$CI_BUILD_NUMBER" ]; then
    ( cd "$REPO" && xcrun agvtool new-version -all "$CI_BUILD_NUMBER" ) \
        || echo "⚠️ agvtool new-version failed (continuing with committed version)"
fi

# ── Miller Suite registry ────────────────────────────────────────────────────
# Ari/Suite/MillerSuiteRegistry.json is git-ignored (private), but the project
# copies it into the app, so the archive fails without the file. Xcode Cloud
# takes it from the secret environment variable MILLER_SUITE_REGISTRY_B64
# (base64 of the file). Without the secret an empty registry is written: the
# build then succeeds, but the Suite covers nothing in it (Ari's own purchases
# still work), so such a build must not be submitted to the store.
SUITE_REGISTRY="$REPO/Ari/Suite/MillerSuiteRegistry.json"
if [ -n "${MILLER_SUITE_REGISTRY_B64:-}" ]; then
    printf '%s' "$MILLER_SUITE_REGISTRY_B64" | base64 -D > "$SUITE_REGISTRY"
    plutil -convert json -o /dev/null "$SUITE_REGISTRY" \
        || { echo "❌ MILLER_SUITE_REGISTRY_B64 does not decode to JSON"; exit 1; }
    echo "==> Miller Suite registry provided from the environment"
elif [ ! -f "$SUITE_REGISTRY" ]; then
    echo '{}' > "$SUITE_REGISTRY"
    echo "⚠️  MILLER_SUITE_REGISTRY_B64 is not set: EMPTY Miller Suite registry. Do NOT submit this build."
fi

# ── Gemma 4 E2B MLX model ────────────────────────────────────────────────────
MODEL_DIR="$REPO/Ari/Local/gemma-4-e2b-it-4bit"
mkdir -p "$MODEL_DIR"

echo "==> Downloading Gemma 4 E2B MLX model..."

# Round 20: pinned to one commit of the repository (never "main") and every file is checked against a SHA-256 before the build continues. The two
# large files' hashes are the ones Hugging Face publishes for that commit (git-lfs oid); the small files were hashed when the commit was reviewed.
# To move to a newer revision: pick the commit, download the files, update GEMMA_REVISION and every hash below in ONE commit.
GEMMA_REVISION="238767527555cb75a05732a84dff5d6ba0dd6809"
HF_BASE="https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit/resolve/$GEMMA_REVISION"
gemma_sha256() {
    case "$1" in
        config.json) echo 6397cb6eca41b911d1dcab74e17941351057bd759284052a2331918ff6f9246c;;
        generation_config.json) echo d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de;;
        model.safetensors) echo 038e39a37a7667373d2c3991375446b10c96ae1d717a68674870343db376b76e;;
        model.safetensors.index.json) echo edb157dbf495e23f37377af4a628a9ad13c4ee7937f93ccb36ec9e9a19940f16;;
        processor_config.json) echo de3e580aebdc98272d4c4547daffe6525fcbae18a83a0e0bcf0d7444d4ee6f37;;
        tokenizer.json) echo cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f;;
        tokenizer_config.json) echo 080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656;;
        chat_template.jinja) echo 2f1b4d75d067bae3fe44e676721c7f077d243bc007156cb9c2f8b5836613d082;;
        *) echo "";;
    esac
}
for f in config.json generation_config.json model.safetensors model.safetensors.index.json \
         processor_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
    echo "  Downloading $f..."
    # Retry transient network/TLS failures. A single curl exit 35 (SSL connect
    # error) against huggingface.co used to abort the whole archive under set -e,
    # failing the macOS build for reasons that had nothing to do with the app.
    curl -L --fail --progress-bar \
         --retry 5 --retry-delay 3 --retry-all-errors \
         --connect-timeout 30 --max-time 1800 \
         "$HF_BASE/$f" -o "$MODEL_DIR/$f"
    want="$(gemma_sha256 "$f")"
    got="$(shasum -a 256 "$MODEL_DIR/$f" | cut -d' ' -f1)"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        echo "error: $f does not match the pinned SHA-256 (wanted '$want', got '$got'); refusing to build with an unverified model" >&2
        rm -f "$MODEL_DIR/$f"
        exit 1
    fi
done

echo "==> Model ready ($(du -sh "$MODEL_DIR" | cut -f1))"
echo "==> CI setup complete. MLX will compile from source via SPM."
