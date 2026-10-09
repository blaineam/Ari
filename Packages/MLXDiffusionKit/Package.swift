// swift-tools-version: 5.9
import PackageDescription

// Stable Diffusion from a single-file checkpoint (`.safetensors`), on MLX.
//
// Two libraries, split along one line — whether the code touches MLX:
//
//   - CheckpointKit is plain Swift. It reads a safetensors header without
//     loading the weights, decides what architecture the file is, maps the
//     original Stability key names onto the network's, tokenizes prompts for
//     CLIP and computes the sampler's noise schedule. The importer needs all
//     of it, the screenshot build links it, and the iOS Simulator can test it:
//     MLX aborts the process the moment it is touched there.
//   - MLXDiffusionKit is the network itself — U-Net, the two CLIP text
//     encoders and the VAE — adapted from ml-explore/mlx-swift-examples'
//     StableDiffusion library (MIT; see PROVENANCE.md), and the pipeline that
//     loads a checkpoint into it and denoises.
//
// The live test target is opt-in: it loads a real multi-gigabyte checkpoint
// named by an environment variable and skips when it is absent.
let package = Package(
    name: "MLXDiffusionKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "CheckpointKit", targets: ["CheckpointKit"]),
        .library(name: "MLXDiffusionKit", targets: ["MLXDiffusionKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.31.0")
    ],
    targets: [
        .target(
            name: "CheckpointKit",
            resources: [.copy("Resources/clip-merges.txt"), .copy("Resources/picture-model-directory.json")]
        ),
        .target(
            name: "MLXDiffusionKit",
            dependencies: [
                "CheckpointKit",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        .testTarget(
            name: "MLXDiffusionKitLiveTests",
            dependencies: ["MLXDiffusionKit", "CheckpointKit"]
        ),
    ]
)
