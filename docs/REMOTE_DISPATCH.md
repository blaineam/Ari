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
5.12.1 and to the App Store in 5.13.0.

The labels and help lines in the table are the English source strings: they are
`String(localized:)` keys in `Ari/Localizable.xcstrings`, translated into all
eight app languages (the idle-mode help line is a `%lld` format string so each
translation places the minute count where its grammar wants it).

## Privacy

Private conversations are encrypted before anything leaves the device, on every
transport: `QueuedPrompt` prompt/result/error fields, conversation sync files,
and `AssistantDeltaPayload.text`. A receiver whose private section is locked
simply drops the delta rather than showing partial content.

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
| `RemoteDispatch/LANPeerTransport.swift` | Direct LAN transport |
| `RemoteDispatch/CloudKitSignalService.swift` | Push signals |
| `RemoteDispatch/AriHelpersRegistry.swift` | Device discovery + heartbeats |
| `RemoteDispatch/UbiquitousDirectoryWatcher.swift` | NSMetadataQuery wrapper |
| `RemoteDispatch/RemoteCodeSessionState.swift` | Code session mirroring |
| `ChatUI/ChatView.swift` | `executeRemotePrompt`, sync file read/write, UI |

## Tests

`AriTests/AssistantStreamSyncTests.swift` pins the merge semantics — in
particular that in-place content growth registers as a change, since that is the
regression the count gate caused.
