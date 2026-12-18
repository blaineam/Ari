//
//  GitServiceTests.swift
//  AriTests
//
//  In-process git (SwiftGitX + libgit2) against throwaway repositories in the
//  temp directory: status / log / show / diff / add / commit / amend /
//  checkout / stash, pull (fast-forward, up-to-date, true merge, conflicts)
//  from a local bare "remote" over file://, and the agent worktree lifecycle
//  (add → commit → diff → merge → prune). No network, no real remotes.
//
//  Repositories are laid out by hand (HEAD + objects/ + refs/ + config) so the
//  tests depend on nothing but the code under test.
//

import XCTest
@testable import Ari

enum GitFixtures {
    /// Create an empty repository whose HEAD points at `refs/heads/main`.
    static func initRepo(at url: URL, bare: Bool = false, user: (String, String)? = ("Ari Tests", "tests@example.invalid"),
                         origin: URL? = nil) throws {
        let gitDir = bare ? url : url.appendingPathComponent(".git", isDirectory: true)
        for sub in ["objects/info", "objects/pack", "refs/heads", "refs/tags"] {
            try FileManager.default.createDirectory(at: gitDir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        var config = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = \(bare)\n\tlogallrefupdates = true\n"
        if let (name, email) = user {
            config += "[user]\n\tname = \(name)\n\temail = \(email)\n"
        }
        if let origin {
            config += "[remote \"origin\"]\n\turl = \(origin.absoluteString)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
        }
        try config.write(to: gitDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
    }

    static func write(_ rel: String, _ content: String, in repo: URL) throws {
        let url = repo.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    static func read(_ rel: String, in repo: URL) throws -> String {
        try String(contentsOf: repo.appendingPathComponent(rel), encoding: .utf8)
    }

    /// "[abcd1234] message" → "abcd1234"
    static func shortID(fromCommitOutput out: String) -> String {
        String(out.dropFirst().prefix(8))
    }
}

@MainActor
final class GitServiceTests: XCTestCase {

    private let git = GitService.shared
    private var root: URL!
    private var repo: URL!
    private var savedIdentity: (String, String) = ("", "")

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitServiceTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        repo = root.appendingPathComponent("repo", isDirectory: true)
        try GitFixtures.initRepo(at: repo)
        let id = GitIdentityStore.shared
        savedIdentity = (id.name, id.email)
        id.name = "Ari Tests"
        id.email = "tests@example.invalid"
    }

    override func tearDown() async throws {
        let id = GitIdentityStore.shared
        if id.name != savedIdentity.0 { id.name = savedIdentity.0 }
        if id.email != savedIdentity.1 { id.email = savedIdentity.1 }
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    @discardableResult
    private func commitFile(_ rel: String, _ content: String, _ message: String, in dir: URL? = nil) throws -> String {
        let d = dir ?? repo!
        try GitFixtures.write(rel, content, in: d)
        _ = try git.add(at: d, path: rel)
        return GitFixtures.shortID(fromCommitOutput: try git.commit(at: d, message: message, addAll: false, amend: false))
    }

    // MARK: - Local read/write ops

    func testStatusAddCommitLogShowAndDiff() throws {
        try GitFixtures.write("README.md", "# Hello\n", in: repo)
        XCTAssertTrue(try git.status(at: repo).hasSuffix("?? README.md"))
        XCTAssertEqual(try git.add(at: repo, path: "README.md"), "Staged: README.md")
        XCTAssertTrue(try git.status(at: repo).hasSuffix("A  README.md"))

        let out = try git.commit(at: repo, message: "Initial commit", addAll: false, amend: false)
        XCTAssertTrue(out.hasPrefix("["))
        XCTAssertTrue(out.hasSuffix("] Initial commit"))
        let first = GitFixtures.shortID(fromCommitOutput: out)
        XCTAssertEqual(try git.status(at: repo), "## main\nWorking tree clean.")

        try GitFixtures.write("README.md", "# Hello\nMore\n", in: repo)
        XCTAssertTrue(try git.status(at: repo).hasSuffix(" M README.md"))
        let wt = try git.diff(at: repo)
        XCTAssertTrue(wt.hasPrefix("<!-- GIT_DIFF_RESULT -->\n```diff\ndiff --git a/README.md b/README.md\n"), wt)
        XCTAssertTrue(wt.contains("\n+More\n"))
        XCTAssertEqual(try git.diff(at: repo, staged: true), "No changes.")
        XCTAssertEqual(try git.diff(at: repo, path: "other/"), "No changes.", "path filter excludes README")

        let second = try commitFile("README.md", "# Hello\nMore\n", "Add more")
        let log = try git.log(at: repo)
        XCTAssertEqual(log, "\(second) Add more\n\(first) Initial commit")
        XCTAssertEqual(try git.log(at: repo, limit: 1), "\(second) Add more")
        XCTAssertEqual(try git.log(at: repo, limit: 5, ref: first), "\(first) Initial commit")
        XCTAssertEqual(try git.log(at: repo, path: "README.md"), log)

        let show = try git.show(at: repo, ref: second)
        XCTAssertTrue(show.hasPrefix("commit \(second)"))
        XCTAssertTrue(show.contains("Author: Ari Tests <tests@example.invalid>"))
        XCTAssertTrue(show.contains("    Add more"))
        XCTAssertTrue(show.contains("[\(second) diff]\ndiff --git a/README.md b/README.md"))
        XCTAssertTrue(try git.show(at: repo, ref: "main").hasPrefix("commit \(second)"), "branch names resolve")
        XCTAssertTrue(try git.diff(at: repo, ref: second).contains("+More"), "ref diff is the commit vs its parent")
    }

    func testSymbolicAndShortRefsResolve() throws {
        let first = try commitFile("a.txt", "1\n", "one")
        let second = try commitFile("a.txt", "2\n", "two")
        XCTAssertTrue(try git.show(at: repo, ref: "HEAD").hasPrefix("commit \(second)"))
        XCTAssertTrue(try git.show(at: repo, ref: "HEAD~1").hasPrefix("commit \(first)"))
        XCTAssertTrue(try git.show(at: repo, ref: first).hasPrefix("commit \(first)"), "abbreviated SHAs resolve")
        XCTAssertEqual(try git.log(at: repo, limit: 10, ref: "HEAD~1"), "\(first) one")
        XCTAssertThrowsError(try git.show(at: repo, ref: "no-such-ref")) { error in
            XCTAssertEqual(error.localizedDescription, "Could not resolve ref 'no-such-ref' to a commit.")
        }
    }

    func testAddAllAndCommitAllAndAmend() throws {
        try commitFile("a.txt", "a", "base")
        try GitFixtures.write("b.txt", "b", in: repo)
        try GitFixtures.write("c.txt", "c", in: repo)
        XCTAssertEqual(try git.add(at: repo, path: "."), "Staged 2 path(s).")
        _ = try git.commit(at: repo, message: "b and c", addAll: false, amend: false)
        XCTAssertTrue(try git.status(at: repo).hasSuffix("Working tree clean."))

        try GitFixtures.write("a.txt", "a2", in: repo)
        let all = try git.commit(at: repo, message: "commit -a", addAll: true, amend: false)
        XCTAssertTrue(all.hasSuffix("] commit -a"))
        XCTAssertTrue(try git.status(at: repo).hasSuffix("Working tree clean."))

        try GitFixtures.write("d.txt", "d", in: repo)
        _ = try git.add(at: repo, path: "d.txt")
        let amended = try git.commit(at: repo, message: "commit -a, amended", addAll: false, amend: true)
        XCTAssertTrue(amended.hasPrefix("Amended HEAD → "))
        XCTAssertTrue(amended.hasSuffix(" — commit -a, amended"))
        let log = try git.log(at: repo).components(separatedBy: "\n")
        XCTAssertEqual(log.count, 3, "amend rewrites HEAD instead of adding a commit")
        XCTAssertTrue(log[0].hasSuffix(" commit -a, amended"))
        XCTAssertTrue(try git.show(at: repo, ref: "HEAD").contains("b/d.txt"), "staged file folded into the amended commit")
    }

    func testCommitNeedsAnIdentity() throws {
        let bare = root.appendingPathComponent("anon", isDirectory: true)
        try GitFixtures.initRepo(at: bare, user: nil)
        try GitFixtures.write("x", "x", in: bare)
        _ = try git.add(at: bare, path: "x")
        GitIdentityStore.shared.name = ""
        XCTAssertThrowsError(try git.commit(at: bare, message: "m", addAll: false, amend: false)) { error in
            XCTAssertEqual(error.localizedDescription, GitServiceError.identityNotSet.localizedDescription)
        }
        XCTAssertThrowsError(try git.stash(at: bare, action: "push", message: nil)) { error in
            XCTAssertEqual(error.localizedDescription, GitServiceError.identityNotSet.localizedDescription)
        }
        GitIdentityStore.shared.name = "Fallback Name"
        let out = try git.commit(at: bare, message: "with fallback identity", addAll: false, amend: false)
        XCTAssertTrue(out.hasSuffix("] with fallback identity"))
        let config = try GitFixtures.read(".git/config", in: bare)
        XCTAssertTrue(config.contains("Fallback Name"), "global identity is written into the repo config")
        XCTAssertTrue(try git.show(at: bare, ref: "main").contains("Author: Fallback Name <tests@example.invalid>"))
    }

    func testCheckoutBranchesAndDetachedCommits() throws {
        let first = try commitFile("f.txt", "one", "one")
        XCTAssertEqual(try git.checkout(at: repo, ref: "feature", createBranch: true), "Switched to a new branch 'feature'")
        XCTAssertTrue(try git.status(at: repo).hasPrefix("## feature\n"))
        try commitFile("f.txt", "two", "two")
        XCTAssertEqual(try git.checkout(at: repo, ref: "main", createBranch: false), "Switched to branch 'main'")
        XCTAssertEqual(try GitFixtures.read("f.txt", in: repo), "one")
        let detached = try git.checkout(at: repo, ref: first, createBranch: false)
        XCTAssertTrue(detached.hasPrefix("Note: switching to '\(first)' (detached HEAD at \(first))"))
        XCTAssertTrue(try git.status(at: repo).hasPrefix("## (detached HEAD)\n"))
        XCTAssertThrowsError(try git.checkout(at: repo, ref: "nope", createBranch: false))

        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try GitFixtures.initRepo(at: empty)
        XCTAssertThrowsError(try git.checkout(at: empty, ref: "x", createBranch: true)) { error in
            XCTAssertEqual(error.localizedDescription, "Cannot create branch — HEAD has no commit yet.")
        }
    }

    func testStashPushListApplyPopDrop() throws {
        try commitFile("s.txt", "base\n", "base")
        XCTAssertEqual(try git.stash(at: repo, action: "list", message: nil), "No stash entries.")
        XCTAssertEqual(try git.stash(at: repo, action: "push", message: nil), "No local changes to stash.")

        try GitFixtures.write("s.txt", "work in progress\n", in: repo)
        let pushed = try git.stash(at: repo, action: "push", message: "wip one")
        XCTAssertTrue(pushed.hasPrefix("Stashed ("))
        XCTAssertEqual(try GitFixtures.read("s.txt", in: repo), "base\n")
        let list = try git.stash(at: repo, action: "list", message: nil)
        XCTAssertTrue(list.hasPrefix("stash@{0}: "))
        XCTAssertTrue(list.contains("wip one"))

        XCTAssertEqual(try git.stash(at: repo, action: "apply", message: nil), "Applied most recent stash (left on stack).")
        XCTAssertEqual(try GitFixtures.read("s.txt", in: repo), "work in progress\n")
        try GitFixtures.write("s.txt", "base\n", in: repo)
        XCTAssertEqual(try git.stash(at: repo, action: "pop", message: nil), "Popped most recent stash.")
        XCTAssertEqual(try GitFixtures.read("s.txt", in: repo), "work in progress\n")
        XCTAssertEqual(try git.stash(at: repo, action: "pop", message: nil), "No stash entries to pop.")

        _ = try git.stash(at: repo, action: "push", message: nil)
        XCTAssertEqual(try git.stash(at: repo, action: "drop", message: nil), "Dropped most recent stash.")
        XCTAssertEqual(try git.stash(at: repo, action: "drop", message: nil), "No stash entries to drop.")
        XCTAssertEqual(try git.stash(at: repo, action: "apply", message: nil), "No stash entries to apply.")
        XCTAssertThrowsError(try git.stash(at: repo, action: "shelve", message: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("got 'shelve'"))
        }
    }

    func testOperationsOutsideARepositoryReportNotARepository() {
        let plain = root.appendingPathComponent("plain", isDirectory: true)
        try? FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        XCTAssertThrowsError(try git.status(at: plain)) { error in
            XCTAssertEqual(error.localizedDescription, GitServiceError.notARepository(plain).localizedDescription)
            XCTAssertTrue(error.localizedDescription.hasPrefix("Not a git repository:"))
        }
        for action in ["pop", "list", "apply", "drop", "push"] {
            XCTAssertThrowsError(try git.stash(at: plain, action: action, message: nil), action)
        }
        XCTAssertThrowsError(try git.listWorktrees(at: plain))
        XCTAssertThrowsError(try git.removeWorktree(at: plain, name: "x"))
        XCTAssertThrowsError(try git.mergeAgentBranch(at: plain, branchOrName: "ari/agent/x"))
    }

    func testErrorDescriptions() {
        XCTAssertTrue(GitServiceError.identityNotSet.localizedDescription.hasPrefix("Git identity not set."))
        XCTAssertEqual(GitServiceError.operationFailed("boom").localizedDescription, "boom")
        XCTAssertTrue(GitServiceError.branchHasNoUpstream.localizedDescription.contains("no upstream"))
        XCTAssertEqual(GitServiceError.alreadyUpToDate.localizedDescription, "Already up to date.")
        XCTAssertTrue(GitServiceError.sshOnIOS.localizedDescription.hasPrefix("SSH remotes can't authenticate on iOS"))
    }

    // MARK: - Remotes over file://

    func testPullFastForwardsMergesAndReportsConflictsFromALocalBareRemote() async throws {
        let remote = root.appendingPathComponent("remote.git", isDirectory: true)
        try GitFixtures.initRepo(at: remote, bare: true, user: nil)
        let remoteURL = "file://" + remote.path
        let config = try GitFixtures.read(".git/config", in: repo)
            + "[remote \"origin\"]\n\turl = \(remoteURL)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
        try config.write(to: repo.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)

        try commitFile("shared.txt", "line one\n", "one")
        try GitService.runPushOnAnonymousRemote(workdir: repo, authedURL: remoteURL, branch: "main", force: false)

        // A second clone that starts at the same commit.
        let clone = root.appendingPathComponent("clone", isDirectory: true)
        try FileManager.default.copyItem(at: repo, to: clone)

        let two = try commitFile("shared.txt", "line one\nline two\n", "two")
        try GitService.runPushOnAnonymousRemote(workdir: repo, authedURL: remoteURL, branch: "main", force: false)

        let ff = try await git.pull(at: clone, remoteName: nil, branch: nil, rebase: false)
        XCTAssertEqual(ff, "Fast-forwarded main → \(two).")
        XCTAssertEqual(try GitFixtures.read("shared.txt", in: clone), "line one\nline two\n")
        let again = try await git.pull(at: clone, remoteName: "origin", branch: "main", rebase: false)
        XCTAssertEqual(again, "Already up to date with origin/main.")
        let rebase = try await git.pull(at: clone, remoteName: nil, branch: nil, rebase: true)
        XCTAssertTrue(rebase.hasPrefix("[git_pull] Fetched from origin. Rebase isn't wired"))

        // Diverge on different files → a real merge commit.
        try commitFile("clone-only.txt", "c\n", "clone work", in: clone)
        try commitFile("origin-only.txt", "o\n", "origin work")
        try GitService.runPushOnAnonymousRemote(workdir: repo, authedURL: remoteURL, branch: "main", force: false)
        let merged = try await git.pull(at: clone, remoteName: nil, branch: nil, rebase: false)
        XCTAssertTrue(merged.hasPrefix("Merged origin/main → "), merged)
        XCTAssertEqual(try GitFixtures.read("origin-only.txt", in: clone), "o\n")
        XCTAssertTrue(try git.log(at: clone, limit: 1).hasSuffix("Merge remote-tracking branch 'origin/main'"))

        // Both sides edit the same line → conflicts are left for the user.
        try commitFile("shared.txt", "CLONE\n", "clone edit", in: clone)
        try commitFile("shared.txt", "ORIGIN\n", "origin edit")
        try GitService.runPushOnAnonymousRemote(workdir: repo, authedURL: remoteURL, branch: "main", force: false)
        let conflicted = try await git.pull(at: clone, remoteName: nil, branch: nil, rebase: false)
        XCTAssertTrue(conflicted.hasPrefix("Merge produced conflicts in the working tree."), conflicted)
        XCTAssertTrue(try GitFixtures.read("shared.txt", in: clone).contains("<<<<<<<"))

        // Pushing a branch that does not exist locally fails loudly.
        XCTAssertThrowsError(try GitService.runPushOnAnonymousRemote(workdir: clone, authedURL: remoteURL, branch: "nope", force: false))
    }

    func testPushAndPullRemoteValidation() async throws {
        try commitFile("a", "a", "a")
        do {
            _ = try await git.push(at: repo, remoteName: nil, branch: nil, force: false)
            XCTFail("push without a remote")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Remote 'origin' not found.")
        }
        do {
            _ = try await git.pull(at: repo, remoteName: "upstream", branch: nil, rebase: false)
            XCTFail("pull without a remote")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Remote 'upstream' not found.")
        }

        let config = try GitFixtures.read(".git/config", in: repo)
        try (config + "[remote \"origin\"]\n\turl = git@github.com:example/repo.git\n").write(
            to: repo.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        do {
            _ = try await git.push(at: repo, remoteName: "origin", branch: "main", force: false)
            XCTFail("ssh push on iOS")
        } catch {
            XCTAssertEqual(error.localizedDescription, GitServiceError.sshOnIOS.localizedDescription)
        }
        do {
            _ = try await git.pull(at: repo, remoteName: "origin", branch: "main", rebase: false)
            XCTFail("ssh pull on iOS")
        } catch {
            XCTAssertEqual(error.localizedDescription, GitServiceError.sshOnIOS.localizedDescription)
        }
    }

    // MARK: - Agent worktrees

    func testWorktreeLifecycleFastForwardMerge() throws {
        try commitFile("app.swift", "let v = 1\n", "base")
        let created = try git.addWorktree(at: repo, name: "Fix bug #12!")
        XCTAssertEqual(created.name, "Fix-bug--12")
        XCTAssertEqual(created.branch, "ari/agent/Fix-bug--12")
        XCTAssertEqual(created.baseRef, "HEAD")
        XCTAssertEqual(try GitFixtures.read("app.swift", in: created.path), "let v = 1\n")
        XCTAssertTrue(git.isAriWorktreePath(created.path, workdir: repo))
        XCTAssertFalse(git.isAriWorktreePath(repo, workdir: repo))

        let listed = try git.listAriWorktrees(at: repo)
        XCTAssertEqual(listed.map(\.name), ["Fix-bug--12"])
        XCTAssertEqual(listed.first?.branch, "ari/agent/Fix-bug--12")

        XCTAssertThrowsError(try git.addWorktree(at: repo, name: "Fix bug #12!")) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("Worktree path already exists"))
        }

        try commitFile("app.swift", "let v = 2\n", "agent change", in: created.path)
        let diff = try git.worktreeDiff(at: repo, branchOrName: "Fix-bug--12")
        XCTAssertTrue(diff.hasPrefix("worktree_diff branch=ari/agent/Fix-bug--12 base=HEAD"))
        XCTAssertTrue(diff.contains("agent change"))
        XCTAssertTrue(diff.contains("-let v = 1\n+let v = 2"), diff)
        let byBranch = try git.worktreeDiff(at: repo, branchOrName: "ari/agent/Fix-bug--12", baseRef: "main")
        XCTAssertTrue(byBranch.contains("base=main"))
        XCTAssertThrowsError(try git.worktreeDiff(at: repo, branchOrName: "   "))

        let merged = try git.mergeAgentBranch(at: repo, branchOrName: "Fix-bug--12")
        XCTAssertTrue(merged.hasPrefix("Fast-forwarded main → ari/agent/Fix-bug--12"), merged)
        XCTAssertEqual(try GitFixtures.read("app.swift", in: repo), "let v = 2\n")
        XCTAssertEqual(try git.mergeAgentBranch(at: repo, branchOrName: "Fix-bug--12"), "Already up to date with ari/agent/Fix-bug--12.")

        let removed = try git.removeWorktree(at: repo, name: "Fix-bug--12")
        XCTAssertTrue(removed.hasPrefix("Removed worktree 'Fix-bug--12' at "))
        XCTAssertTrue(removed.hasSuffix("Deleted local branch 'ari/agent/Fix-bug--12'."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path.path))
        XCTAssertTrue(try git.listAriWorktrees(at: repo).isEmpty)
        XCTAssertThrowsError(try git.removeWorktree(at: repo, name: "Fix-bug--12"))
    }

    func testWorktreeMergeOfDivergedBranchCreatesMergeCommit() throws {
        try commitFile("a.txt", "a\n", "base")
        let wt = try git.addWorktree(at: repo, name: "wt", branch: "feature/agent", baseRef: "main")
        // An implement sub-agent's branch is always a private ari/agent/* one, whatever name was asked for.
        XCTAssertEqual(wt.branch, "ari/agent/feature/agent")
        XCTAssertEqual(wt.baseRef, "main")
        try commitFile("agent.txt", "agent\n", "agent work", in: wt.path)
        try commitFile("main.txt", "main\n", "main work")

        XCTAssertThrowsError(try git.mergeAgentBranch(at: wt.path, branchOrName: "main")) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("Refuse to merge while cwd is a linked worktree"))
        }
        let merged = try git.mergeAgentBranch(at: repo, branchOrName: "ari/agent/feature/agent", message: "Integrate agent")
        XCTAssertTrue(merged.hasPrefix("Merged 'ari/agent/feature/agent' into HEAD → "), merged)
        XCTAssertEqual(try GitFixtures.read("agent.txt", in: repo), "agent\n")
        XCTAssertTrue(try git.log(at: repo, limit: 1).hasSuffix(" Integrate agent"))
        XCTAssertThrowsError(try git.mergeAgentBranch(at: repo, branchOrName: "ari/agent/missing"))

        _ = try git.removeWorktree(at: repo, name: "wt")
    }

    func testWorktreeCreationFailures() throws {
        XCTAssertThrowsError(try git.addWorktree(at: repo, name: "early")) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("HEAD has no commit"), error.localizedDescription)
        }
        try commitFile("a", "a", "a")
        XCTAssertThrowsError(try git.addWorktree(at: repo, name: "bad-base", baseRef: "nope")) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("Could not resolve base ref 'nope'"))
        }
        // An unsafe branch name falls back to the agent default.
        let safe = try git.addWorktree(at: repo, name: "x", branch: "../../evil")
        XCTAssertEqual(safe.branch, "ari/agent/x")
        let blank = try git.addWorktree(at: repo, name: "  !!  ")
        XCTAssertEqual(blank.name.count, 8, "an empty sanitised name becomes a short random id")
        _ = try git.removeWorktree(at: repo, name: safe.name)
        _ = try git.removeWorktree(at: repo, name: blank.name)
    }
}

