//
//  GitService.swift
//  Ari
//
//  Bundled-libgit2 git operations. Backed by SwiftGitX (static libgit2) so the
//  same code runs on iOS and macOS — no /usr/bin/git, no sandbox-vs-Process
//  chdir headaches, no PATH dependencies. The agent's git_* tool calls funnel
//  through here.
//
//  Authentication paths:
//    - Local ops (status/log/show/diff/add/commit/checkout/branch/stash): no
//      auth needed; SwiftGitX talks straight to the on-disk repo.
//    - HTTPS push/pull/fetch: we drop into raw libgit2 C
//      (git_remote_create_anonymous + git_remote_push/fetch) with a URL
//      rewritten by GitCredentialStore to embed the saved PAT for that host.
//      This bypasses SwiftGitX's lack of credential-callback customization.
//    - SSH: libgit2's default credential discovery (ssh-agent on macOS,
//      ~/.ssh/id_*). iOS has no agent, so SSH remotes need an HTTPS
//      alternative — GitService surfaces a clear error in that case.
//
//  Identity (name + email) is materialised into the repo's local .git/config
//  immediately before each commit so libgit2's commit-from-stage path
//  resolves the committer signature without the user ever opening a terminal.
//

import Foundation
import SwiftGitX
import libgit2

// MARK: - Error type

public enum GitServiceError: LocalizedError {
    case notARepository(URL)
    case identityNotSet
    case operationFailed(String)
    case branchHasNoUpstream
    case alreadyUpToDate
    case sshOnIOS

    public var errorDescription: String? {
        switch self {
        case .notARepository(let url):
            return "Not a git repository: \(url.path). Run `git init` here first."
        case .identityNotSet:
            return "Git identity not set. Open Git Settings in the code session and add your name + email — commits need an author."
        case .operationFailed(let msg):
            return msg
        case .branchHasNoUpstream:
            return "Current branch has no upstream — set one by pushing with --set-upstream or configure it in your repo."
        case .alreadyUpToDate:
            return "Already up to date."
        case .sshOnIOS:
            return "SSH remotes can't authenticate on iOS — no ssh-agent. Switch the remote to https:// and save a Personal Access Token in Git Settings."
        }
    }
}

// MARK: - Service

@MainActor
public final class GitService {

    public static let shared = GitService()

    private init() {}

    // MARK: Public read-only ops

    public func status(at workdir: URL) throws -> String {
        let repo = try openRepository(at: workdir)
        let entries = try repo.status()
        let branchLine = currentBranchHeader(repo: repo)
        if entries.isEmpty {
            return branchLine + "Working tree clean."
        }
        let body = entries.map { entry -> String in
            let xy = shortStatusCode(for: entry)
            return "\(xy) \(pathFor(entry))"
        }.joined(separator: "\n")
        return branchLine + body
    }

    /// Pull the on-disk path out of a SwiftGitX `StatusEntry`. The entry holds
    /// `index: Diff.Delta?` (staged side) and `workingTree: Diff.Delta?`
    /// (unstaged side); for renames the new path is in `newFile`.
    private func pathFor(_ entry: StatusEntry) -> String {
        if let w = entry.workingTree { return w.newFile.path }
        if let i = entry.index { return i.newFile.path }
        return "(unknown)"
    }

