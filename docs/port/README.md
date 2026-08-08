# Ari Helper — Windows & Android Port

This directory is the working plan for bringing Ari Helper to Windows and Android.
It is written to be picked up and put down by **different agents at different times**
with no shared memory between sessions.

If you are an agent starting a session here, read this file, then `STATUS.md`, then
`CONVENTIONS.md`, then the phase doc for the task you picked. Do not read everything.

---

## The one-paragraph summary

Ari Helper today is ~94k lines of Swift for iOS/macOS, with no portable core: SwiftUI
and Apple frameworks are woven directly through the domain logic. The port has two
halves. **Phase 0** happens in the Swift repo — it extracts the portable domain logic
into a headless `AriKit` module and produces golden test fixtures. **Phases 1–4** build
a Kotlin Multiplatform + Compose Multiplatform app for Windows and Android against
those fixtures.

Phase 0 is worth doing on its own merits even if the port never ships: it untangles
`Bot: LLM` and breaks up a 17,730-line view file.

---

## Scope decisions (settled — do not relitigate)

| Decision | Rationale |
| --- | --- |
| **Target stack: Kotlin Multiplatform + Compose Multiplatform** | Windows and Android from one codebase. The port's dominant cost is UI, so a shared UI toolkit beats a shared core. Android is not a second port. |
| **Remote Dispatch is Apple-only. Not ported.** | Owner decision, 2026-08-07. Removes all of `RemoteDispatch/` (5.2k lines) and the hardest design problem (a new E2EE sync transport). |
| **CloudKit is Apple-only. Not ported.** | Same decision. Conversation storage on Windows/Android is **local-only**. |
| **Apple Watch is Apple-only. Not ported.** | `WatchRelay/` (1.2k lines) drops out with Remote Dispatch. |
| **Siri / App Intents / Shortcuts are Apple-only.** | No Windows analog. Android gets its own entry points in Phase 3, not a port of `AppIntents.swift`. |
| **CodeSession is Windows-only, and last.** | 21.6k lines, needs a real shell/git/LSP host. Android cannot host it meaningfully. |
| **MLX is not ported. llama.cpp is the local engine off-Apple.** | MLX is Metal-only. `llama.xcframework` already exists in-tree, and the llama.cpp C API is identical on every platform. Model catalog splits: MLX safetensors on Apple, GGUF elsewhere. |

Accepted parity gaps are tracked in `reference/apple-api-substitutions.md`.

---

## Phase map

| Phase | Where | What | Size | Depends on |
| --- | --- | --- | --- | --- |
| **0** | Swift repo | Extract headless `AriKit` + golden fixtures | L | — |
| **1** | New Kotlin repo | Windows MVP: chat, providers, llama.cpp, storage, settings | XL | Phase 0 |
| **2** | Same Kotlin repo | Android target; platform shims only | M | Phase 1 |
| **3** | Same Kotlin repo | MCP, Draw Things, TTS, OCR/search, entry points | L | Phase 2 |
| **4** | Same Kotlin repo | CodeSession, Windows desktop only | XL | Phase 3 |

Sizes are relative, for a solo part-time developer: S = a sitting, M = a few sittings,
L = weeks, XL = months.

Phases 1–4 each have a doc. Phase 0 is the only one specified down to individual
tasks right now — **Phase 1+ tasks get expanded when the phase is reached**, because
their shape depends on what Phase 0 actually produces. Expanding them early would
produce fiction.

---

## Resume protocol

Follow this exactly. It is the whole reason this directory exists.

1. **Read `STATUS.md`.** It is the single source of truth for progress. The phase docs
   describe *what the work is*; `STATUS.md` records *what has happened*.
2. **Pick the first task whose status is `todo` and whose `Depends on` tasks are all `done`.**
   Do not pick a task out of order to "get a quick win" — the dependency order exists
   because later extractions assume earlier ones landed.
3. **Set that task's status to `in_progress` in `STATUS.md` and commit that change alone**
   before starting work. This is how a later agent knows something was interrupted.
4. **Do the work** as specified in the phase doc, following `CONVENTIONS.md`.
5. **Run the task's Verify command.** Check the exit code. A task is not done because
   the code looks right.
6. **Update `STATUS.md`**: set `done`, fill in the commit SHA and a one-line note about
   anything the next agent needs to know (a surprise, a deviation, a deferred sub-item).
7. **Commit and push.** Direct to `main`, no PR.

### If you find a task already marked `in_progress`

Someone was interrupted. Do not assume it is finished, and do not start something else.
Inspect the working tree and the recent commits, decide whether the work landed, and
either finish it or reset the status to `todo` with a note explaining what you found.

### If a task turns out to be wrong

The plan was written from a static read of the codebase and will be wrong somewhere.
If a task is mis-specified, **fix the task description in the phase doc**, note the
change in `STATUS.md`, and proceed. Do not silently do something different — the next
agent reads the doc, not your reasoning.

---

## Files here

| File | Purpose |
| --- | --- |
| `README.md` | This file. Entry point and resume protocol. |
| `STATUS.md` | Live progress ledger. The source of truth. |
| `CONVENTIONS.md` | Rules of engagement: verification, commits, style. |
| `ARCHITECTURE.md` | Map of the current Swift codebase and the target architecture. |
| `phase-0-arikit.md` | Phase 0, fully specified per task. |
| `phase-1-windows-mvp.md` | Phase 1 plan. Tasks expanded at phase start. |
| `phase-2-android.md` | Phase 2 plan. |
| `phase-3-parity.md` | Phase 3 plan. |
| `phase-4-codesession.md` | Phase 4 plan. |
| `reference/data-formats.md` | On-disk conversation format, crypto, media layout. |
| `reference/provider-matrix.md` | Every model provider and its port status. |
| `reference/apple-api-substitutions.md` | Apple API → Windows/Android equivalents, and the gaps. |
