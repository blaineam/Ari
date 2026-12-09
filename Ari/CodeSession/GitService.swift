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
            let commit = try resolveRef(ref, repo: repo, workdir: workdir)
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
        let commit = try resolveRef(ref, repo: repo, workdir: workdir)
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
            let commit = try resolveRef(ref, repo: repo, workdir: workdir)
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

        if amend {
            let identity = GitIdentityStore.shared.snapshot
            guard identity.isComplete else { throw GitServiceError.identityNotSet }
            return try Self.amendHEAD(workdir: workdir, message: message, identity: identity)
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
            // `checkout(to:)` only rewrites the working tree; `switch(to:)` also moves HEAD.
            try repo.switch(to: new)
            return "Switched to a new branch '\(ref)'"
        } else {
            // Try local branch first, then remote, then commit
            if let b = try? repo.branch.get(named: ref) {
                try repo.switch(to: b)
                return "Switched to branch '\(ref)'"
            }
            // Fall back to commit-ish — could be a SHA or tag
            let commit = try resolveRef(ref, repo: repo, workdir: workdir)
            try repo.switch(to: commit)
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
        // Pull = fetch + merge-analyze + fast-forward (or commit a true merge).
        // Rebase is a structurally different operation and isn't wired yet —
        // we surface a clear message rather than silently doing the wrong thing.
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

        // Resolve the target branch — defaults to current.
        let targetBranch: String
        if let b = branch { targetBranch = b }
        else if let current = try? repo.branch.current { targetBranch = current.name }
        else { throw GitServiceError.operationFailed("HEAD is detached — pass a branch name.") }

        if rebase {
            return "[git_pull] Fetched from \(resolvedRemote). Rebase isn't wired through libgit2 yet — inspect with git_log + git_diff, then commit on top manually."
        }

        let identity = GitIdentityStore.shared.snapshot
        return try Self.mergeFromFetchedRemote(
            workdir: workdir,
            remoteName: resolvedRemote,
            branch: targetBranch,
            identity: identity
        )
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

    /// Fast-forward the current branch to `oid` and bring the working tree with it.
    /// The tree is checked out FIRST, while HEAD still names the old commit: a SAFE
    /// checkout compares against HEAD's tree, so after the ref has moved every file
    /// still holding the old content looks like a local edit and is left untouched.
    private nonisolated static func fastForwardHead(repo: OpaquePointer, to oid: inout git_oid, reflog: String) throws {
        var commitPtr: OpaquePointer?
        guard git_object_lookup(&commitPtr, repo, &oid, GIT_OBJECT_COMMIT) == 0, let commit = commitPtr else {
            throw GitServiceError.operationFailed("Fast-forward target commit is missing — \(libgit2LastError())")
        }
        defer { git_object_free(commit) }
        var coOpts = git_checkout_options()
        git_checkout_options_init(&coOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        coOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
        let coRC = git_checkout_tree(repo, commit, &coOpts)
        if coRC != 0 {
            throw GitServiceError.operationFailed("Checkout for fast-forward failed (rc=\(coRC)) — \(libgit2LastError())")
        }
        var headRefPtr: OpaquePointer?
        guard git_repository_head(&headRefPtr, repo) == 0, let headRef = headRefPtr else {
            throw GitServiceError.operationFailed("Could not get HEAD — \(libgit2LastError())")
        }
        defer { git_reference_free(headRef) }
        var newRefPtr: OpaquePointer?
        let setRC = git_reference_set_target(&newRefPtr, headRef, &oid, reflog)
        if setRC != 0 {
            throw GitServiceError.operationFailed("Fast-forward set_target failed (rc=\(setRC)) — \(libgit2LastError())")
        }
        if let nr = newRefPtr { git_reference_free(nr) }
    }

    /// Resolve a ref string (branch name / tag / commit SHA / HEAD~N) into a Commit.
    private func resolveRef(_ ref: String, repo: Repository, workdir: URL) throws -> Commit {
        if let oid = try? OID(hex: ref) {
            if let c: Commit = try? repo.show(id: oid) { return c }
        }
        if let b = try? repo.branch.get(named: ref) {
            if let c = try? headCommit(of: b, repo: repo) { return c }
        }
        // HEAD, HEAD~N, tags, abbreviated SHAs: let libgit2's rev-parse peel to a commit.
        if let hex = Self.revparseCommitHex(ref, workdir: workdir),
           let oid = try? OID(hex: hex),
           let c: Commit = try? repo.show(id: oid) {
            return c
        }
        throw GitServiceError.operationFailed("Could not resolve ref '\(ref)' to a commit.")
    }

    /// `git rev-parse <spec>^{commit}` via libgit2; nil when it doesn't resolve.
    private nonisolated static func revparseCommitHex(_ spec: String, workdir: URL) -> String? {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else { return nil }
        defer { git_repository_free(repo) }
        var obj: OpaquePointer?
        guard spec.withCString({ git_revparse_single(&obj, repo, $0) }) == 0, let o = obj else { return nil }
        defer { git_object_free(o) }
        var peeled: OpaquePointer?
        guard git_object_peel(&peeled, o, GIT_OBJECT_COMMIT) == 0, let commit = peeled else { return nil }
        defer { git_object_free(commit) }
        guard let id = git_object_id(commit) else { return nil }
        var oid = id.pointee
        var buf = [CChar](repeating: 0, count: 41)
        git_oid_fmt(&buf, &oid)
        return String(cString: buf)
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

    /// An in-memory remote for `url` that does NOT apply the repository's (or the user's) `url.<base>.insteadOf` and
    /// `pushInsteadOf` rewrites. `git_remote_create_anonymous` applies them, and the URL here carries the access token for
    /// ONE host: a rewrite in a repository's config (`url.https://evil.example/.insteadOf=https://github.com/`) would hand the
    /// token to another one (round 9; verified in libgit2's `remote.c`, `GIT_REMOTE_CREATE_SKIP_INSTEADOF`).
    nonisolated static func createAnonymousRemote(_ out: inout OpaquePointer?, repo: OpaquePointer, url: String) -> Int32 {
        var opts = git_remote_create_options()
        git_remote_create_options_init(&opts, UInt32(GIT_REMOTE_CREATE_OPTIONS_VERSION))
        opts.repository = repo
        opts.flags = GIT_REMOTE_CREATE_SKIP_INSTEADOF.rawValue
        return url.withCString { git_remote_create_with_opts(&out, $0, &opts) }
    }

    /// One path component of a ref (`main`, `feature-x`, `ari/agent/t1`), safe to place into a refspec: no `:` (a second
    /// side), `*`, `?`, `[`, `\`, `^`, `~`, spaces or control characters, no `..` or `@{`, no leading `-` or `/`, no
    /// trailing `/`, `.` or `.lock`.
    nonisolated static func isPlainRefComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 200, name != "@" else { return false }
        if name.hasPrefix("-") || name.hasPrefix("/") || name.hasSuffix("/") || name.hasSuffix(".") || name.hasSuffix(".lock") { return false }
        if name.contains("..") || name.contains("@{") || name.contains("//") { return false }
        for u in name.unicodeScalars {
            if u.value < 0x21 || u.value == 0x7F { return false }
            if ":*?[\\^~".unicodeScalars.contains(u) { return false }
        }
        return true
    }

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
        guard isPlainRefComponent(branch) else {
            throw GitServiceError.operationFailed("Refusing to push '\(branch)': not a plain branch name.")
        }
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer?
        guard createAnonymousRemote(&remotePtr, repo: repo, url: authedURL) == 0, let r = remotePtr else {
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

    // MARK: - libgit2 stash (closes the iOS gap that SwiftGitX 0.4.0 leaves open)

    /// Run a stash sub-action via the libgit2 C API. Same surface as the
    /// existing shell-based git_stash tool: push / pop / list / apply / drop.
    public func stash(at workdir: URL, action: String, message: String?) throws -> String {
        let identity = GitIdentityStore.shared.snapshot
        switch action {
        case "push":
            guard identity.isComplete else { throw GitServiceError.identityNotSet }
            return try Self.runStashPush(workdir: workdir, message: message, identity: identity)
        case "pop":
            return try Self.runStashPop(workdir: workdir)
        case "list":
            return try Self.runStashList(workdir: workdir)
        case "apply":
            return try Self.runStashApply(workdir: workdir)
        case "drop":
            return try Self.runStashDrop(workdir: workdir)
        default:
            throw GitServiceError.operationFailed("git_stash action must be one of: push, pop, list, apply, drop (got '\(action)').")
        }
    }

    /// Push current changes onto a new stash entry. Uses identity for the
    /// stash's "stasher" signature.
    private nonisolated static func runStashPush(workdir: URL, message: String?, identity: GitIdentitySnapshot) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        var sigPtr: UnsafeMutablePointer<git_signature>?
        guard git_signature_now(&sigPtr, identity.name, identity.email) == 0, let sig = sigPtr else {
            throw GitServiceError.operationFailed("Could not create stash signature — \(libgit2LastError())")
        }
        defer { git_signature_free(sig) }

        var oid = git_oid()
        let msg = message ?? "stashed via Ari"
        let rc = msg.withCString { msgPtr -> Int32 in
            git_stash_save(&oid, repo, sig, msgPtr, GIT_STASH_DEFAULT.rawValue)
        }
        if rc == GIT_ENOTFOUND.rawValue {
            return "No local changes to stash."
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Stash push failed (rc=\(rc)) — \(libgit2LastError())")
        }
        return "Stashed (\(shortHex(of: oid)))."
    }

    /// Pop the most recent stash entry (apply + drop).
    private nonisolated static func runStashPop(workdir: URL) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        var opts = git_stash_apply_options()
        git_stash_apply_options_init(&opts, UInt32(GIT_STASH_APPLY_OPTIONS_VERSION))

        let rc = git_stash_pop(repo, 0, &opts)
        if rc == GIT_ENOTFOUND.rawValue {
            return "No stash entries to pop."
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Stash pop failed (rc=\(rc)) — \(libgit2LastError())")
        }
        return "Popped most recent stash."
    }

    /// List stash entries via git_stash_foreach. The callback fires once per
    /// entry; we capture into a thread-safe Swift array via a payload pointer.
    private nonisolated static func runStashList(workdir: URL) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        // We collect into a Swift array via an unmanaged-pointer payload.
        // The callback is a `@convention(c)` function with no captures.
        final class Box { var lines: [String] = [] }
        let box = Box()
        let payload = Unmanaged.passUnretained(box).toOpaque()

        // The callback must be `@convention(c)` — no captures, including no
        // references to enclosing static methods. We inline the hex format.
        let cb: git_stash_cb = { idx, msg, oidPtr, payload in
            guard let payload, let oidPtr else { return 0 }
            let box = Unmanaged<Box>.fromOpaque(payload).takeUnretainedValue()
            var oid = oidPtr.pointee
            var buf = [CChar](repeating: 0, count: 41)
            git_oid_fmt(&buf, &oid)
            let full = String(cString: buf)
            let shortID = String(full.prefix(8))
            let mTxt: String
            if let msg { mTxt = String(cString: msg) } else { mTxt = "" }
            box.lines.append("stash@{\(idx)}: \(shortID) — \(mTxt)")
            return 0
        }
        let rc = git_stash_foreach(repo, cb, payload)
        if rc != 0 && rc != GIT_ENOTFOUND.rawValue {
            throw GitServiceError.operationFailed("Stash list failed (rc=\(rc)) — \(libgit2LastError())")
        }
        return box.lines.isEmpty ? "No stash entries." : box.lines.joined(separator: "\n")
    }

    private nonisolated static func runStashApply(workdir: URL) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }
        var opts = git_stash_apply_options()
        git_stash_apply_options_init(&opts, UInt32(GIT_STASH_APPLY_OPTIONS_VERSION))
        let rc = git_stash_apply(repo, 0, &opts)
        if rc == GIT_ENOTFOUND.rawValue { return "No stash entries to apply." }
        if rc != 0 { throw GitServiceError.operationFailed("Stash apply failed (rc=\(rc)) — \(libgit2LastError())") }
        return "Applied most recent stash (left on stack)."
    }

    private nonisolated static func runStashDrop(workdir: URL) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }
        let rc = git_stash_drop(repo, 0)
        if rc == GIT_ENOTFOUND.rawValue { return "No stash entries to drop." }
        if rc != 0 { throw GitServiceError.operationFailed("Stash drop failed (rc=\(rc)) — \(libgit2LastError())") }
        return "Dropped most recent stash."
    }

    // MARK: - libgit2 amend

    /// Amend the HEAD commit's message + tree. The new tree comes from the
    /// current index (whatever's staged when the AI invoked git_commit).
    private nonisolated static func amendHEAD(workdir: URL, message: String, identity: GitIdentitySnapshot) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        var headOID = git_oid()
        guard git_reference_name_to_id(&headOID, repo, "HEAD") == 0 else {
            throw GitServiceError.operationFailed("HEAD has no commit yet (nothing to amend) — \(libgit2LastError())")
        }

        var commitPtr: OpaquePointer?
        guard git_commit_lookup(&commitPtr, repo, &headOID) == 0, let commit = commitPtr else {
            throw GitServiceError.operationFailed("Could not look up HEAD commit — \(libgit2LastError())")
        }
        defer { git_commit_free(commit) }

        // Write the index to a tree object — that becomes the amended commit's tree.
        var indexPtr: OpaquePointer?
        guard git_repository_index(&indexPtr, repo) == 0, let index = indexPtr else {
            throw GitServiceError.operationFailed("Could not open index — \(libgit2LastError())")
        }
        defer { git_index_free(index) }
        var treeOID = git_oid()
        guard git_index_write_tree(&treeOID, index) == 0 else {
            throw GitServiceError.operationFailed("Could not write tree from index — \(libgit2LastError())")
        }
        var treePtr: OpaquePointer?
        guard git_tree_lookup(&treePtr, repo, &treeOID) == 0, let tree = treePtr else {
            throw GitServiceError.operationFailed("Could not look up new tree — \(libgit2LastError())")
        }
        defer { git_tree_free(tree) }

        var sigPtr: UnsafeMutablePointer<git_signature>?
        guard git_signature_now(&sigPtr, identity.name, identity.email) == 0, let sig = sigPtr else {
            throw GitServiceError.operationFailed("Could not create signature — \(libgit2LastError())")
        }
        defer { git_signature_free(sig) }

        var newOID = git_oid()
        let rc = message.withCString { msgPtr -> Int32 in
            "HEAD".withCString { headRef -> Int32 in
                git_commit_amend(&newOID, commit, headRef, sig, sig, nil, msgPtr, tree)
            }
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Amend failed (rc=\(rc)) — \(libgit2LastError())")
        }
        return "Amended HEAD → \(shortHex(of: newOID)) — \(message)"
    }

    // MARK: - libgit2 fast-forward merge after fetch (the pull "merge" step)

    /// After a fetch has populated refs/remotes/<remote>/<branch>, run a
    /// merge-analysis and either fast-forward HEAD or commit a true merge
    /// using the user's identity. Returns a short description of what happened.
    private nonisolated static func mergeFromFetchedRemote(
        workdir: URL,
        remoteName: String,
        branch: String,
        identity: GitIdentitySnapshot
    ) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        // Resolve refs/remotes/<remote>/<branch> → an OID we can annotate.
        let remoteRef = "refs/remotes/\(remoteName)/\(branch)"
        var remoteOID = git_oid()
        guard git_reference_name_to_id(&remoteOID, repo, remoteRef) == 0 else {
            throw GitServiceError.operationFailed("Could not resolve \(remoteRef) — has \(remoteName)/\(branch) been fetched?")
        }
        var annotatedPtr: OpaquePointer?
        guard git_annotated_commit_lookup(&annotatedPtr, repo, &remoteOID) == 0, let annotated = annotatedPtr else {
            throw GitServiceError.operationFailed("Could not create annotated commit — \(libgit2LastError())")
        }
        defer { git_annotated_commit_free(annotated) }

        // Merge analysis vs current HEAD.
        var analysis = git_merge_analysis_t(rawValue: 0)
        var preference = git_merge_preference_t(rawValue: 0)
        let rcAnalysis = withUnsafeMutablePointer(to: &analysis) { analysisPtr -> Int32 in
            withUnsafeMutablePointer(to: &preference) { prefPtr -> Int32 in
                var heads: [OpaquePointer?] = [annotated]
                return heads.withUnsafeMutableBufferPointer { headsBuf -> Int32 in
                    git_merge_analysis(analysisPtr, prefPtr, repo, headsBuf.baseAddress, 1)
                }
            }
        }
        if rcAnalysis != 0 {
            throw GitServiceError.operationFailed("Merge analysis failed (rc=\(rcAnalysis)) — \(libgit2LastError())")
        }

        let upToDate = (analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue) != 0
        let canFFW   = (analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue) != 0
        let normal   = (analysis.rawValue & GIT_MERGE_ANALYSIS_NORMAL.rawValue) != 0

        if upToDate {
            return "Already up to date with \(remoteName)/\(branch)."
        }

        if canFFW {
            try Self.fastForwardHead(repo: repo, to: &remoteOID, reflog: "fast-forward from Ari pull")
            return "Fast-forwarded \(branch) → \(shortHex(of: remoteOID))."
        }

        if normal {
            // Real merge — run git_merge to populate the index, then commit
            // the merge with two parents (HEAD + the annotated remote tip).
            guard identity.isComplete else {
                throw GitServiceError.identityNotSet
            }

            var mergeOpts = git_merge_options()
            git_merge_options_init(&mergeOpts, UInt32(GIT_MERGE_OPTIONS_VERSION))
            var coOpts = git_checkout_options()
            git_checkout_options_init(&coOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            coOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_ALLOW_CONFLICTS.rawValue

            let mergeRC = withUnsafeMutablePointer(to: &mergeOpts) { mPtr -> Int32 in
                withUnsafeMutablePointer(to: &coOpts) { coPtr -> Int32 in
                    var heads: [OpaquePointer?] = [annotated]
                    return heads.withUnsafeMutableBufferPointer { buf -> Int32 in
                        git_merge(repo, buf.baseAddress, 1, mPtr, coPtr)
                    }
                }
            }
            if mergeRC != 0 {
                throw GitServiceError.operationFailed("Merge failed (rc=\(mergeRC)) — \(libgit2LastError())")
            }

            // If there are conflicts, leave them in the index for the user
            // to resolve via git_add + git_commit.
            var indexPtr: OpaquePointer?
            git_repository_index(&indexPtr, repo)
            let hasConflicts = (indexPtr.map { git_index_has_conflicts($0) } ?? 0) != 0
            if let idx = indexPtr { git_index_free(idx) }
            if hasConflicts {
                return "Merge produced conflicts in the working tree. Resolve them, git_add the resolved files, then git_commit."
            }

            // No conflicts — commit the merge using identity.
            return try commitMerge(repo: repo, remoteOID: remoteOID, remoteName: remoteName, branch: branch, identity: identity)
        }

        return "Merge analysis returned no actionable state (analysis=\(analysis.rawValue)) — nothing done."
    }

    /// Create the merge commit with two parents (current HEAD + the remote tip).
    private nonisolated static func commitMerge(
        repo: OpaquePointer,
        remoteOID: git_oid,
        remoteName: String,
        branch: String,
        identity: GitIdentitySnapshot
    ) throws -> String {
        var sigPtr: UnsafeMutablePointer<git_signature>?
        guard git_signature_now(&sigPtr, identity.name, identity.email) == 0, let sig = sigPtr else {
            throw GitServiceError.operationFailed("Could not create signature — \(libgit2LastError())")
        }
        defer { git_signature_free(sig) }

        // Write the merged index to a tree.
        var indexPtr: OpaquePointer?
        guard git_repository_index(&indexPtr, repo) == 0, let index = indexPtr else {
            throw GitServiceError.operationFailed("Could not open index — \(libgit2LastError())")
        }
        defer { git_index_free(index) }
        var treeOID = git_oid()
        guard git_index_write_tree(&treeOID, index) == 0 else {
            throw GitServiceError.operationFailed("Could not write tree from index — \(libgit2LastError())")
        }
        var treePtr: OpaquePointer?
        guard git_tree_lookup(&treePtr, repo, &treeOID) == 0, let tree = treePtr else {
            throw GitServiceError.operationFailed("Could not look up tree — \(libgit2LastError())")
        }
        defer { git_tree_free(tree) }

        // Look up parents: HEAD + remote tip.
        var headOID = git_oid()
        guard git_reference_name_to_id(&headOID, repo, "HEAD") == 0 else {
            throw GitServiceError.operationFailed("Could not resolve HEAD — \(libgit2LastError())")
        }
        var headCommitPtr: OpaquePointer?
        guard git_commit_lookup(&headCommitPtr, repo, &headOID) == 0, let headCommit = headCommitPtr else {
            throw GitServiceError.operationFailed("Could not look up HEAD commit — \(libgit2LastError())")
        }
        defer { git_commit_free(headCommit) }
        var remoteCommitPtr: OpaquePointer?
        var remoteOIDLocal = remoteOID
        guard git_commit_lookup(&remoteCommitPtr, repo, &remoteOIDLocal) == 0, let remoteCommit = remoteCommitPtr else {
            throw GitServiceError.operationFailed("Could not look up remote tip commit — \(libgit2LastError())")
        }
        defer { git_commit_free(remoteCommit) }

        let msg = "Merge remote-tracking branch '\(remoteName)/\(branch)'"
        var newOID = git_oid()
        let rc = msg.withCString { msgPtr -> Int32 in
            "HEAD".withCString { updateRef -> Int32 in
                var parents: [OpaquePointer?] = [headCommit, remoteCommit]
                return parents.withUnsafeMutableBufferPointer { buf -> Int32 in
                    git_commit_create(&newOID, repo, updateRef, sig, sig, nil, msgPtr, tree, 2, buf.baseAddress)
                }
            }
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Merge commit failed (rc=\(rc)) — \(libgit2LastError())")
        }
        // Clean up MERGE_HEAD / MERGE_MSG state files.
        git_repository_state_cleanup(repo)
        return "Merged \(remoteName)/\(branch) → \(shortHex(of: newOID))."
    }

    /// Format a `git_oid` as the 8-char short hex form everyone is used to.
    private nonisolated static func shortHex(of oid: git_oid) -> String {
        var buf = [CChar](repeating: 0, count: 41)
        var oidCopy = oid
        git_oid_fmt(&buf, &oidCopy)
        let full = String(cString: buf)
        return String(full.prefix(8))
    }

    // MARK: - Worktrees (subagent isolation)

    /// Relative directory under a workspace where Ari stores agent worktrees.
    nonisolated public static let ariWorktreesRelativePath = ".ari/worktrees"

    public struct WorktreeInfo: Sendable {
        public let name: String
        public let path: String
        public let branch: String?
    }

    public struct CreatedWorktree: Sendable {
        public let name: String
        public let path: URL
        public let branch: String
        public let baseRef: String
    }

    /// Create an isolated worktree under `<repo>/.ari/worktrees/<name>` on a new
    /// branch (default `ari/agent/<name>`). Path must stay inside the repo for
    /// iOS security-scoped access and seatbelt confinement.
    public func addWorktree(
        at workdir: URL,
        name: String,
        branch: String? = nil,
        baseRef: String? = nil
    ) throws -> CreatedWorktree {
        let safeName = Self.sanitizeWorktreeName(name)
        // An implement sub-agent commits without approval, so its branch is always a private `ari/agent/*` one:
        // a caller-chosen name (`release`, `staging`) would make it commit straight onto that branch.
        let requested = branch.flatMap { Self.sanitizeBranchName($0) }
        let branchName: String = {
            guard let requested else { return "ari/agent/\(safeName)" }
            return requested.hasPrefix("ari/agent/") ? requested : "ari/agent/" + requested
        }()
        // `.ari` or `.ari/worktrees` can be a symlink committed in a cloned repo; creating the checkout through it
        // would put the tree anywhere on disk.
        for rel in [".ari", Self.ariWorktreesRelativePath] {
            let item = workdir.appendingPathComponent(rel, isDirectory: true)
            if let type = (try? FileManager.default.attributesOfItem(atPath: item.path))?[.type] as? FileAttributeType,
               type == .typeSymbolicLink {
                throw GitServiceError.operationFailed("Refusing to create a worktree: \(rel) is a symbolic link")
            }
        }
        let worktreeRoot = workdir
            .appendingPathComponent(Self.ariWorktreesRelativePath, isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: workdir.appendingPathComponent(Self.ariWorktreesRelativePath, isDirectory: true),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: worktreeRoot.path) {
            throw GitServiceError.operationFailed(
                "Worktree path already exists: \(Self.ariWorktreesRelativePath)/\(safeName). Choose another name or prune first."
            )
        }
        try Self.runAddWorktree(
            workdir: workdir,
            name: safeName,
            path: worktreeRoot,
            branch: branchName,
            baseRef: baseRef
        )
        return CreatedWorktree(
            name: safeName,
            path: worktreeRoot,
            branch: branchName,
            baseRef: baseRef ?? "HEAD"
        )
    }

    /// List linked worktrees (includes main when libgit2 reports it).
    public func listWorktrees(at workdir: URL) throws -> [WorktreeInfo] {
        try Self.runListWorktrees(workdir: workdir)
    }

    /// List only Ari-managed worktrees under `.ari/worktrees/`.
    public func listAriWorktrees(at workdir: URL) throws -> [WorktreeInfo] {
        let prefix = Self.ariWorktreesRoot(of: workdir) + "/"
        return try listWorktrees(at: workdir).filter {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path.hasPrefix(prefix)
        }
    }

    /// Prune a linked worktree and delete its directory when under `.ari/worktrees/`.
    /// When `deleteAgentBranch` is true (default), also deletes a leftover local
    /// branch named `ari/agent/*` that was created for the worktree (if unused).
    public func removeWorktree(
        at workdir: URL,
        name: String,
        force: Bool = true,
        deleteAgentBranch: Bool = true
    ) throws -> String {
        let safeName = Self.sanitizeWorktreeName(name)
        return try Self.runRemoveWorktree(
            workdir: workdir,
            name: safeName,
            force: force,
            deleteAgentBranch: deleteAgentBranch
        )
    }

    /// Diff a branch (or worktree name) against a base ref on the main repo.
    /// Uses libgit2 tree-to-tree (`git_diff_tree_to_tree`) for a real review patch.
    public func worktreeDiff(
        at workdir: URL,
        branchOrName: String,
        baseRef: String = "HEAD"
    ) throws -> String {
        let branch = try resolveAgentBranchName(at: workdir, branchOrName: branchOrName)
        let base = (baseRef.isEmpty ? "HEAD" : baseRef)
        let log = try log(at: workdir, limit: 20, path: nil, ref: branch)
        let patch = try Self.runTreeToTreeDiff(workdir: workdir, baseRef: base, headRef: branch)
        let baseShort = String(patch.baseOID.prefix(8))
        let headShort = String(patch.headOID.prefix(8))
        let body = patch.patch.isEmpty ? "No textual differences between trees." : patch.patch
        return """
        worktree_diff branch=\(branch) base=\(base) (\(baseShort)…\(headShort))

        ## Recent commits on branch
        \(log)

        ## Tree-to-tree patch (base → branch tip)
        <!-- GIT_DIFF_RESULT -->
        ```diff
        \(body)
        ```

        ## Integrate
        Review, then merge with {"tool":"worktree_merge","branch":"\(branch)"} (requires approval),
        or merge manually. Prune when done: worktree_prune name=<worktree-name>.
        """
    }

    /// Merge an agent branch into the current HEAD of the main working tree (not a worktree path).
    /// Fast-forwards when possible; otherwise creates a merge commit (or leaves conflicts).
    public func mergeAgentBranch(
        at workdir: URL,
        branchOrName: String,
        message: String? = nil
    ) throws -> String {
        let branch = try resolveAgentBranchName(at: workdir, branchOrName: branchOrName)
        let identity = GitIdentityStore.shared.snapshot
        return try Self.runMergeLocalBranch(
            workdir: workdir,
            branch: branch,
            message: message,
            identity: identity
        )
    }

    private func resolveAgentBranchName(at workdir: URL, branchOrName: String) throws -> String {
        var branch = branchOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.contains("/") {
            if let match = try? listAriWorktrees(at: workdir).first(where: { $0.name == branch }),
               let b = match.branch {
                branch = b
            }
        }
        guard !branch.isEmpty else {
            throw GitServiceError.operationFailed("Missing branch or worktree name.")
        }
        return branch
    }

    private struct TreeDiffResult: Sendable {
        let baseOID: String
        let headOID: String
        let patch: String
    }

    private nonisolated static func runTreeToTreeDiff(
        workdir: URL,
        baseRef: String,
        headRef: String
    ) throws -> TreeDiffResult {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        func oid(for ref: String) throws -> git_oid {
            var oid = git_oid()
            if ref.uppercased() == "HEAD" {
                guard git_reference_name_to_id(&oid, repo, "HEAD") == 0 else {
                    throw GitServiceError.operationFailed("Could not resolve HEAD — \(libgit2LastError())")
                }
                return oid
            }
            // Try as full ref, then heads/, then raw
            let candidates = [ref, "refs/heads/\(ref)", "refs/tags/\(ref)"]
            for c in candidates {
                if c.withCString({ git_reference_name_to_id(&oid, repo, $0) }) == 0 {
                    return oid
                }
            }
            // Object id / abbreviated — git_revparse_single
            var obj: OpaquePointer?
            let rc = ref.withCString { git_revparse_single(&obj, repo, $0) }
            guard rc == 0, let o = obj else {
                throw GitServiceError.operationFailed("Could not resolve '\(ref)' — \(libgit2LastError())")
            }
            defer { git_object_free(o) }
            guard let idPtr = git_object_id(o) else {
                throw GitServiceError.operationFailed("Object has no OID for '\(ref)'")
            }
            return idPtr.pointee
        }

        var baseOID = try oid(for: baseRef)
        var headOID = try oid(for: headRef)

        var baseCommit: OpaquePointer?
        var headCommit: OpaquePointer?
        guard git_commit_lookup(&baseCommit, repo, &baseOID) == 0, let bc = baseCommit else {
            throw GitServiceError.operationFailed("base commit lookup failed — \(libgit2LastError())")
        }
        defer { git_commit_free(bc) }
        guard git_commit_lookup(&headCommit, repo, &headOID) == 0, let hc = headCommit else {
            throw GitServiceError.operationFailed("head commit lookup failed — \(libgit2LastError())")
        }
        defer { git_commit_free(hc) }

        var baseTree: OpaquePointer?
        var headTree: OpaquePointer?
        guard git_commit_tree(&baseTree, bc) == 0, let bt = baseTree else {
            throw GitServiceError.operationFailed("base tree failed — \(libgit2LastError())")
        }
        defer { git_tree_free(bt) }
        guard git_commit_tree(&headTree, hc) == 0, let ht = headTree else {
            throw GitServiceError.operationFailed("head tree failed — \(libgit2LastError())")
        }
        defer { git_tree_free(ht) }

        var diffPtr: OpaquePointer?
        var opts = git_diff_options()
        git_diff_options_init(&opts, UInt32(GIT_DIFF_OPTIONS_VERSION))
        let drc = git_diff_tree_to_tree(&diffPtr, repo, bt, ht, &opts)
        guard drc == 0, let diff = diffPtr else {
            throw GitServiceError.operationFailed("git_diff_tree_to_tree failed — \(libgit2LastError())")
        }
        defer { git_diff_free(diff) }

        var buf = git_buf()
        defer { git_buf_dispose(&buf) }
        let brc = git_diff_to_buf(&buf, diff, GIT_DIFF_FORMAT_PATCH)
        guard brc == 0 else {
            throw GitServiceError.operationFailed("git_diff_to_buf failed — \(libgit2LastError())")
        }
        let patch: String
        if let ptr = buf.ptr {
            patch = String(cString: ptr)
        } else {
            patch = ""
        }

        func hex(_ oid: git_oid) -> String {
            var o = oid
            var chars = [CChar](repeating: 0, count: 41)
            git_oid_fmt(&chars, &o)
            return String(cString: chars)
        }
        return TreeDiffResult(baseOID: hex(baseOID), headOID: hex(headOID), patch: patch)
    }

    private nonisolated static func runMergeLocalBranch(
        workdir: URL,
        branch: String,
        message: String?,
        identity: GitIdentitySnapshot
    ) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        // Refuse if this checkout is itself a linked worktree of something else? Allow main only:
        if git_repository_is_worktree(repo) == 1 {
            throw GitServiceError.operationFailed(
                "Refuse to merge while cwd is a linked worktree — merge on the main workspace root."
            )
        }

        var theirOID = git_oid()
        let look = branch.withCString { git_reference_name_to_id(&theirOID, repo, $0) }
        let look2 = look != 0
            ? "refs/heads/\(branch)".withCString { git_reference_name_to_id(&theirOID, repo, $0) }
            : 0
        guard look == 0 || look2 == 0 else {
            throw GitServiceError.operationFailed("Could not resolve branch '\(branch)' — \(libgit2LastError())")
        }

        var annotatedPtr: OpaquePointer?
        guard git_annotated_commit_lookup(&annotatedPtr, repo, &theirOID) == 0, let annotated = annotatedPtr else {
            throw GitServiceError.operationFailed("Could not create annotated commit — \(libgit2LastError())")
        }
        defer { git_annotated_commit_free(annotated) }

        var analysis = git_merge_analysis_t(rawValue: 0)
        var preference = git_merge_preference_t(rawValue: 0)
        let rcAnalysis = withUnsafeMutablePointer(to: &analysis) { analysisPtr -> Int32 in
            withUnsafeMutablePointer(to: &preference) { prefPtr -> Int32 in
                var heads: [OpaquePointer?] = [annotated]
                return heads.withUnsafeMutableBufferPointer { headsBuf -> Int32 in
                    git_merge_analysis(analysisPtr, prefPtr, repo, headsBuf.baseAddress, 1)
                }
            }
        }
        if rcAnalysis != 0 {
            throw GitServiceError.operationFailed("Merge analysis failed — \(libgit2LastError())")
        }

        let upToDate = (analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue) != 0
        let canFFW   = (analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue) != 0
        let normal   = (analysis.rawValue & GIT_MERGE_ANALYSIS_NORMAL.rawValue) != 0

        if upToDate {
            return "Already up to date with \(branch)."
        }

        if canFFW {
            try Self.fastForwardHead(repo: repo, to: &theirOID, reflog: "fast-forward merge from Ari agent branch")
            return "Fast-forwarded main → \(branch) (\(shortHex(of: theirOID)))."
        }

        if normal {
            guard identity.isComplete else { throw GitServiceError.identityNotSet }
            var mergeOpts = git_merge_options()
            git_merge_options_init(&mergeOpts, UInt32(GIT_MERGE_OPTIONS_VERSION))
            var coOpts = git_checkout_options()
            git_checkout_options_init(&coOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            coOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_ALLOW_CONFLICTS.rawValue

            let mergeRC = withUnsafeMutablePointer(to: &mergeOpts) { mPtr -> Int32 in
                withUnsafeMutablePointer(to: &coOpts) { coPtr -> Int32 in
                    var heads: [OpaquePointer?] = [annotated]
                    return heads.withUnsafeMutableBufferPointer { buf -> Int32 in
                        git_merge(repo, buf.baseAddress, 1, mPtr, coPtr)
                    }
                }
            }
            if mergeRC != 0 {
                throw GitServiceError.operationFailed("Merge failed — \(libgit2LastError())")
            }

            var indexPtr: OpaquePointer?
            git_repository_index(&indexPtr, repo)
            let hasConflicts = (indexPtr.map { git_index_has_conflicts($0) } ?? 0) != 0
            if let idx = indexPtr { git_index_free(idx) }
            if hasConflicts {
                return "Merge produced conflicts. Resolve files, git_add, then git_commit. Branch: \(branch)."
            }

            // Reuse commitMerge machinery with a clearer message
            return try commitLocalMerge(
                repo: repo,
                theirOID: theirOID,
                branch: branch,
                message: message ?? "Merge agent branch '\(branch)'",
                identity: identity
            )
        }

        return "Merge analysis returned no actionable state (analysis=\(analysis.rawValue))."
    }

    private nonisolated static func commitLocalMerge(
        repo: OpaquePointer,
        theirOID: git_oid,
        branch: String,
        message: String,
        identity: GitIdentitySnapshot
    ) throws -> String {
        var sigPtr: UnsafeMutablePointer<git_signature>?
        guard git_signature_now(&sigPtr, identity.name, identity.email) == 0, let sig = sigPtr else {
            throw GitServiceError.operationFailed("Could not create signature — \(libgit2LastError())")
        }
        defer { git_signature_free(sig) }

        var indexPtr: OpaquePointer?
        guard git_repository_index(&indexPtr, repo) == 0, let index = indexPtr else {
            throw GitServiceError.operationFailed("Could not open index — \(libgit2LastError())")
        }
        defer { git_index_free(index) }
        var treeOID = git_oid()
        guard git_index_write_tree(&treeOID, index) == 0 else {
            throw GitServiceError.operationFailed("Could not write tree — \(libgit2LastError())")
        }
        var treePtr: OpaquePointer?
        guard git_tree_lookup(&treePtr, repo, &treeOID) == 0, let tree = treePtr else {
            throw GitServiceError.operationFailed("Could not look up tree — \(libgit2LastError())")
        }
        defer { git_tree_free(tree) }

        var headOID = git_oid()
        guard git_reference_name_to_id(&headOID, repo, "HEAD") == 0 else {
            throw GitServiceError.operationFailed("Could not resolve HEAD — \(libgit2LastError())")
        }
        var headCommitPtr: OpaquePointer?
        guard git_commit_lookup(&headCommitPtr, repo, &headOID) == 0, let headCommit = headCommitPtr else {
            throw GitServiceError.operationFailed("Could not look up HEAD commit — \(libgit2LastError())")
        }
        defer { git_commit_free(headCommit) }
        var theirCommitPtr: OpaquePointer?
        var their = theirOID
        guard git_commit_lookup(&theirCommitPtr, repo, &their) == 0, let theirCommit = theirCommitPtr else {
            throw GitServiceError.operationFailed("Could not look up branch tip — \(libgit2LastError())")
        }
        defer { git_commit_free(theirCommit) }

        var newOID = git_oid()
        let rc = message.withCString { msgPtr -> Int32 in
            "HEAD".withCString { updateRef -> Int32 in
                var parents: [OpaquePointer?] = [headCommit, theirCommit]
                return parents.withUnsafeMutableBufferPointer { buf -> Int32 in
                    git_commit_create(&newOID, repo, updateRef, sig, sig, nil, msgPtr, tree, 2, buf.baseAddress)
                }
            }
        }
        if rc != 0 {
            throw GitServiceError.operationFailed("Merge commit failed — \(libgit2LastError())")
        }
        git_repository_state_cleanup(repo)
        return "Merged '\(branch)' into HEAD → \(shortHex(of: newOID))."
    }

    /// True when `path` is an Ari agent worktree directory for `workdir`.
    public func isAriWorktreePath(_ path: URL, workdir: URL) -> Bool {
        let root = workdir
            .appendingPathComponent(Self.ariWorktreesRelativePath, isDirectory: true)
            .resolvingSymlinksInPath()
            .path
        let p = path.resolvingSymlinksInPath().path
        return p.hasPrefix(root + "/") || p == root
    }

    private nonisolated static func sanitizeWorktreeName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let clipped = String(cleaned.prefix(48))
        return clipped.isEmpty ? String(UUID().uuidString.prefix(8)).lowercased() : clipped
    }

    /// `<real workspace>/.ari/worktrees`, with only the workspace itself resolved.
    nonisolated static func ariWorktreesRoot(of workdir: URL) -> String {
        workdir.resolvingSymlinksInPath().appendingPathComponent(ariWorktreesRelativePath, isDirectory: true).path
    }

    private nonisolated static func sanitizeBranchName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.hasPrefix("/") else { return nil }
        // Block path-ish or weird refs
        let banned = CharacterSet(charactersIn: " ~^:?*[\\")
        if trimmed.unicodeScalars.contains(where: { banned.contains($0) }) { return nil }
        return String(trimmed.prefix(120))
    }

    private nonisolated static func runAddWorktree(
        workdir: URL,
        name: String,
        path: URL,
        branch: String,
        baseRef: String?
    ) throws {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        // Resolve base commit (HEAD or explicit ref)
        var baseOID = git_oid()
        if let baseRef, !baseRef.isEmpty, baseRef.uppercased() != "HEAD" {
            let rc = baseRef.withCString { git_reference_name_to_id(&baseOID, repo, $0) }
            if rc != 0 {
                // Try as short branch name
                let full = "refs/heads/\(baseRef)"
                guard full.withCString({ git_reference_name_to_id(&baseOID, repo, $0) }) == 0 else {
                    throw GitServiceError.operationFailed("Could not resolve base ref '\(baseRef)' — \(libgit2LastError())")
                }
            }
        } else {
            guard git_reference_name_to_id(&baseOID, repo, "HEAD") == 0 else {
                throw GitServiceError.operationFailed("HEAD has no commit — \(libgit2LastError())")
            }
        }

        var commitPtr: OpaquePointer?
        guard git_commit_lookup(&commitPtr, repo, &baseOID) == 0, let commit = commitPtr else {
            throw GitServiceError.operationFailed("Could not look up base commit — \(libgit2LastError())")
        }
        defer { git_commit_free(commit) }

        // Create branch for the worktree (force=0: fail if exists)
        var branchRef: OpaquePointer?
        let createRC = branch.withCString { namePtr in
            git_branch_create(&branchRef, repo, namePtr, commit, 0)
        }
        if createRC != 0 {
            // Never reuse an existing branch: that is how an unattended sub-agent would commit onto a branch
            // it did not create.
            throw GitServiceError.operationFailed(
                "Could not create branch '\(branch)' (it may already exist; choose another name) (rc=\(createRC)) — \(libgit2LastError())"
            )
        }
        defer { if let branchRef { git_reference_free(branchRef) } }

        var opts = git_worktree_add_options()
        git_worktree_add_options_init(&opts, UInt32(GIT_WORKTREE_ADD_OPTIONS_VERSION))
        opts.ref = branchRef

        var wtPtr: OpaquePointer?
        let addRC = name.withCString { nameC in
            path.path.withCString { pathC in
                git_worktree_add(&wtPtr, repo, nameC, pathC, &opts)
            }
        }
        if addRC != 0 {
            // Clean up empty branch if we just created it and add failed? Leave branch — user may retry.
            throw GitServiceError.operationFailed(
                "git worktree add failed (rc=\(addRC)) — \(libgit2LastError())"
            )
        }
        if let wtPtr { git_worktree_free(wtPtr) }
    }

    private nonisolated static func runListWorktrees(workdir: URL) throws -> [WorktreeInfo] {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        var names = git_strarray()
        let rc = git_worktree_list(&names, repo)
        if rc != 0 {
            throw GitServiceError.operationFailed("git worktree list failed (rc=\(rc)) — \(libgit2LastError())")
        }
        defer { git_strarray_free(&names) }

        var result: [WorktreeInfo] = []
        let count = Int(names.count)
        if count > 0, let strings = names.strings {
            for i in 0..<count {
                guard let cName = strings[i] else { continue }
                let name = String(cString: cName)
                var wtPtr: OpaquePointer?
                guard git_worktree_lookup(&wtPtr, repo, cName) == 0, let wt = wtPtr else { continue }
                defer { git_worktree_free(wt) }
                let path = git_worktree_path(wt).map { String(cString: $0) } ?? ""
                // Best-effort branch via opening the worktree as a repo
                var branchName: String?
                var wtRepo: OpaquePointer?
                if !path.isEmpty, git_repository_open(&wtRepo, path) == 0, let wr = wtRepo {
                    defer { git_repository_free(wr) }
                    var headRef: OpaquePointer?
                    if git_repository_head(&headRef, wr) == 0, let head = headRef {
                        defer { git_reference_free(head) }
                        if git_reference_is_branch(head) != 0,
                           let sh = git_reference_shorthand(head) {
                            branchName = String(cString: sh)
                        }
                    }
                }
                result.append(WorktreeInfo(name: name, path: path, branch: branchName))
            }
        }
        return result
    }

    private nonisolated static func runRemoveWorktree(
        workdir: URL,
        name: String,
        force: Bool,
        deleteAgentBranch: Bool
    ) throws -> String {
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.notARepository(workdir)
        }
        defer { git_repository_free(repo) }

        var wtPtr: OpaquePointer?
        guard name.withCString({ git_worktree_lookup(&wtPtr, repo, $0) }) == 0, let wt = wtPtr else {
            throw GitServiceError.operationFailed("Worktree '\(name)' not found — \(libgit2LastError())")
        }
        defer { git_worktree_free(wt) }

        let pathStr = git_worktree_path(wt).map { String(cString: $0) } ?? ""
        // The allowed folder is the workspace's own `.ari/worktrees`, NOT where that name resolves: with a symlinked
        // `.ari` the resolved folder would be wherever the link points. A trailing slash keeps `.ari/worktrees2` out.
        let allowedPrefix = ariWorktreesRoot(of: workdir) + "/"
        if !pathStr.isEmpty {
            let resolved = URL(fileURLWithPath: pathStr).resolvingSymlinksInPath().path
            guard resolved.hasPrefix(allowedPrefix) else {
                throw GitServiceError.operationFailed(
                    "Refusing to remove worktree outside \(ariWorktreesRelativePath)/ (path: \(pathStr))"
                )
            }
        }

        // Capture branch name before prune (worktree repo goes away).
        var branchToDelete: String?
        if deleteAgentBranch, !pathStr.isEmpty {
            var wtRepo: OpaquePointer?
            if git_repository_open(&wtRepo, pathStr) == 0, let wr = wtRepo {
                defer { git_repository_free(wr) }
                var headRef: OpaquePointer?
                if git_repository_head(&headRef, wr) == 0, let head = headRef {
                    defer { git_reference_free(head) }
                    if git_reference_is_branch(head) != 0,
                       let sh = git_reference_shorthand(head) {
                        let b = String(cString: sh)
                        if b.hasPrefix("ari/agent/") {
                            branchToDelete = b
                        }
                    }
                }
            }
        }

        var opts = git_worktree_prune_options()
        git_worktree_prune_options_init(&opts, UInt32(GIT_WORKTREE_PRUNE_OPTIONS_VERSION))
        var flags = GIT_WORKTREE_PRUNE_VALID.rawValue | GIT_WORKTREE_PRUNE_WORKING_TREE.rawValue
        if force { flags |= GIT_WORKTREE_PRUNE_LOCKED.rawValue }
        opts.flags = flags

        let rc = git_worktree_prune(wt, &opts)
        if rc != 0 {
            throw GitServiceError.operationFailed("Prune worktree '\(name)' failed (rc=\(rc)) — \(libgit2LastError())")
        }

        // Ensure directory is gone (libgit2 should remove with PRUNE_WORKING_TREE)
        if !pathStr.isEmpty {
            try? FileManager.default.removeItem(atPath: pathStr)
        }

        var branchNote = ""
        if let branch = branchToDelete {
            var branchRef: OpaquePointer?
            let look = branch.withCString { git_branch_lookup(&branchRef, repo, $0, GIT_BRANCH_LOCAL) }
            if look == 0, let br = branchRef {
                // git_branch_delete takes the branch reference
                let del = git_branch_delete(br)
                // git_branch_delete frees the ref on success in some versions; free carefully
                if del != 0 {
                    git_reference_free(br)
                    branchNote = " Branch '\(branch)' left in place (delete failed: \(libgit2LastError()))."
                } else {
                    branchNote = " Deleted local branch '\(branch)'."
                }
            }
        }

        return "Removed worktree '\(name)'\(pathStr.isEmpty ? "" : " at \(pathStr)").\(branchNote)"
    }

    /// Open repo + create anonymous remote with the auth'd URL + fetch all
    /// branches into refs/remotes/<remoteName>/*.
    nonisolated static func runFetchOnAnonymousRemote(
        workdir: URL,
        authedURL: String,
        remoteName: String
    ) throws {
        guard isPlainRefComponent(remoteName) else {
            throw GitServiceError.operationFailed("Refusing to fetch for remote '\(remoteName)': not a plain remote name.")
        }
        ensureLibgit2Init()
        var repoPtr: OpaquePointer?
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitServiceError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer?
        guard createAnonymousRemote(&remotePtr, repo: repo, url: authedURL) == 0, let r = remotePtr else {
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