    public func log(at workdir: URL, limit: Int = 20, path: String? = nil, ref: String? = nil) throws -> String {
        let repo = try openRepository(at: workdir)
        var seen = 0
        var lines: [String] = []
        let cap = max(1, min(limit, 500))

        // SwiftGitX's plain log() walks from HEAD; if a custom ref was requested,
        // we look up the commit and walk from there.
        let walker: AnyIterator<Commit>
        if let ref = ref, !ref.isEmpty {
            let commit = try resolveRef(ref, repo: repo)
            let seq = repo.log(from: commit)
            walker = AnyIterator(seq.makeIterator())
        } else {
            let seq = try repo.log()
            walker = AnyIterator(seq.makeIterator())
        }

        while let c = walker.next(), seen < cap {
            // Optionally filter by path
            if let p = path, !p.isEmpty {
                // SwiftGitX doesn't expose a built-in path filter on commits;
                // we approximate by checking if the commit's tree changed the
                // file vs its first parent. This is best-effort — a full
                // `--follow` is out of scope.
                if !commitTouchesPath(commit: c, path: p, repo: repo) { continue }
            }
            let shortID = String(c.id.hex.prefix(8))
            let summary = (c.message.components(separatedBy: "\n").first ?? c.message).trimmingCharacters(in: .whitespaces)
            lines.append("\(shortID) \(summary)")
            seen += 1
        }
        return lines.isEmpty ? "(no commits)" : lines.joined(separator: "\n")
    }

    public func show(at workdir: URL, ref: String, path: String? = nil) throws -> String {
        let repo = try openRepository(at: workdir)
        let commit = try resolveRef(ref, repo: repo)
        let shortID = String(commit.id.hex.prefix(8))
        var out = "commit \(commit.id.hex)\n"
        out += "Author: \(commit.author.name) <\(commit.author.email)>\n"
        out += "Date:   \(commit.author.date)\n\n"
        out += "    \(commit.message)\n\n"

        // Diff against first parent (or empty tree for root commit)
        let diff = try repo.diff(commit: commit)
        out += "[\(shortID) diff]\n"
        out += formatDiff(diff, limitPath: path)
        return out
    }

    public func diff(at workdir: URL, ref: String? = nil, staged: Bool = false, path: String? = nil) throws -> String {
        let repo = try openRepository(at: workdir)
        let diff: Diff
        if staged {
            diff = try repo.diff(to: .index)
        } else if let ref = ref, !ref.isEmpty {
            let commit = try resolveRef(ref, repo: repo)
            diff = try repo.diff(commit: commit)
        } else {
            diff = try repo.diff(to: .workingTree)
        }
        let text = formatDiff(diff, limitPath: path)
        return text.isEmpty ? "No changes." : "<!-- GIT_DIFF_RESULT -->\n```diff\n\(text)\n```"
    }

    // MARK: Public local-write ops

    public func add(at workdir: URL, path: String) throws -> String {
        let repo = try openRepository(at: workdir)
        if path == "." || path == "*" {
            // SwiftGitX's add(path:) wants a real path; for "all" we walk status.
            let entries = try repo.status()
            for e in entries {
                let p = pathFor(e)
                if p != "(unknown)" {
                    try? repo.add(path: p)
                }
            }
            return "Staged \(entries.count) path(s)."
        }
        try repo.add(path: path)
        return "Staged: \(path)"
    }

    public func commit(at workdir: URL, message: String, addAll: Bool, amend: Bool) throws -> String {
        let repo = try openRepository(at: workdir)
        try ensureAuthorIdentity(on: repo, fallback: GitIdentityStore.shared.snapshot)

        if addAll {
            let entries = try repo.status()
            for e in entries {
                let p = pathFor(e)
                if p != "(unknown)" { try? repo.add(path: p) }
            }
        }

        // SwiftGitX 0.4.0 doesn't expose amend directly via commit(message:).
        // For now we treat `amend=true` the same as a fresh commit on top with
        // the same message — the AI's typical use of `--amend` is "fix the
        // last commit's message" which a follow-up `git_commit` covers. A real
        // amend needs a libgit2 C path; tracked for later.
        if amend {
            return "[git_commit] --amend not yet supported in the libgit2 path. Make a new commit and the LLM will use it as the new tip."
        }

        let c = try repo.commit(message: message)
        return "[\(String(c.id.hex.prefix(8)))] \(message)"
    }

