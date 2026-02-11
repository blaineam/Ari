// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "llama-cpp",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
        .visionOS(.v1)
    ],
    products: [
        .library(
            name: "llama",
            targets: ["llama"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b7999/llama-b7999-xcframework.zip",
            checksum: "b3d2d04e251bd697a1f20841aa3d91a1883c0680a6ace36e7ce8ed553eb2d7f8"
        )
    ]
)

// MARK: - Update Instructions
// To update llama.cpp to a new version:
// 1. Go to https://github.com/ggml-org/llama.cpp/releases
// 2. Find the latest release with an XCFramework (look for llama-bXXXX-xcframework.zip)
// 3. Run: ./scripts/update-llama.sh bXXXX
// 4. Or manually update the URL and checksum above (see LLAMA_UPDATE.md)
