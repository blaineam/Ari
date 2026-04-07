#!/bin/sh
# Download pre-built MLX xcframeworks for local development.
# Run from the Ari project root (where Ari.xcodeproj lives).
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
MLX_PKG="$PROJECT_ROOT/Packages/MLXPrebuilt"

TAG=$(gh release list --repo blaineam/Ari --limit 10 --json tagName -q '.[].tagName' | grep '^mlx-xcfw-' | head -1)
if [ -z "$TAG" ]; then
    echo "ERROR: No mlx-xcfw-* release found" >&2
    exit 1
fi
echo "Downloading MLX xcframeworks ($TAG)..."
cd "$MLX_PKG"
gh release download "$TAG" --repo blaineam/Ari --pattern "mlx-xcframeworks.zip" --clobber
unzip -o -q mlx-xcframeworks.zip
rm -f mlx-xcframeworks.zip
echo "Done — $(ls *.xcframework 2>/dev/null | wc -l | tr -d ' ') xcframeworks extracted to Packages/MLXPrebuilt/"
