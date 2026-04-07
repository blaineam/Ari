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

# ── 2. MLX XCFrameworks (optional) ──────────────────────────────────────────
# If GITHUB_TOKEN is set, download pre-built MLX xcframeworks from the
# GitHub Release created by build-mlx-xcframeworks workflow.
# The zip contains xcframeworks + a Package.swift with binary targets.
# On cache miss, Xcode falls back to compiling from source packages.

if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "==> [2/2] Checking for MLX XCFrameworks..."

    GH_REPO="blaineam/Ari"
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

        # Verify Xcode version matches (binary .swiftmodule files are compiler-specific)
        CURRENT_XC_BUILD=$(xcodebuild -version | tail -1 | awk '{print $3}')
        TAG_XC_BUILD=$(echo "$CACHE_TAG" | sed 's/.*-xc//')
        if [ "$CURRENT_XC_BUILD" != "$TAG_XC_BUILD" ]; then
            echo "  WARNING: Xcode version mismatch — xcframeworks built with $TAG_XC_BUILD, current is $CURRENT_XC_BUILD"
            echo "  Skipping xcframeworks, will compile from source."
            CACHE_TAG=""
        fi
    fi

    if [ -n "$CACHE_TAG" ]; then
        DOWNLOAD_URL=$(curl -sf -H "Authorization: token $GITHUB_TOKEN" \
            "https://api.github.com/repos/${GH_REPO}/releases/tags/${CACHE_TAG}" \
            | python3 -c "
import sys, json
release = json.load(sys.stdin)
for asset in release.get('assets', []):
    if asset['name'] == 'mlx-xcframeworks.zip':
        print(asset['url'])
        break
" 2>/dev/null || true)

        if [ -n "$DOWNLOAD_URL" ]; then
            CACHE_DIR="${TMPDIR:-/tmp}/mlx-cache"
            mkdir -p "$CACHE_DIR"
            echo "  Downloading mlx-xcframeworks.zip..."
            if curl -sfL -H "Authorization: token $GITHUB_TOKEN" \
                    -H "Accept: application/octet-stream" \
                    "$DOWNLOAD_URL" -o "$CACHE_DIR/mlx-xcframeworks.zip"; then
                echo "  Downloaded ($(du -h "$CACHE_DIR/mlx-xcframeworks.zip" | cut -f1))"

                # Extract into Packages/mlx-swift — overrides remote mlx-swift with binaries
                MLX_PKG="$REPO/Packages/mlx-swift"
                mkdir -p "$MLX_PKG/Sources"
                unzip -o -q "$CACHE_DIR/mlx-xcframeworks.zip" -d "$MLX_PKG"
                rm -f "$CACHE_DIR/mlx-xcframeworks.zip"
                echo "  Extracted xcframeworks to $MLX_PKG"
                echo "  XCFrameworks: $(ls "$MLX_PKG"/*.xcframework 2>/dev/null | wc -l | tr -d ' ') modules"

                # Create Package.swift for local binary override
                cat > "$MLX_PKG/Sources/Bridge.swift" << 'SWIFT'
// Bridge target for mlx-swift binary package
import Foundation
SWIFT
                cat > "$MLX_PKG/Package.swift" << 'SWIFT'
// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "mlx-swift",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MLX", targets: ["MLXBridge"]),
        .library(name: "MLXNN", targets: ["MLXBridge"]),
        .library(name: "MLXOptimizers", targets: ["MLXBridge"]),
        .library(name: "MLXRandom", targets: ["MLXBridge"]),
        .library(name: "MLXFast", targets: ["MLXBridge"]),
        .library(name: "MLXFFT", targets: ["MLXBridge"]),
        .library(name: "MLXLinalg", targets: ["MLXBridge"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-numerics", from: "1.0.0"),
    ],
    targets: [
        .binaryTarget(name: "Cmlx", path: "Cmlx.xcframework"),
        .binaryTarget(name: "MLX", path: "MLX.xcframework"),
        .binaryTarget(name: "MLXNN", path: "MLXNN.xcframework"),
        .binaryTarget(name: "MLXOptimizers", path: "MLXOptimizers.xcframework"),
        .binaryTarget(name: "MLXRandom", path: "MLXRandom.xcframework"),
        .binaryTarget(name: "MLXFast", path: "MLXFast.xcframework"),
        .binaryTarget(name: "MLXFFT", path: "MLXFFT.xcframework"),
        .binaryTarget(name: "MLXLinalg", path: "MLXLinalg.xcframework"),
        .target(
            name: "MLXBridge",
            dependencies: [
                "Cmlx", "MLX", "MLXNN", "MLXOptimizers", "MLXRandom",
                "MLXFast", "MLXFFT", "MLXLinalg",
                .product(name: "Numerics", package: "swift-numerics"),
            ],
            path: "Sources",
            sources: ["Bridge.swift"]
        ),
    ]
)
SWIFT
                echo "  Created Package.swift and Bridge.swift"

                # Add local package reference to xcodeproj so SPM uses prebuilt binaries
                PBXPROJ="$REPO/Ari.xcodeproj/project.pbxproj"
                if [ -f "$PBXPROJ" ]; then
                    echo "  Adding local mlx-swift package reference to xcodeproj..."

                    # Add XCLocalSwiftPackageReference to package references list
                    sed -i '' 's|0DMLX00020000000000000002 /\* XCRemoteSwiftPackageReference "mlx-swift-lm" \*/,|0DMLX00050000000000000001 /* XCLocalSwiftPackageReference "Packages/mlx-swift" */,\
				0DMLX00020000000000000002 /* XCRemoteSwiftPackageReference "mlx-swift-lm" */,|' "$PBXPROJ"

                    # Add the XCLocalSwiftPackageReference definition
                    sed -i '' 's|		0DMLX00020000000000000002 /\* XCRemoteSwiftPackageReference "mlx-swift-lm" \*/ = {|		0DMLX00050000000000000001 /* XCLocalSwiftPackageReference "Packages/mlx-swift" */ = {\
			isa = XCLocalSwiftPackageReference;\
			relativePath = Packages/mlx-swift;\
		};\
		0DMLX00020000000000000002 /* XCRemoteSwiftPackageReference "mlx-swift-lm" */ = {|' "$PBXPROJ"

                    # Remove package refs from MLX and MLXRandom so they resolve from local
                    sed -i '' '/0DMLX00030000000000000001/,/};/{/package = /d;}' "$PBXPROJ"
                    sed -i '' '/0DMLX00030000000000000002/,/};/{/package = /d;}' "$PBXPROJ"

                    echo "  xcodeproj updated for local mlx-swift package"
                fi

                echo "==> MLX XCFrameworks ready"
            else
                echo "  WARNING: Failed to download xcframeworks, will compile from source."
            fi
        else
            echo "  No mlx-xcframeworks.zip in release $CACHE_TAG, will compile from source."
        fi
    else
        echo "  No mlx-xcfw-* release found, will compile from source."
    fi
else
    echo "==> [2/2] GITHUB_TOKEN not set, skipping MLX XCFrameworks check."
fi

echo "==> CI setup complete."
