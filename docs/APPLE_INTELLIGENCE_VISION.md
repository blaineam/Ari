# Image input on Apple Intelligence

How Ari handles image attachments when the **Apple Intelligence** provider is
selected.

## Summary

Ari takes one of two paths, chosen at runtime:

| Path | When | What the model gets |
| --- | --- | --- |
| **Native** | OS 27+, built against the OS 27 SDK, and the model reports `.vision` | The image itself — the model reasons over pixels |
| **Vision-assisted** | OS 26, or a model without `.vision` | An on-device Vision description of the image, as text |

Both run entirely on device. The native path is real multimodal input;
the Vision-assisted path is a genuine capability reduction and is disclosed to
the user as such.

## Release status

The native path first reaches the App Store in **5.13.0**, the release
prepared for the day App Store Connect accepts OS 27 builds. It is compiled
out of every earlier build: 5.12.0 (App Store) and 5.12.1 (TestFlight) were
built with Xcode 26.6, where `canImport(FoundationModels, _version: 2.0)` is
false, so those versions take the Vision-assisted path on every OS. Two
things have to be true for a user to get the native path: the binary was
built with Xcode 27 (the Xcode Cloud workflow's toolchain, not this
machine's `xcode-select`), and the device runs iOS/macOS 27 with a model
that reports `.vision`. The user-facing wording lives in `changelog.txt`
(§ 5.13.0) and the `whats_new` section of `appstore-metadata*.md`.

## Verification

Verified on this machine on 2026-07-18: **macOS 27.0 (build 26A5378n)**,
**Xcode-beta 27** (`/Applications/Xcode-beta.app`, `MacOSX27.0.sdk`).

> **Note on toolchain selection.** `xcode-select -p` points at
> `/Applications/Xcode.app` (Xcode 26.6, SDK 26.5). Inspecting *that* SDK
> shows no image API at all and is how one concludes, incorrectly, that the
> capability doesn't exist. Always pass
> `DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer` when
> building or inspecting the 27 SDK. Do **not** run `xcode-select -s` — it is
> global and other work on this machine depends on the active Xcode.

Re-verified on 2026-09-01 with **Xcode 26.6** (17F113, Swift 6.3.3, SDK
26.5) and **Xcode 27.0 beta** (27A5252f, Swift 6.4, SDK 27.0). This time the
*whole app* was built under both toolchains, for macOS and for the iOS
Simulator (`xcodebuild build`, `-destination` only, `CODE_SIGNING_ALLOWED=NO`,
DerivedData under `/tmp`, exit code 0 for all five builds). The beta Xcode now
ships its Metal toolchain, so the MLX shader step that blocked a full OS 27
build in July no longer does. The beta's `Ari.debug.dylib` contains
`FoundationModelBackend.AttachableImage` and imports
`Attachment<ImageAttachmentContent>.init(_:orientation:)`,
`SystemLanguageModel.capabilities` and
`LanguageModelCapabilities.Capability.vision` (linked against FoundationModels
2.0.68); the 26.6 build compiles the same source with the native path
compiled out.

### The API, as it exists in the OS 27 SDK

From `MacOSX27.0.sdk/.../FoundationModels.swiftinterface`:

```swift
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct Attachment<Content> {}

extension Attachment: PromptRepresentable, InstructionsRepresentable {}
extension Attachment { public func label(_ label: String) -> Attachment<Content> }

extension Attachment where Content == ImageAttachmentContent {
  public init(_ cgImage: CGImage,          orientation: CGImagePropertyOrientation? = nil)
  public init(_ ciImage: CIImage,          orientation: CGImagePropertyOrientation? = nil)
  public init(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation? = nil)
  public init(imageURL: URL,               orientation: CGImagePropertyOrientation? = nil)
}
```

`Transcript.Segment` gains `case attachment(Transcript.AttachmentSegment)` at
27.0. Because `Attachment` is `PromptRepresentable`, it composes directly in a
`PromptBuilder` closure alongside text.

The capability is queryable rather than inferred:

```swift
extension LanguageModelCapabilities.Capability {
  public static var vision: Capability { get }        // also: guidedGeneration, reasoning, toolCalling
}
extension SystemLanguageModel: LanguageModel {
  final public var capabilities: LanguageModelCapabilities { get }   // iOS/macOS 27.0+
}
```

Ari uses `capabilities.contains(.vision)` — not the OS version — as the final
gate, because capabilities can differ by device even on the same OS.

### Compiling against both SDKs

The FoundationModels module is versioned, which gives a clean compile-time
discriminator:

| SDK | `user-module-version` |
| --- | --- |
| MacOSX26.5 / iPhoneOS26.5 / iPhoneSimulator26.5 (Xcode 26.6, 17F113) | `1.5.2` |
| MacOSX27.0 (Xcode 27 beta, 2026-07-18) | `2.0.59` |
| MacOSX27.0 (Xcode 27.0 beta 27A5252f, 2026-09-01) | `2.0.68.1.401` |
| iPhoneSimulator27.0 (same Xcode) | `2.0.68.1.101` |

So `#if canImport(FoundationModels, _version: 2.0)` is true only on the OS 27
SDK. Verified empirically by compiling the same file against both SDKs (true
on 27, false on 26.5). This keeps one source tree building under either
toolchain, with the native path compiled out on 26.

## Measured context-window numbers

All measured on macOS 27.0 with `SystemLanguageModel.tokenCount(for:)` and
`contextSize`. These are real readings, not estimates.

```
contextSize:  8192 tokens   (OS 27)      <- 4096 on OS 26
```

**Cost of one image, by resolution** (baseline text prompt = 11 tokens):

| Image | Total | Image cost |
| --- | --- | --- |
| 64×64 | 30 | 19 |
| 256×256 | 78 | 67 |
| 512×512 | 158 | **147** |
| 900×300 | 206 | **195** |
| 1024×1024 | 158 | **147** |
| 2048×1536 | 206 | **195** |
| 4032×3024 | 158 | **147** |

**Cost by count** (512×512 each):

| Images | Image tokens | Per image |
| --- | --- | --- |
| 1 | 147 | 147 |
| 2 | 294 | 147 |
| 3 | 441 | 147 |
| 4 | 588 | 147 |
| 6 | 882 | 147 |

Two conclusions drive the implementation:

1. **Cost is bounded and resolution-independent above ~512px.** A 12-megapixel
   photo costs the same as a 1024×1024 one — the framework downscales
   internally, as Apple's documentation states. There is no reason for Ari to
   pre-scale images.
2. **Cost is exactly linear in count**, ~147–195 tokens each.

So on the native path the correct control is a cap on the *number* of
attachments, not truncation. Ari caps at **8 images** (~1,560 tokens of 8,192).
This is the opposite of the Vision-assisted path, where the OCR text is
unbounded and must be truncated.

## Verified behaviour

Ari's real `FoundationModelBackend` was compiled from the branch sources and
driven with real JPEG data, exactly as `Bot.swift` drives it. The test images
contain **no text whatsoever**, so no OCR pipeline could answer; and each test
has a **control** run with the identical prompt and no attachment.

**Single image** — ground truth: yellow square, red triangle, green circle:

```
imageSupport:  native
CONTROL (no image): "The shapes from left to right are a blue rectangle,
                     a red circle, and a green triangle."      <- all wrong
TEST (with image):  "Square, yellow; Triangle, red; Circle, green"   <- 6/6
```

**Multi-image ordering** — A = one purple circle, B = three orange squares:

```
[both]        "The first image is a purple circle on a white background.
               The second image is three orange squares on a white background."
[A, B]        "The second image contains squares."     <- correct
[B, A]        "The first image contains squares."      <- correct
```

The reversal case is the important one: it shows attachment order is preserved
and each image is delivered independently, rather than one answer happening to
fit.

Note: asking the model *how many* images were attached returns unreliable
answers (it said "3" for 2). That is a model limitation in counting, not a
delivery bug — the content and ordering tests above disprove any delivery
issue.

## Architecture

```
attachment (JPEG Data)
   │
   ├── imageSupport == .native ────► CGImageSourceCreateWithData (+ EXIF orientation)
   │                                     └─► Attachment(cgImage, orientation:)
   │                                           └─► session.streamResponse { prompt; attachments }
   │
   └── imageSupport == .visionAssisted ──► VisionImageContextBuilder
                                             ├─ RecognizeDocumentsRequest  (title, text, tables, lists, barcodes)
                                             └─ ClassifyImageRequest       (scene/object labels)
                                                  └─► VisionImagePromptAssembler (budget, truncate, disclose)
                                                        └─► session.streamResponse(to: composedPrompt)
```

### Why `RecognizeDocumentsRequest` on the fallback path

Ari already uses `VNRecognizeTextRequest` in `VisualMediaIndexing.swift` for
search indexing. The fallback deliberately uses the newer
`RecognizeDocumentsRequest` because it preserves document **structure** — a
model reading a flattened OCR dump of a receipt loses the row/column
relationships that make the answer derivable. Tables render as pipe-delimited
rows, which models parse reliably and which cost fewer tokens than markdown.

### Honesty guarantees

1. **Never a silent drop.** If Vision extracts nothing on the fallback path,
   the model is still told an image was attached and instructed not to guess.
2. **Never a silent drop on degradation either.** When Apple Intelligence is
   unavailable and Ari falls back to the local MLX engine, that engine gets the
   same Vision description rather than discarding attachments.
3. **The UI states which path is in use.** `ChatBackendImageSupport
   .userExplanation` returns `nil` for `.native` (nothing to warn about) and
   the Vision-assisted explanation otherwise. The chat attachment strip and
   Settings both read it, so the disclosure follows the actual runtime path
   rather than being hardcoded.

### Runtime gating

Three independent conditions must hold for the native path, and each can fail
alone:

1. Compiled against an SDK with `Attachment` (`canImport(_version: 2.0)`).
2. Running OS 27+ (`#available`).
3. The model reports `.vision` (`capabilities.contains(.vision)`).

Anything less degrades to Vision-assisted, which still works. Apple
Intelligence itself remains unavailable on ineligible hardware, when switched
off, while assets download, and in some regions —
`FoundationModelBackend.availability` maps each to a user-facing reason.
Attachment stays available in every case, so the affordance is never dead.

## Files

| File | Role |
| --- | --- |
| `Ari/Backends/FoundationModelBackend.swift` | Runtime capability gate, native `Attachment` path, JPEG decode, token-budgeted fallback |
| `Ari/Backends/VisionImageContext.swift` | Vision extraction, rendering, budgeting, prompt composition (OS 26 fallback) |
| `Ari/Backends/ChatModelBackend.swift` | `ChatBackendImageSupport`, image-carrying messages, protocol overload |
| `Ari/Cloud/Bot.swift` | Routes attachments to the provider; Vision-composes for the local-engine fallback |
| `Ari/ChatUI/ChatView.swift` | Capability gate + runtime-accurate disclosure |
| `Ari/Cloud/APISettingsView.swift` | Settings explanation |
| `AriTests/VisionImageContextTests.swift` | Rendering, budgeting, composition, capability tests |

## Building

Use the beta toolchain explicitly; do not change the global active Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
  xcodebuild -project Ari.xcodeproj -scheme Ari \
    -destination 'platform=macOS' \
    -derivedDataPath /tmp/ari-vision27 -skipMacroValidation build
```

## Testing

Unit tests never invoke real Vision or Foundation Models requests — output
varies by OS revision and hardware and is not a useful assertion. The
deterministic layers are tested through the `VisionImageContextBuilding` mock
seam.

`AriTests` runs on a physical iPhone (the simulator crashes during MLX Metal
initialization). The macOS verification above sidesteps that for the
Foundation Models path specifically.
