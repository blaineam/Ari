//
//  ConversationSnapshotManager.swift
//  Ari
//
//  Per-turn workspace snapshots so the user can ask "show me everything that's
//  changed since I sent this message." Snapshots live in memory only — they
//  cost a `git stash create` (instant tree object, no working-tree mutation)
//  and unlock a "Diff since here" button on every user message in the
//  conversation.
//
//  When Feature D (libgit2) lands, the shell-out below can be swapped for
//  in-process libgit2 calls without changing the snapshot API.
//

import Foundation
import Combine

#if os(macOS)

@MainActor
final class ConversationSnapshotManager: ObservableObject {
    static let shared = ConversationSnapshotManager()

    /// What we captured for a single workspace at a single point in the conversation.
    enum WorkspaceSnapshot: Equatable {
        /// A git tree-ish object (commit SHA from `git stash create`, or HEAD if
        /// the working tree was clean at snapshot time). Diff is `git diff <sha>`.
        case git(treeish: String)

        /// Workspace isn't a git repository — we can't snapshot, but we still
        /// remember the reason so the diff view can guide the user.
        case unsupported(reason: String)
    }

    /// messageID → per-workspace snapshot.
    /// One workspace can be in multiple conversations, so we key on message ID
    /// rather than workspace URL.
    @Published private(set) var snapshots: [UUID: [URL: WorkspaceSnapshot]] = [:]

    /// Per-message-ID flag: true when running diffSinceMessage(id) would
    /// produce non-empty changes. Drives MessageView's "Diff since here"
    /// button visibility — without this we showed the button for every
    /// snapshot, even when the diff at that anchor was empty.
    /// Refreshed by refreshChangeFlags(), which the agentic loop triggers
    /// after every bot turn (and the host can trigger ad hoc).
    @Published private(set) var changeFlags: [UUID: Bool] = [:]

    /// Tracks which message IDs we've already attempted to snapshot, so the
    /// Combine subscription stays idempotent on rapid `objectWillChange` storms.
    private var attempted: Set<UUID> = []

    private var cancellable: AnyCancellable?

    private init() {
        observeChatModel()
    }

    // MARK: - Observation

    private func observeChatModel() {
        cancellable = ChatModel.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Defer one runloop tick so the change has actually applied to `conversations`.
                DispatchQueue.main.async { self?.scanForNewUserMessages() }
            }
    }

    private func scanForNewUserMessages() {
        let convs = ChatModel.shared.conversations + ChatModel.shared.privateConversations
        for conv in convs {
            // Grab the most recent user message. If we haven't attempted it yet, snapshot.
            guard let lastUser = conv.messages.last(where: { $0.isCurrentUser }) else { continue }
            guard !attempted.contains(lastUser.id) else { continue }
            attempted.insert(lastUser.id)
            Task { [weak self] in await self?.captureSnapshot(forMessageID: lastUser.id) }
        }
    }

    // MARK: - Public API

    /// Whether a snapshot exists for this message (the UI hides the diff button when false).
    func hasSnapshot(forMessageID id: UUID) -> Bool {
        guard let perWS = snapshots[id], !perWS.isEmpty else { return false }
        return true
    }

    /// Capture the workspace state right now and store it against `messageID`.
    /// Safe to call multiple times — the first non-empty snapshot wins.
    func captureSnapshot(forMessageID messageID: UUID) async {
        let workspaces = CodeSessionManager.shared.workspaceURLs
        guard !workspaces.isEmpty else {
            // No active workspace — nothing to snapshot. Leave attempted=true so
            // we don't spin trying.
            return
        }

        // Capture work happens off the main thread.
        var perWorkspace: [URL: WorkspaceSnapshot] = [:]
        for url in workspaces {
            perWorkspace[url] = await snapshotWorkspace(url)
        }

        await MainActor.run {
            // Only assign if we haven't been beaten by an earlier-fired snapshot for this ID.
            if snapshots[messageID] == nil {
                snapshots[messageID] = perWorkspace
            }
        }
    }

    /// Build a unified-diff string showing everything that's changed across every
    /// tracked workspace since `messageID` was sent. Returns nil if no snapshot
    /// exists for that ID. Returns a friendly "no changes" string when there's
    /// nothing to show.
    func diffSinceMessage(_ messageID: UUID) async -> String? {
        guard let perWorkspace = snapshots[messageID] else { return nil }

        var combined = ""
        var sawWorkspaceWithChanges = false

        for (url, snapshot) in perWorkspace {
            switch snapshot {
            case .git(let treeish):
                let diff = await Git.diff(against: treeish, in: url)
                if !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sawWorkspaceWithChanges = true
                    combined += "## \(url.lastPathComponent)\n```diff\n\(diff)\n```\n\n"
                }
            case .unsupported(let reason):
                combined += "## \(url.lastPathComponent)\n_\(reason)_\n\n"
            }
        }

        if !sawWorkspaceWithChanges && combined.isEmpty {
            return "No changes since this turn."
        }
        if !sawWorkspaceWithChanges {
            // Only unsupported workspaces — show the messages we did collect.
            return combined
        }
        return combined
    }

    /// True when the diff at this message's snapshot anchor would be
    /// non-empty. Used by the "Diff since here" button to hide itself when
    /// nothing has changed. Computed lazily by refreshChangeFlags() so
    /// MessageView doesn't have to spawn git work on every render.
    func hasChanges(forMessageID id: UUID) -> Bool {
        changeFlags[id] ?? false
    }

    /// Walk every captured snapshot and ask git whether the working tree
    /// has drifted from it. Updates `changeFlags` on MainActor. Idempotent
    /// — safe to spam from a defer block after each agentic-loop turn.
    func refreshChangeFlags() async {
        let ids = await MainActor.run { Array(snapshots.keys) }
        var out: [UUID: Bool] = [:]
        for id in ids {
            guard let perWorkspace = await MainActor.run(body: { snapshots[id] }) else { continue }
            var hasDiff = false
            for (url, snapshot) in perWorkspace {
                if case .git(let treeish) = snapshot {
                    let diff = await Git.diff(against: treeish, in: url)
                    if !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        hasDiff = true
                        break
                    }
                }
                // .unsupported snapshots don't represent real diffs — leave flag false.
            }
            out[id] = hasDiff
        }
        await MainActor.run {
            self.changeFlags = out
        }
    }

    /// Clear all snapshots (e.g. on conversation reset).
    func clearAll() {
        snapshots.removeAll()
        attempted.removeAll()
        changeFlags.removeAll()
    }

    // MARK: - Snapshot strategies

    private nonisolated func snapshotWorkspace(_ url: URL) async -> WorkspaceSnapshot {
        // Try `git stash create` — produces a commit object representing the
        // working-tree state without disturbing the index or working tree.
        // Empty output means "nothing to stash" — fall through to HEAD.
        if let sha = await Git.run(["stash", "create"], in: url)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sha.isEmpty {
            return .git(treeish: sha)
        }
        if let head = await Git.run(["rev-parse", "HEAD"], in: url)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !head.isEmpty {
            return .git(treeish: head)
        }
        return .unsupported(reason: "Not a git repository. Run `git init` here to enable per-turn diffs.")
    }
}

