// swift-tools-version: 5.10
import PackageDescription
import Foundation

// Local binary override for ml-explore/mlx-swift.
// Provides the same products as the upstream package, backed by pre-built
// xcframeworks with injected .swiftmodule files.
//
// When xcframeworks are present (CI or after running scripts/download-mlx.sh),
// this package provides pre-built binaries. When absent, products are
// backed by a stub target so the project can still resolve — SPM will
// also resolve mlx-swift from the remote URL for mlx-swift-lm.

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let hasPrebuilt = FileManager.default.fileExists(
    atPath: packageDir.appendingPathComponent("MLX.xcframework").path
)

let binaryTargets: [Target] = hasPrebuilt ? [
    .binaryTarget(name: "Cmlx", path: "Cmlx.xcframework"),
    .binaryTarget(name: "MLX", path: "MLX.xcframework"),
    .binaryTarget(name: "MLXNN", path: "MLXNN.xcframework"),
    .binaryTarget(name: "MLXOptimizers", path: "MLXOptimizers.xcframework"),
    .binaryTarget(name: "MLXRandom", path: "MLXRandom.xcframework"),
    .binaryTarget(name: "MLXFast", path: "MLXFast.xcframework"),
    .binaryTarget(name: "MLXFFT", path: "MLXFFT.xcframework"),
    .binaryTarget(name: "MLXLinalg", path: "MLXLinalg.xcframework"),
] : []

let bridgeDeps: [Target.Dependency] = hasPrebuilt
    ? ["Cmlx", "MLX", "MLXNN", "MLXOptimizers", "MLXRandom",
       "MLXFast", "MLXFFT", "MLXLinalg",
       .product(name: "Numerics", package: "swift-numerics")]
    : []

let deps: [Package.Dependency] = hasPrebuilt
    ? [.package(url: "https://github.com/apple/swift-numerics", from: "1.0.0")]
    : []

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
    dependencies: deps,
    targets: [
        .target(
            name: "MLXBridge",
            dependencies: bridgeDeps,
            path: "Sources",
            sources: ["Bridge.swift"]
        ),
    ] + binaryTargets
)
