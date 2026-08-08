# Phase 0 — Extract `AriKit`

**Where:** the existing Swift repo (`Ari/Ari/`).
**Size:** L.
**Depends on:** nothing.
**Ships value independently:** yes — this untangles `Bot: LLM` and breaks up a
17,730-line view file whether or not the port continues.

---

## Goal

Produce `AriKit`: a headless, UI-free, platform-light Swift module containing the
domain logic of Ari Helper. The Apple app becomes a consumer of it. The Kotlin port
becomes a translation of it.

## Definition of done

1. `AriKit` builds for macOS and iOS with **no** `import SwiftUI`, `import UIKit`, or
   `import AppKit` anywhere in the module.
2. `Bot` no longer inherits from `LLM`.
3. `ChatView.swift` is under 4,000 lines, and contains no provider selection, streaming
   assembly, or retry logic.
4. The app builds and runs on macOS and iOS with **no user-visible behaviour change**.
5. Golden fixtures exist under `docs/port/fixtures/` and `AriKitTests` passes against them.
6. `docs/port/reference/data-formats.md` matches what the code actually does.

## Ground rules

Re-read `CONVENTIONS.md`. The one that matters most here: **Phase 0 changes no
behaviour.** Preserve every legacy decode path — `Conversation` V1–V5 and the
hand-written `Message` decoder exist because real users have data in those shapes.

---

## Task list

Tasks are ordered by dependency. `Depends on` is binding.

---

### P0-01 — Create the `AriKit` module skeleton
**Size:** S · **Depends on:** —

Create a local Swift package `AriKit` and wire it into the Xcode project as a
dependency of the `Ari` target. Add an `AriKitTests` test target.

- Location: `Ari/Ari/Packages/AriKit/` (alongside the existing `Packages/mlx-swift`).
- Platforms: `.macOS(.v14)`, `.iOS(.v17)` — match what `Ari` currently requires; check
  the project settings rather than assuming.
- The package starts effectively empty (one placeholder type) but must build and link.
- Add a build-time guard: a test that fails if `AriKit` sources import SwiftUI/UIKit/AppKit.
  A simple source-scanning unit test is fine and is worth more than good intentions.

**Verify:** `xcodebuild -scheme Ari -destination 'platform=macOS' build` exits 0, and
`xcodebuild test -scheme Ari -only-testing:AriKitTests` exits 0.

**Note for next agent:** record in `STATUS.md` the exact deployment targets you used.

---

### P0-02 — Move the pure data models
**Size:** M · **Depends on:** P0-01

Move into `AriKit/Sources/AriKit/Model/`:

| From | Type |
| --- | --- |
| `ChatUI/Message.swift` | `Message`, `VideoGenerationStatus`, `SuggestedMessage`, `PromptCategory`, prompt catalogs |
| `ChatUI/ChatModel.swift` | `Conversation`, `ConversationV1`–`V5`, `ConversationDeletionGuard` |
| `Cloud/ModelClients.swift:7` | `ModelProvider` (and only that, for now) |
| `Local/LLM.swift:26,1960` | `Chat`, `Role` |
| `Backends/ChatModelBackend.swift` | whole file — it is already Foundation-only |

Obstacles you will hit:

- `Message.swift` imports UIKit. The import is for image helpers, not the model. Split
  the file: the `Codable` model goes to `AriKit`; UIKit conveniences stay in the app
  target as an extension.
- `Message`'s URL computed properties (`imageURL`, `userImageURLs`, `videoURL`, …)
  resolve against `Storage` subdirectories (`GeneratedImages`, `UserImages`,
  `PrivateGeneratedImages`, …). These depend on P0-03. **For this task, move the stored
  properties and the custom `init(from:)`/`encode(to:)` only**, and leave the URL
  accessors behind in the app target as an extension. P0-03 pulls them across.
- `ModelProvider.isSelectable` calls `ClaudeCodeCLI.isAvailable`. That is a
  macOS-process concern. Move `isSelectable` out of `AriKit` — the app supplies
  selectability. Keep `isPrivateProvider` in `AriKit` (Fortress Mode depends on it and
  it is pure).

**Verify:** app builds for macOS and iOS; `AriKitTests` passes; round-trip a real
conversation JSON file from disk through the moved decoder and compare field-by-field
against the pre-move decode. Do not skip this — it is the migration safety net.

---

### P0-03 — Extract storage behind `ContainerLocator`
**Size:** M · **Depends on:** P0-02

Introduce in `AriKit`:

```swift
public protocol ContainerLocator {
    var documentsRoot: URL { get }
    var cachesRoot: URL { get }
    /// Where conversations live. Apple resolves this to the iCloud ubiquity
    /// container when available; other platforms return a local directory.
    var conversationsRoot: URL { get }
}
```

