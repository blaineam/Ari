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

mkdir -p "$MLX_PKG/Sources"
cd "$MLX_PKG"
gh release download "$TAG" --repo blaineam/Ari --pattern "mlx-xcframeworks.zip" --clobber
unzip -o -q mlx-xcframeworks.zip
rm -f mlx-xcframeworks.zip

# Create Package.swift and Bridge.swift for local binary override
cat > "Sources/Bridge.swift" << 'SWIFT'
// Bridge target for mlx-swift binary package
import Foundation
SWIFT
cat > "Package.swift" << 'SWIFT'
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
        .library(name: "MLXFast", targets: ["MLXBridge"]),
        .library(name: "MLXFFT", targets: ["MLXBridge"]),
        .library(name: "MLXLinalg", targets: ["MLXBridge"]),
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
        .binaryTarget(name: "MLXFast", path: "MLXFast.xcframework"),
        .binaryTarget(name: "MLXFFT", path: "MLXFFT.xcframework"),
        .binaryTarget(name: "MLXLinalg", path: "MLXLinalg.xcframework"),
        .target(
            name: "MLXBridge",
            dependencies: [
                "Cmlx", "MLX", "MLXNN", "MLXOptimizers", "MLXRandom",
                "MLXFast", "MLXFFT", "MLXLinalg",
                .product(name: "Numerics", package: "swift-numerics"),
            ],
            path: "Sources",
            sources: ["Bridge.swift"],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalPerformanceShadersGraph"),
            ]
        ),
    ]
)
SWIFT

echo "Done — $(ls *.xcframework 2>/dev/null | wc -l | tr -d ' ') xcframeworks extracted to Packages/mlx-swift/"
