# Phase 3 — Parity features

**Where:** the Kotlin repo, both targets.
**Size:** L.
**Depends on:** Phase 2 complete.

> Expand into numbered `P3-nn` tasks in `STATUS.md` at phase start.

---

## Goal

Close the gap between "a good chat app" and "Ari Helper", for everything that is not
CodeSession and not Apple-only.

Each work area below is independent. This phase parallelises well across agents — one
area per agent, no shared files beyond `commonMain` registration points.

---

## Work areas

### A. MCP client
`MCP/MCPClient.swift` (32 KB) plus `MCPManager` and settings UI. JSON-RPC over stdio and
HTTP — portable with no Apple dependency. Windows stdio transport needs care around
process creation and pipe handling; Android realistically supports HTTP transport only.

### B. Draw Things (image generation)
`DrawThings/` (5.9k lines), gRPC. Portable, but the protocol has sharp edges that are
already known and documented in-tree: non-standard `0x80` trailers, fp16 NHWC tensors,
and `scaleFactor` values other than 1 causing crashes. Read `docs/DRAW_THINGS.md` and
the Swift implementation before writing the Kotlin client — these were expensive to
learn the first time.

Desktop-first; Draw Things on a phone is a remote-server story.

### C. Text-to-speech and dictation
`Audio/` (583 lines) is thin because it delegates to Apple frameworks. The port is
almost entirely platform binding:

| | Windows | Android |
| --- | --- | --- |
| TTS | WinRT `SpeechSynthesizer`, or SAPI | `TextToSpeech` |
| STT | Windows Speech Recognition | `SpeechRecognizer` |

The Ava cloud voice path, if it is provider-based, ports as an ordinary HTTP client.

### D. Image understanding / OCR
`Backends/VisionImageContext.swift` (14 KB) describes images on-device so text-only
models can reason about attachments. Substitutes: Windows.Media.Ocr or a bundled ONNX
model on Windows; ML Kit on Android.

Fidelity will differ from Apple's Vision framework. That is acceptable — the feature is
"describe the image well enough to be useful", not "match Vision".

### E. Conversation search
Apple indexes conversations into Spotlight, including image contents
(`ChatUI/ConversationSpotlight.swift`, `VisualMediaIndexing.swift`), with private media
excluded.

- **Android:** AppSearch is a real equivalent. Build it.
- **Windows:** no good system equivalent. Build **in-app** full-text search instead.
  Do not attempt Windows Search integration; it is not worth the cost.

Preserve the privacy rule absolutely: **private conversations and private media are
never indexed.**

### F. Local inference API server
`LocalAPI/LocalInferenceServer.swift` (42 KB) — an OpenAI-compatible loopback server.
Ports cleanly and is genuinely useful on Windows, where other local tooling can point
at it. Desktop only.

Keep it loopback-bound by default. It is an inference endpoint with no auth.

### G. Entry points and integrations
Not a port — a rebuild per platform.

- **Android:** app shortcuts, a Quick Settings tile, home-screen widget, share-target
  intent, and Assistant integration. This is the closest thing to the Siri/Shortcuts
  experience and is worth real effort.
- **Windows:** protocol handler (`ari://`), a CLI entry point, jump list, and
  share-target registration.

### H. Video generation
The Sora path in `ModelClients.swift` — job submission plus polling, with
`VideoGenerationStatus` already modelled in `Message`. Small, mostly HTTP.

### I. Documentation
`DocumentationView.swift` is 2,110 lines of in-app docs. The **content** ports; the view
does not. Consider extracting the content to markdown assets rendered by the existing
markdown component rather than translating a giant Swift view.

---

## Sequencing

No hard dependencies between areas. Suggested order by user-visible value: C (TTS/STT),
E (search), A (MCP), G (entry points), D (OCR), B (Draw Things), F (local API), H (video),
I (docs).
