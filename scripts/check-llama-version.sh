#!/bin/bash

XCFRAMEWORK_PATH="llama.xcframework"

echo "🔍 Checking llama.cpp XCFramework..."
echo ""

# Check if framework exists
if [ ! -d "$XCFRAMEWORK_PATH" ]; then
    echo "❌ llama.xcframework not found"
    exit 1
fi

echo "✅ Framework found"
echo ""

# Check for multimodal support
echo "📦 Checking for multimodal support..."
MTMD_HEADERS=$(find "$XCFRAMEWORK_PATH" -name "*mtmd*.h" -o -name "clip.h" | wc -l | tr -d ' ')

if [ "$MTMD_HEADERS" -gt 0 ]; then
    echo "✅ Multimodal support: YES"
    echo "   Found $MTMD_HEADERS vision-related headers"
else
    echo "❌ Multimodal support: NO"
    echo "   This is an official build without vision support"
    echo "   Run: ./scripts/build-llama-xcframework.sh"
fi
echo ""

# Check build info
if [ -f "$XCFRAMEWORK_PATH/BUILD_INFO.txt" ]; then
    echo "📋 Build Information:"
    cat "$XCFRAMEWORK_PATH/BUILD_INFO.txt" | sed 's/^/   /'
else
    echo "⚠️  No BUILD_INFO.txt found (official release or old build)"
fi
echo ""

# Check framework size
SIZE=$(du -sh "$XCFRAMEWORK_PATH" | cut -f1)
echo "💾 Framework size: $SIZE"
echo ""

# Check platforms
echo "🎯 Supported platforms:"
for PLATFORM_DIR in "$XCFRAMEWORK_PATH"/*; do
    if [ -d "$PLATFORM_DIR" ] && [[ $(basename "$PLATFORM_DIR") != "Modules" ]]; then
        PLATFORM=$(basename "$PLATFORM_DIR")
        echo "   ✅ $PLATFORM"
    fi
done
echo ""

# Check latest llama.cpp commit
echo "🌐 Checking latest llama.cpp version..."
LATEST_COMMIT=$(curl -s https://api.github.com/repos/ggerganov/llama.cpp/commits/master | python3 -c "import sys, json; print(json.load(sys.stdin)['sha'][:7])" 2>/dev/null)

if [ -n "$LATEST_COMMIT" ]; then
    echo "   Latest commit: $LATEST_COMMIT"

    if [ -f "$XCFRAMEWORK_PATH/BUILD_INFO.txt" ]; then
        CURRENT_COMMIT=$(grep "Commit:" "$XCFRAMEWORK_PATH/BUILD_INFO.txt" | awk '{print $2}')
        if [ "$CURRENT_COMMIT" = "$LATEST_COMMIT" ]; then
            echo "   ✅ Your build is up to date!"
        else
            echo "   ⚠️  Newer version available"
            echo "   Your commit: $CURRENT_COMMIT"
            echo "   To update: ./scripts/build-llama-xcframework.sh"
        fi
    fi
else
    echo "   ⚠️  Could not check latest version (offline?)"
fi
echo ""

# Recommendations
if [ "$MTMD_HEADERS" -eq 0 ]; then
    echo "💡 Recommendation:"
    echo "   Build custom framework with multimodal support for Gemma 3 vision:"
    echo "   ./scripts/build-llama-xcframework.sh"
    echo ""
fi