Then move `Storage.swift` and the conversation persistence out of `ChatModel.swift`
into an `AriKit` `ConversationStore` that takes a `ContainerLocator`. The Apple app
supplies an implementation backed by `iCloudManager`; `AriKit` never imports CloudKit
and never mentions iCloud.

Persistence behaviour to carry over exactly (see `reference/data-formats.md`):

- per-file storage: `<UUID>.json` per conversation plus `index.json`
- private conversations as `<UUID>.encrypted`
- legacy single-file `conversations.json` migration, including the `.migrated` and
  `.backup` sidecars
- the resilient rebuild path: when the directory holds **more** per-file conversations
  than `index.json` lists, the directory wins. This exists to survive a truncated
  index; do not "simplify" it away.

Now move `Message`'s URL accessors across, resolving against `ContainerLocator`.

**Verify:** with a copy of a real conversations directory, load through the new store
and assert the same conversation count, ordering, and private/regular split as before.
Test the truncated-`index.json` case explicitly.

---

### P0-04 — Extract crypto behind `SecretStore`
**Size:** S · **Depends on:** P0-01

`EncryptionManager.swift`, `PassphraseManager.swift`, and the portable half of
`ImageEncryptionHelper.swift` are already Foundation/CryptoKit-only. The only thing
tying them to Apple is Keychain access via `Security`.

Introduce:

```swift
public protocol SecretStore {
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String) throws
    func removeItem(forKey key: String) throws
}
```

`KeychainManager` stays in the app target and conforms to it. `AriKit` gets
`ConversationCrypto` (AES-256-GCM) and `PassphraseVault`.

Carry over exactly:

- the **passphrase history** decrypt path. `decryptReportingLegacy` tries the current
  key then each historical key. Dropping this silently orphans older private
  conversations.
- HKDF-SHA256 derivation with the per-device random salt for the media cache key
  (`AriEncryptionProvider`), including reading the salt from the secret store and
  generating it once on first use.

**Verify:** encrypt/decrypt round trip; a fixture encrypted under an older key still
decrypts through the history path.

**Warning:** do not run the full `AriTests` suite while working here — it overwrites the
live passphrase, which syncs via iCloud Keychain. Run `AriKitTests` only.

---

### P0-05 — Break `Bot: LLM`
**Size:** L · **Depends on:** P0-02

The centrepiece. `Cloud/Bot.swift:132` currently reads `class Bot: LLM`.

Convert inheritance to composition:

- `Bot` holds a backend (`ChatModelBackend`) rather than *being* an inference engine.
- The local llama.cpp engine becomes a `ChatModelBackend` conformer wrapping `LLM`,
  parallel to the existing `LocalEngineBackend` and `FoundationModelBackend`. Check
  `Backends/LocalEngineBackend.swift` first — some of this may already exist and want
  extending rather than replacing.
- `Bot.hasLocalModel` (currently `modelPath.isEmpty == false`) becomes a question asked
  of the backend, not of `Bot`'s inherited state.
- The `Bot.canUseProvider` / `busyProviders` static lock is provider serialization and
  overlaps with `LocalRunScheduler` (P0-08). **Leave it alone in this task.** Note the
  overlap in `STATUS.md` and resolve it in P0-08.

Expect this to surface real coupling: `Bot` reaches inherited `LLM` state in more places
than the header suggests. Work through it mechanically and do not change generation
behaviour. Metal teardown ordering is load-bearing — `hasLocalModel` exists to avoid a
Metal cleanup crash on termination, so whatever replaces it must answer correctly
during shutdown.

**Verify:** app builds for macOS and iOS. Manually exercise: a cloud chat, a local
chat, switching providers mid-conversation, and app termination with a local model
loaded (the Metal teardown path). Unit-green is not sufficient here — say what you
exercised.

---

### P0-06 — Split the provider clients
**Size:** L · **Depends on:** P0-02, P0-05

`Cloud/ModelClients.swift` is 172 KB — one `CloudModelClient` class plus nine
`extension CloudModelClient` blocks, each roughly one provider.

Split into one file per provider under `AriKit/Sources/AriKit/Providers/`, each
conforming to a shared protocol. Providers: OpenAI, Anthropic, Grok, Gemini, Ollama,
AWS Bedrock, Draw Things, plus the Sora video path. See `reference/provider-matrix.md`.

- `AWSSignatureV4.swift` moves too — it is Foundation-only and Bedrock needs it.
- `ClaudeCodeCLI` / `ClaudeAgentClient` **stay in the app target**. They spawn a macOS
  process; they are not portable and not in scope.
- `ModelClients.swift` imports SwiftUI for `ObservableObject`/`@Published`. In `AriKit`,
  expose plain `AsyncThrowingStream` and let the app wrap it in an observable. Do not
  move `@Published` state into the module.
- `EndpointValidator` and `PinnedSession` move; certificate pinning is portable in
  principle but check what `PinnedSession` actually pins before assuming.

