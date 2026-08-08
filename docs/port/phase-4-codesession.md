# Phase 4 — CodeSession (Windows only)

**Where:** the Kotlin repo, `desktopMain`.
**Size:** XL — effectively a second app.
**Depends on:** Phase 3 complete.

> Expand into numbered `P4-nn` tasks in `STATUS.md` at phase start. Consider whether
> this should be a separate deliverable rather than part of the same binary.

---

## Goal

Bring Ari's agentic coding mode to Windows desktop.

**Not on Android.** A phone cannot host a shell, a git worktree, and a language server
in any way that is worth 21.6k lines of work.

---

## Reality check before starting

This is the largest single subsystem in Ari — `CodeSessionManager.swift` alone is 279 KB
and `ToolCallParser.swift` is 139 KB. It is 22 files and 21.6k lines, and it is macOS-gated
throughout (27 `#if os(macOS)` blocks in `CodeSessionManager` alone).

Before committing to it, make an explicit decision with the owner: **is Windows
CodeSession worth roughly the same effort as Phases 1 and 2 combined?** The answer may
be no, or "not until Windows users ask". Record the decision in `STATUS.md` either way.

One simplification is already banked: remote approval was a Remote Dispatch concern
(`RemoteApprovalManager`, `RemoteCodeSessionState`), so Windows needs only local
in-app tool approval.

---

## Work areas

### A. Shell execution
`ShellExecutor.swift` (45 KB) and `InteractiveShellSession.swift`. Windows means
PowerShell and cmd rather than a POSIX shell — this is a rewrite, not a translation.
Quoting, path separators, environment inheritance, and signal/termination semantics all
differ. Budget accordingly.

### B. Sandboxing
`CodeSessionSandbox.swift` relies on macOS sandbox facilities. Windows has no direct
equivalent. Options: job objects plus a restricted token, containerised execution, or
an explicit "no sandbox, user consents per workspace" posture.

**This is a security decision, not an implementation detail.** Do not ship an
unsandboxed agentic shell without the owner explicitly choosing that.

### C. Git
`GitService.swift` (70 KB) plus `GitCredentialStore` and `GitDiffView`. The Swift side
uses `libgit`. Options: JGit (pure JVM, well-trodden), or a JNI binding to libgit2.
JGit is the lower-risk choice on the JVM.

Credential storage goes through the `SecretStore` abstraction from Phase 1.

### D. Tool-call parsing
`ToolCallParser.swift` (139 KB) is the largest pure-logic file in the subsystem and the
most mechanical to port — it is string and JSON handling with no platform dependency.

**Do this first.** It is the best candidate for golden-fixture testing in the whole
phase: capture inputs and expected parses from the Swift side before writing Kotlin,
exactly as P0-10 did for streams.

### E. LSP
`LSPManager.swift` (30 KB). LSP is platform-neutral by design; the work is server
discovery and process launching on Windows.

### F. Workspace, file versioning, subagents
`WorkspaceManager` (38 KB), `FileVersionStore`, `SubAgentRunner` (25 KB),
`SessionMemoryStore`, `ConversationSnapshotManager`. Mostly portable logic over the
filesystem. Watch for case-insensitive paths and path length limits on Windows.

### G. Sandboxed browser
`SandboxedBrowserManager.swift` (38 KB) is WebKit-based. On Windows this is WebView2,
and the sandboxing story is different again. Consider deferring — it is the least
essential piece of CodeSession.

### H. UI
`CodeSessionView.swift` (120 KB) plus `GitDiffView` and `ManualEditView`. Compose
desktop rewrite. Diff rendering and the file tree are the substantial pieces.

---

## Suggested order

D (parser, fixture-tested) → A (shell) → C (git) → F (workspace) → H (UI) → E (LSP) →
B (sandbox decision, but decide it before A ships to users) → G (browser, optional).
