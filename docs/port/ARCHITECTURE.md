# Architecture: what exists, and what we're aiming at

A map of the Swift codebase as it stands, annotated for portability. Line counts are
from 2026-08-07 and will drift; treat them as relative weight, not gospel.

Source root: `Ari/Ari/Ari/` (referred to below as `<src>`).

---

## Current subsystem map

| Directory | Lines | Files | Port disposition |
| --- | --- | --- | --- |
| `ChatUI/` | 26.0k | 15 | **Rewrite.** UI, but with domain logic trapped inside it. |
| `CodeSession/` | 21.6k | 22 | Phase 4, Windows only. |
| `Cloud/` | 11.9k | 12 | Logic ports; the provider clients are the bulk of Phase 1. |
| `Local/` | 6.7k | 5 | Splits: llama.cpp path ports, MLX path does not. |
| `DrawThings/` | 5.9k | 6 | Ports cleanly (gRPC over HTTP/2). Phase 3. |
| `RemoteDispatch/` | 5.2k | 15 | **Not ported.** Apple-only by decision. |
| `MCP/` | 1.6k | 3 | Ports cleanly (JSON-RPC over stdio/HTTP). Phase 3. |
| `LocalAPI/` | 1.3k | 2 | Ports cleanly. OpenAI-compatible loopback server. Phase 3. |
| `WatchRelay/` | 1.2k | 3 | **Not ported.** |
| `Backends/` | 1.2k | 5 | `ChatModelBackend` is the existing seam — keep it. `FoundationModelBackend` is Apple-only. |
| `Audio/` | 0.6k | 2 | Phase 3 (TTS/STT). Platform-specific by nature. |

Plus notable root files:

| File | Lines | Note |
| --- | --- | --- |
| `AppIntents.swift` | 2,465 | Apple-only. Android gets new entry points, not a port. |
| `DocumentationView.swift` | 2,110 | In-app docs. Content ports, view does not. |
| `ImageEncryptionHelper.swift` | 670 | Portable logic (AES-GCM over image data). |
| `ContentView.swift` | 583 | Root view. Rewrite. |
| `PassphraseManager.swift` | 409 | Portable logic; Keychain backing needs an abstraction. |
| `iCloudManager.swift` | 393 | **Apple-only**, but threaded into the storage layer — see below. |
| `KeychainManager.swift` | 375 | Abstract behind `SecretStore`. |
| `Storage.swift` | 170 | Directory locator. Needs a container abstraction. |
| `EncryptionManager.swift` | 156 | AES-256-GCM. Portable. |

### The biggest single files

These dominate the effort and none of them can be skimmed:

| File | Size |
| --- | --- |
| `CodeSession/CodeSessionManager.swift` | 279 KB |
| `Cloud/ModelClients.swift` | 172 KB |
| `CodeSession/ToolCallParser.swift` | 139 KB |
| `CodeSession/CodeSessionView.swift` | 120 KB |
| `Cloud/APISettingsView.swift` | 117 KB |
| `ChatUI/ChatView.swift` | **17,730 lines** |
| `Local/LLM.swift` | 100 KB |
| `Local/ModelManagementView.swift` | 91 KB |
| `Cloud/Bot.swift` | 78 KB |
| `Local/MLXInference.swift` | 76 KB |

---

## The three structural knots

Phase 0 exists to untie these. Everything else in the port is volume, not difficulty.

### 1. `class Bot: LLM`

`<src>/Cloud/Bot.swift:132` declares `class Bot: LLM`, where `LLM` is the local
llama.cpp inference engine at `<src>/Local/LLM.swift:63` (`open class LLM: ObservableObject`).

Cloud chat orchestration **inherits from** the local inference engine. Every cloud
conversation drags along model paths, sampling params, template handling, and Metal
teardown concerns — see `Bot.hasLocalModel`, which asks whether `modelPath.isEmpty`.

This must become composition before anything can be extracted, and it is the single
highest-value change in Phase 0 for the Apple app's own health.

### 2. `ChatView.swift` is 17,730 lines

It is not just a view. The send path, streaming assembly, provider selection, retry,
attachment handling, and media routing all live inside it, mixed with SwiftUI.

