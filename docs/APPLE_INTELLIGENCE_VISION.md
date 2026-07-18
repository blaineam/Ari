# Image input on Apple Intelligence

How Ari handles image attachments when the **Apple Intelligence** provider is
selected, and why it works the way it does.

## Summary

Apple's on-device Foundation Models framework **cannot accept image input in
the SDK Ari currently builds against** (iOS/macOS 26). Native multimodal
prompting exists, but it is an **OS 27** API and is still marked beta.

Rather than disable image attachments for this provider — or accept them and
silently drop them, which is what Ari did previously — attachments are analyzed
**on-device with the Vision framework** and the resulting description is passed
to the language model as text. Everything stays on device, which is the reason
to route through Apple Intelligence in the first place.

This is a real capability reduction, not a workaround that achieves parity. The
model reasons over a Vision-derived description, not over pixels. Ari states
that to the user rather than papering over it.

## Verification

Checked against the installed SDK and Apple's live documentation on
2026-07-18. Toolchain: **Xcode 26.6 (17F113)**, SDKs iOS 26.5 / macOS 26.5.
Ari's deployment target is **26.0** (`IPHONEOS_DEPLOYMENT_TARGET` /
`MACOSX_DEPLOYMENT_TARGET` in `Ari.xcodeproj/project.pbxproj`).

### What the installed SDK exposes

From
`iPhoneOS26.5.sdk/System/Library/Frameworks/FoundationModels.framework/Modules/FoundationModels.swiftmodule/arm64e-apple-ios.swiftinterface`:

```swift
public enum Segment : Swift.Sendable, Swift.Identifiable, Swift.Equatable {
  case text(FoundationModels.Transcript.TextSegment)
  case structure(FoundationModels.Transcript.StructuredSegment)
}
```

`Transcript.Segment` has **only** `.text` and `.structure`. The string `image`
does not appear anywhere in the 1,501-line interface. The `PromptRepresentable`
conformances are `String`, `Array`, `Optional`, `GeneratedContent` and `Prompt`
— there is no way to hand a `CGImage`, `CVPixelBuffer` or image `URL` to
`SystemLanguageModel`.

### What Apple documents

