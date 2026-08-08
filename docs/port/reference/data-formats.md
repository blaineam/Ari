# Reference: on-disk data formats

> **Status: first draft, written from a static read of the Swift source on 2026-08-07.**
> P0-10 rewrites this from the extracted code and backs every claim with a fixture.
> Until then, treat it as a map, not a contract — verify against the source before
> relying on any detail.

Source of truth in the Swift tree: `ChatUI/ChatModel.swift`, `ChatUI/Message.swift`,
`Storage.swift`, `EncryptionManager.swift`, `PassphraseManager.swift`.

---

## Conversation storage

Per-file layout inside the conversations directory:

```
<conversationsRoot>/
  index.json                  ← manifest of regular conversations
  <UUID>.json                 ← one regular conversation
  <UUID>.encrypted            ← one private conversation (AES-GCM over the JSON)
  conversations.json          ← legacy single-file store (migrated on load)
  conversations.json.migrated ← post-migration marker/backup
  conversations.json.backup   ← pre-migration backup
```

On Apple, `conversationsRoot` resolves through `iCloudManager` to the ubiquity
container when available and a local directory otherwise. On Windows and Android it is
always local — see `ContainerLocator` in Phase 0 / P0-03.

### Load rules that must be preserved

1. If `index.json` exists, per-file storage is in use.
2. If the directory contains **more** `<UUID>.json` files than `index.json` lists, the
   **directory wins** and the index is rebuilt. This exists to survive a truncated
   index stranding intact conversations. Do not simplify it away.
3. Only files matching exactly `<UUID>.json` are conversations. `index.json` is not,
   and `.encrypted` files are handled separately.
4. Legacy `conversations.json` is migrated to per-file storage, with backups written.

Windows and Android have no legacy users, so rule 4 can be skipped there — but note
the skip explicitly rather than forgetting it.

---

## `Conversation`

Codable. Current fields:

| Field | Type | Note |
| --- | --- | --- |
| `id` | UUID | |
| `title` | String | defaults to `"New Chat"` |
| `messages` | `[Message]` | seeded with a default greeting message |
| `history` | `[Chat]` | model-facing turn history, distinct from `messages` |
| `selectedProvider` | `ModelProvider` | per-conversation isolated state |
| `selectedModel` | String | defaults to `"gemma-4-e2b-it-4bit"` |
| `lastUsedProvider` | `ModelProvider?` | **deprecated**, migration only |
| `lastUsedModel` | `String?` | **deprecated**, migration only |
| `isPrivate` | Bool | drives `.encrypted` storage and index exclusion |
| `lastModified` | Date | |
| `lastAccessed` | Date | recency sort |
| `hasUnreadMessages` | Bool | |
| `draftPrompt` | `String?` | unsent text |
| `lastViewedMediaIndex` | `Int?` | gallery position |

Note that `messages` (what the user sees) and `history` (what the model sees) are
separate. Do not collapse them in the port.

### Legacy versions

`ConversationV1` … `ConversationV5` are declared alongside `Conversation` and exist
purely for decoding older files. Every one of them must survive the port to `AriKit`.
Fixtures for all five are required by P0-10.

---

## `Message`

Codable with a **hand-written** `init(from:)` and `encode(to:)`. The custom decoder
exists to migrate old records that stored full URLs into the current filename-based
form — it reads a legacy URL and keeps only `lastPathComponent`. Losing this loses
media on old conversations.

| Field | Type |
| --- | --- |
| `id` | UUID |
| `content` | String |
| `isCurrentUser` | Bool |
| `timestamp` | Date |
| `imageFilename` | `String?` — AI-generated image |
| `remoteImageURL` | `URL?` — backup of the remote source |
| `userImageFilename` | `String?` — legacy single user image |
| `userImageFilenames` | `[String]?` — current multi-image form |
| `attachedDocumentFilenames` | `[String]?` |
| `videoFilename` | `String?` |
| `videoThumbnailFilename` | `String?` |
| `videoGenerationJobId` | `String?` |
| `videoGenerationStatus` | `VideoGenerationStatus?` |
| `videoGenerationProgress` | `Int?` |
| `generatedByProvider` | `ModelProvider?` |
| `generatedByModel` | `String?` |

### Media directory layout

Filenames resolve against subdirectories chosen by the conversation's `isPrivate` flag:

| Content | Regular | Private |
| --- | --- | --- |
| AI-generated images | `GeneratedImages/` | `PrivateGeneratedImages/` |
| User-supplied images | `UserImages/` | `PrivateUserImages/` |
| AI-generated video | `GeneratedVideos/` | `PrivateGeneratedVideos/` |
| Documents | (see `attachedDocumentURLs`) | — |

Media in the `Private*` directories is encrypted and is **never** indexed for search.

---

## Encryption

**Conversations and media:** AES-256-GCM, using CryptoKit's combined sealed-box
representation (nonce ‖ ciphertext ‖ tag in one blob).

**Passphrase:** a 256-bit random key — not user-chosen — held in the Keychain and
synced across the user's Apple devices via iCloud Keychain. Off-Apple it lives in the
platform secret store and does not sync.

**Passphrase history:** decryption tries the current key first, then each historical
key in turn (`decryptReportingLegacy`). This is how conversations encrypted under a
previous passphrase remain readable after a rotation. It must be ported.

**Media cache key:** derived with `HKDF<SHA256>` from the passphrase using a
**per-device random 16-byte salt** stored in the secret store under
`ari-mediastream-cache-salt`, generated once on first use. A single HKDF expand is
sufficient because the passphrase is already a random 256-bit key, not a password.

---

## Configuration

`config.fbs` plus `config_clean_generated.swift` (808 lines) and `MinimalFlatBuffer.swift`
indicate a FlatBuffers-based config path. This was not investigated in detail during
scoping. **Open question for P0-10:** what actually uses this, and does the port need
it at all, or is it legacy? Answer it in this document rather than leaving it here.