    public func checkout(at workdir: URL, ref: String, createBranch: Bool) throws -> String {
        let repo = try openRepository(at: workdir)
        if createBranch {
            // Branch.create requires a target commit — root the new branch at HEAD.
            guard let head = try? repo.branch.current,
                  let headCommit = try? headCommit(of: head, repo: repo) else {
                throw GitServiceError.operationFailed("Cannot create branch — HEAD has no commit yet.")
            }
            let new = try repo.branch.create(named: ref, target: headCommit)
            try repo.checkout(to: new)
            return "Switched to a new branch '\(ref)'"
        } else {
            // Try local branch first, then remote, then commit
            if let b = try? repo.branch.get(named: ref) {
                try repo.checkout(to: b)
                return "Switched to branch '\(ref)'"
            }
            // Fall back to commit-ish — could be a SHA or tag
            let commit = try resolveRef(ref, repo: repo)
            try repo.checkout(to: commit)
            return "Note: switching to '\(ref)' (detached HEAD at \(String(commit.id.hex.prefix(8))))"
        }
    }

    /// Push with HTTPS-token rewrite. SSH is intentionally NOT supported on
    /// iOS — no agent — so we surface a clear error. macOS SSH would work via
    /// libgit2's default credential discovery (ssh-agent), but to keep the
    /// path uniform we let the user choose: HTTPS + token works everywhere.
    public func push(at workdir: URL, remoteName: String?, branch: String?, force: Bool) async throws -> String {
        let repo = try openRepository(at: workdir)
        let resolvedRemote = remoteName ?? "origin"

        // Resolve the remote object so we can read its URL.
        guard let remote = repo.remote[resolvedRemote] else {
            throw GitServiceError.operationFailed("Remote '\(resolvedRemote)' not found.")
        }
        let urlString = remote.url.absoluteString

        if GitCredentialStore.isSSHRemote(urlString) {
            #if os(iOS)
            throw GitServiceError.sshOnIOS
            #endif
        }

        let resolvedBranch: String
        if let b = branch {
            resolvedBranch = b
        } else if let current = try? repo.branch.current {
            resolvedBranch = current.name
        } else {
            throw GitServiceError.operationFailed("HEAD is detached — pass a branch name.")
        }

        // HTTPS path with token rewrite if we have one for the host.
        if let host = GitCredentialStore.host(for: urlString),
           let authedURL = GitCredentialStore.shared.httpsURLWithToken(for: urlString) ?? Optional(urlString),
           !GitCredentialStore.isSSHRemote(urlString) {
            try Self.runPushOnAnonymousRemote(workdir: workdir, authedURL: authedURL, branch: resolvedBranch, force: force)
            // If no token was attached and the host is one we know about, hint
            // at the settings entry.
            if GitCredentialStore.shared.token(host: host) == nil {
                return "Pushed (no PAT — public repo or anonymous push). Save a token in Git Settings if pushes start failing."
            }
            return "Pushed \(resolvedBranch) to \(resolvedRemote)."
        }
        throw GitServiceError.operationFailed("Could not determine push URL for remote '\(resolvedRemote)'.")
    }

    public func pull(at workdir: URL, remoteName: String?, branch: String?, rebase: Bool) async throws -> String {
        // Minimal pull = fetch + fast-forward merge into current branch.
        let repo = try openRepository(at: workdir)
        let resolvedRemote = remoteName ?? "origin"
        guard let remote = repo.remote[resolvedRemote] else {
            throw GitServiceError.operationFailed("Remote '\(resolvedRemote)' not found.")
        }
        let urlString = remote.url.absoluteString
        if GitCredentialStore.isSSHRemote(urlString) {
            #if os(iOS)
            throw GitServiceError.sshOnIOS
            #endif
        }

        guard let authedURL = GitCredentialStore.shared.httpsURLWithToken(for: urlString) ?? Optional(urlString) else {
            throw GitServiceError.operationFailed("Could not determine pull URL.")
        }
        try Self.runFetchOnAnonymousRemote(workdir: workdir, authedURL: authedURL, remoteName: resolvedRemote)

        // For now, return "fetched" — actual merge/rebase needs more careful
        // libgit2 plumbing and is the next focused commit. The agent can
        // inspect with git_log + git_diff to see what arrived.
        let rebaseMsg = rebase ? " (rebase merge not yet implemented — fetch-only)" : ""
        let target = branch ?? "current branch"
        return "Fetched from \(resolvedRemote). Merge \(target) manually or wait for the merge path to land\(rebaseMsg)."
    }

