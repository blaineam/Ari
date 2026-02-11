# Building Custom llama.cpp XCFramework with Multimodal Support

This guide explains how to build a custom llama.cpp XCFramework that includes multimodal (vision) support for Gemma 3 and other vision models.

## Why Custom Build?

Official llama.cpp releases **don't include multimodal/CLIP support**. You need a custom build to use:
- Gemma 3 vision
- LLaVA models
- Any model with image understanding

## Prerequisites

Install required tools:
```bash
brew install cmake git
```

## Quick Build

Build from latest master:
```bash
./scripts/build-llama-xcframework.sh
```

Build from specific version:
```bash
./scripts/build-llama-xcframework.sh b7999
```

Build from specific commit:
```bash
./scripts/build-llama-xcframework.sh a1b2c3d
```

## What It Does

1. **Clones llama.cpp** from GitHub
2. **Builds for all platforms:**
   - iOS Device (arm64)
   - iOS Simulator (arm64 + x86_64)
   - macOS (arm64 + x86_64)
3. **Enables features:**
   - ✅ Metal GPU acceleration
   - ✅ Multimodal/CLIP support
   - ✅ Embedded Metal library
4. **Creates XCFramework** with proper module map
5. **Backs up old framework** automatically
6. **Installs** to project directory

## Build Time

- **First build:** 15-30 minutes (downloads + compiles everything)
- **Incremental:** 5-10 minutes (if source already cloned)

The script builds for 3 platforms in parallel, so it's faster than manual builds.

## Output

After building, you'll have:
```
llama.xcframework/
├── Info.plist
├── BUILD_INFO.txt              # Build details
├── ios-arm64/
│   └── llama.framework/
│       ├── Headers/
│       │   ├── llama.h
│       │   ├── clip.h
│       │   ├── llama-mtmd.h    # Multimodal support!
│       │   └── ...
│       └── Modules/
│           └── module.modulemap
├── ios-arm64_x86_64-simulator/
└── macos-arm64_x86_64/
```

## Module Map

The build script creates a custom module map that exposes:
```swift
import llama              // Main llama.cpp
import llama.clip         // CLIP vision model
import llama.mtmd         // Multimodal interface
import llama.ggml         // GGML backend
```

## Troubleshooting

### "cmake: command not found"
```bash
brew install cmake
```

### "xcodebuild: command not found"
Install Xcode from Mac App Store and run:
```bash
sudo xcode-select --install
```

### Build fails with Metal errors
Make sure you're building on a Mac with Apple Silicon or recent Intel Mac with Metal support.

### "No such file or directory: clip.h"
The llama.cpp version you're building might not have multimodal support yet. Try:
```bash
./scripts/build-llama-xcframework.sh master
```

### Build is too slow
The script builds for 3 platforms. On slower Macs, this can take 30+ minutes. Be patient!

### Out of disk space
The build process needs ~5GB of free space. Clean up:
```bash
# Build artifacts are in /tmp and cleaned automatically
# But you can also:
rm -rf ~/Library/Developer/Xcode/DerivedData/*
```

## Updating llama.cpp

To update to a newer version:

1. **Find latest commit:**
   ```bash
   git ls-remote https://github.com/ggerganov/llama.cpp.git HEAD
   ```

2. **Build that version:**
   ```bash
   ./scripts/build-llama-xcframework.sh <commit-hash>
   ```

3. **Or use a tag:**
   ```bash
   ./scripts/build-llama-xcframework.sh b7999
   ```

## Verifying the Build

Check that multimodal support is included:
```bash
# Check for mtmd headers
find llama.xcframework -name "*mtmd*"

# Check module map
cat llama.xcframework/ios-arm64/llama.framework/Modules/module.modulemap
```

You should see references to `clip` and `mtmd` modules.

## Build Customization

Edit the script to customize the build:

### Enable/Disable Features

In `build-llama-xcframework.sh`, modify the CMake options:

```bash
cmake "$BUILD_DIR/llama.cpp" \
    -DGGML_METAL=ON              # Metal GPU (keep ON)
    -DGGML_OPENMP=OFF            # OpenMP (usually OFF on Apple)
    -DGGML_BLAS=OFF              # BLAS acceleration (OFF for Metal)
    -DLLAMA_CURL=OFF             # HTTP support (not needed)
```

### Change Deployment Target

Default is iOS 16.0. To change:
```bash
-DCMAKE_OSX_DEPLOYMENT_TARGET="15.0"  # iOS 15+
```

### Add More Architectures

To add visionOS or tvOS, add more build_platform calls:
```bash
build_platform "visionOS" "arm64" "xros" "visionos-arm64"
```

## CI/CD Integration

You can run this in CI/CD:
```yaml
- name: Build llama.xcframework
  run: |
    cd Ari
    ./scripts/build-llama-xcframework.sh master
```

## Comparison with Official Builds

| Feature | Official Release | Custom Build |
|---------|-----------------|--------------|
| Metal GPU | ✅ | ✅ |
| Multimodal | ❌ | ✅ |
| CLIP | ❌ | ✅ |
| Size | 171 MB | ~200 MB |
| Build Time | Instant (download) | 15-30 min |

## Getting Help

If you encounter issues:
1. Check the BUILD_INFO.txt in the xcframework
2. Verify prerequisites are installed
3. Try building from `master` branch
4. Check llama.cpp issues: https://github.com/ggerganov/llama.cpp/issues
