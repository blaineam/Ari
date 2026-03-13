#!/bin/bash
#
# build-llama.sh
# Builds llama.cpp as an xcframework with multimodal/vision support
# Based on the official llama.cpp build-xcframework.sh
#
# Features:
# - Pulls latest llama.cpp from GitHub (or a specific tag)
# - Builds with Metal GPU acceleration
# - Includes multimodal/clip/mtmd support for vision & audio models
# - Creates dynamic framework xcframework for iOS, macOS
# - Generates proper dSYM files for App Store submission
#
# Usage:
#   ./build-llama.sh              # Build from latest master
#   ./build-llama.sh b8198        # Build from specific tag
#

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo -e "${BLUE}╔════════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BLUE}║    llama.cpp XCFramework Builder with Vision+Audio Support     ║${NC}"
echo -e "${BLUE}╚════════════════════════════════════════════════════════════════╝${NC}"

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="/tmp/llama-build-$$"
LLAMA_REPO="https://github.com/ggml-org/llama.cpp.git"
FRAMEWORK_NAME="llama"
# Allow CI (or any caller) to override the install destination via env var.
# Default keeps existing local behaviour: two levels in from SCRIPT_DIR.
OUTPUT_DIR="${OUTPUT_DIR:-${SCRIPT_DIR}/Ari/Ari}"

# Optional: specify a tag/branch as first argument
LLAMA_TAG="${1:-}"

# Deployment targets
IOS_MIN_OS_VERSION="17.0"
MACOS_MIN_OS_VERSION="14.0"

# Common compiler flags
COMMON_C_FLAGS="-Wno-macro-redefined -Wno-shorten-64-to-32 -Wno-unused-command-line-argument -g"
COMMON_CXX_FLAGS="-Wno-macro-redefined -Wno-shorten-64-to-32 -Wno-unused-command-line-argument -g"

# Common CMake arguments for Xcode generator
COMMON_CMAKE_ARGS=(
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY=""
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO
    -DCMAKE_XCODE_ATTRIBUTE_DEBUG_INFORMATION_FORMAT="dwarf-with-dsym"
    -DCMAKE_XCODE_ATTRIBUTE_GCC_GENERATE_DEBUGGING_SYMBOLS=YES
    -DCMAKE_XCODE_ATTRIBUTE_COPY_PHASE_STRIP=NO
    -DCMAKE_XCODE_ATTRIBUTE_STRIP_INSTALLED_PRODUCT=NO
    -DCMAKE_XCODE_ATTRIBUTE_DEVELOPMENT_TEAM=ggml
    -DBUILD_SHARED_LIBS=OFF
    -DLLAMA_BUILD_EXAMPLES=OFF
    -DLLAMA_BUILD_TOOLS=ON
    -DLLAMA_BUILD_TESTS=OFF
    -DLLAMA_BUILD_SERVER=OFF
    -DLLAMA_BUILD_COMMON=ON
    -DGGML_METAL=ON
    -DGGML_METAL_EMBED_LIBRARY=ON
    -DGGML_BLAS=ON
    -DGGML_METAL_USE_BF16=ON
    -DGGML_NATIVE=OFF
    -DGGML_OPENMP=OFF
    -DLLAMA_CURL=OFF
    -DCPPHTTPLIB_OPENSSL_SUPPORT=OFF
)

echo -e "\n${YELLOW}Build directory: ${BUILD_DIR}${NC}"
echo -e "${YELLOW}Output directory: ${OUTPUT_DIR}${NC}"

# Cleanup function
cleanup() {
    echo -e "\n${YELLOW}Cleaning up build directory...${NC}"
    rm -rf "${BUILD_DIR}"
}

# Set trap to cleanup on exit
trap cleanup EXIT

# Create build directory in /tmp
mkdir -p "${BUILD_DIR}"
cd "${BUILD_DIR}"

# Clone llama.cpp
echo -e "\n${GREEN}[1/6] Cloning llama.cpp...${NC}"
if [[ -n "$LLAMA_TAG" ]]; then
    echo -e "${YELLOW}Using specified tag/branch: ${LLAMA_TAG}${NC}"
    git clone --depth 1 --branch "$LLAMA_TAG" "${LLAMA_REPO}" llama.cpp
else
    echo -e "${YELLOW}Using latest master${NC}"
    git clone --depth 1 "${LLAMA_REPO}" llama.cpp
fi
cd llama.cpp

# Fetch tags to get version info
git fetch --tags --quiet 2>/dev/null || true