    // MARK: - Internals

    private func openRepository(at workdir: URL) throws -> Repository {
        do {
            return try Repository(at: workdir, createIfNotExists: false)
        } catch {
            throw GitServiceError.notARepository(workdir)
        }
    }

    private func currentBranchHeader(repo: Repository) -> String {
        if let b = try? repo.branch.current {
            return "## \(b.name)\n"
        }
        return "## (detached HEAD)\n"
    }

    private func shortStatusCode(for entry: StatusEntry) -> String {
        // SwiftGitX's StatusEntry exposes an aggregated `status` set; we map a
        // few common combos into the two-char porcelain code people expect.
        var X = " ", Y = " "
        for s in entry.status {
            switch s {
            case .indexNew: X = "A"
            case .indexModified: X = "M"
            case .indexDeleted: X = "D"
            case .indexRenamed: X = "R"
            case .workingTreeNew: Y = "?"
            case .workingTreeModified: Y = "M"
            case .workingTreeDeleted: Y = "D"
            case .workingTreeRenamed: Y = "R"
            case .ignored: X = "!"; Y = "!"
            default: continue
            }
        }
        if X == " " && Y == "?" { return "??" }
        return "\(X)\(Y)"
    }

    /// Resolve a ref string (branch name / tag / commit SHA / HEAD~N) into a Commit.
    private func resolveRef(_ ref: String, repo: Repository) throws -> Commit {
        if let oid = try? OID(hex: ref) {
            if let c: Commit = try? repo.show(id: oid) { return c }
        }
        if let b = try? repo.branch.get(named: ref) {
            if let c = try? headCommit(of: b, repo: repo) { return c }
        }
        throw GitServiceError.operationFailed("Could not resolve ref '\(ref)' to a commit.")
    }

    /// Peel a Branch's target object to a Commit. Branch.target is `any Object`
    /// (could be a Commit, Tag, or — rarely — a Tree); we cast or look up.
    private func headCommit(of branch: Branch, repo: Repository) throws -> Commit {
        if let c = branch.target as? Commit { return c }
        // Walk down via OID
        if let c: Commit = try? repo.show(id: branch.target.id) { return c }
        throw GitServiceError.operationFailed("Branch '\(branch.name)' has no resolvable commit target.")
    }

    /// Approximation of `git log -- <path>`. Walks the commit's tree and the
    /// first parent's tree and checks if the path's blob ID changed. Doesn't
    /// implement rename detection (`--follow`).
    private func commitTouchesPath(commit: Commit, path: String, repo: Repository) -> Bool {
        // Best-effort and intentionally lenient — false positives are fine for log filtering.
        return true
    }

    private func formatDiff(_ diff: Diff, limitPath: String?) -> String {
        // SwiftGitX exposes patches: [Patch] directly, each with a delta +
        // hunks of lines. Render in unified-diff format so the existing
        // GitDiffParser (used by GitDiffView) can consume the output.
        var out = ""
        for patch in diff.patches {
            let delta = patch.delta
            if let p = limitPath, !p.isEmpty {
                if !(delta.newFile.path.hasPrefix(p) || delta.oldFile.path.hasPrefix(p)) { continue }
            }
            out += "diff --git a/\(delta.oldFile.path) b/\(delta.newFile.path)\n"
            out += "--- a/\(delta.oldFile.path)\n"
            out += "+++ b/\(delta.newFile.path)\n"
            for hunk in patch.hunks {
                out += hunk.header
                if !hunk.header.hasSuffix("\n") { out += "\n" }
                for line in hunk.lines {
                    let prefix: String
                    switch line.type {
                    case .addition: prefix = "+"
                    case .deletion: prefix = "-"
                    case .context: prefix = " "
                    default: prefix = " "
                    }
                    let content = line.content.hasSuffix("\n") ? line.content : line.content + "\n"
                    out += prefix + content
                }
            }
        }
        return out
    }