**Record the SSE/streaming quirks per provider as you go** into
`reference/provider-matrix.md`. Every provider has a slightly different delta shape,
and that knowledge is currently only in this file. Capturing it is half the value of
this task for Phase 1.

**Verify:** one live round trip per provider you have credentials for; note in
`STATUS.md` which providers went untested.

---

### P0-07 — Extract `ChatEngine` from `ChatView`
**Size:** XL · **Depends on:** P0-05, P0-06

The heart of the phase. Pull out of `ChatUI/ChatView.swift` into an `AriKit` `ChatEngine`:

- the send path: prompt → provider selection → backend call → stream assembly → message append
- retry and "retry across models"
- attachment handling: images, documents, PDFs (the *routing*, not the rendering)
- streaming delta accumulation and cancellation
- title generation
- error → user-facing message mapping

Left behind in the app target: everything SwiftUI, media rendering, syntax
highlighting, sensitive-content presentation, gallery integration.

Approach: do this in slices, committing each. One giant commit here is unreviewable
and unbisectable. A reasonable slicing is (a) send path, (b) streaming/cancellation,
(c) retry, (d) attachments, (e) title generation. Each slice should leave the app
building and working.

**Target:** `ChatView.swift` under 4,000 lines when done.

**Verify per slice:** app builds; the affected flow works by hand on macOS. At the end
of the task, exercise a full session: new chat, send, stream, cancel mid-stream, retry
on a different model, attach an image, attach a PDF, private conversation, delete.

---

### P0-08 — Extract `LocalRunScheduler`, drop the CloudKit tail
**Size:** S · **Depends on:** P0-05

Move the fair round-robin scheduler from `Cloud/LocalRunScheduler.swift` into `AriKit`.

- Port everything above ~line 426.
- **Drop** the CloudKit signal mirror from ~line 426 onward (`CloudKitSignalService.shared.sendSignal`,
  `applyRemote`, the `RemoteCodeSessionMonitor`-shaped file mirroring). Confirm by
  reading, not by line number — the file will have shifted.
- It imports SwiftUI for `ObservableObject`. Same treatment as P0-06: `AriKit` exposes
  plain state and callbacks; the app wraps it.
- Resolve the overlap flagged in P0-05: `Bot`'s static `busyProviders` lock and this
  scheduler both serialize resource-limited providers. Pick one. The scheduler is the
  better mechanism — it queues fairly rather than refusing with "provider busy" — so
  prefer folding `Bot`'s lock into it. Preserve the current provider classification:
  `local`, `ollama`, `drawThings`, `claudeAgent` are serialized; the rest are not.

**Verify:** run two conversations against Ollama concurrently and confirm they alternate
per prompt rather than one blocking the other for a whole batch.

---

### P0-09 — Break up `ChatView.swift`
**Size:** M · **Depends on:** P0-07

Mechanical follow-up. Split what remains of `ChatView.swift` into feature-scoped view
files under `ChatUI/`. This is pure file surgery — no logic changes, no behaviour
changes.

Do the same for `Cloud/APISettingsView.swift` (117 KB) if time allows; it is the next
worst offender and Phase 1 needs to read it to rebuild settings.

**Verify:** app builds and runs; `git diff --stat` shows moves, not rewrites.

---

### P0-10 — Golden fixtures and the port contract
**Size:** M · **Depends on:** P0-03, P0-04, P0-06, P0-07

This is what makes Phase 1 verifiable instead of vibes. Produce, under
`docs/port/fixtures/`:

| Fixture set | Contents |
| --- | --- |
| `conversations/` | Real-shaped conversation JSON at V1, V2, V3, V4, V5 and current, each with the expected decoded result as a sibling `.expected.json`. Scrub personal content. |
| `crypto/` | A known passphrase, salt, plaintext, and the exact AES-GCM ciphertext bytes. Plus one legacy-key case for the history path. |
| `streams/` | Recorded raw SSE/response bodies per provider, with the expected assembled text and the expected delta sequence. One per provider from P0-06. |
| `index/` | A conversations directory including the truncated-`index.json` case from P0-03. |

Then write `docs/port/reference/data-formats.md` for real (it is currently a first
draft written from a static read) and add `AriKitTests` cases that run against every
fixture.

**These fixtures are the acceptance criteria for Phase 1.** The Kotlin `commonMain`
code is correct when it passes the same fixtures.

**Verify:** `AriKitTests` exits 0 with every fixture exercised. Confirm the count of
fixtures asserted matches the count of files present — a fixture nobody loads is worse
than no fixture.

---

## Phase 0 exit review

Before marking the phase done, confirm each item of **Definition of done** above with a
command and its exit code, and record the results in `STATUS.md`. In particular verify
the no-UI-imports guard actually runs and actually fails when it should — introduce a
temporary `import SwiftUI` into an `AriKit` file, confirm the test goes red, then revert.
