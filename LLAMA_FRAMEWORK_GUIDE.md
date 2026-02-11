# llama.cpp Framework Management Guide

Complete guide for managing your custom llama.cpp XCFramework with multimodal support.

## Current Status

Your project uses a **custom-built** llama.cpp framework with:
- ✅ Multimodal/CLIP support (for vision models)
- ✅ Metal GPU acceleration
- ✅ iOS, iOS Simulator, and macOS support
- 📦 Size: ~414 MB (vs 171 MB official builds)

**Why custom?** Official llama.cpp releases don't include vision/multimodal support needed for Gemma 3 vision.

## Quick Reference

### Check Current Framework
```bash
cd Ari
./scripts/check-llama-version.sh
```

### Build Updated Framework
```bash
./scripts/build-llama-xcframework.sh        # From latest master
./scripts/build-llama-xcframework.sh b7999  # From specific version
```

### Update to Official (No Vision)
```bash
./scripts/find-latest-llama.sh              # Find latest version
./scripts/update-llama.sh b7999             # Update Package.swift
# Then add as SPM dependency in Xcode
```

## When to Use Each Approach

### Custom Build (Current Setup)
**Use when:**
- ✅ Need Gemma 3 vision support
- ✅ Need LLaVA or other vision models
- ✅ Want latest llama.cpp features with vision

**Pros:**
- Full multimodal support
- Latest features
- Complete control

**Cons:**
- 15-30 minute build time
- Need to rebuild for updates
- Larger framework size

### Official SPM Build
**Use when:**
- ❌ Don't need vision models
- ✅ Want fastest updates (just change version)
- ✅ Want smallest framework size

**Pros:**
- Instant updates (just download)
- Smaller size (171 MB)
- Official releases

**Cons:**
- **No vision/multimodal support**
- Limited to what's in official builds

## Building Custom Framework

### Prerequisites
```bash
brew install cmake git
```

### Build Process
```bash
cd /Users/blainemiller/Documents/mine/Personal/Apps/Ari/Ari
./scripts/build-llama-xcframework.sh
```

**What happens:**
1. Clones llama.cpp from GitHub
2. Builds for iOS, iOS Simulator, macOS
3. Enables Metal + multimodal support
4. Creates XCFramework
5. Backs up old framework
6. Installs new framework

**Time:** 15-30 minutes first time, 5-10 minutes incremental

### After Building
```bash
# In Xcode:
1. Product → Clean Build Folder (⇧⌘K)
2. Build project
3. Test Gemma 3!
```

## Troubleshooting

### Gemma 3 Not Working

Your framework has multimodal support, so the issue is likely:

1. **Template format** - ✅ Fixed in LLM.swift
2. **Repetition detection** - ✅ Fixed (less aggressive)
3. **DRY sampler** - ✅ Disabled for Gemma
4. **Model file** - Check if your Gemma 3 model is corrupted

Try:
```bash
# Check framework
./scripts/check-llama-version.sh

# Check debug output when testing
# Look for token IDs and decoded values
```

### Build Fails

**"cmake: command not found"**
```bash
brew install cmake
```

**"xcodebuild: command not found"**
```bash
sudo xcode-select --install
```

**"No such file: clip.h"**
The llama.cpp version doesn't have multimodal yet. Build from master:
```bash
./scripts/build-llama-xcframework.sh master
```

### Can't Import llama.mtmd

Check that your module map includes mtmd:
```bash
cat llama.xcframework/ios-arm64/llama.framework/Modules/module.modulemap
```

Should show:
```
explicit module mtmd {
    header "llama-mtmd.h"
    export *
}
```

## Framework Architecture

### Current Structure
```
llama.xcframework/
├── Info.plist
├── BUILD_INFO.txt (if custom built)
├── ios-arm64/
│   └── llama.framework/
│       ├── llama (binary)
│       ├── Headers/
│       │   ├── llama.h           # Main API
│       │   ├── clip.h            # Vision model
│       │   ├── llama-mtmd.h      # Multimodal interface
│       │   ├── ggml*.h           # GGML backend
│       │   └── ...
│       └── Modules/
│           └── module.modulemap   # Swift module definition
├── ios-arm64_x86_64-simulator/
└── macos-arm64_x86_64/
```

### Module Usage
```swift
import llama              // Main llama.cpp API
import llama.mtmd         // Multimodal support
import llama.clip         // CLIP vision model
import llama.ggml         // Low-level GGML
```

## Updating Strategy

### For Vision Models (Gemma 3, LLaVA)
**Use custom builds:**
```bash
# Every few weeks/months, rebuild
./scripts/build-llama-xcframework.sh master
```

### For Text-Only Models
**Consider switching to SPM:**
1. Remove custom framework
2. Add Package.swift as local package
3. Use `./scripts/update-llama.sh` to update versions

## Performance Considerations

### Framework Size
- Custom build: ~414 MB (includes vision)
- Official build: ~171 MB (no vision)

### Build Time
- Custom: 15-30 min first build, 5-10 min updates
- Official: Instant (just download)

### Runtime Performance
Both are identical - same Metal GPU acceleration, same inference speed.

## Best Practices

1. **Backup before building**
   - Script automatically backs up to `llama.xcframework.backup-{timestamp}`

2. **Build from stable commits**
   ```bash
   # Use tags instead of master for stability
   ./scripts/build-llama-xcframework.sh b7999
   ```

3. **Test after updating**
   - Always test with your models after framework updates
   - Check for API changes in llama.cpp releases

4. **Keep BUILD_INFO.txt**
   - Tracks which version you built
   - Helps debugging

5. **Monitor llama.cpp releases**
   - Watch: https://github.com/ggerganov/llama.cpp/releases
   - Major features worth rebuilding for:
     - New model support
     - Performance improvements
     - Bug fixes

## Migration Path

### To Official SPM (Lose Vision)
```bash
# 1. Update Package.swift
./scripts/update-llama.sh b7999

# 2. In Xcode:
- Remove embedded llama.xcframework
- Add Package.swift as local package
- Add llama dependency to target

# 3. Update imports (if needed)
# May need to change vision code
```

### To Custom Build (Gain Vision)
```bash
# 1. Build custom framework
./scripts/build-llama-xcframework.sh

# 2. In Xcode:
- Remove SPM package
- Add llama.xcframework to project
- Link to target

# 3. Ensure imports work
import llama.mtmd  // Should work now
```

## Support

- llama.cpp issues: https://github.com/ggerganov/llama.cpp/issues
- llama.cpp multimodal: https://github.com/ggerganov/llama.cpp/tree/master/examples/llava
- Build script: `scripts/build-llama-xcframework.sh`
- Check status: `scripts/check-llama-version.sh`