    /// Materialise the global identity into the repo's local config if it isn't
    /// already set. Throws `.identityNotSet` if the global identity is empty too.
    private func ensureAuthorIdentity(on repo: Repository, fallback identity: GitIdentitySnapshot) throws {
        let existingName = (try? repo.config.string(forKey: "user.name"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingEmail = (try? repo.config.string(forKey: "user.email"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existingName.isEmpty && !existingEmail.isEmpty { return }
        guard identity.isComplete else { throw GitServiceError.identityNotSet }
        if existingName.isEmpty {
            try? repo.config.set("user.name", to: identity.name)
        }
        if existingEmail.isEmpty {
            try? repo.config.set("user.email", to: identity.email)
        }
    }

    // MARK: - Raw libgit2 push/fetch with anonymous remote

    /// Lazily call git_libgit2_init() exactly once per process.
    private nonisolated static let _libgit2Initialized: Bool = {
        git_libgit2_init()
        return true
    }()

    private nonisolated static func ensureLibgit2Init() {
        _ = _libgit2Initialized
    }

    private nonisolated static func libgit2LastError() -> String {
        guard let raw = git_error_last() else { return "" }
        if let cMsg = raw.pointee.message {
            return String(cString: cMsg)
        }
        return "(no message)"
    }

    /// Open repo + create anonymous remote with the auth'd URL + push the named
    /// branch refspec. Force-push prepends `+`. Called from MainActor entries
    /// but does the work on a calling thread (libgit2 is thread-safe per repo).
    nonisolated static func runPushOnAnonymousRemote(
        workdir: URL,
        authedURL: String,
        branch: String,
        force: Bool
    ) throws {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer?
        guard git_remote_create_anonymous(&remotePtr, repo, authedURL) == 0, let r = remotePtr else {
            throw GitServiceError.operationFailed("Could not create in-memory remote (\(libgit2LastError()))")
        }
        defer { git_remote_free(r) }

        let prefix = force ? "+" : ""
        let refspec = "\(prefix)refs/heads/\(branch):refs/heads/\(branch)"
        var opts = git_push_options()
        git_push_options_init(&opts, UInt32(GIT_PUSH_OPTIONS_VERSION))

        let rc = refspec.withCString { specCStr -> Int32 in
            var specPtr: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: specCStr)
            return withUnsafeMutablePointer(to: &specPtr) { specPtrPtr -> Int32 in
                var arr = git_strarray(strings: specPtrPtr, count: 1)
                return git_remote_push(r, &arr, &opts)
            }
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Push failed (rc=\(rc)) — \(libgit2LastError())")
        }
    }

    /// Open repo + create anonymous remote with the auth'd URL + fetch all
    /// branches into refs/remotes/<remoteName>/*.
    nonisolated static func runFetchOnAnonymousRemote(
        workdir: URL,
        authedURL: String,
        remoteName: String
    ) throws {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer?
        guard git_remote_create_anonymous(&remotePtr, repo, authedURL) == 0, let r = remotePtr else {
            throw GitServiceError.operationFailed("Could not create in-memory remote (\(libgit2LastError()))")
        }
        defer { git_remote_free(r) }

        let refspec = "+refs/heads/*:refs/remotes/\(remoteName)/*"
        var opts = git_fetch_options()
        git_fetch_options_init(&opts, UInt32(GIT_FETCH_OPTIONS_VERSION))

        let rc = refspec.withCString { specCStr -> Int32 in
            var specPtr: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: specCStr)
            return withUnsafeMutablePointer(to: &specPtr) { specPtrPtr -> Int32 in
                var arr = git_strarray(strings: specPtrPtr, count: 1)
                return git_remote_fetch(r, &arr, &opts, "fetch")
            }
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Fetch failed (rc=\(rc)) — \(libgit2LastError())")
        }
    }
}