// MARK: - Git tools through the Code Session

final class CodeSessionGitToolTests: CodeSessionManagerTestCase {

    private var savedIdentity: (String, String) = ("", "")

    override func setUp() async throws {
        try await super.setUp()
        try GitFixtures.initRepo(at: workspace)
        let id = GitIdentityStore.shared
        savedIdentity = (id.name, id.email)
        id.name = "Ari Tests"
        id.email = "tests@example.invalid"
    }

    override func tearDown() async throws {
        let id = GitIdentityStore.shared
        if id.name != savedIdentity.0 { id.name = savedIdentity.0 }
        if id.email != savedIdentity.1 { id.email = savedIdentity.1 }
        try await super.tearDown()
    }

    func testGitToolsDriveTheRepositoryAndWrapFailures() async throws {
        try put("main.swift", "print(1)\n")
        let r1 = try await run("git_status")
        XCTAssertTrue(r1.hasSuffix("?? main.swift"))
        let r2 = try await run("git_add", ["path": "main.swift"])
        XCTAssertEqual(r2, "Staged: main.swift")
        let commit = try await run("git_commit", ["message": "init"])
        XCTAssertTrue(commit.hasSuffix("] init"))
        let sha = GitFixtures.shortID(fromCommitOutput: commit)
        let r3 = try await run("git_log", ["limit": "5"])
        XCTAssertEqual(r3, "\(sha) init")
        let r4 = try await run("git_show", ["ref": sha])
        XCTAssertTrue(r4.hasPrefix("commit \(sha)"))

        try put("main.swift", "print(2)\n")
        let r5 = try await run("git_diff")
        XCTAssertTrue(r5.contains("+print(2)"))
        let r6 = try await run("git_commit", ["message": "amend", "amend": "true", "add_all": "true"])
        XCTAssertTrue(r6.hasPrefix("Amended HEAD"))
        let r7 = try await run("git_stash", ["action": "list"])
        XCTAssertEqual(r7, "No stash entries.")
        let r8 = try await run("git_checkout", ["ref": "dev", "create_branch": "true"])
        XCTAssertEqual(r8, "Switched to a new branch 'dev'")

        // Library failures come back as text the model can read, not thrown errors.
        let r9 = try await run("git_show", ["ref": "nope"])
        XCTAssertTrue(r9.hasPrefix("[git_show failed] Could not resolve ref 'nope'"))
        let r10 = try await run("git_checkout", ["ref": "nope"])
        XCTAssertTrue(r10.hasPrefix("[git_checkout failed]"))
        let r11 = try await run("git_stash", ["action": "bogus"])
        XCTAssertTrue(r11.hasPrefix("[git_stash failed]"))
        let r12 = try await run("git_push")
        XCTAssertEqual(r12, "[git_push failed] Remote 'origin' not found.")
        let r13 = try await run("git_pull")
        XCTAssertEqual(r13, "[git_pull failed] Remote 'origin' not found.")
        let r14 = try await run("git_add", ["path": "missing.txt"])
        XCTAssertTrue(r14.hasPrefix("[git_add failed]"))

        try FileManager.default.removeItem(at: workspace.appendingPathComponent(".git"))
        let r15 = try await run("git_status")
        XCTAssertTrue(r15.hasPrefix("[git_status failed] Not a git repository"))
        let r16 = try await run("git_log")
        XCTAssertTrue(r16.hasPrefix("[git_log failed]"))
        let r17 = try await run("git_diff")
        XCTAssertTrue(r17.hasPrefix("[git_diff failed]"))
        let r18 = try await run("git_commit", ["message": "x"])
        XCTAssertTrue(r18.hasPrefix("[git_commit failed]"))
    }

