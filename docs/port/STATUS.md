# STATUS — Ari Helper port

**This file is the single source of truth for progress.** The phase docs say what the
work is; this file says what has happened.

Update it in the same commit as the work. See the resume protocol in `README.md`.

Last updated: 2026-08-08 — plan authored, no implementation work started.

---

## Current state

**Active phase:** Phase 0 (not started)
**Next task:** `P0-01`

Nothing has been implemented yet. The `AriKit` module does not exist. No Kotlin repo
exists. The plan in this directory was written from a static read of the Swift source
on 2026-08-07 and has not been validated by contact with the code.

---

## Phase 0 — Extract `AriKit`

Statuses: `todo` · `in_progress` · `done` · `blocked`

| ID | Task | Size | Depends on | Status | Commit | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| P0-01 | Create `AriKit` module skeleton | S | — | todo | | |
| P0-02 | Move pure data models | M | P0-01 | todo | | |
| P0-03 | Extract storage behind `ContainerLocator` | M | P0-02 | todo | | |
| P0-04 | Extract crypto behind `SecretStore` | S | P0-01 | todo | | |
| P0-05 | Break `Bot: LLM` | L | P0-02 | todo | | |
| P0-06 | Split the provider clients | L | P0-02, P0-05 | todo | | |
| P0-07 | Extract `ChatEngine` from `ChatView` | XL | P0-05, P0-06 | todo | | |
| P0-08 | Extract `LocalRunScheduler`, drop CloudKit tail | S | P0-05 | todo | | |
| P0-09 | Break up `ChatView.swift` | M | P0-07 | todo | | |
| P0-10 | Golden fixtures + port contract | M | P0-03, P0-04, P0-06, P0-07 | todo | | |

P0-04 has no dependency on P0-02 and can be worked in parallel by a second agent.

### Phase 0 exit checklist

Fill in with the verifying command and its exit code before declaring the phase done.

- [ ] `AriKit` builds for macOS and iOS with no SwiftUI/UIKit/AppKit imports
- [ ] the no-UI-imports guard has been proven to fail when violated
- [ ] `Bot` no longer inherits from `LLM`
- [ ] `ChatView.swift` under 4,000 lines
- [ ] app builds and runs on macOS and iOS with no behaviour change
- [ ] golden fixtures exist and `AriKitTests` exercises all of them
- [ ] `reference/data-formats.md` rewritten from the extracted code

---

## Phase 1 — Windows MVP

Not started. Expand work areas A–I from `phase-1-windows-mvp.md` into `P1-nn` tasks
here when Phase 0 completes.

**Decisions to record when the phase opens:** Kotlin/Compose/JDK versions, Windows
packaging route, licensing model.

## Phase 2 — Android

Not started. Expand into `P2-nn` at phase start.

## Phase 3 — Parity features

Not started. Expand into `P3-nn` at phase start.

## Phase 4 — CodeSession

Not started. **Requires an explicit go/no-go decision with the owner before any work** —
see the reality check in `phase-4-codesession.md`.

---

## Open questions

Answer these in the relevant reference doc and strike them here, rather than letting
them accumulate.

| # | Question | Blocks | Raised |
| --- | --- | --- | --- |
| Q1 | Is the FlatBuffers config path (`config.fbs`, `config_clean_generated.swift`, `MinimalFlatBuffer.swift`) still live, and does the port need it? | P0-10 | 2026-08-08 |
| Q2 | What surface of `MediaStream` and `Tessera` does Ari actually use? Both are in-house Swift libraries with no documented API. | Phase 1 area G | 2026-08-08 |
| Q3 | What does `PinnedSession` pin, and does the port need certificate pinning? | P0-06 | 2026-08-08 |
| Q4 | Licensing model on Windows and Android — direct key (Haven model) or store billing? | Phase 1 area I | 2026-08-08 |
| Q5 | Which GGUF model becomes the Windows/Android default, replacing `gemma-4-e2b-it-4bit`? | Phase 1 area F | 2026-08-08 |

---

## Decision log

Append here whenever a scope or architecture decision is made or changed. Never edit a
past entry — add a new one superseding it.

| Date | Decision | Rationale |
| --- | --- | --- |
| 2026-08-07 | Remote Dispatch, CloudKit sync, and Apple Watch stay Apple-only; not ported | Owner decision. Removes 6.4k lines and the need for a new E2EE sync transport. Storage off-Apple is local-only. |
| 2026-08-07 | Target stack is Kotlin Multiplatform + Compose Multiplatform | The port's dominant cost is UI, so a shared UI toolkit beats a shared core; Android comes from the same codebase rather than being a second port. |
| 2026-08-07 | llama.cpp + GGUF is the local engine off-Apple; MLX is not ported | MLX is Metal-only. `llama.xcframework` already exists in-tree and the llama.cpp C API is identical everywhere. |
| 2026-08-08 | CodeSession is Windows-only and last, behind an explicit go/no-go | 21.6k lines, ~the cost of Phases 1+2 combined, and meaningless on a phone. |
