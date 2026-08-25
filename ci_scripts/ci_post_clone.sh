#!/bin/sh
# Xcode Cloud post-clone script
#
# Downloads the bundled MLX model from HuggingFace (~3.6 GB).
# MLX Swift libraries compile from source via normal SPM resolution.

set -e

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

# Give every Xcode Cloud upload a UNIQUE, increasing build number so it never
# collides with an existing TestFlight build. The committed CURRENT_PROJECT_VERSION
# fell below ASC's max (builds already up to 578), which silently failed the upload
# after a successful archive. CI_BUILD_NUMBER is monotonic per workflow (~run number,
# currently >578) so it clears the existing builds and keeps climbing.
#
# +2 OFFSET (permanent, 2026-08-24): two LOCAL rocket uploads took build numbers
# 638 and 639 while chasing the ITMS-90111 beta-build-machine rejection, so XCC
# run #638's own build 638 bounced ("bundle version must be higher"). The offset
# lifts every future run past the squatted numbers; it must never shrink or
# numbers would repeat. Run # = build # is therefore now run # + 2.
if [ -n "$CI_BUILD_NUMBER" ]; then
    BUILD_NUM=$((CI_BUILD_NUMBER + 2))
    echo "==> Setting CFBundleVersion to CI_BUILD_NUMBER+2=$BUILD_NUM"
    ( cd "$REPO" && xcrun agvtool new-version -all "$BUILD_NUM" ) \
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
    # Retry transient network/TLS failures. A single curl exit 35 (SSL connect
    # error) against huggingface.co used to abort the whole archive under set -e,
    # failing the macOS build for reasons that had nothing to do with the app.
    curl -L --fail --progress-bar \
         --retry 5 --retry-delay 3 --retry-all-errors \
         --connect-timeout 30 --max-time 1800 \
         "$HF_BASE/$f" -o "$MODEL_DIR/$f"
done

echo "==> Model ready ($(du -sh "$MODEL_DIR" | cut -f1))"
echo "==> CI setup complete. MLX will compile from source via SPM."