    func testWorktreeToolsListDiffMergeAndPrune() async throws {
        try put("a.txt", "a\n")
        _ = try await run("git_add", ["path": "a.txt"])
        _ = try await run("git_commit", ["message": "base"])
        let r19 = try await run("worktree_list")
        XCTAssertEqual(r19, "No Ari agent worktrees under .ari/worktrees/.")

        let wt = try GitService.shared.addWorktree(at: workspace, name: "agent1")
        try GitFixtures.write("a.txt", "agent\n", in: wt.path)
        _ = try GitService.shared.add(at: wt.path, path: "a.txt")
        _ = try GitService.shared.commit(at: wt.path, message: "agent edit", addAll: false, amend: false)

        let list = try await run("worktree_list")
        XCTAssertTrue(list.hasPrefix("- agent1 branch=ari/agent/agent1\n  "), list)
        let r20 = try await run("worktree_diff", ["name": "agent1"])
        XCTAssertTrue(r20.contains("+agent"))
        let r21 = try await run("worktree_diff", ["name": "agent1", "base_ref": "nope"])
        XCTAssertTrue(r21.hasPrefix("[worktree_diff failed]"))

        // Inside the worktree the git tools target the worktree, and merging is refused.
        try await m.withIsolatedWorkspace(wt.path) {
            let r22 = try await run("git_status")
            XCTAssertTrue(r22.hasPrefix("## ari/agent/agent1\n"))
            let refused = await runError("worktree_merge", ["name": "agent1"])
            XCTAssertTrue(refused?.localizedDescription.hasPrefix("worktree_merge must run on the main workspace") == true)
        }

        let r23 = try await run("worktree_merge", ["branch": "ari/agent/agent1"])
        XCTAssertTrue(r23.hasPrefix("Fast-forwarded main"))
        XCTAssertEqual(try disk("a.txt"), "agent\n")
        let r24 = try await run("worktree_merge", ["name": "missing"])
        XCTAssertTrue(r24.hasPrefix("[worktree_merge failed]"))
        let r25 = try await run("worktree_prune", ["name": "agent1"])
        XCTAssertTrue(r25.hasPrefix("Removed worktree 'agent1'"))
        let pruneMissing = await runError("worktree_prune", ["id": "agent1", "force": "false"])
        XCTAssertNotNil(pruneMissing)
    }

    func testPruneOnDeactivateRemovesAgentWorktrees() async throws {
        try put("a.txt", "a\n")
        _ = try await run("git_add", ["path": "a.txt"])
        _ = try await run("git_commit", ["message": "base"])
        let wt = try GitService.shared.addWorktree(at: workspace, name: "leftover")
        let saved = UserDefaults.standard.object(forKey: SubAgentPreferences.pruneOnDeactivateKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: SubAgentPreferences.pruneOnDeactivateKey) }
            else { UserDefaults.standard.removeObject(forKey: SubAgentPreferences.pruneOnDeactivateKey) }
        }

        SubAgentPreferences.pruneOnDeactivate = false
        m.pruneAriWorktreesIfConfigured()
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt.path.path), "setting off: nothing pruned")

        SubAgentPreferences.pruneOnDeactivate = true
        m.pruneAriWorktreesIfConfigured()
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt.path.path))
        XCTAssertTrue(try GitService.shared.listAriWorktrees(at: workspace).isEmpty)
    }
}
