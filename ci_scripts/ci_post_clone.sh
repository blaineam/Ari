#!/bin/sh
# Xcode Cloud post-clone script
#
# 1. Downloads the bundled MLX model from HuggingFace (~3.6 GB)
# 2. Builds or restores from cache the MLX xcframeworks
#
# Cache strategy: GitHub Releases, keyed by mlx-swift revision + Xcode build
# version. Set GITHUB_TOKEN (contents: read-write) as a secret environment
# variable in the Xcode Cloud workflow to enable caching.
# Without GITHUB_TOKEN the script falls back to building from source every time
# (via normal SPM resolution — no xcframeworks).

set -e

REPO="$CI_PRIMARY_REPOSITORY_PATH"

# ── 1. Gemma 4 E2B MLX model ─────────────────────────────────────────────────
MODEL_DIR="$REPO/Ari/Local/gemma-4-e2b-it-4bit"
mkdir -p "$MODEL_DIR"

echo "==> [1/2] Downloading Gemma 4 E2B MLX model..."

HF_BASE="https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit/resolve/main"
for f in config.json generation_config.json model.safetensors model.safetensors.index.json \
         processor_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
    echo "  Downloading $f..."
    curl -L --fail --progress-bar "$HF_BASE/$f" -o "$MODEL_DIR/$f"
done

echo "==> Model ready  ($(du -sh "$MODEL_DIR" | cut -f1))"

# ── 2. MLX XCFrameworks (build or cache) ──────────────────────────────────────

if [ -z "${GITHUB_TOKEN:-}" ]; then
    echo "==> [2/2] GITHUB_TOKEN not set — MLX will compile from source via SPM."
    echo "==> CI setup complete."
    exit 0
fi

echo "==> [2/2] Checking for MLX XCFrameworks..."

