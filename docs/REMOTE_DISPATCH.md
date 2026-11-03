# Remote Dispatch — Architecture

Cross-device prompt execution: queue a prompt on one device, run it on another,
watch the answer stream back.

## Transports

Three of them, fastest first. All three carry the same payloads and every
receiver is idempotent, so a message arriving on two transports is harmless and
a message lost on one costs latency, never correctness.

| Transport | Latency | Role |
|---|---|---|
| `LANPeerTransport` | single-digit ms | Same Wi-Fi. Bonjour + TLS-PSK over TCP. |
| CloudKit push (`CloudKitSignalService`) | a few hundred ms | Anywhere. Silent pushes with embedded payloads. |
| iCloud Drive files | seconds to minutes | Catch-up + system of record. |

**iCloud Drive is not a streaming transport.** It propagates a rewritten file on
its own schedule with no upper bound. It is the durable store and the recovery
path; it is never what makes the UI feel live.

### LANPeerTransport

- Advertises `_ari-dispatch._tcp` under this device's ID; `NWBrowser` finds peers.
- Pre-shared key lives in the **iCloud Keychain** (`kSecAttrSynchronizable`), so
  it exists on exactly the devices signed into the user's account. A device that
  can't produce it fails the TLS handshake and never reaches the message layer.
- Dial tie-break: the lexicographically smaller device ID dials, the other
  listens, so two peers that discover each other don't open two half-used sockets.
- Framing: 4-byte big-endian length prefix + JSON body.
- User-disableable (Settings → Direct Device Link). Off ⇒ CloudKit only.
- Message types: `heartbeat`, `queue`, `assistantDelta`, `imageProgress`,
  `codeSession`, `conversationSync`, `conversationPayload`,
  `attachmentManifest`, `attachmentRequest`, `attachmentChunk`.
- `broadcast(type:payload:completion:)` — the optional completion fires once
  the frame is through to every peer, so a bulk sender can keep exactly one
  frame in the send queue instead of dumping a whole file's worth in at once.

