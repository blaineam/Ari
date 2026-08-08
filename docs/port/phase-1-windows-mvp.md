# Phase 1 — Windows MVP

**Where:** a new Kotlin Multiplatform repo (`ari-kt`).
**Size:** XL.
**Depends on:** Phase 0 complete.

> **Tasks below are work areas, not final tasks.** Expand them into numbered `P1-nn`
> tasks in `STATUS.md` at the start of the phase, once `AriKit`'s actual shape is
> known. Writing them now would be fiction.

---

## Goal

A Windows desktop app that a real user could use as their daily Ari: chat with cloud
providers, chat with a local GGUF model, keep conversations locally, and configure it
all. Not parity — the smallest thing that is genuinely good.

## Definition of done

1. Runs on Windows 11 as a distributable build (not just from an IDE).
2. Chat works against OpenAI, Anthropic, Grok, Gemini, and Ollama.
3. Local inference works via llama.cpp with a downloadable GGUF model.
4. Conversations persist locally across restarts, including private (encrypted) ones.
5. `commonMain` passes every Phase 0 golden fixture.
6. Provider serialization behaves: two conversations against Ollama alternate per prompt.

## Explicitly not in this phase

MCP, Draw Things, TTS, OCR, Spotlight-equivalent search, video generation, CodeSession,
Android. Resist all of them — Phase 1 is already XL.

---

## Work areas

### A. Repo and toolchain
Kotlin Multiplatform project with `commonMain`, `desktopMain`, and an `androidMain`
source set created but empty (so Phase 2 is a fill-in, not a restructure). Compose
Multiplatform for UI. Decide and record: Kotlin version, Compose version, JDK target,
and the Windows packaging route (jpackage vs Conveyor vs MSIX). Record the decision
and *why* in `STATUS.md` — Phase 2 and 4 inherit it.

### B. Port the model layer
Direct translation of `AriKit/Model`: `Message`, `Conversation` + V1–V5 migrations,
`ModelProvider`, `Chat`/`Role`, `ChatBackendMessage`. Use `kotlinx.serialization`.

The hand-written Swift decoders exist for a reason. Reproduce their behaviour, then
prove it against the `conversations/` fixtures. This is the first place Kotlin and
Swift will disagree, and the fixtures are how you find out.

### C. Port storage
`ConversationStore` against an `expect` `ContainerLocator`. Per-file `<UUID>.json` plus
`index.json`, `.encrypted` for private, and the directory-wins rebuild path. Windows
resolves the container to `%APPDATA%/AriHelper`.

No iCloud, no sync, no migration from a legacy single file — Windows has no legacy
users. Skip the `conversations.json` migration path entirely and note that you did.

### D. Port crypto
AES-256-GCM plus HKDF-SHA256, `expect` `SecretStore` backed by DPAPI or Windows
Credential Manager. Verify byte-for-byte against the `crypto/` fixtures — if Kotlin
produces different ciphertext for the same passphrase, salt, and plaintext, something
is wrong and it matters.

Passphrase history decryption comes along; it costs little now and cannot be
retrofitted once users have data.

### E. Port the provider clients
The bulk of the phase. One client per provider against the shared protocol, verified
against the `streams/` fixtures. `reference/provider-matrix.md` carries the per-provider
streaming quirks captured during P0-06 — read it before writing any of these.

Ktor for HTTP. AWS SigV4 for Bedrock can wait for Phase 3 if it drags.

### F. Local inference via llama.cpp
JNI bridge to llama.cpp. Reuse the build knowledge in `scripts/build-llama-xcframework.sh`
and `scripts/update-llama.sh` for version pinning, but the Windows build is CMake with
CUDA and/or Vulkan backends.

Also port: model download and management (the portable half of `ModelManagementView`),
GGUF catalog, prompt templating (`Template` / `CustomTemplate` from `LLM.swift`), and
sampling params.

**Model catalog diverges here.** Apple ships MLX safetensors; Windows ships GGUF. The
default model must be re-chosen for GGUF and sized to typical Windows RAM/VRAM rather
than to a phone.

### G. Chat UI
Compose translation of the post-P0-09 `ChatView`: message list, streaming render,
markdown, code blocks with syntax highlighting and copy, attachments, retry, model
picker, conversation sidebar, private conversations.

### H. Settings
Compose translation of `APISettingsView` (117 KB — the largest single UI job in the
phase): API keys, endpoints, model selection, Fortress Mode, passphrase management.

### I. Packaging
Signed Windows installer. Decide the licensing story: the Apple app uses StoreKit;
Windows most likely mirrors the Haven model — direct download, one-time licence key,
no recurring cost. Confirm with the owner before building anything billing-shaped.

---

## Sequencing note

B → C → D can proceed in parallel with E once the model layer lands. F is independent
of E and can be worked by a separate agent. G and H depend on everything but can be
prototyped against fakes early — do that, because the UI is where the estimate is
least trustworthy.