# ---------------------------------------------------------------------------
# Cache key: mlx-swift rev (from Package.resolved) + Xcode build version
# ---------------------------------------------------------------------------
XCODE_BUILD=$(xcodebuild -version | tail -1 | awk '{print $3}')
MLX_SWIFT_REV=$(python3 -c "
import json, sys
resolved = json.load(open('$REPO/Ari.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'))
for pin in resolved['pins']:
    if pin['identity'] == 'mlx-swift':
        rev = pin['state'].get('revision', '')
        print(rev[:12])
        sys.exit(0)
print('unknown')
" 2>/dev/null || echo "unknown")

CACHE_TAG="mlx-xcfw-${MLX_SWIFT_REV}-xc${XCODE_BUILD}"
GH_REPO="blaineam/Ari"

echo "  Cache key: $CACHE_TAG"
echo "  Xcode: $XCODE_BUILD"
echo "  mlx-swift: $MLX_SWIFT_REV"

# ---------------------------------------------------------------------------
# Helper: download a GitHub Release asset by API URL
# ---------------------------------------------------------------------------
download_asset() {
    _URL="$1"; _DEST="$2"
    echo "  Downloading $(basename "$_DEST")..."
    curl -fL \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/octet-stream" \
        "$_URL" -o "$_DEST"
    echo "  Downloaded: $(du -sh "$_DEST" | cut -f1)"
}

# ---------------------------------------------------------------------------
# Helper: upload a file as a GitHub Release asset
# ---------------------------------------------------------------------------
upload_asset() {
    _BASE="$1"; _FILE="$2"; _NAME="$3"
    _TMP=$(mktemp)
    echo "  Uploading $(du -sh "$_FILE" | cut -f1) -> $_NAME"
    _HTTP=$(curl -sS -X POST \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Content-Type: application/octet-stream" \
        "${_BASE}?name=${_NAME}" \
        --data-binary "@${_FILE}" \
        --max-time 1800 \
        -w "%{http_code}" \
        -o "$_TMP")
    echo "  Upload HTTP $_HTTP"
    if [ "$_HTTP" -lt 200 ] || [ "$_HTTP" -ge 300 ]; then
        head -3 "$_TMP" 2>/dev/null || true
        rm -f "$_TMP"
        return 1
    fi
    rm -f "$_TMP"
}

# ---------------------------------------------------------------------------
# Try to restore from cache
# ---------------------------------------------------------------------------
CACHE_HIT=0
MLX_PKG="$REPO/Packages/mlx-swift"

RELEASE_JSON=$(curl -fsL \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$GH_REPO/releases/tags/$CACHE_TAG" \
    2>/dev/null || echo "")

if [ -n "$RELEASE_JSON" ]; then
    ASSET_URL=$(echo "$RELEASE_JSON" | python3 -c "
import sys, json
release = json.loads(sys.stdin.read(), strict=False)
for asset in release.get('assets', []):
    if asset['name'] == 'mlx-xcframeworks.zip':
        print(asset['url'])
        break
" 2>/dev/null || true)

    if [ -n "$ASSET_URL" ]; then
        echo "  Cache hit — downloading xcframeworks"
        CACHE_DIR="${TMPDIR:-/tmp}/mlx-cache"
        mkdir -p "$CACHE_DIR" "$MLX_PKG"
        download_asset "$ASSET_URL" "$CACHE_DIR/mlx-xcframeworks.zip"
        unzip -o -q "$CACHE_DIR/mlx-xcframeworks.zip" -d "$MLX_PKG"
        rm -f "$CACHE_DIR/mlx-xcframeworks.zip"
        CACHE_HIT=1
        echo "  XCFrameworks restored from cache"
    else
        echo "  Cache release exists but mlx-xcframeworks.zip missing — will build"
    fi
else
    echo "  No cache entry for $CACHE_TAG — will build"
fi

# ---------------------------------------------------------------------------
# Build xcframeworks if cache missed
# ---------------------------------------------------------------------------
if [ "$CACHE_HIT" -eq 0 ]; then
    echo "==> Building MLX xcframeworks from source..."

    BUILD_DIR="${TMPDIR:-/tmp}/mlx-build"
    mkdir -p "$BUILD_DIR/Sources/Dummy"

    echo 'import Foundation' > "$BUILD_DIR/Sources/Dummy/Dummy.swift"

    # Create a minimal SPM package that depends on mlx-swift
    cat > "$BUILD_DIR/Package.swift" << 'PKGSWIFT'
// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "MLXBuild",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "Dummy", targets: ["Dummy"])],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift.git", from: "0.31.1"),
    ],
    targets: [
        .target(name: "Dummy", dependencies: [
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXNN", package: "mlx-swift"),
            .product(name: "MLXOptimizers", package: "mlx-swift"),
            .product(name: "MLXRandom", package: "mlx-swift"),
        ], path: "Sources/Dummy"),
    ]
)
PKGSWIFT

    cd "$BUILD_DIR"
    echo "  Resolving packages..."
    swift package resolve

    # Helper: build a single platform into its DerivedData
    build_platform() {
        _BP_NAME="$1"; _BP_DEST="$2"; _BP_DD="$3"
        echo "  Building $_BP_NAME ($_BP_DEST)..."
        xcodebuild build \
            -scheme MLXBuild \
            -destination "$_BP_DEST" \
            -configuration Release \
            -derivedDataPath "$_BP_DD" \
            -skipPackagePluginValidation \
            -skipMacroValidation \
            2>&1 | tail -5
    }

    # Helper: stage .o → .a, .swiftmodule dirs, .bundle, and Cmlx headers
    stage_products() {
        _SP_DD="$1"; _SP_PRODUCTS="$2"; _SP_STAGE="$3"
        PRODUCTS_DIR="$_SP_DD/Build/Products/$_SP_PRODUCTS"
        mkdir -p "$_SP_STAGE"

        for obj in "$PRODUCTS_DIR"/*.o; do
            NAME=$(basename "$obj" .o)
            [ "$NAME" = "Dummy" ] && continue
            libtool -static -o "$_SP_STAGE/lib${NAME}.a" "$obj" 2>/dev/null
            # Strip debug symbols so .a files don't reference DerivedData .o paths.
            # Without this, dsymutil warns "unable to open object file" during archive.
            strip -S "$_SP_STAGE/lib${NAME}.a" 2>/dev/null || true
        done

        for mod in "$PRODUCTS_DIR"/*.swiftmodule; do
            [ ! -d "$mod" ] && continue
            NAME=$(basename "$mod")
            [ "$NAME" = "Dummy.swiftmodule" ] && continue
            cp -R "$mod" "$_SP_STAGE/$NAME"
        done

        for bundle in "$PRODUCTS_DIR"/*.bundle; do
            [ ! -d "$bundle" ] && continue
            cp -R "$bundle" "$_SP_STAGE/$(basename "$bundle")"
        done

        # Cmlx C headers
        CMLX_HEADERS=$(find "$BUILD_DIR/.build/checkouts/mlx-swift" "$_SP_DD/SourcePackages/checkouts/mlx-swift" \
            -type d -path "*/Source/Cmlx/include" 2>/dev/null | head -1)
        if [ -n "$CMLX_HEADERS" ] && [ -f "$CMLX_HEADERS/mlx.h" ]; then
            mkdir -p "$_SP_STAGE/CmlxHeaders/include"
            cp -R "$CMLX_HEADERS"/* "$_SP_STAGE/CmlxHeaders/include/"
        fi
    }

    # ── Build iOS and Simulator (single-arch builds) ──
    for PLATFORM_INFO in \
        "ios|generic/platform=iOS|Release-iphoneos" \
        "sim|generic/platform=iOS Simulator|Release-iphonesimulator"; do

        PLAT_NAME=$(echo "$PLATFORM_INFO" | cut -d'|' -f1)
        PLAT_DEST=$(echo "$PLATFORM_INFO" | cut -d'|' -f2)
        PLAT_PRODUCTS=$(echo "$PLATFORM_INFO" | cut -d'|' -f3)
        PLAT_DD="${TMPDIR:-/tmp}/mlx-dd-$PLAT_NAME"

        build_platform "$PLAT_NAME" "$PLAT_DEST" "$PLAT_DD"
        stage_products "$PLAT_DD" "$PLAT_PRODUCTS" "${TMPDIR:-/tmp}/mlx-staged-$PLAT_NAME"
        echo "  $PLAT_NAME: $(ls "${TMPDIR:-/tmp}/mlx-staged-$PLAT_NAME"/lib*.a 2>/dev/null | wc -l | tr -d ' ') libraries staged"
    done

    # ── Build macOS for BOTH architectures (arm64 + x86_64) ──
    # Each arch needs its own build because xcodebuild only produces
    # .swiftmodule binaries for the architecture it actually compiles.
    # We then lipo the .a files together and merge .swiftmodule dirs.
    # NOTE: Use -destination "platform=macOS" for both — putting arch in the
    # destination string causes arm64 to fail on Apple Silicon CI runners.
    # Control architecture purely via ARCHS build setting.
    for ARCH in arm64 x86_64; do
        ARCH_DD="${TMPDIR:-/tmp}/mlx-dd-macos-${ARCH}"
        echo "  Building macOS-${ARCH}..."
        xcodebuild build \
            -scheme MLXBuild \
            -destination "platform=macOS" \
            -configuration Release \
            -derivedDataPath "$ARCH_DD" \
            -skipPackagePluginValidation \
            -skipMacroValidation \
            ONLY_ACTIVE_ARCH=YES \
            ARCHS="${ARCH}" \
            2>&1 | tail -20
        stage_products "$ARCH_DD" "Release" "${TMPDIR:-/tmp}/mlx-staged-macos-${ARCH}"
        echo "  macOS-${ARCH} staged files:"
        ls -la "${TMPDIR:-/tmp}/mlx-staged-macos-${ARCH}"/lib*.a 2>/dev/null || echo "    (no .a files!)"
        ls -d "${TMPDIR:-/tmp}/mlx-staged-macos-${ARCH}"/*.swiftmodule 2>/dev/null | head -5 || echo "    (no .swiftmodule dirs!)"
        echo "  macOS-${ARCH}: $(ls "${TMPDIR:-/tmp}/mlx-staged-macos-${ARCH}"/lib*.a 2>/dev/null | wc -l | tr -d ' ') libraries staged"
    done

    # Merge macOS arm64 + x86_64 into a single macOS staging dir
    MACOS_STAGE="${TMPDIR:-/tmp}/mlx-staged-macos"
    ARM64_STAGE="${TMPDIR:-/tmp}/mlx-staged-macos-arm64"
    X86_STAGE="${TMPDIR:-/tmp}/mlx-staged-macos-x86_64"
    mkdir -p "$MACOS_STAGE"

    # lipo .a files together — iterate BOTH stages to catch all libraries
    ALL_LIBS=""
    for LIB in "$ARM64_STAGE"/lib*.a "$X86_STAGE"/lib*.a; do
        [ ! -f "$LIB" ] && continue
        LIBNAME=$(basename "$LIB")
        # Skip if already processed
        echo "$ALL_LIBS" | grep -q "$LIBNAME" && continue
        ALL_LIBS="$ALL_LIBS $LIBNAME"

        ARM64_LIB="$ARM64_STAGE/$LIBNAME"
        X86_LIB="$X86_STAGE/$LIBNAME"

        if [ -f "$ARM64_LIB" ] && [ -f "$X86_LIB" ]; then
            lipo -create "$ARM64_LIB" "$X86_LIB" -output "$MACOS_STAGE/$LIBNAME"
            echo "  lipo: $LIBNAME (universal)"
        elif [ -f "$ARM64_LIB" ]; then
            cp "$ARM64_LIB" "$MACOS_STAGE/$LIBNAME"
            echo "  lipo: $LIBNAME (arm64 only)"
        else
            cp "$X86_LIB" "$MACOS_STAGE/$LIBNAME"
            echo "  lipo: $LIBNAME (x86_64 only)"
        fi
    done

    # Merge .swiftmodule dirs from both arch builds
    for STAGE_DIR in "$ARM64_STAGE" "$X86_STAGE"; do
        for MOD in "$STAGE_DIR"/*.swiftmodule; do
            [ ! -d "$MOD" ] && continue
            MODNAME=$(basename "$MOD")
            mkdir -p "$MACOS_STAGE/$MODNAME"
            # Copy all files, skip if already exists (arm64 files won't overwrite x86_64 and vice versa)
            for F in "$MOD"/*; do
                [ ! -e "$F" ] && continue
                FNAME=$(basename "$F")
                if [ ! -e "$MACOS_STAGE/$MODNAME/$FNAME" ]; then
                    cp -R "$F" "$MACOS_STAGE/$MODNAME/$FNAME"
                fi
            done
        done
    done

    # Copy Cmlx headers + bundles from whichever stage has them
    for STAGE_DIR in "$ARM64_STAGE" "$X86_STAGE"; do
        if [ -d "$STAGE_DIR/CmlxHeaders" ] && [ ! -d "$MACOS_STAGE/CmlxHeaders" ]; then
            cp -R "$STAGE_DIR/CmlxHeaders" "$MACOS_STAGE/CmlxHeaders"
        fi
        for bundle in "$STAGE_DIR"/*.bundle; do
            [ ! -d "$bundle" ] && continue
            BNAME=$(basename "$bundle")
            [ ! -d "$MACOS_STAGE/$BNAME" ] && cp -R "$bundle" "$MACOS_STAGE/$BNAME"
        done
    done

    echo "  macOS (universal): $(ls "$MACOS_STAGE"/lib*.a 2>/dev/null | wc -l | tr -d ' ') libraries staged"
    echo "  macOS swiftmodule dirs: $(ls -d "$MACOS_STAGE"/*.swiftmodule 2>/dev/null | wc -l | tr -d ' ')"

    # Copy Cmlx C headers to all platforms (they're platform-independent)
    CMLX_SRC=""
    for PLAT in macos ios sim; do
        [ -d "${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include" ] && CMLX_SRC="${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include" && break
    done
    if [ -n "$CMLX_SRC" ]; then
        for PLAT in macos ios sim; do
            if [ ! -d "${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include" ]; then
                mkdir -p "${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include"
                cp -R "$CMLX_SRC"/* "${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include/"
            fi
        done
    fi

    # Create xcframeworks
    # xcodebuild -create-xcframework auto-creates .swiftmodule dirs with
    # .swiftdoc/.abi.json but STRIPS binary .swiftmodule files (since there
    # are no .swiftinterface files without BUILD_LIBRARY_FOR_DISTRIBUTION).
    # We inject the binary .swiftmodule files after creation.
    # Only Cmlx needs -headers for its C header files.
    echo "  Creating xcframeworks..."
    XCF_DIR="${TMPDIR:-/tmp}/mlx-xcframeworks"
    mkdir -p "$XCF_DIR"

    LIBS=$(ls "${TMPDIR:-/tmp}/mlx-staged-macos"/lib*.a 2>/dev/null | xargs -I{} basename {} .a | sed 's/^lib//')

    for NAME in $LIBS; do
        ARGS=""
        for PLAT in macos ios sim; do
            LIB="${TMPDIR:-/tmp}/mlx-staged-$PLAT/lib${NAME}.a"
            [ ! -f "$LIB" ] && continue
            ARGS="$ARGS -library $LIB"

            # Only Cmlx needs C headers
            if [ "$NAME" = "Cmlx" ] && [ -d "${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include" ]; then
                ARGS="$ARGS -headers ${TMPDIR:-/tmp}/mlx-staged-$PLAT/CmlxHeaders/include"
            fi
        done

        [ -z "$ARGS" ] && continue

        xcodebuild -create-xcframework $ARGS -output "$XCF_DIR/${NAME}.xcframework" 2>&1 | tail -2 || {
            echo "  WARNING: ${NAME}.xcframework creation failed"
        }
    done

    # Inject binary .swiftmodule files into the auto-created .swiftmodule dirs.
    # xcodebuild creates the directory structure but strips the binary files.
    INJECTED=0
    for NAME in $LIBS; do
        XCF="$XCF_DIR/${NAME}.xcframework"
        [ ! -d "$XCF" ] && continue

        for PLAT in macos ios sim; do
            SWIFTMOD="${TMPDIR:-/tmp}/mlx-staged-$PLAT/${NAME}.swiftmodule"
            [ ! -d "$SWIFTMOD" ] && continue

            # Find binary .swiftmodule files and copy into matching xcframework dirs
            find "$SWIFTMOD" -name "*.swiftmodule" -type f | while read -r MODFILE; do
                MODNAME=$(basename "$MODFILE")
                # Find the matching file location in the xcframework
                DEST=$(find "$XCF" -path "*/${NAME}.swiftmodule" -type d | while read -r XCFMOD; do
                    # Check this is the right platform by looking for matching .swiftdoc
                    DOCNAME=$(echo "$MODNAME" | sed 's/\.swiftmodule$/.swiftdoc/')
                    if [ -f "$XCFMOD/$DOCNAME" ]; then
                        echo "$XCFMOD"
                        break
                    fi
                done)
                if [ -n "$DEST" ]; then
                    cp "$MODFILE" "$DEST/$MODNAME"
                    INJECTED=$((INJECTED + 1))
                fi
            done
        done
    done
    echo "  Injected $INJECTED binary .swiftmodule file(s)"

    echo "  XCFrameworks created: $(ls "$XCF_DIR"/*.xcframework 2>/dev/null | wc -l | tr -d ' ') modules"

    # Move to final location
    mkdir -p "$MLX_PKG"
    cp -R "$XCF_DIR"/*.xcframework "$MLX_PKG/" 2>/dev/null || true

    # Copy resource bundles (e.g. mlx-swift_Cmlx.bundle containing default.metallib)
    # These are platform-specific; prefer macos stage, fall back to others.
    for PLAT in macos ios sim; do
        for bundle in "${TMPDIR:-/tmp}/mlx-staged-$PLAT"/*.bundle; do
            [ ! -d "$bundle" ] && continue
            BNAME=$(basename "$bundle")
            if [ ! -d "$MLX_PKG/$BNAME" ]; then
                cp -R "$bundle" "$MLX_PKG/$BNAME"
                echo "  Copied resource bundle: $BNAME (from $PLAT)"
            fi
        done
    done

    # Upload to cache
    echo "  Uploading xcframeworks to GitHub cache..."
    _CREATE_TMP=$(mktemp)
    _CREATE_HTTP=$(curl -sS -X POST \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -H "Content-Type: application/json" \
        "https://api.github.com/repos/$GH_REPO/releases" \
        -d "{
            \"tag_name\": \"$CACHE_TAG\",
            \"name\": \"MLX XCFrameworks (mlx@${MLX_SWIFT_REV}, xc${XCODE_BUILD})\",
            \"body\": \"Pre-built MLX Swift XCFrameworks.\\nmlx-swift: ${MLX_SWIFT_REV}\\nXcode: ${XCODE_BUILD}\\nBuilt: $(date -u +%Y-%m-%dT%H:%M:%SZ)\",
            \"draft\": false,
            \"prerelease\": true
        }" \
        -w "%{http_code}" \
        -o "$_CREATE_TMP")

    if [ "$_CREATE_HTTP" -ge 200 ] && [ "$_CREATE_HTTP" -lt 300 ]; then
        RELEASE_RESP=$(cat "$_CREATE_TMP")
    else
        echo "  Create release failed (HTTP $_CREATE_HTTP); fetching existing..."
        RELEASE_RESP=$(curl -sS \
            -H "Authorization: Bearer $GITHUB_TOKEN" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/$GH_REPO/releases/tags/$CACHE_TAG" \
            || echo "")
    fi
    rm -f "$_CREATE_TMP"

    UPLOAD_BASE=$(echo "$RELEASE_RESP" | grep -o '"upload_url":[[:space:]]*"https://[^{]*' | grep -o 'https://[^"]*' | head -1)

    if [ -n "$UPLOAD_BASE" ]; then
        cd "$MLX_PKG"
        zip -r -q /tmp/mlx-xcframeworks.zip *.xcframework *.bundle
        upload_asset "$UPLOAD_BASE" /tmp/mlx-xcframeworks.zip mlx-xcframeworks.zip && \
            echo "  Cached xcframeworks uploaded" || \
            echo "  WARNING: Upload failed (non-fatal)"
        rm -f /tmp/mlx-xcframeworks.zip
    else
        echo "  WARNING: Could not get upload URL — cache upload skipped"
    fi

    # Debug symbols are stripped from .a files (strip -S) during staging,
    # so DerivedData .o paths are no longer referenced. Safe to clean up.
    rm -rf "$XCF_DIR" "${TMPDIR:-/tmp}"/mlx-dd-* "${TMPDIR:-/tmp}"/mlx-staged-* "$BUILD_DIR"
fi

# ---------------------------------------------------------------------------
# Setup local package override
# ---------------------------------------------------------------------------
XCF_COUNT=$(ls "$MLX_PKG"/*.xcframework 2>/dev/null | wc -l | tr -d ' ')
if [ "$XCF_COUNT" -gt 0 ]; then
    echo "  Setting up local mlx-swift package ($XCF_COUNT xcframeworks)..."

    mkdir -p "$MLX_PKG/Sources"
    cat > "$MLX_PKG/Sources/Bridge.swift" << 'SWIFT'
// Bridge target for mlx-swift binary package
import Foundation
SWIFT

    # Copy resource bundles (metallib etc.) into Sources so SPM can include them
    for bundle in "$MLX_PKG"/*.bundle; do
        [ ! -d "$bundle" ] && continue
        cp -R "$bundle" "$MLX_PKG/Sources/$(basename "$bundle")"
        echo "  Placed $(basename "$bundle") in Sources/ for SPM resource bundling"
    done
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
        .target(
            name: "MLXBridge",
            dependencies: [
                "Cmlx", "MLX", "MLXNN", "MLXOptimizers", "MLXRandom",
                .product(name: "Numerics", package: "swift-numerics"),
            ],
            path: "Sources",
            sources: ["Bridge.swift"],
            resources: [.copy("mlx-swift_Cmlx.bundle")],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalPerformanceShadersGraph"),
            ]
        ),
    ]
)
SWIFT

    # Inject local package reference into xcodeproj
    PBXPROJ="$REPO/Ari.xcodeproj/project.pbxproj"
    if [ -f "$PBXPROJ" ]; then
        echo "  Injecting local mlx-swift package reference into xcodeproj..."

        sed -i '' 's|0DMLX00020000000000000002 /\* XCRemoteSwiftPackageReference "mlx-swift-lm" \*/,|0DMLX00050000000000000001 /* XCLocalSwiftPackageReference "Packages/mlx-swift" */,\
				0DMLX00020000000000000002 /* XCRemoteSwiftPackageReference "mlx-swift-lm" */,|' "$PBXPROJ"

        sed -i '' 's|		0DMLX00020000000000000002 /\* XCRemoteSwiftPackageReference "mlx-swift-lm" \*/ = {|		0DMLX00050000000000000001 /* XCLocalSwiftPackageReference "Packages/mlx-swift" */ = {\
			isa = XCLocalSwiftPackageReference;\
			relativePath = Packages/mlx-swift;\
		};\
		0DMLX00020000000000000002 /* XCRemoteSwiftPackageReference "mlx-swift-lm" */ = {|' "$PBXPROJ"

        sed -i '' '/0DMLX00030000000000000001/,/};/{/package = /d;}' "$PBXPROJ"
        sed -i '' '/0DMLX00030000000000000002/,/};/{/package = /d;}' "$PBXPROJ"

        echo "  xcodeproj updated for local mlx-swift package"
    fi

    # Debug: verify xcframework contents
    echo "  === XCFramework verification ==="
    for xcf in "$MLX_PKG"/*.xcframework; do
        XCFNAME=$(basename "$xcf")
        PLATFORMS=$(find "$xcf" -maxdepth 1 -type d ! -name "*.xcframework" | xargs -I{} basename {} | tr '\n' ' ')
        MODFILES=$(find "$xcf" -name "*.swiftmodule" -type f 2>/dev/null | wc -l | tr -d ' ')
        MODNAMES=$(find "$xcf" -name "*.swiftmodule" -type f 2>/dev/null | xargs -I{} basename {} | sort -u | tr '\n' ' ')
        HEADERS=$(find "$xcf" -name "*.h" -type f 2>/dev/null | wc -l | tr -d ' ')
        echo "  $XCFNAME: platforms=[$PLATFORMS] swiftmods=$MODFILES headers=$HEADERS"
        [ -n "$MODNAMES" ] && echo "    modules: $MODNAMES"
        # Show architectures for any .a files
        for afile in $(find "$xcf" -name "*.a" -type f 2>/dev/null); do
            ARCHS_IN_LIB=$(lipo -archs "$afile" 2>/dev/null || echo "unknown")
            echo "    $(basename "$(dirname "$afile")")/$(basename "$afile"): $ARCHS_IN_LIB"
        done
    done
    echo "  ==="

    echo "==> MLX XCFrameworks ready ($XCF_COUNT modules)"
else
    echo "  No xcframeworks available — MLX will compile from source via SPM."
fi

echo "==> CI setup complete."
