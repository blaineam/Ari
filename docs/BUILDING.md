# Building Ari

The quick version is in the [readme](../README.md). This page has the rest.

Ari is an assistant for iPhone, iPad, Mac and Apple Watch. It runs language, vision and picture models on the device, and can also use your own server or your own account with a cloud provider.

- On-device models through MLX and llama.cpp
- Remote Dispatch: ask on one device, run on another
- Code Session, Film Studio, Soundboard and MCP servers

## First build

Open `Ari.xcodeproj` in Xcode to build. Two things to know:

- `Ari/Suite/MillerSuiteRegistry.json` is not in this repository. An empty stand-in is enough: `echo '{}' > Ari/Suite/MillerSuiteRegistry.json`. Everything but the shared Miller Suite plans works without the real one.
- MLX compiles from source through Swift packages, which takes a while the first time. `scripts/download-mlx.sh` fetches prebuilt MLX frameworks instead. They only work with the Xcode version they were made with.

No model comes with the source. Ari downloads the ones you pick inside the app.

## More to read

- [Pictures and video on your own computer](SELF_HOSTED_MEDIA.md), with ComfyUI and LocalAI
- [Any OpenAI-compatible server](CUSTOM_OPENAI_ENDPOINT.md) as a provider
- [Images and Apple Intelligence](APPLE_INTELLIGENCE_VISION.md)
- [The llama.cpp framework](../LLAMA_FRAMEWORK_GUIDE.md) and [how to update it](../LLAMA_UPDATE.md)