`conversationPayload` is the only content the LAN carries that no other
transport carries in full — see [Conversation payloads over the
LAN](#conversation-payloads-over-the-lan). The three `attachment*` types carry
the bytes those conversations point at, handled entirely off the main actor —
see [Attachments over the LAN](#attachments-over-the-lan).

### CloudKit signals

`DispatchSignals` zone, one `DispatchSignal` record per event, payload embedded
as JSON under 90KB (`CloudKitSignalService.maxPayloadSize`). Types: `queue`,
`approval`, `codeSession`, `conversationSync`, `imageProgress`, `heartbeat`,
`assistantDelta`.

**iOS requires `UIBackgroundModes: remote-notification`** (set in
`Ari/Info.plist`, *not* via `INFOPLIST_KEY_…` — that build setting doesn't
propagate when an explicit `INFOPLIST_FILE` is used). Without it, silent pushes
are only delivered while the app is foregrounded, and since every fallback is a
main-runloop `Timer` that iOS suspends in the background, dispatch effectively
stops the moment the phone is pocketed.

Every record in a push batch is delivered individually, ordered by timestamp.

## Data flow

1. Sender writes `DispatchQueue/<promptID>.json` and pushes the changed prompt.
2. Executor picks it up (`DispatchQueueProcessor.processWorkFromQueue`), marks it
   `assigned` → `processing` in its own file.
3. Executor runs the prompt. While it runs:
   - `AssistantStreamSync` publishes the assistant text on every streaming chunk,
     throttled to ~450ms.
   - `writeConversationSyncFile` snapshots the conversation to
     `ConversationSync/sync_<convID>.json` every 3s and pushes a
     `conversationSync` poke.
   - macOS also publishes `CodeSessionSync_<convID>.json` metrics.
4. Sender merges deltas as they arrive; on completion, `QueuedPrompt.result`
   carries the authoritative final text.

## Storage layout

```
<iCloud container>/Documents/
  AriHelpers/AriHelper_<deviceID>.json     device heartbeats, one file per device
  DispatchQueue/<promptID>.json            queued prompts, one file per prompt
  ConversationSync/
    sync_<convID>.json|.encrypted          conversation snapshots
    CodeSessionSync_<convID>.json          code session metrics
    ImageProgressSync_<convID>.json        image generation progress
```

**One file per object, never a shared document.** A shared `DispatchQueue.json`
was read-modify-write from every device: the executor wrote status transitions
while the dispatcher wrote cancels, and last-writer-wins across the whole file
silently discarded one side's changes. That was the single biggest source of
"sometimes it works and sometimes it doesn't". Per-object files make concurrent
writes touch disjoint state.

Migration from the legacy `DispatchQueue.json` runs once on first launch
(`migrateFromSharedQueueFile`).

## Change detection

`UbiquitousDirectoryWatcher` (NSMetadataQuery) on `AriHelpers/` and
`DispatchQueue/`. `FileManager.contentsOfDirectory` on a ubiquitous folder only
reports what the sync daemon already materialised — polling it never *asks* for
anything. The 3s/10s timers remain as a floor.

## Conversation payloads over the LAN

`RemoteDispatch/ConversationPayloadSync.swift`.

`conversationSync` used to be a bare poke: the conversation's UUID, meaning
"your copy is stale, re-read the file". The poke arrived in milliseconds; the
file it pointed at arrived whenever iCloud Drive got round to it. The other
device knew instantly that something had changed and still had nothing to show.

A `conversationPayload` carries the conversation itself, so a peer on the same
Wi-Fi renders it immediately. **The poke still ships with every payload**, so a
peer that can't apply one — older build, locked private section, oversized
conversation — still knows to re-read the file.

### On the wire, and not

| | |
|---|---|
| Messages, title, model selection, timestamps | Yes — a snapshot, trimmed to a trailing window when the whole thing won't fit. |
| Attachment bytes (images, video, documents) | **Not in this frame.** A payload carries filenames only — but `AttachmentLANSync` is handed the same conversation immediately after and moves the bytes over the same link. See [Attachments over the LAN](#attachments-over-the-lan). Generation progress has its own path (`imageProgress`). |
| `draftPrompt` | **Never.** Unsent typing belongs to the device it was typed on, and a peer snapshot may not overwrite a non-empty local draft. It still syncs through the iCloud store. |
| `history` | Full snapshots only. A trimmed one omits it and the receiver keeps its own. |

Budget: 512KB per frame (`ConversationPayloadSync.maxPayloadBytes`), well under
the transport's own 4MB refusal. Over budget, the snapshot is retried with a
trailing window of 64/32/16/8/4/2/1 messages; if even one message doesn't fit,
nothing is sent and the poke plus the file carry it.

CloudKit stays poke-only: 90KB can't hold a conversation with any history, and
degrading to a payload-free signal is exactly what it already does.

### Where payloads are published

Two places, both **after** the durable write — the LAN copy is an accelerator
and must never hold the only copy:

- `ChatModel.performPerFileSave()`, once the file I/O completes, for every
  conversation that was actually written. This is the general "a conversation
  changed" hook. The legacy monolithic `performSave()` deliberately does not
  publish: it has no dirty set and rewrites everything, so it would broadcast
  the whole store on every save.
- `ChatView.writeConversationSyncFile(_:isFinal:)`, alongside the poke, during a
  dispatched run. `isFinal` bypasses the throttle so a finished answer ships
  even if it lands inside the interval after the last progress write.

Throttled to one payload per conversation per second, skipped entirely when no
peer is connected, when a save changed nothing a peer can see (body
fingerprint), when the conversation has no user message yet (`ChatModel` makes
placeholder conversations at launch and after the last delete), and in
screenshot mode.

### The merge rule

`ConversationPayloadMerge.resolve(incoming:isPartial:into:isDeletedLocally:)` —
a pure function, so the rules are testable without a transport, a keychain or a
`ChatModel`. In order:

1. **A conversation deleted on this device is never resurrected.** Tombstones
   (`ChatModel.isTombstoned`) beat any snapshot, however new.
2. **No local copy** → take the snapshot whole. A *partial* one is refused
   (`.ignoredIncomplete`): the older messages and the history aren't in it.
3. **Snapshot newer than local** (`Conversation.lastModified`) → its scalars and
   its version of every message it carries win; messages only this device has
   are kept.
4. **Snapshot older or the same age** → local scalars and local message content
   stand, but messages this device has never seen are **still added**. A device
   that has been offline holds real messages under an old `lastModified`, and
   losing them to a timestamp comparison would be worse than the bug newer-wins
   prevents. Ties keep local — the same convention as
   `QueuedPrompt.newerPause`.

Message reconciliation is id-keyed throughout (`ConversationMerge`), so applying
a payload twice is a no-op and out-of-order delivery converges.

The receiver persists what it applied (`markDirty` + `save`) before anything
else, so content that arrived over LAN is in this device's own store and on its
way to iCloud. Nothing is ever held only in a LAN frame.

## Attachments over the LAN

`RemoteDispatch/AttachmentLANSync.swift`.

Carrying the conversation fixed the words and left the pictures behind. A
message points at its media by NAME — `imageFilename`, `userImageFilenames`,
`attachedDocumentFilenames`, `videoFilename`, `videoThumbnailFilename` — and
those names resolve against directories in the iCloud container, so a peer
rendered the answer in milliseconds and drew a placeholder next to it until
iCloud Drive got round to the file. This moves the bytes.

### The protocol: manifest → request → chunk → verify

| Message | Direction | Carries |
|---|---|---|
| `attachmentManifest` | sender → peers | Per file: an opaque `fileID`, the directory, the filename, the byte size, a SHA-256. Encrypted as a whole for a private conversation. |
| `attachmentRequest` | receiver → sender | The `fileID`s the receiver is **missing**. |
| `attachmentChunk` | sender → receiver | `{fileID, index, count, data}` — 128KB of raw bytes. No name, no directory. |

**Pull, not push.** The sender has no idea what the peer already holds; pushing
would mean re-shipping a conversation's whole image history on every save. The
receiver answers "do I have it?" with one `stat`, and it is the side that pays
for a stalled transfer in memory, so it is the side that meters the link.

A chunk is deliberately anonymous. What a `fileID` MEANS was settled by the
manifest, which is what lets a private conversation's file list be encrypted
without having to encrypt anything else.

### What crosses, and what doesn't

| | |
|---|---|
| Ceiling | **16MB per file** (`AttachmentLANSync.maxFileBytes`). Covers every generated image (1.5–3MB), every phone photo (2–5MB) and every attached document with headroom. Above it — essentially generated video — iCloud's own background transfer is genuinely better: it resumes, it survives a quit, and it doesn't hold a chat hostage to a 60MB upload. |
| Chunk | 128KB raw (`chunkBytes`) ≈ 235KB on the wire after the two base64 passes, against the transport's 4MB refusal. |
| In flight | Two files (`maxFilesInFlight`), so worst-case buffering is 32MB. |
| Per manifest | 32 files (`maxManifestEntries`), newest message first. A long media history drains across successive publishes; iCloud carries the backlog meanwhile. |
| No peer connected | Nothing happens at all. |

### Not starving dispatch traffic

Chunks share the one existing connection and are **completion-gated**: the next
frame is built only after the transport reports the previous one processed,
plus a few milliseconds. A 16MB video therefore puts one 235KB frame in the
send queue instead of 128 of them, so an interactive frame — a heartbeat, a
stream delta, a queue signal — waits about 20ms rather than behind a whole
file. A second connection would have bought back those 20ms at the cost of its
own Bonjour service, its own TLS handshake and its own place in the
restart/lifecycle logic; it isn't worth it.

Everything runs on one serial utility queue, off the transport's queue and off
the main thread. The single main-actor hop is a coalesced republish (at most
one per conversation per second) after a file lands, so the bubble showing a
placeholder re-reads it.

### Verification, atomicity, resumability

The receiver buffers chunks keyed by index, reassembles, hashes, and **only
then** writes — to a dot-prefixed temp file in the destination directory,
renamed into place. A partial transfer can never be observed as a complete
attachment, and a rejected one leaves nothing behind at all, not even a temp
file.

Resume is **restart, not byte-level**. A dropped connection abandons the
buffer; the next manifest offers the file again and the receiver asks again
from chunk 0. At a 16MB ceiling that costs a second or two, where byte-level
resume would need durable partial state and a resume handshake — real
machinery, for an accelerator whose fallback is already running in parallel.

Idempotence, both halves: a second manifest for a file already on disk asks for
nothing, and an install that finds identical bytes reports "already present"
and writes nothing. Duplicate and out-of-order chunks overwrite harmlessly.

### Privacy

Private-conversation attachments are **already AES-GCM ciphertext on disk** —
`ImageEncryptionHelper` encrypts through `EncryptionManager` before writing
anything into a `Private…` directory. So the bytes go on the wire verbatim and
the LAN carries exactly the ciphertext the file carries, under the same
iCloud-Keychain passphrase, byte-identical to what iCloud syncs. No second
crypto layer, and the same treatment `conversationPayload` gets.

Two consequences worth knowing:

- The **manifest** is the only part that names a private file, so it goes out
  under that same envelope. A device whose private section is locked can't read
  one and falls back to the file, exactly as it does for payloads.
- A device that *can* read the manifest doesn't need the passphrase to finish
  the job: the hash is over the ciphertext. **A private attachment lands on a
  device whose private section is locked**, and decrypts when it's unlocked.

Destinations are an allowlist of eight directories, and a filename must be a
plain filename — no separators, no `..`, no leading dot (which is also what
stops a manifest naming the installer's own temp file). Anything bound for the
private tree that isn't even shaped like a sealed box is refused on arrival.

### iCloud is still the system of record

More so here than anywhere else in this subsystem: these files are *in* the
iCloud container. Every byte this moves is a byte iCloud is already moving. A
file over the ceiling, a peer that never connects, a transfer that dies
halfway — each one leaves the attachment arriving exactly as it does today.

## Merging

`ConversationMerge.merged(incoming:into:)` merges **by message id**.

Do not reintroduce a `incoming.messages.count > local.messages.count` gate. A
streaming assistant reply is one message rewritten in place, so the count never
moves and every partial update is discarded — which is why dispatch used to show
live token counts beside a message that stayed frozen until the run finished.
`Conversation`'s own `==` is id-only and reports every snapshot as equal; use
`ConversationMerge.changed(from:to:)` for content comparison.

Local-only messages (typed on this device while a dispatch was in flight) and
device-local sticky dispatch fields survive a remote snapshot.

## Terminal mirroring

The Mac's interactive terminal tabs (`PTYShellSession`, SwiftTerm) can be
watched and driven from an iPhone or iPad. Off by default: Code Session
settings → "Mirror terminals to my other devices".

**Output, executor → viewer.** `TerminalMirrorPublisher` (macOS) taps every
non-primary terminal in `TerminalSessionStore` through
`PTYShellSession.onMirrorOutput`. Chunks are coalesced for ~40 ms and sent to
LAN peers as `terminalOutput` frames carrying `firstSeq…seq` (the range of
`outputSequence` values folded in), raw bytes, and metadata (cols/rows, title,
cwd, isAlive, conversation). Every 3 s, when something changed, a
`terminalSnapshot` (last 48 KB of `replayBuffer` + metadata, as of `seq`) is
written to `ConversationSync/TerminalSync_<terminalID>.json` in the iCloud
container and pushed as a CloudKit signal of the same name, so a device off
the LAN still sees the screen. The file is deleted when the tab closes or the
toggle is turned off.

**Input, viewer → executor.** `terminalInput` (bytes or a key name
`sendKey` understands), `terminalResize` and `terminalResync` go over the LAN
when a peer is connected; otherwise `TerminalMirrorInputSender` wraps the same
JSON in a `QueuedPrompt.codeSessionControl` with the matching action, which
rides the existing queue + "queue" CloudKit push and passes
`isAuthorizedForControl` on the Mac before `TerminalMirrorPublisher
.handleIncoming` routes it to `write` / `sendKey` / `resizeFromRemote`.
Remote resize is ignored unless "Let remote viewers resize" is on, in which
case the PTY grows to the larger of the local and remote views.

**Viewer side (both platforms).** `RemoteTerminalDirectory` owns one
`RemoteTerminalSession` per terminal id. The session conforms to
`TerminalByteStream`, so the shared `TerminalEmulatorView` renders it. Chunks
apply strictly in order; an early chunk is parked, and a gap that does not
close in 0.6 s asks the executor for a snapshot. A snapshot is applied as a
full reset (`ESC c`) followed by the replay tail, which puts the emulator on
the same screen as the Mac. Directory monitoring (file poll every 3 s plus an
`NSMetadataQuery` watcher) starts with the code-session monitor on the sticky
remote conversation. The iOS UI is `RemoteTerminalsSheet` →
`RemoteTerminalScreen` (terminal icon in the remote session bar) with a key
bar: esc, tab, ctrl, ⌃C/⌃D/⌃Z, arrows, home/end, page keys.

**Security.** Nothing is published with the toggle off. The shell's
environment is scrubbed of secret-looking variables before it starts; what is
mirrored is whatever is on the screen, so the setting says so. LAN frames are
TLS-PSK; the iCloud fallback is gated like every other code-session control.

## Priority — when this device runs dispatched work

`RemoteDispatch/DispatchGate.swift` decides *when* the executor takes work:
`DispatchQueueProcessor` consults it before `checkForWork` and at every batch
iteration boundary (`waitWhileHeld()`). The person at the keyboard picks one of
three modes under API settings › Direct Device Link › Dispatch Priority
(`remoteDispatchPriorityMode` in UserDefaults):

| Mode | Label | Behaviour |
|---|---|---|
| `.always` | Immediately | Dispatched prompts run on arrival — the pre-5.12.1 behaviour. |
| `.userIdle` (default) | When I'm not prompting | Holds while this device's own prompts are in flight. A local prompt preempts an in-flight dispatched *single*: it is cancelled and requeued, never failed. Batches yield at their next iteration boundary. |
| `.machineIdle` | Only while this Mac is idle | As above, plus waits for `machineIdleThreshold` (180 s) without keyboard, mouse or scroll input. macOS only — `CGEventSource` seconds-since-last-input, sandbox-safe: it reads how long ago input happened, never what it was. Elsewhere behaves like `.userIdle`. |

The gate mirrors ChatView's in-flight conversation set through a single
`.onChange` and excludes the dispatch runner's own conversation, so a device
never blocks itself on the work it is executing. Shipped to TestFlight in
5.12.1 and to the App Store in 6.0.0.

The labels and help lines in the table are the English source strings: they are
`String(localized:)` keys in `Ari/Localizable.xcstrings`, translated into all
eight app languages (the idle-mode help line is a `%lld` format string so each
translation places the minute count where its grammar wants it).

## Privacy

Private conversations are encrypted before anything leaves the device, on every
transport: `QueuedPrompt` prompt/result/error fields, conversation sync files,
`AssistantDeltaPayload.text`, and `ConversationPayload.body`. All of it is
AES-256-GCM under the `PassphraseManager` passphrase, which lives in the iCloud
Keychain (`kSecAttrSynchronizable`) — so the peer already holds the key or it
holds nothing. A receiver whose private section is locked simply drops the
payload rather than showing partial content, and reads the file later.

A payload that claims `isPrivate` but arrived unencrypted is **refused**, not
applied. Private content never travels this path in the clear, whatever the
sender says.

## Authorization

`isAuthorizedDevice` accepts either an entry in `AriHelpersRegistry.registeredDevices`
*or* a heartbeat file on disk. Registry membership matters: a device discovered
instantly over the CloudKit heartbeat fast path shows up in the picker before its
heartbeat file has materialised locally, and a file-only check rejected its
prompts as "unregistered" while the UI happily listed it.

Code-session control commands additionally require the source device to be
currently online (`isAuthorizedForControl`).

## Things not to do again

- **Don't `evictUbiquitousItem` to force freshness.** The old
  `forceRefreshQueueFile()` evicted and re-downloaded the shared queue file,
  blocking up to 3s, before every prompt *and* between every batch iteration — a
  20-item batch spent up to a minute on it. Eviction can also race an in-flight
  upload of the file being evicted. Cancel/pause arrive as pushes; the in-memory
  queue is already current.
- **Don't collapse a push batch by signal type.** Keying payloads by type alone
  delivers only the last record of each type, which starves one conversation when
  two dispatch at once and makes any sequenced stream lossy.
- **Don't push whole collections.** Signal payloads carry only what changed; a
  full queue with an attached image blows the 90KB cap and silently degrades to a
  payload-free poke.
- **Don't `chatModel.save()` per streaming delta.** Persist on the final delta only.

## Key files

| File | Role |
|---|---|
| `RemoteDispatch/DispatchQueueProcessor.swift` | Queue store, work selection, execution |
| `RemoteDispatch/DispatchGate.swift` | Priority gate: when this device runs dispatched work |
| `RemoteDispatch/AssistantStreamSync.swift` | Live text + `ConversationMerge` |
| `RemoteDispatch/ConversationPayloadSync.swift` | Conversation content over the LAN + its merge rule |
| `RemoteDispatch/AttachmentLANSync.swift` | Attachment bytes over the LAN: manifest, chunking, hash-verified atomic install |
| `RemoteDispatch/LANPeerTransport.swift` | Direct LAN transport |
| `RemoteDispatch/CloudKitSignalService.swift` | Push signals |
| `RemoteDispatch/AriHelpersRegistry.swift` | Device discovery + heartbeats |
| `RemoteDispatch/UbiquitousDirectoryWatcher.swift` | NSMetadataQuery wrapper |
| `RemoteDispatch/RemoteCodeSessionState.swift` | Code session mirroring |
| `RemoteDispatch/TerminalMirrorSync.swift` | Terminal mirror payloads + viewer-side `RemoteTerminalSession` / directory |
| `RemoteDispatch/TerminalMirrorPublisher.swift` | macOS: streams PTY output, snapshots to iCloud, applies remote input |
| `RemoteDispatch/RemoteTerminalView.swift` | iOS terminal list + full-screen emulator with key bar |
| `ChatUI/ChatView.swift` | `executeRemotePrompt`, sync file read/write, UI |

## Tests

`AriTests/AssistantStreamSyncTests.swift` pins the merge semantics — in
particular that in-place content growth registers as a change, since that is the
regression the count gate caused.

`AriTests/ConversationPayloadSyncTests.swift` pins the LAN payload rules:
newer-wins, older-loses, ties keep local, an older snapshot still contributing
messages nobody else has, concurrent edits on both sides, tombstones beating any
snapshot, partial payloads not creating conversations or blanking history, local
drafts surviving, and a payload from a build that predates a field decoding
rather than throwing.

`AriTests/AttachmentLANSyncTests.swift` pins the attachment rules in six
classes: which message field maps to which directory (and to the `Private…`
tree for a private conversation); filenames that could escape the directory
being refused; the manifest diff asking only for what's missing; chunking and
reassembly including a ragged last chunk, a missing one, and duplicates
arriving out of order; the 16MB ceiling and the per-manifest cap against real
files in a temp directory; a truncated or corrupted transfer being rejected
with *nothing* written — not even a temp file — and an existing copy left
untouched; a second delivery of the same bytes being a no-op that doesn't even
rewrite the file; a sealed box installing into the private tree without the
key; and every wire envelope decoding when a build that predates one of its
fields wrote it.

All of these run on the **macOS** host — the iOS simulator host crashes in MLX
init:

```
xcodebuild test -project Ari.xcodeproj -scheme Ari \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:AriTests/ConversationPayloadMergeTests \
  -only-testing:AriTests/AttachmentInstallerTests \
  -only-testing:AriTests/AttachmentManifestBuildTests
```

## Watching it work

`~/Library/Logs/Ari/dispatch.log` (macOS) / the app's `Library/Logs` (iOS).
`DispatchDiagnosticLog` writes one line per payload on each side:

```
LAN conversation payload SENT conv=8f3a2b10 12 of 340 messages, 18422B
LAN conversation payload APPLIED conv=8f3a2b10 from=9c14ee72: 11 → 12 messages, straight off the wire
```

`SENT` with no matching `APPLIED` on the other device means the LAN link is
down (look for `LAN has NO peers`) and iCloud is carrying it. `SKIPPED` means
the conversation was too big even trimmed and the file is carrying it.

### Attachments

Four lines tell the whole story of one file. On the device that has it:

```
LAN attachment MANIFEST SENT conv=8f3a2b10 2 file(s), 3.4MB offered
LAN attachment SENT GeneratedImages/generated_1759000042.png id=b41c7e02 1.8MB in 15 chunk(s) to 9c14ee72 in 0.4s
```

On the device that wants it:

```
LAN attachment MANIFEST APPLIED conv=8f3a2b10 from=4d90aa11: 1 of 2 file(s) missing here
LAN attachment REQUESTED 1 file(s), 0 still queued
LAN attachment RECEIVED GeneratedImages/generated_1759000042.png id=b41c7e02 1.8MB from=4d90aa11 — hash verified, installed
```

Reading them:

- **`1 of 2 file(s) missing here`** is the protocol working. The file it
  already had is never asked for and never sent twice.
- **`RECEIVED … hash verified, installed`** is the one to watch for. Nothing is
  written before that line.
- **`SKIPPED`** always says which of the reasons it was and always ends the
  same way — `iCloud carries it`. Over the 16MB ceiling, hash mismatch
  (truncated or corrupted), transfer went quiet, gone from disk since it was
  offered, or a manifest that named a destination we won't write.
- **`MANIFEST SENT` with no `MANIFEST APPLIED`** on the other device is the LAN
  link, not this path — look for `LAN has NO peers`.
- **`could not decrypt (locked private section)`** means the receiver's private
  section is locked, so it can't read the file list. The attachment arrives
  over iCloud instead.

#### Seeing it on two devices

With both devices on the same Wi-Fi and Ari running on each, `tail -f` the log
on both (macOS: `~/Library/Logs/Ari/dispatch.log`; iPhone: Settings → the
in-app diagnostics, or the Xcode device console). Confirm `LAN broadcasting to
1 peer(s)` appears on both, then generate an image, or send a message with a
photo attached, on one device.

The proof that it came over the LAN and not iCloud is the timing and the
pairing: `MANIFEST SENT` → `MANIFEST APPLIED` → `REQUESTED` → `RECEIVED …
installed` inside a second or two of each other, with the picture appearing in
the peer's chat at the moment the `RECEIVED` line lands. An attachment that
arrived over iCloud instead produces none of those lines on the receiving
device — the image simply shows up, tens of seconds to minutes later, with
nothing in the log. Turning Wi-Fi off on one device (or `LANPeerTransportEnabled
= false`) reproduces the old behaviour for comparison.
