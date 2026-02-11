#!/bin/bash

set -e  # Exit on error

# Configuration
LLAMA_REPO="https://github.com/ggerganov/llama.cpp.git"
BUILD_DIR="/tmp/llama-build-$$"
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
OUTPUT_DIR="$PROJECT_ROOT"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

print_step() {
    echo -e "${BLUE}==>${NC} $1"
}

print_success() {
    echo -e "${GREEN}✓${NC} $1"
}

print_error() {
    echo -e "${RED}✗${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
}

# Parse arguments
VERSION="${1:-master}"
ENABLE_METAL=1

print_step "Building llama.cpp XCFramework with multimodal support"
echo "Version/Tag: $VERSION"
echo "Build directory: $BUILD_DIR"
echo "Output directory: $OUTPUT_DIR"
echo ""

# Check dependencies
print_step "Checking dependencies..."
command -v cmake >/dev/null 2>&1 || { print_error "cmake is required but not installed. Install with: brew install cmake"; exit 1; }
command -v git >/dev/null 2>&1 || { print_error "git is required but not installed."; exit 1; }
print_success "All dependencies found"

# Clean up function
cleanup() {
    if [ -d "$BUILD_DIR" ]; then
        print_step "Cleaning up build directory..."
        rm -rf "$BUILD_DIR"
    fi
}
trap cleanup EXIT

# Create build directory
print_step "Creating build directory..."
mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# Clone llama.cpp
print_step "Cloning llama.cpp repository..."
git clone --depth 1 --branch "$VERSION" "$LLAMA_REPO" llama.cpp
cd llama.cpp

COMMIT_HASH=$(git rev-parse --short HEAD)
print_success "Cloned llama.cpp at commit $COMMIT_HASH"

# Function to build for a specific platform
build_platform() {
    local PLATFORM=$1
    local ARCH=$2
    local SDK=$3
    local BUILD_SUBDIR=$4

    print_step "Building for $PLATFORM ($ARCH)..."

    BUILD_PATH="$BUILD_DIR/build-$BUILD_SUBDIR"
    mkdir -p "$BUILD_PATH"
    cd "$BUILD_PATH"

    # CMake configuration
    cmake "$BUILD_DIR/llama.cpp" \
        -DCMAKE_SYSTEM_NAME="$PLATFORM" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="16.0" \
        -DCMAKE_OSX_SYSROOT="$SDK" \
        -DCMAKE_INSTALL_PREFIX="$BUILD_PATH/install" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF \
        -DGGML_METAL=ON \
        -DGGML_METAL_EMBED_LIBRARY=ON \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF \
        -DLLAMA_BUILD_SERVER=OFF \
        -DLLAMA_CURL=OFF \
        -DGGML_OPENMP=OFF \
        -DGGML_BLAS=OFF \
        -DGGML_LLAMAFILE=OFF \
        -DLLAMA_BUILD_TOOLS=OFF

    # Build
    cmake --build . --config Release --parallel
    cmake --install . --config Release

    print_success "Built for $PLATFORM ($ARCH)"
}

# Build for each platform
print_step "Building for all platforms..."
echo ""

# iOS Device (arm64)
build_platform "iOS" "arm64" "iphoneos" "ios-arm64"

# iOS Simulator (arm64 + x86_64)
build_platform "iOS" "arm64;x86_64" "iphonesimulator" "ios-simulator"

# macOS (arm64 + x86_64)
build_platform "Darwin" "arm64;x86_64" "macosx" "macos"

# Create XCFramework
print_step "Creating XCFramework..."
XCFRAMEWORK_PATH="$BUILD_DIR/llama.xcframework"

xcodebuild -create-xcframework \
    -library "$BUILD_DIR/build-ios-arm64/install/lib/libllama.a" \
    -headers "$BUILD_DIR/build-ios-arm64/install/include" \
    -library "$BUILD_DIR/build-ios-simulator/install/lib/libllama.a" \
    -headers "$BUILD_DIR/build-ios-simulator/install/include" \
    -library "$BUILD_DIR/build-macos/install/lib/libllama.a" \
    -headers "$BUILD_DIR/build-macos/install/include" \
    -output "$XCFRAMEWORK_PATH"

print_success "XCFramework created"

# Create custom module map with mtmd support
print_step "Creating module map with multimodal support..."

for PLATFORM_DIR in "$XCFRAMEWORK_PATH"/*; do
    if [ -d "$PLATFORM_DIR" ]; then
        FRAMEWORK_DIR=$(find "$PLATFORM_DIR" -name "*.framework" -type d | head -1)
        if [ -n "$FRAMEWORK_DIR" ]; then
            MODULES_DIR="$FRAMEWORK_DIR/Modules"
            mkdir -p "$MODULES_DIR"

            cat > "$MODULES_DIR/module.modulemap" << 'EOF'
framework module llama {
    umbrella header "llama.h"

    export *
    module * { export * }

    explicit module ggml {
        header "ggml.h"
        header "ggml-alloc.h"
        header "ggml-backend.h"
        header "ggml-metal.h"
        header "ggml-cpu.h"
        export *
    }

    explicit module clip {
        header "clip.h"
        export *
    }

    explicit module mtmd {
        header "llama-mtmd.h"
        export *
    }

    link "c++"
    link framework "Accelerate"
    link framework "Metal"
    link framework "Foundation"
}
EOF
            print_success "Created module map for $(basename "$FRAMEWORK_DIR")"
        fi
    fi
done

# Copy to project
print_step "Installing XCFramework..."
BACKUP_DIR="$OUTPUT_DIR/llama.xcframework.backup-$(date +%Y%m%d-%H%M%S)"
if [ -d "$OUTPUT_DIR/llama.xcframework" ]; then
    print_warning "Backing up existing framework to $(basename "$BACKUP_DIR")"
    mv "$OUTPUT_DIR/llama.xcframework" "$BACKUP_DIR"
fi

cp -R "$XCFRAMEWORK_PATH" "$OUTPUT_DIR/llama.xcframework"
print_success "Installed to $OUTPUT_DIR/llama.xcframework"

# Create build info file
cat > "$OUTPUT_DIR/llama.xcframework/BUILD_INFO.txt" << EOF
Built: $(date)
Commit: $COMMIT_HASH
Version: $VERSION
Features: Metal, Multimodal (CLIP/mtmd)
Platforms: iOS (arm64), iOS Simulator (arm64/x86_64), macOS (arm64/x86_64)
EOF

echo ""
print_success "Build complete!"
echo ""
echo "Build Information:"
echo "  Commit: $COMMIT_HASH"
echo "  Location: $OUTPUT_DIR/llama.xcframework"
echo "  Backup: $BACKUP_DIR"
echo ""
echo "Next steps:"
echo "  1. Clean build folder in Xcode (⇧⌘K)"
echo "  2. Rebuild your project"
echo "  3. Test with Gemma 3!"
