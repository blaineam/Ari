// swift-tools-version: 5.10
import PackageDescription

// Local binary override for ml-explore/mlx-swift.
// Provides the same products as the upstream package, backed by pre-built
// xcframeworks with BUILD_LIBRARY_FOR_DISTRIBUTION (.swiftinterface files).
//
// The xcframeworks are downloaded by ci_post_clone.sh (CI) or scripts/download-mlx.sh (local).
// mlx-swift-lm resolves its mlx-swift dependency from this local package automatically.

let package = Package(
    name: "mlx-swift",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Same product names as upstream mlx-swift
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
        // Bridge target ensures all binary deps + Numerics are linked
        .target(
            name: "MLXBridge",
            dependencies: [
                "Cmlx", "MLX", "MLXNN", "MLXOptimizers", "MLXRandom",
                "MLXFast", "MLXFFT", "MLXLinalg",
                .product(name: "Numerics", package: "swift-numerics"),
            ],
            path: "Sources",
            sources: ["Bridge.swift"]
        ),
        .binaryTarget(name: "Cmlx", path: "Cmlx.xcframework"),
        .binaryTarget(name: "MLX", path: "MLX.xcframework"),
        .binaryTarget(name: "MLXNN", path: "MLXNN.xcframework"),
        .binaryTarget(name: "MLXOptimizers", path: "MLXOptimizers.xcframework"),
        .binaryTarget(name: "MLXRandom", path: "MLXRandom.xcframework"),
        .binaryTarget(name: "MLXFast", path: "MLXFast.xcframework"),
        .binaryTarget(name: "MLXFFT", path: "MLXFFT.xcframework"),
        .binaryTarget(name: "MLXLinalg", path: "MLXLinalg.xcframework"),
    ]
)