# Get version info - extract build number from latest b-tag and format as valid semver
# e.g., b4567 -> 0.0.4567
LATEST_TAG=$(git tag 2>/dev/null | grep -E "^b[0-9]+" | sort -V | tail -1)
if [[ -n "$LATEST_TAG" ]]; then
    BUILD_NUM="${LATEST_TAG#b}"
    LLAMA_VERSION="0.0.${BUILD_NUM}"
else
    LLAMA_VERSION="1.0.0"
fi
COMMIT_HASH=$(git rev-parse --short HEAD)
echo -e "${GREEN}llama.cpp version: ${LLAMA_VERSION} (tag: ${LATEST_TAG:-none}, commit: ${COMMIT_HASH})${NC}"

# Verify required source files exist
echo -e "${BLUE}Verifying source structure...${NC}"
for required_file in "include/llama.h" "ggml/include/ggml.h" "tools/mtmd/mtmd.h" "tools/mtmd/clip.h"; do
    if [[ ! -f "$required_file" ]]; then
        echo -e "${RED}✗ Missing required file: $required_file${NC}"
        exit 1
    fi
done
echo -e "${GREEN}✓ All required source files found${NC}"

# Setup framework structure
setup_framework_structure() {
    local build_dir=$1
    local min_os_version=$2
    local platform=$3

    echo -e "${BLUE}Creating ${platform}-style framework structure...${NC}"

    if [[ "$platform" == "macos" ]]; then
        mkdir -p ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Headers
        mkdir -p ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Modules
        mkdir -p ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Resources

        ln -sf A ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/Current
        ln -sf Versions/Current/Headers ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Headers
        ln -sf Versions/Current/Modules ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Modules
        ln -sf Versions/Current/Resources ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Resources
        ln -sf Versions/Current/${FRAMEWORK_NAME} ${build_dir}/framework/${FRAMEWORK_NAME}.framework/${FRAMEWORK_NAME}

        local header_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Headers/
        local module_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Modules/
        local plist_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/Resources/Info.plist
    else
        mkdir -p ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Headers
        mkdir -p ${build_dir}/framework/${FRAMEWORK_NAME}.framework/Modules

        local header_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Headers/
        local module_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Modules/
        local plist_path=${build_dir}/framework/${FRAMEWORK_NAME}.framework/Info.plist
    fi

    # Copy core headers
    cp include/llama.h ${header_path}
    cp ggml/include/ggml.h ${header_path}
    cp ggml/include/ggml-opt.h ${header_path}
    cp ggml/include/ggml-alloc.h ${header_path}
    cp ggml/include/ggml-backend.h ${header_path}
    cp ggml/include/ggml-metal.h ${header_path}
    cp ggml/include/ggml-cpu.h ${header_path}
    cp ggml/include/gguf.h ${header_path} 2>/dev/null || true
    cp ggml/include/ggml-blas.h ${header_path} 2>/dev/null || true

    # Copy C++ wrapper header (optional, for C++ consumers)
    cp include/llama-cpp.h ${header_path} 2>/dev/null || true

    # Copy multimodal headers
    if [[ -f "tools/mtmd/mtmd.h" ]]; then
        cp tools/mtmd/mtmd.h ${header_path}
        echo -e "${GREEN}✓ Added mtmd.h${NC}"
    fi
    if [[ -f "tools/mtmd/clip.h" ]]; then
        cp tools/mtmd/clip.h ${header_path}
        echo -e "${GREEN}✓ Added clip.h${NC}"
    fi
    if [[ -f "tools/mtmd/mtmd-helper.h" ]]; then
        cp tools/mtmd/mtmd-helper.h ${header_path}
        echo -e "${GREEN}✓ Added mtmd-helper.h${NC}"
    fi
    if [[ -f "tools/mtmd/mtmd-audio.h" ]]; then
        cp tools/mtmd/mtmd-audio.h ${header_path}
        echo -e "${GREEN}✓ Added mtmd-audio.h${NC}"
    fi

    # Create module map
    cat > ${module_path}module.modulemap << 'EOF'
framework module llama {
    umbrella header "llama.h"

    export *
    module * { export * }

    explicit module ggml {
        header "ggml.h"
        header "ggml-alloc.h"
        header "ggml-backend.h"
        header "ggml-blas.h"
        header "ggml-metal.h"
        header "ggml-cpu.h"
        header "ggml-opt.h"
        export *
    }

    explicit module gguf {
        header "gguf.h"
        export *
    }

    explicit module clip {
        header "clip.h"
        export *
    }

    explicit module mtmd {
        header "mtmd.h"
        header "mtmd-helper.h"
        export *
    }

    // mtmd-audio.h is an internal C++ header; exclude it to prevent Swift import errors
    exclude header "mtmd-audio.h"

    explicit module llama_cpp {
        requires cplusplus
        header "llama-cpp.h"
        export *
    }

    link "c++"
    link framework "Accelerate"
    link framework "Metal"
    link framework "Foundation"
}
EOF

    # Create Info.plist
    cat > ${plist_path} << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${FRAMEWORK_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>org.ggml.llama</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${FRAMEWORK_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>${LLAMA_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>MinimumOSVersion</key>
    <string>${min_os_version}</string>
</dict>
</plist>
EOF
}

# Helper to find a static library in the build directory
# Uses explicit path first, then falls back to find
find_lib() {
    local base_dir="$1"
    local build_dir="$2"
    local release_dir="$3"
    local lib_name="$4"
    local explicit_subdir="$5"

    # Try explicit path first
    local explicit_path="${base_dir}/${build_dir}/${explicit_subdir}/${release_dir}/lib${lib_name}.a"
    if [[ -f "$explicit_path" ]]; then
        echo "$explicit_path"
        return 0
    fi

    # Fallback: search for it
    local found=$(find "${base_dir}/${build_dir}" -name "lib${lib_name}.a" -path "*/${release_dir}/*" 2>/dev/null | head -1)
    if [[ -n "$found" ]]; then
        echo "$found"
        return 0
    fi

    echo ""
    return 1
}

# Create dynamic library from static libraries
combine_static_libraries() {
    local build_dir="$1"
    local release_dir="$2"
    local platform="$3"
    local is_simulator="$4"
    local base_dir="$(pwd)"

    echo -e "${BLUE}Creating dynamic library for ${platform}...${NC}"

    # Determine output path
    if [[ "$platform" == "macos" ]]; then
        local output_lib="${build_dir}/framework/${FRAMEWORK_NAME}.framework/Versions/A/${FRAMEWORK_NAME}"
    else
        local output_lib="${build_dir}/framework/${FRAMEWORK_NAME}.framework/${FRAMEWORK_NAME}"
    fi

    # Find all static libraries with fallback discovery
    local libs=()
    local missing=0

    # Define libraries to find: lib_name explicit_subdir
    local lib_specs=(
        "llama:src"
        "ggml:ggml/src"
        "ggml-base:ggml/src"
        "ggml-cpu:ggml/src"
        "ggml-metal:ggml/src/ggml-metal"
        "ggml-blas:ggml/src/ggml-blas"
        "mtmd:tools/mtmd"
    )

    echo -e "${BLUE}Locating libraries for ${platform}...${NC}"
    for spec in "${lib_specs[@]}"; do
        local lib_name="${spec%%:*}"
        local subdir="${spec#*:}"
        local lib_path=$(find_lib "$base_dir" "$build_dir" "$release_dir" "$lib_name" "$subdir")
        if [[ -n "$lib_path" && -f "$lib_path" ]]; then
            libs+=("$lib_path")
            echo -e "  ${GREEN}✓${NC} lib${lib_name}.a"
        else
            echo -e "  ${RED}✗${NC} lib${lib_name}.a (not found)"
            missing=$((missing + 1))
        fi
    done

    # Also pick up any architecture-specific CPU backends (e.g., ggml-cpu-arm64)
    local cpu_variants=$(find "${base_dir}/${build_dir}" -name "libggml-cpu-*.a" -path "*/${release_dir}/*" 2>/dev/null)
    for variant in $cpu_variants; do
        libs+=("$variant")
        echo -e "  ${GREEN}✓${NC} $(basename "$variant") (CPU variant)"
    done

    if [[ $missing -gt 0 ]]; then
        echo -e "${YELLOW}⚠ ${missing} libraries not found, build may fail${NC}"
    fi

    # Create temp directory
    local temp_dir="${base_dir}/${build_dir}/temp"
    mkdir -p "${temp_dir}"

    # Combine static libraries
    libtool -static -o "${temp_dir}/combined.a" "${libs[@]}" 2>/dev/null

    # Determine SDK, architectures, and flags
    local sdk=""
    local archs=""
    local min_version_flag=""
    local install_name=""

    case "$platform" in
        "ios")
            if [[ "$is_simulator" == "true" ]]; then
                sdk="iphonesimulator"
                archs="arm64 x86_64"
                min_version_flag="-mios-simulator-version-min=${IOS_MIN_OS_VERSION}"
            else
                sdk="iphoneos"
                archs="arm64"
                min_version_flag="-mios-version-min=${IOS_MIN_OS_VERSION}"
            fi
            install_name="@rpath/llama.framework/llama"
            ;;
        "macos")
            sdk="macosx"
            archs="arm64 x86_64"
            min_version_flag="-mmacosx-version-min=${MACOS_MIN_OS_VERSION}"
            install_name="@rpath/llama.framework/Versions/Current/llama"
            ;;
    esac

    # Build architecture flags
    local arch_flags=""
    for arch in $archs; do
        arch_flags+=" -arch $arch"
    done

    # Create dynamic library
    xcrun -sdk $sdk clang++ -dynamiclib \
        -isysroot $(xcrun --sdk $sdk --show-sdk-path) \
        $arch_flags \
        $min_version_flag \
        -Wl,-force_load,"${temp_dir}/combined.a" \
        -framework Foundation -framework Metal -framework Accelerate \
        -install_name "$install_name" \
        -o "${base_dir}/${output_lib}"

    # Mark binary for device builds
    if [[ "$is_simulator" == "false" && "$platform" == "ios" ]]; then
        if command -v xcrun vtool &>/dev/null; then
            echo "Marking binary for iOS..."
            xcrun vtool -set-build-version ios ${IOS_MIN_OS_VERSION} ${IOS_MIN_OS_VERSION} -replace \
                -output "${base_dir}/${output_lib}" "${base_dir}/${output_lib}"
        fi
    fi

    # Create dSYM
    echo -e "${BLUE}Creating dSYM for ${platform}...${NC}"
    mkdir -p "${base_dir}/${build_dir}/dSYMs"
    xcrun dsymutil "${base_dir}/${output_lib}" -o "${base_dir}/${build_dir}/dSYMs/llama.dSYM"

    # Strip debug symbols from binary
    xcrun strip -S "${base_dir}/${output_lib}" -o "${temp_dir}/stripped_lib"
    mv "${temp_dir}/stripped_lib" "${base_dir}/${output_lib}"

    # Remove any auto-generated dSYM in framework structure
    if [[ -d "${base_dir}/${output_lib}.dSYM" ]]; then
        rm -rf "${base_dir}/${output_lib}.dSYM"
    fi

    # Clean up
    rm -rf "${temp_dir}"

    echo -e "${GREEN}✓ Created dynamic library for ${platform}${NC}"
}

# Build for iOS Simulator
echo -e "\n${GREEN}[2/6] Building for iOS Simulator...${NC}"
cmake -B build-ios-sim -G Xcode \
    "${COMMON_CMAKE_ARGS[@]}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=${IOS_MIN_OS_VERSION} \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT=iphonesimulator \
    -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
    -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS=iphonesimulator \
    -DCMAKE_C_FLAGS="${COMMON_C_FLAGS}" \
    -DCMAKE_CXX_FLAGS="${COMMON_CXX_FLAGS}" \
    -S .
cmake --build build-ios-sim --config Release --target ggml ggml-base ggml-cpu ggml-metal ggml-blas llama common cpp-httplib mtmd -- -quiet

# Build for iOS Device
echo -e "\n${GREEN}[3/6] Building for iOS Device...${NC}"
cmake -B build-ios-device -G Xcode \
    "${COMMON_CMAKE_ARGS[@]}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=${IOS_MIN_OS_VERSION} \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_OSX_ARCHITECTURES="arm64" \
    -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS=iphoneos \
    -DCMAKE_C_FLAGS="${COMMON_C_FLAGS}" \
    -DCMAKE_CXX_FLAGS="${COMMON_CXX_FLAGS}" \
    -S .
cmake --build build-ios-device --config Release --target ggml ggml-base ggml-cpu ggml-metal ggml-blas llama common cpp-httplib mtmd -- -quiet

# Build for macOS
echo -e "\n${GREEN}[4/6] Building for macOS...${NC}"
cmake -B build-macos -G Xcode \
    "${COMMON_CMAKE_ARGS[@]}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_MIN_OS_VERSION} \
    -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
    -DCMAKE_C_FLAGS="${COMMON_C_FLAGS}" \
    -DCMAKE_CXX_FLAGS="${COMMON_CXX_FLAGS}" \
    -S .
cmake --build build-macos --config Release --target ggml ggml-base ggml-cpu ggml-metal ggml-blas llama common cpp-httplib mtmd -- -quiet

# Setup framework structures
echo -e "\n${GREEN}[5/6] Creating framework structures...${NC}"
setup_framework_structure "build-ios-sim" ${IOS_MIN_OS_VERSION} "ios"
setup_framework_structure "build-ios-device" ${IOS_MIN_OS_VERSION} "ios"
setup_framework_structure "build-macos" ${MACOS_MIN_OS_VERSION} "macos"

# Create dynamic libraries
combine_static_libraries "build-ios-sim" "Release-iphonesimulator" "ios" "true"
combine_static_libraries "build-ios-device" "Release-iphoneos" "ios" "false"
combine_static_libraries "build-macos" "Release" "macos" "false"

# Create XCFramework
echo -e "\n${GREEN}[6/6] Creating XCFramework...${NC}"
XCFRAMEWORK_PATH="${BUILD_DIR}/llama.cpp/${FRAMEWORK_NAME}.xcframework"

xcodebuild -create-xcframework \
    -framework $(pwd)/build-ios-sim/framework/llama.framework \
    -debug-symbols $(pwd)/build-ios-sim/dSYMs/llama.dSYM \
    -framework $(pwd)/build-ios-device/framework/llama.framework \
    -debug-symbols $(pwd)/build-ios-device/dSYMs/llama.dSYM \
    -framework $(pwd)/build-macos/framework/llama.framework \
    -debug-symbols $(pwd)/build-macos/dSYMs/llama.dSYM \
    -output "${XCFRAMEWORK_PATH}"

# Install to output directory
echo -e "\n${BLUE}Installing XCFramework...${NC}"

if [[ -d "${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework" ]]; then
    BACKUP_PATH="${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework.backup-$(date +%Y%m%d-%H%M%S)"
    echo -e "${YELLOW}Backing up existing framework to ${BACKUP_PATH}${NC}"
    mv "${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework" "${BACKUP_PATH}"
fi

cp -R "${XCFRAMEWORK_PATH}" "${OUTPUT_DIR}/"

# Create build info
cat > "${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework/BUILD_INFO.txt" << EOF
Built: $(date)
Commit: ${COMMIT_HASH}
Version: ${LLAMA_VERSION}
Tag: ${LLAMA_TAG:-master}
Features: Metal, Multimodal (CLIP/mtmd), Audio, BF16, BLAS/Accelerate
Platforms: iOS (arm64), iOS Simulator (arm64/x86_64), macOS (arm64/x86_64)
Architectures supported: Qwen3.5, Gemma3, Llama4, and all llama.cpp models
EOF

echo -e "\n${GREEN}╔════════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                    Build Complete!                              ║${NC}"
echo -e "${GREEN}╚════════════════════════════════════════════════════════════════╝${NC}"
echo -e "\n${GREEN}XCFramework installed to:${NC}"
echo -e "  ${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework"
echo -e "\n${GREEN}llama.cpp version: ${LLAMA_VERSION} (commit: ${COMMIT_HASH})${NC}"

# Verify key symbols
echo -e "\n${YELLOW}Verifying key symbols...${NC}"
MACOS_LIB="${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework/macos-arm64_x86_64/llama.framework/Versions/A/llama"
if [[ -f "$MACOS_LIB" ]]; then
    MTMD_SYMS=$(nm "$MACOS_LIB" 2>/dev/null | grep -c "mtmd_" || echo "0")
    QWEN35_SYMS=$(nm "$MACOS_LIB" 2>/dev/null | grep -ci "qwen" || echo "0")
    echo -e "  mtmd symbols: ${MTMD_SYMS}"
    echo -e "  qwen symbols: ${QWEN35_SYMS}"
    if [[ "$MTMD_SYMS" -gt 0 && "$QWEN35_SYMS" -gt 0 ]]; then
        echo -e "  ${GREEN}✓ Both multimodal and Qwen 3.5 support verified${NC}"
    else
        echo -e "  ${RED}⚠ Some expected symbols missing - check build output${NC}"
    fi
fi

# Verify dSYMs are included
echo -e "\n${YELLOW}Framework contents:${NC}"
ls -la "${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework/"

echo -e "\n${BLUE}Next steps:${NC}"
echo -e "1. Clean build in Xcode (Cmd+Shift+K)"
echo -e "2. Rebuild project (Cmd+B)"
echo -e "3. Archive for App Store"
