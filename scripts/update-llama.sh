#!/bin/bash

# Usage: ./scripts/update-llama.sh b5046

if [ -z "$1" ]; then
    echo "❌ Usage: ./scripts/update-llama.sh <build-number>"
    echo "   Example: ./scripts/update-llama.sh b5046"
    exit 1
fi

BUILD_NUMBER="$1"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${BUILD_NUMBER}/llama-${BUILD_NUMBER}-xcframework.zip"
TEMP_FILE="$(mktemp -t llama-xcframework).zip"
trap 'rm -f "${TEMP_FILE}"' EXIT

echo "📦 Updating llama.cpp to ${BUILD_NUMBER}..."
echo "🔗 URL: ${URL}"

# Download the file
echo "⬇️  Downloading..."
if ! curl -L -f -o "${TEMP_FILE}" "${URL}"; then
    echo "❌ Download failed"
    exit 1
fi

# Calculate checksum
echo "🔐 Calculating checksum..."
CHECKSUM=$(shasum -a 256 "${TEMP_FILE}" | awk '{print $1}')
echo "✅ Checksum: ${CHECKSUM}"

# Update Package.swift
echo "📝 Updating Package.swift..."
if [[ "$OSTYPE" == "darwin"* ]]; then
    # macOS
    sed -i '' "s|url: \"https://github.com/ggml-org/llama.cpp/releases/download/[^\"]*\"|url: \"${URL}\"|g" Package.swift
    sed -i '' "s|checksum: \"[^\"]*\"|checksum: \"${CHECKSUM}\"|g" Package.swift
else
    # Linux
    sed -i "s|url: \"https://github.com/ggml-org/llama.cpp/releases/download/[^\"]*\"|url: \"${URL}\"|g" Package.swift
    sed -i "s|checksum: \"[^\"]*\"|checksum: \"${CHECKSUM}\"|g" Package.swift
fi

# Clean up
rm "${TEMP_FILE}"

echo "✅ Package.swift updated successfully!"
echo ""
echo "🎉 llama.cpp updated to ${BUILD_NUMBER}"
echo "   URL: ${URL}"
echo "   Checksum: ${CHECKSUM}"
echo ""
echo "Next steps:"
echo "1. Open your Xcode project"
echo "2. File → Packages → Update to Latest Package Versions"
echo "3. Clean build folder (Cmd+Shift+K)"
echo "4. Rebuild project"
