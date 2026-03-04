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
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b8192/llama-b8192-xcframework.zip",
            checksum: "34750d8056be51d7a295c28a34cca21634c54e8c4d5072e79fca019ec99cc6fd"
        )
    ]
)

// MARK: - Update Instructions
// To update llama.cpp to a new version:
// 1. Go to https://github.com/ggml-org/llama.cpp/releases
// 2. Find the latest release with an XCFramework (look for llama-bXXXX-xcframework.zip)
// 3. Run: ./scripts/update-llama.sh bXXXX
// 4. Or manually update the URL and checksum above (see LLAMA_UPDATE.md)
