# Conventions for agents working the port

Read this once per session. It is short on purpose.

---

## Verification

**Never report success from a command whose exit code you did not check.**

A pipeline like `xcodebuild ... | grep -q "BUILD SUCCEEDED" && echo ok` reports success
when `xcodebuild` never ran, when it crashed, and when `grep` matched a line in an
unrelated log. Check `$?` on the real command, or use `set -o pipefail`.

Do not pipe `xcodebuild` through `tail`, `head`, or `grep` and then judge the result by
what came out. Capture the full log to a file, check the exit code, and grep the file
afterward if you need detail.

```bash
set -o pipefail
xcodebuild -project Ari.xcodeproj -scheme Ari -destination 'platform=macOS' build 2>&1 | tee /tmp/ari-build.log
echo "exit=${PIPESTATUS[0]}"
```

**Builds must be synchronous.** Do not background an `xcodebuild` and report on it
before it finishes. If you are a subagent, your build must complete inside your own
run — a build that is still going when you return is a build nobody checked.

**Unit-green is not working.** For anything with a UI or runtime behaviour, a passing
test suite is necessary and not sufficient. Say plainly what you verified and what you
did not.

**Read the xcresult, not the log**, for test failures. `AriTests` runs on macOS.

---

## Do not run the full AriTests suite casually

The full suite overwrites the **live encryption passphrase**, which syncs through
iCloud Keychain and will disturb the developer's real private conversations. Run
targeted tests for the module you touched. If you believe you need the full suite,
say so and let the owner run it.

---

## Git

- Commit directly to `main`. No PRs, no feature branches.
- Push after committing.
- Never commit a dirty tree mid-sweep — commit the task you finished, not everything
  lying around.
- One task per commit where possible. Reference the task ID: `P0-04: extract crypto into AriKit`.
- End commit messages with the standard co-author trailer.

---

## Documentation is part of the task

Every task that changes behaviour or structure updates, in the same commit:

- `docs/port/STATUS.md` — always
- the relevant phase doc, if the task turned out to be mis-specified
- `changelog.txt` — if user-visible behaviour changed
- any `docs/` page describing a subsystem you restructured

A task is not done when the code compiles. It is done when the next agent can pick up
without asking you anything.

---

## Phase 0 specific: behaviour must not change

Phase 0 is a **refactor**. The shipping app's behaviour is the specification and must
be preserved exactly. This means:

- No "while I'm here" improvements. If you spot a bug, note it in `STATUS.md` and leave
  it. A behaviour change hidden inside a big move is invisible in review and will be
  blamed on the port six months from now.
- No API redesign beyond what the extraction requires. `ChatModelBackend` already exists
  and is good; conform to it rather than inventing a parallel abstraction.
- Preserve legacy decode paths. `Conversation` carries V1–V5 migration structs and
  `Message` has a hand-written decoder for filename migration. Real users have data in
  those shapes. Moving this code without carrying the migrations forward silently
  destroys chat history.

## Phases 1–4 specific: match the fixtures

The Kotlin app is verified against the golden fixtures produced in P0-10. If Kotlin and
Swift disagree about a fixture, the **Swift behaviour wins** unless it is provably a bug,
because Swift is what shipped.

---

## Style

Match the surrounding code. The Swift codebase uses substantial explanatory comments on
non-obvious decisions — the `LocalRunScheduler` header explaining *why* fair scheduling
exists is the house style. Carry that voice into Kotlin. Comments explain why, not what.

Do not add file-header comment blocks with dates to new Kotlin files.
