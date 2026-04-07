// swift-tools-version: 5.10
import PackageDescription

// MLXPrebuilt: Pre-compiled MLX binary targets + source transitive deps.
//
// The .xcframework files are downloaded by ci_post_clone.sh in CI,
// or locally via: scripts/download-mlx.sh
//
// Only MLX-specific modules are binary targets. Shared transitive deps
// (swift-collections, swift-nio, etc.) resolve from source to avoid
// conflicts with other project dependencies.

let package = Package(
    name: "MLXPrebuilt",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MLXPrebuilt", targets: ["MLXPrebuiltBridge"]),
    ],
    dependencies: [
        // Transitive source deps needed by the binary targets at compile/link time
        .package(url: "https://github.com/apple/swift-numerics", from: "1.0.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", .upToNextMinor(from: "1.2.0")),
    ],
    targets: [
        .target(
            name: "MLXPrebuiltBridge",
            dependencies: [
                // Binary targets (pre-compiled, the expensive stuff)
                "Cmlx",
                "MLX",
                "MLXNN",
                "MLXOptimizers",
                "MLXRandom",
                "MLXFast",
                "MLXFFT",
                "MLXLinalg",
                "MLXLLM",
                "MLXVLM",
                "MLXLMCommon",
                // Source transitive deps (cheap to compile, avoids conflicts)
                .product(name: "Numerics", package: "swift-numerics"),
                .product(name: "Transformers", package: "swift-transformers"),
            ],
            path: "Sources",
            sources: ["Bridge.swift"]
        ),

        // MLX core (from mlx-swift)
        .binaryTarget(name: "Cmlx", path: "Cmlx.xcframework"),
        .binaryTarget(name: "MLX", path: "MLX.xcframework"),
        .binaryTarget(name: "MLXNN", path: "MLXNN.xcframework"),
        .binaryTarget(name: "MLXOptimizers", path: "MLXOptimizers.xcframework"),
        .binaryTarget(name: "MLXRandom", path: "MLXRandom.xcframework"),
        .binaryTarget(name: "MLXFast", path: "MLXFast.xcframework"),
        .binaryTarget(name: "MLXFFT", path: "MLXFFT.xcframework"),
        .binaryTarget(name: "MLXLinalg", path: "MLXLinalg.xcframework"),

        // MLX LM (from mlx-swift-lm)
        .binaryTarget(name: "MLXLLM", path: "MLXLLM.xcframework"),
        .binaryTarget(name: "MLXVLM", path: "MLXVLM.xcframework"),
        .binaryTarget(name: "MLXLMCommon", path: "MLXLMCommon.xcframework"),

    ]
)
