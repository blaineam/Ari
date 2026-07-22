# Code Session: Subagents & Worktree Isolation

**Status:** Feature set complete for the planned scope (2026-07-21).  
**Last updated:** 2026-07-21 (Shell Helper v2 fix + changelog/iOS session notes)

### Also closed (session polish)
* Shell Helper v2 — multi-word commands work; upgrade prompt for old installs  
* Removed LocalAPI `* 2.swift` conflict junk  
* Changelog Unreleased covers iOS Code Session + subagents/worktrees

---

## Shipped (full list)

| Feature | Status |
|---------|--------|
| `task` research / implement modes | Done |
| libgit2 worktrees under `.ari/worktrees/` | Done |
| `worktree_list` / `worktree_prune` | Done |
| **Tree-to-tree `worktree_diff`** (`git_diff_tree_to_tree` + patch) | Done |
| **`worktree_merge`** into main HEAD (FF or merge commit, approval) | Done |
| Prune deletes `ari/agent/*` branch | Done |
| Isolation **stack** + parent security-scope refresh | Done |
| Subagent **allowlist** (depth + batch intersection) | Done |
| **Native API tools** for subagents (Grok/OpenAI filtered schema) | Done |
| Parallel consecutive read-only tools / research tasks | Done (MainActor-interleaved network) |
| Settings UI + live nested steps | Done |
| Parent model inheritance | Done |
| Doom-loop + session metrics for subagents | Done |
| DocumentationView Code Session section | Done |

### Workflow for models / users

1. `task` with `mode=implement` → private branch + worktree  
2. `worktree_diff` → review tree-to-tree patch  
3. `worktree_merge` (approval) → land on main HEAD  
4. `worktree_prune` → remove worktree + `ari/agent/*` branch  

Research: `task` / `mode=research` (or default).

---

## Known limits (not bugs — intentional or platform)

1. **MainActor manager** — Parallel research overlaps network I/O at `await` points; not a multi-process agent pool.  
2. **Implement stays serial** — Isolation stack is LIFO; concurrent implement would still share the top frame if you forced it. Cap + serial mutations prevent that.  
3. **Custom branch names** on implement are **not** auto-deleted on prune (only `ari/agent/*`).  
4. **Merge conflicts** leave the index for the user (`git_add` / `git_commit`).  
5. **No GitHub PR creation** / remote auto-push from agents.  
6. **iOS** still has no shell/LSP; implement uses libgit2 only.  
7. Real-device Files-provider security-scope should still be smoke-tested on hardware (code re-starts parent scopes and tries parent bookmarks for worktree managers).

---

## Key files

| File | Role |
|------|------|
| `CodeSession/SubAgentRunner.swift` | Modes, registry, prefs, loop, native context |
| `CodeSession/GitService.swift` | Worktrees, tree-to-tree diff, local branch merge |
| `CodeSession/CodeSessionManager.swift` | Dispatch, parallel batch, isolation stack, allowlist |
| `CodeSession/ToolCallParser.swift` | Schemas, safety, filtered tool defs |
| `Cloud/Bot.swift` | Subagent system prompt + tools override |
| `CodeSession/CodeSessionView.swift` | Settings UI |
| `ChatUI/ChatView.swift` | Live activity, parent model hook |
| `DocumentationView.swift` | User-facing Code Session docs |
| `changelog.txt` | Release notes |

---

## Regression checklist

- [ ] research task without git  
- [ ] implement creates `.ari/worktrees/` + branch; main clean  
- [ ] `worktree_diff` shows multi-file patch vs HEAD  
- [ ] `worktree_merge` FF or merge commit; conflicts reported  
- [ ] `worktree_prune` removes tree + `ari/agent/*` branch  
- [ ] deactivate prune when toggle on  
- [ ] Grok/OpenAI subagent receives restricted `tools` array  
- [ ] batch inside implement cannot call browser tools  
- [ ] implement still needs Smart Auto approval; merge needs approval  
