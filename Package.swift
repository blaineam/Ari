// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "mlx-swift-lm",
    platforms: [
        .iOS(.v16),
        .macOS(.v14),
        .visionOS(.v1)
    ],
    products: [
        .library(
            name: "MLXInference",
            targets: ["MLXInference"]
        )
    ],
    dependencies: [
        // MLX Swift - Apple's machine learning framework for Apple Silicon
        .package(url: "https://github.com/ml-explore/mlx-swift.git", from: "0.31.3"),
        // MLX Swift LM - High-level LLM and VLM inference
        .package(url: "https://github.com/ml-explore/mlx-swift-examples.git", from: "2.29.1"),
    ],
    targets: [
        .target(
            name: "MLXInference",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-examples"),
                .product(name: "MLXVLM", package: "mlx-swift-examples"),
                .product(name: "MLXLMCommon", package: "mlx-swift-examples"),
            ]
        )
    ]
)

// MARK: - Migration Notes (llama.cpp → MLX Swift)
//
// Previous: llama.xcframework binary target (GGUF models)
// Current: mlx-swift + mlx-swift-examples SPM packages (safetensors models)
//
// Key differences:
// - Models are directories (safetensors + config.json) not single GGUF files
// - Vision models bundle their own encoder (no separate mmproj files)
// - Native Apple Silicon optimization via Metal (faster than llama.cpp on Apple devices)
// - Models from mlx-community on HuggingFace (pre-quantized for Apple Silicon)
//
// To add a new model:
// 1. Find the model on https://huggingface.co/mlx-community
// 2. Add it to MLXModelRegistry.availableModels in MLXInference.swift
// 3. Users download via Model Management UI