// MARK: - Minimal git subprocess shim

/// Thin wrapper around Process for the few git invocations the snapshot manager needs.
/// Sandboxed Process can spawn `/usr/bin/git` against directories we've been granted
/// access to via security-scoped bookmarks (which the workspace flow already does).
/// When Feature D's libgit2 integration lands, replace this with in-process calls.
private enum Git {
    /// Run `git <args>` in `cwd`. Returns stdout on success (even when empty), nil
    /// when the binary couldn't be spawned or exited non-zero.
    static func run(_ args: [String], in cwd: URL, timeout: TimeInterval = 15) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                // The workspace may be a repository the user just cloned: its
                // own config must not be able to run programs (fsmonitor,
                // hooks) when we only want a diff or a stash.
                process.arguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"] + args
                process.currentDirectoryURL = cwd

                // Strip ANY env vars that might leak across into git's behavior in surprising ways.
                var env = ProcessInfo.processInfo.environment
                for sensitive in ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GROK_API_KEY",
                                  "GOOGLE_API_KEY", "API_KEY", "SECRET", "TOKEN", "PASSWORD"] {
                    for k in env.keys where k.uppercased().contains(sensitive) {
                        env.removeValue(forKey: k)
                    }
                }
                // Force English output so we can grep stderr stably if needed.
                env["LANG"] = "C"
                env["LC_ALL"] = "C"
                // Don't paginate / launch editors.
                env["GIT_PAGER"] = "cat"
                env["GIT_EDITOR"] = ":"
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                // Watchdog
                var timedOut = false
                let timer = DispatchWorkItem {
                    if process.isRunning {
                        timedOut = true
                        process.terminate()
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

                do {
                    try process.run()
                    process.waitUntilExit()
                    timer.cancel()

                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let out = String(data: outData, encoding: .utf8) ?? ""

                    if timedOut || process.terminationStatus != 0 {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: out)
                    }
                } catch {
                    timer.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// `git diff <treeish>` — patch text for working tree vs the given treeish.
    /// Always runs with `--no-color` and large context.
    static func diff(against treeish: String, in cwd: URL) async -> String {
        // We pass --no-color explicitly because some users have `color.ui = always`
        // in their global config; ANSI codes would break GitDiffParser.
        let args = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3", treeish]
        return await run(args, in: cwd) ?? ""
    }
}

#endif
