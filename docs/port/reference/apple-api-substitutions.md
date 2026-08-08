# Reference: Apple API substitutions

Every Apple framework Ari depends on, and what replaces it — or doesn't.

Import counts are from a census of `<src>` on 2026-08-07 and indicate breadth of use.

---

## Direct substitutions

| Apple | Used for | Windows | Android |
| --- | --- | --- | --- |
| `Security` / Keychain (4) | API keys, passphrase, cache salt | DPAPI or Credential Manager | Android Keystore |
| `CryptoKit` (5) | AES-256-GCM, HKDF-SHA256 | JVM `javax.crypto` / BouncyCastle | same |
| `CommonCrypto` (2) | legacy hashing in `PassphraseManager` | JVM | same |
| `AVFoundation` (7) / `AVKit` | audio playback, media | JavaFX Media or platform APIs | ExoPlayer / MediaPlayer |
| `Speech` (2) | dictation | Windows Speech Recognition | `SpeechRecognizer` |
| `Vision` (2) | on-device OCR and subject detection | Windows.Media.Ocr or bundled ONNX | ML Kit |
| `PDFKit` (2) | PDF attachment parsing | PDFBox | PdfRenderer or PDFBox-Android |
| `ImageIO` (8) / `CoreImage` / `CoreGraphics` | image decode, resize, metadata | JVM ImageIO / Skia via Compose | Android graphics |
| `WebKit` (2) | in-app web content, sandboxed browser | WebView2 | Android WebView |
| `UserNotifications` (2) | local notifications | Windows toast | `NotificationManager` |
| `Network` (3) | connectivity checks | JVM networking | `ConnectivityManager` |
| `os` / `Logger` (8) | logging | SLF4J or equivalent | same |
| `UniformTypeIdentifiers` (11) | file type handling | MIME/extension mapping | same |
| `QuickLook` (3) | attachment preview | shell preview or in-app viewer | in-app viewer |
| `StoreKit` (2) | purchases | direct licence key (likely) | Play Billing |
| `CoreSpotlight` (3) | conversation search index | **in-app search only** | AppSearch |

## Near-equivalents worth pursuing

| Apple | Windows | Android |
| --- | --- | --- |
| `FoundationModels` (2) — on-device system LLM | **Phi Silica** via Windows AI Foundry (Copilot+ PCs only) | **Gemini Nano** via AICore / ML Kit GenAI |
| App Intents / Siri | protocol handler + CLI + jump list | App shortcuts, Quick Settings tile, widget, share target, Assistant |

Neither system-model substitute matches Apple's availability story: Phi Silica requires
a Copilot+ PC, and Gemini Nano requires a supported device. Both must degrade to
"unavailable" cleanly — which the existing `ChatBackendAvailability` /
`ChatBackendUnavailableReason` types already model well. Reuse that design rather than
inventing a new one.

## No substitute — permanently out of scope

| Apple | Why |
| --- | --- |
| `CloudKit` (2) | Owner decision: Remote Dispatch and chat sync stay Apple-only. Storage off-Apple is local-only. |
| WatchConnectivity / `AriWatch` | No equivalent product surface. |
| `MLX`, `MLXVLM`, `MLXLLM`, `MLXLMCommon`, `MLXRandom`, `MLXHuggingFace` | Metal-only. Replaced by llama.cpp + GGUF, which is a different model catalog, not a shim. |
| Apple sandbox (`CodeSessionSandbox`) | Windows has no direct equivalent. Phase 4 must make an explicit security decision. |

---

## Third-party Swift dependencies

| Dependency | Kotlin equivalent |
| --- | --- |
| `swift-transformers`, `Tokenizers` | HuggingFace tokenizers via JNI, or a Kotlin port |
| `swift-jinja` | a JVM Jinja implementation, for chat templates |
| `GzipSwift` | JVM `java.util.zip` |
| `SwiftProtobuf` (3) | protobuf-kotlin |
| `FlatBuffers` (4) | flatbuffers-java — **first confirm the config path is still live**; see the open question in `data-formats.md` |
| `MarkdownUI` (3) | a Compose markdown renderer |
| `Splash` (3) | a Compose syntax highlighter |
| `libgit` | JGit (preferred) or libgit2 via JNI — Phase 4 |
| `MediaStream` (6) | **owner's own Swift library.** Needs a Kotlin equivalent or a scoped reimplementation. Establish what Ari actually uses from it before Phase 1 area G. |
| `Tessera` (3) | **owner's own Swift library.** Same — determine the used surface first. |

`MediaStream` and `Tessera` are the two dependencies most likely to be underestimated,
because they are in-house and their surface area is not documented anywhere the port
plan can see. Scope them explicitly during P0-07.
