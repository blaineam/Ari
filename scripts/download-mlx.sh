#!/bin/sh
# Download pre-built MLX xcframeworks for local development.
# Run from the Ari project root (where Ari.xcodeproj lives).
#
# NOTE: The xcframeworks contain binary .swiftmodule files, which are
# compiler-version-specific. They must match your local Xcode version.
# If you get "unable to resolve Swift module dependency to a compatible
# module" errors, delete the xcframeworks and build from source:
#   rm -rf Packages/mlx-swift/*.xcframework
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
MLX_PKG="$PROJECT_ROOT/Packages/mlx-swift"

TAG=$(gh release list --repo blaineam/Ari --limit 10 --json tagName -q '.[].tagName' | grep '^mlx-xcfw-' | head -1)
if [ -z "$TAG" ]; then
    echo "ERROR: No mlx-xcfw-* release found" >&2
    exit 1
fi
echo "Downloading MLX xcframeworks ($TAG)..."

# Clean old xcframeworks before extracting
rm -rf "$MLX_PKG"/*.xcframework "$MLX_PKG"/Resources/ 2>/dev/null || true

cd "$MLX_PKG"
gh release download "$TAG" --repo blaineam/Ari --pattern "mlx-xcframeworks.zip" --clobber
unzip -o -q mlx-xcframeworks.zip
rm -f mlx-xcframeworks.zip
echo "Done — $(ls *.xcframework 2>/dev/null | wc -l | tr -d ' ') xcframeworks extracted to Packages/mlx-swift/"