[Foundation Models framework](https://developer.apple.com/documentation/foundationmodels)
now lists a **"Prompt attachments"** section containing
[`Attachment`](https://developer.apple.com/documentation/foundationmodels/attachment),
[`ImageAttachmentContent`](https://developer.apple.com/documentation/foundationmodels/imageattachmentcontent),
[`ImageReference`](https://developer.apple.com/documentation/foundationmodels/imagereference),
and the guide
[Analyzing images with multimodal prompting](https://developer.apple.com/documentation/foundationmodels/analyzing-images-with-multimodal-prompting).
`Transcript.Segment` gains an `attachment(_:)` case.

Every one of those symbols is marked:

> iOS 27.0+ Beta · iPadOS 27.0+ Beta · macOS 27.0+ Beta · visionOS 27.0+ Beta · watchOS 27.0+ Beta

So the capability is real but **not reachable from the SDK Ari targets**, and
not from any SDK installed on this machine. The docs site defaults to the
newest (beta) SDK, which is why the API appears in web documentation while
being absent from the local `.swiftinterface` — a discrepancy worth
remembering when checking Apple capabilities.

### Context window

Per
[Managing the context window](https://developer.apple.com/documentation/foundationmodels/managing-the-context-window):
the model has a **4,096-token window per session**, shared between input and
output. A token is roughly three to four characters in Latin-alphabet
languages. `SystemLanguageModel.contextSize` reports the real value (iOS 26.0+,
back-deployed), and `SystemLanguageModel.tokenCount(for:)` measures a prompt
exactly (**iOS/macOS 26.4+**).

This budget is the binding constraint on the design: a single text-dense
screenshot can easily produce more OCR text than the entire window holds.

## Architecture

```
attachment  ──►  VisionImageContextBuilder      (Vision, on-device)
                   ├─ RecognizeDocumentsRequest  → title, text, tables, lists, barcodes
                   └─ ClassifyImageRequest       → scene/object labels
                          │
                          ▼
                 VisionImageContext             (structured extraction)
                          │
                          ▼
                 VisionImagePromptAssembler      (budget, truncate, disclose)
                          │
                          ▼
                 FoundationModelBackend          (token-fit, then prompt)
                          │
                          ▼
                 SystemLanguageModel             (text only)
```

### Why `RecognizeDocumentsRequest`

Ari already uses `VNRecognizeTextRequest` in `VisualMediaIndexing.swift` for
search indexing. The new path deliberately uses the newer
`RecognizeDocumentsRequest` instead, because it preserves document
**structure**. A language model reading a flattened OCR dump of a receipt or a
spreadsheet loses the row/column relationships that make the answer derivable
at all. Tables are rendered as pipe-delimited rows — models parse those
reliably and they cost far fewer tokens than markdown table syntax.

### Budgeting

`VisionImagePromptAssembler` caps the description at ~2,400 characters
(~700 tokens) by default and splits that allowance evenly across attachments,
so one dense image cannot starve the others. On iOS/macOS 26.4+,
`FoundationModelBackend.characterBudget(for:model:default:)` measures the
user's own prompt with the real tokenizer and sizes the allowance against the
model's actual remaining window instead of the static heuristic. Truncation
prefers line boundaries so a table is never cut mid-row.

### Honesty guarantees

These are the behaviours the tests pin down, because they are what stop the
feature from misleading users:

1. **Never a silent drop.** If Vision extracts nothing, the prompt still tells
   the model an image was attached and instructs it not to guess.
2. **Never a silent drop on fallback either.** When Apple Intelligence is
   unavailable and Ari degrades to the local MLX engine, the fallback receives
   the same Vision description rather than discarding attachments
   (`Bot.respondWithAppleIntelligence(to:images:)`).
3. **The model is told it is reading a description**, not seeing an image, so
   it doesn't confabulate visual detail it was never given.
4. **The user is told too** — in the chat attachment strip and in Settings.

### Runtime availability

Apple Intelligence is absent on ineligible hardware, when the user has it
switched off, while assets are downloading, and in some regions.
`ChatBackendSelector.supportsFoundationModels` gates whether the framework
exists at all; `FoundationModelBackend.availability` maps
`SystemLanguageModel.availability` to a user-facing reason. Image attachment
remains available in every case, because the Vision path works whether the
system model answers or the local engine does — so the affordance is never
dead, only reduced.

## Moving to the OS 27 SDK

When Ari adopts the OS 27 SDK, the change is contained:

1. `FoundationModelBackend.imageSupport` becomes a runtime check returning
   `.native` on 27+ and `.visionAssisted` on 26.
2. Add an `#available(iOS 27.0, macOS 27.0, *)` branch in
   `streamResponse(to:images:history:instructions:)` that builds
   `Attachment(cgImage)` segments instead of calling `composePrompt`.
3. Everything in `VisionImageContext.swift` stays as the 26.x fallback.

The `ChatBackendImageSupport` enum exists precisely so this distinction can be
made without touching call sites.

## Files

| File | Role |
| --- | --- |
| `Ari/Backends/VisionImageContext.swift` | Vision extraction, rendering, budgeting, prompt composition |
| `Ari/Backends/FoundationModelBackend.swift` | Image-aware streaming, token-fit against the real window |
| `Ari/Backends/ChatModelBackend.swift` | `ChatBackendImageSupport`, image-carrying messages, protocol overload |
| `Ari/Cloud/Bot.swift` | Routes attachments to the provider; Vision-composes for the fallback |
| `Ari/ChatUI/ChatView.swift` | Capability gate + user-facing disclosure |
| `Ari/Cloud/APISettingsView.swift` | Settings explanation |
| `AriTests/VisionImageContextTests.swift` | Rendering, budgeting, composition, capability tests |

## Testing

`AriTests` must run on a **physical iPhone** — the simulator crashes during
MLX Metal initialization when the test host launches.

The tests never invoke real Vision requests. Vision's output for a given image
varies by OS revision and hardware and is not a useful unit-test assertion.
Everything deterministic — rendering, budgeting, truncation, composition,
capability declaration — is tested through the `VisionImageContextBuilding`
mock seam, mirroring the existing `VisualMediaAnalyzing` pattern.

End-to-end behaviour on a real device (actual OCR quality, real token counts,
Apple Intelligence availability transitions) requires manual verification.
