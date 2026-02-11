# Updating llama.cpp XCFramework

This project uses Swift Package Manager with binary targets to manage the llama.cpp XCFramework. This makes updates easy and automatic.

## Quick Update

To update to the latest llama.cpp version:

1. **Find the latest build number** at https://github.com/ggml-org/llama.cpp/releases
   - Look for releases with `-xcframework.zip` files
   - Example: `b5046`, `b4351`, etc.

2. **Run the update script:**
   ```bash
   cd /Users/blainemiller/Documents/mine/Personal/Apps/Ari/Ari
   ./scripts/update-llama.sh b5046
   ```

3. **Update in Xcode:**
   - Open Xcode
   - File → Packages → Update to Latest Package Versions
   - Product → Clean Build Folder (⇧⌘K)
   - Rebuild project

## Manual Update

If the script doesn't work, you can manually update `Package.swift`:

1. Download the XCFramework:
   ```bash
   curl -L -O https://github.com/ggml-org/llama.cpp/releases/download/b5046/llama-b5046-xcframework.zip
   ```

2. Calculate checksum:
   ```bash
   shasum -a 256 llama-b5046-xcframework.zip
   ```

3. Edit `Package.swift` and update:
   - `url:` with the new download URL
   - `checksum:` with the SHA256 hash

4. Save and update packages in Xcode

## First-Time Setup

If you haven't set up SPM integration yet:

1. **Open your Xcode project**

2. **Add local package:**
   - File → Add Package Dependencies
   - Click "Add Local..."
   - Select the `Ari` folder (containing Package.swift)
   - Click "Add Package"

3. **Link the framework:**
   - Select your app target
   - General → Frameworks, Libraries, and Embedded Content
   - Click "+" and add `llama`

4. **Remove old embedded framework:**
   - Remove the old `llama.xcframework` from your project
   - You can keep it as backup in `llama.old.xcframework`

## Troubleshooting

### "No such module 'llama'"
- Make sure the package is added to your project
- Clean build folder and rebuild
- Check that `llama` is listed in target dependencies

### "Invalid checksum"
- The download might be corrupt, try again
- Make sure you're using the correct build number
- Verify the URL is accessible

### Build errors after update
- Clean build folder (⇧⌘K)
- Delete derived data: `rm -rf ~/Library/Developer/Xcode/DerivedData`
- Restart Xcode
- If issues persist, check llama.cpp release notes for breaking changes

## Benefits of SPM Approach

✅ **Easy updates** - One command to update
✅ **Version control** - Track which version you're using in git
✅ **Reproducible** - Anyone can build with the exact same version
✅ **No manual downloads** - SPM handles everything
✅ **Multi-platform** - Single XCFramework for iOS, macOS, visionOS

## Current Version

Check `Package.swift` to see which build you're currently using. Look for the URL line:
```swift
url: "https://github.com/ggml-org/llama.cpp/releases/download/bXXXX/..."
```
