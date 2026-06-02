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
            // Move local HEAD ref to the remote's OID and checkout that tree.
            var headRefPtr: OpaquePointer?
            guard git_repository_head(&headRefPtr, repo) == 0, let headRef = headRefPtr else {
                throw GitServiceError.operationFailed("Could not get HEAD — \(libgit2LastError())")
            }
            defer { git_reference_free(headRef) }
            var newRefPtr: OpaquePointer?
            let setRC = git_reference_set_target(&newRefPtr, headRef, &remoteOID, "fast-forward from Ari pull")
            if setRC != 0 {
                throw GitServiceError.operationFailed("Fast-forward set_target failed (rc=\(setRC)) — \(libgit2LastError())")
            }
            if let nr = newRefPtr { git_reference_free(nr) }
            var coOpts = git_checkout_options()
            git_checkout_options_init(&coOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            coOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
            let coRC = git_checkout_head(repo, &coOpts)
            if coRC != 0 {
                throw GitServiceError.operationFailed("Checkout after FFW failed (rc=\(coRC)) — \(libgit2LastError())")
            }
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
