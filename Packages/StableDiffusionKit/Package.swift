// swift-tools-version: 5.9
import PackageDescription

// Apple's Stable Diffusion pipeline, vendored as a local package rather than
// copied into the app target. See PROVENANCE.md for why it is vendored at all;
// the module boundary is a separate matter and it is load-bearing:
//
//   - The pipeline defines types called `Encoder` and `Decoder`. Dropped into
//     the app target those shadow Swift's own Codable protocols, and every
//     Codable type in Ari silently stops conforming — the first symptom was
//     `Message` failing to synthesise Decodable, far from anything to do with
//     image generation.
//   - It calls CBLAS functions deprecated since macOS 13.3, which Ari's
//     warnings-as-errors setting turns into build failures. A package target
//     can carry the flag those headers want without relaxing it app-wide.
let package = Package(
    name: "StableDiffusionKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "StableDiffusionKit", targets: ["StableDiffusionKit"])
    ],
    targets: [
        .target(
            name: "StableDiffusionKit",
            swiftSettings: [
                .define("ACCELERATE_NEW_LAPACK"),
                .define("ACCELERATE_LAPACK_ILP64")
            ]
        )
    ]
)