You cannot port this by reading it once. Phase 0 pulls the orchestration out into a
headless `ChatEngine`; the leftover view code is then rewritten in Compose from a much
smaller surface.

### 3. `iCloudManager` is in the storage layer, not the sync layer

Dropping CloudKit removes Remote Dispatch cleanly, but `iCloudManager` is referenced by
`Storage.swift`, `PassphraseManager.swift`, `ChatUI/Message.swift`, `ChatUI/ChatModel.swift`,
`ChatUI/VisualMediaIndexing.swift`, and `ChatUI/ChatView.swift` — because
`Storage.Directory.cloud` is *where conversations live*, not merely where they sync.

The fix is small but load-bearing: a `ContainerLocator` abstraction that resolves the
app-data root. Apple resolves it to the ubiquity container; Windows and Android resolve
it to a plain local directory.

---

## What Remote Dispatch removal actually removes

Verified by symbol search. Outside `RemoteDispatch/`, only four files reference it:

| File | Impact |
| --- | --- |
| `AppIntents.swift` | Apple-only regardless. Free. |
| `AriApp.swift` | App bootstrap; the Kotlin app has its own entry point. Free. |
| `ChatUI/ChatView.swift` | Being rewritten anyway — just recognise the dispatch code and don't port it. |
| `Cloud/LocalRunScheduler.swift` | **The only real split.** See below. |

`LocalRunScheduler.swift` (28 KB) is two things in one file:

- **Top of file** — fair round-robin scheduling across conversations for backends that
  can only run one prompt at a time. **You need this.** llama.cpp is single-slot, and
  this is what stops a 12-permutation template from locking the provider for every
  other conversation. Port it.
- **From ~line 426** — a CloudKit signal mirror (`RemoteCodeSessionMonitor` shape,
  `CloudKitSignalService.shared.sendSignal`). Drop it.

`RemoteCodeSessionState.swift` has zero references outside `RemoteDispatch/`.

---

## Target architecture (Phases 1–4)

```
┌───────────────────────────────────────────────┐
│  Compose Multiplatform UI                     │
│  desktopMain (Windows)      androidMain       │
├───────────────────────────────────────────────┤
│  commonMain — the Kotlin port of AriKit       │
│    ChatEngine · ConversationStore · Crypto    │
│    ProviderClients · RunScheduler · Models    │
├───────────────────────────────────────────────┤
│  expect/actual platform layer                 │
│    SecretStore · ContainerLocator · Http      │
│    LlamaBridge · Tts · Ocr · Notifications    │
└───────────────────────────────────────────────┘
```

`commonMain` is a direct translation of the `AriKit` module that Phase 0 produces, and
is verified against the same golden fixtures. That correspondence is the whole strategy:
**Phase 0's output is Phase 1's specification.**

Platform bindings, by target:

| Concern | Windows (desktop JVM) | Android |
| --- | --- | --- |
| `SecretStore` | DPAPI / Credential Manager | Android Keystore |
| `ContainerLocator` | `%APPDATA%/AriHelper` | app-private storage |
| `LlamaBridge` | llama.cpp via JNI, CUDA/Vulkan | llama.cpp via JNI, Vulkan/CPU |
| System model | Phi Silica (Windows AI Foundry, Copilot+ only) | Gemini Nano via AICore |
| TTS / STT | WinRT `SpeechSynthesizer` / SAPI | `TextToSpeech` / `SpeechRecognizer` |
| OCR | Windows.Media.Ocr or ONNX | ML Kit |
| Search index | none (in-app search) | AppSearch |
| Billing | direct licence key | Play Billing |

See `reference/apple-api-substitutions.md` for the full table including the gaps.

---

## What "feature parity" means here

Permanently out of scope on Windows and Android:

- Remote Dispatch and cross-device chat sync (owner decision)
- Apple Watch app
- Siri, App Intents, Shortcuts catalog
- Apple Intelligence foundation model — *substituted*, not matched
- Spotlight conversation indexing on Windows (Android gets AppSearch)
- CodeSession on Android

Everything else is in scope across Phases 1–3.
