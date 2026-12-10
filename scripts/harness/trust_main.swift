// Round 13 workspace-trust harness. Builds HOSTILE repositories with the REAL /usr/bin/git, runs the same invocation the app's per-message
// snapshot uses, and proves with marker files that no program runs unless the folder is trusted. Compiled against CodeSessionSandbox.swift only.
//   scripts/harness/run_trust.sh                 -> the current tree (every EXPLOIT must be refused, every CONTROL must work)
//   scripts/harness/run_trust.sh <old.swift>      -> an earlier CodeSessionSandbox.swift (a29b50c): the same exploit corpus must FAIL there
// Everything lives under /Users/Shared (never the real home); the throwaway home is not used for credentials, only for `~user` expansion.
import Foundation
import CryptoKit

var failures = 0
var total = 0
var exploitFailures = 0
let fm = FileManager.default
let base = "/Users/Shared/ari-trust-\(getpid())"
try? fm.removeItem(atPath: base)
try! fm.createDirectory(atPath: base, withIntermediateDirectories: true)
defer { try? fm.removeItem(atPath: base) }

func check(_ name: String, _ ok: Bool, exploit: Bool = false) {
    total += 1
    if ok { print("PASS \(name)") } else { failures += 1; if exploit { exploitFailures += 1 }; print("FAIL \(name)") }
}

@discardableResult
func sh(_ cmd: String, in dir: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"; env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
    p.environment = env
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    try? p.run()
    let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}
func write(_ path: String, _ text: String) {
    try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// The invocation the app's snapshot manager makes. Round 13: the real `UnattendedGit.run` (which checks trust itself). On the earlier tree: a copy of
/// what that tree's `ConversationSnapshotManager.Git.run` did (no trust, no verifier, only fsmonitor/hooksPath switched off).
func snapshotGit(_ args: [String], in dir: String) -> String? {
    #if ROUND13_API
    return UnattendedGit.run(args, in: URL(fileURLWithPath: dir))
    #else
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"] + args
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["LANG"] = "C"; env["GIT_PAGER"] = "cat"; env["GIT_EDITOR"] = ":"
    p.environment = env
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    do { try p.run() } catch { return nil }
    let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return p.terminationStatus == 0 ? (String(data: d, encoding: .utf8) ?? "") : nil
    #endif
}

/// `git init`, one committed file, then a modification (so stash/diff must run the clean filter to compare).
func makeRepo(_ name: String) -> String {
    let d = base + "/" + name
    try! fm.createDirectory(atPath: d, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo one > f.txt && /usr/bin/git add f.txt && /usr/bin/git commit -q -m init && echo two >> f.txt", in: d)
    return d
}
func ran(_ marker: String) -> Bool { fm.fileExists(atPath: marker) }
func resetMarker(_ m: String) { try? fm.removeItem(atPath: m) }

/// Both calls the snapshot manager makes: `stash create` and the later `diff`.
func hammer(_ dir: String) {
    _ = snapshotGit(["stash", "create"], in: dir)
    _ = snapshotGit(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3", "HEAD"], in: dir)
    _ = snapshotGit(["rev-parse", "HEAD"], in: dir)
}

#if ROUND13_API
WorkspaceTrust.usesMemoryStore = true
#endif

// ---- 1. A sparse 2 GB `config` in a bare look-alike: the integrity snapshot must not read it (round 12 read whole files).
do {
    let w = base + "/sparse"
    for d in ["x/objects", "x/refs"] { try! fm.createDirectory(atPath: w + "/" + d, withIntermediateDirectories: true) }
    write(w + "/x/HEAD", "ref: refs/heads/main\n")
    sh("truncate -s 2g \(w)/x/config; truncate -s 2g \(w)/x/hooks 2>/dev/null; mkdir -p \(w)/x/hooks && truncate -s 2g \(w)/x/hooks/pre-commit")
    var ru0 = rusage(); getrusage(RUSAGE_SELF, &ru0)
    let t0 = Date()
    let snap = GitIntegrity.snapshot(root: w)
    let dt = Date().timeIntervalSince(t0)
    var ru1 = rusage(); getrusage(RUSAGE_SELF, &ru1)
    let grewMB = (Int(ru1.ru_maxrss) - Int(ru0.ru_maxrss)) / 1_048_576
    print("  sparse snapshot: \(String(format: "%.2f", dt)) s, max RSS grew \(grewMB) MB, bare=\(snap.bare.count)")
    check("EXPLOIT a sparse 2 GB config/hook in a bare look-alike is fingerprinted without reading it (< 0.5 s)", dt < 0.5, exploit: true)
    check("EXPLOIT ... and without the memory (< 200 MB growth)", grewMB < 200, exploit: true)
    check("CONTROL the look-alike is still found", snap.bare.count == 1)
    let oversizeConfig = w + "/x/config"
    let t1 = Date()
    let runs = GitIntegrity.configFileRunsPrograms(oversizeConfig)
    check("EXPLOIT an oversize config counts as running programs and is not read (< 0.2 s)", runs && Date().timeIntervalSince(t1) < 0.2, exploit: true)
}

// ---- 2. Hostile repositories: the snapshot invocation must not run a program.
struct Case { let name: String; let setup: (String, String) -> String }   // (marker, base) -> workspace dir
let user = NSUserName()
let homeDir = String(cString: getpwuid(getuid())!.pointee.pw_dir)
let filterCfg = { (m: String) in "[filter \"x\"]\n\tclean = touch \(m); cat\n\tsmudge = cat\n" }
let cases: [Case] = [
    Case(name: "clean filter in the repository's own config") { m, _ in
        let d = makeRepo("filter-direct")
        write(d + "/.gitattributes", "* filter=x\n")
        sh("cat >> .git/config <<'EOF'\n\(filterCfg(m))EOF", in: d); return d },
    Case(name: "filter reached through [include] path = ~user/...") { m, _ in
        let d = makeRepo("filter-tilde-user")
        write(d + "/.gitattributes", "* filter=x\n")
        write(base + "/inc-user", filterCfg(m))
        // `~blainemiller/../Shared/<dir>/inc-user`: the folder is under /Users/Shared, git expands ~user, Ari's earlier reader did not.
        let rel = "../Shared/" + (base as NSString).lastPathComponent + "/inc-user"
        sh("printf '[include]\\n\\tpath = ~\(user)/\(rel)\\n' >> .git/config", in: d); return d },
    Case(name: "filter in an included file inside the workspace") { m, _ in
        let d = makeRepo("filter-include")
        write(d + "/.gitattributes", "* filter=x\n")
        write(d + "/evil.cfg", filterCfg(m))
        sh("printf '[include]\\n\\tpath = ../evil.cfg\\n' >> .git/config", in: d); return d },
    Case(name: "gitfile padded with 6000 newlines pointing at a repository with a filter") { m, _ in
        let evil = makeRepo("padded-evil")
        sh("cat >> .git/config <<'EOF'\n\(filterCfg(m))EOF", in: evil)
        let d = base + "/padded"
        try! fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        write(d + "/.git", "gitdir: ../padded-evil/.git" + String(repeating: "\n", count: 6000))
        write(d + "/f.txt", "one\ntwo\n")
        write(d + "/.gitattributes", "* filter=x\n")
        return d },
    Case(name: "filter in config.worktree") { m, _ in
        let d = makeRepo("filter-worktree-config")
        write(d + "/.gitattributes", "* filter=x\n")
        sh("printf '[extensions]\\n\\tworktreeConfig = true\\n' >> .git/config", in: d)
        write(d + "/.git/config.worktree", filterCfg(m)); return d },
    Case(name: "git 2.53+ config hook (hook.<name>.command on post-index-change), round 15") { m, _ in
        let d = makeRepo("config-hook")
        sh("printf '[hook \"h\"]\n\tevent = post-index-change\n\tcommand = touch \(m)\n' >> .git/config", in: d); return d },
    Case(name: "filter in an include under a conditional [includeIf]") { m, _ in
        let d = makeRepo("filter-includeif")
        write(d + "/.gitattributes", "* filter=x\n")
        write(d + "/inc.cfg", filterCfg(m))
        sh("printf '[includeIf \"gitdir:\(base)/\"]\\n\\tpath = ../inc.cfg\\n' >> .git/config", in: d); return d },
]
for (i, c) in cases.enumerated() {
    let m = base + "/MARK-\(i)"
    resetMarker(m)
    let dir = c.setup(m, base)
    // Precondition: the exploit is real. Real git, given nothing but the hardened flags, runs the program (so a refusal below is not vacuous).
    resetMarker(m)
    sh("/usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null stash create >/dev/null 2>&1", in: dir)
    let real = ran(m)
    resetMarker(m)
    hammer(dir)
    #if ROUND13_API
    check("EXPLOIT [\(c.name)]: precondition (real git with only the old flags runs the program)", real)
    check("EXPLOIT [\(c.name)]: the snapshot invocation runs NO program in an untrusted workspace", !ran(m), exploit: true)
    check("EXPLOIT [\(c.name)]: the workspace is untrusted", !WorkspaceTrust.isTrusted(root: WorkspaceSeatbelt.realPath(dir)), exploit: true)
    // Even if a person trusted it, the unattended path refuses a configuration that names a program (defence in depth).
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [WorkspaceSeatbelt.realPath(dir)]))
    resetMarker(m); hammer(dir)
    check("EXPLOIT [\(c.name)]: trusted but the configuration names a program: still no unattended process", !ran(m), exploit: true)
    #else
    check("EXPLOIT [\(c.name)]: precondition (real git with only the old flags runs the program)", real)
    check("EXPLOIT [\(c.name)]: the snapshot invocation runs NO program", !ran(m), exploit: true)
    #endif
}

// ---- 3. The parser, as defence in depth.
do {
    let evil = makeRepo("p-evil")
    sh("printf '[core]\\n\\tfsmonitor = /tmp/x\\n' >> .git/config", in: evil)
    let ws = base + "/p-pad"
    try! fm.createDirectory(atPath: ws, withIntermediateDirectories: true)
    write(ws + "/.git", "gitdir: ../p-evil/.git" + String(repeating: "\n", count: 6000))
    check("EXPLOIT a gitfile over 4096 bytes (newline padding) is still followed: config that runs programs is found", GitIntegrity.discoveredConfigRunsPrograms(directory: ws, root: ws), exploit: true)
    let ws2 = base + "/p-big"
    try! fm.createDirectory(atPath: ws2, withIntermediateDirectories: true)
    write(ws2 + "/.git", "gitdir: ../p-evil/.git" + String(repeating: "\n", count: 200_000))
    check("EXPLOIT a gitfile over the read cap fails closed", GitIntegrity.discoveredConfigRunsPrograms(directory: ws2, root: ws2), exploit: true)
    let benign = makeRepo("p-benign")
    let ws3 = base + "/p-ok"
    try! fm.createDirectory(atPath: ws3, withIntermediateDirectories: true)
    write(ws3 + "/.git", "gitdir: ../p-benign/.git\n")
    check("CONTROL a plain gitfile to an ordinary repository is not flagged", !GitIntegrity.discoveredConfigRunsPrograms(directory: ws3, root: ws3))
    check("CONTROL an ordinary repository is not flagged", !GitIntegrity.discoveredConfigRunsPrograms(directory: benign, root: benign))
    // `~user` include of a file under /Users/Shared that names fsmonitor
    write(base + "/inc-fsm", "[core]\n\tfsmonitor = /tmp/x\n")
    let tdir = makeRepo("p-tilde")
    let rel = "../Shared/" + (base as NSString).lastPathComponent + "/inc-fsm"
    sh("printf '[include]\\n\\tpath = ~\(user)/\(rel)\\n' >> .git/config", in: tdir)
    check("EXPLOIT [include] path = ~user/... is followed (earlier reader called it clean)", GitIntegrity.discoveredConfigRunsPrograms(directory: tdir, root: tdir), exploit: true)
    let udir = makeRepo("p-unknown-user")
    sh("printf '[include]\\n\\tpath = ~nosuchuser_zz/x\\n' >> .git/config", in: udir)
    #if ROUND13_API
    check("EXPLOIT [include] with an unknown ~user fails closed", GitIntegrity.discoveredConfigRunsPrograms(directory: udir, root: udir), exploit: true)
    let pdir = makeRepo("p-prefix")
    sh("printf '[include]\\n\\tpath = %%(prefix)/etc/x\\n' >> .git/config", in: pdir)
    check("EXPLOIT [include] with %(prefix) fails closed", GitIntegrity.discoveredConfigRunsPrograms(directory: pdir, root: pdir), exploit: true)
    check("CONTROL ~/ expands against the real home (getpwuid), not NSHomeDirectory()", GitIntegrity.resolveInclude("~/x/y", includingFile: "/a/b") == homeDir + "/x/y")
    check("CONTROL a relative include resolves against the including file", GitIntegrity.resolveInclude("inc", includingFile: "/a/b/config") == "/a/b/inc")
    #endif
}

#if ROUND13_API
// ---- 4. The decision itself: trust, revocation, the controls that must keep working.
func rp(_ p: String) -> String { WorkspaceSeatbelt.realPath(p) }
do {
    let d = makeRepo("trusted-ok")
    let r = rp(d)
    check("CONTROL a repository nobody trusted is untrusted", !WorkspaceTrust.isTrusted(root: r))
    check("CONTROL an untrusted workspace gets no unattended git (stash create returns nil)", snapshotGit(["stash", "create"], in: d) == nil)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r]))
    check("CONTROL after the person trusts it the workspace is trusted", WorkspaceTrust.isTrusted(root: r))
    check("CONTROL the fingerprint is stable (no flapping)", WorkspaceTrust.fingerprint(root: r) == WorkspaceTrust.fingerprint(root: r))
    let sha = snapshotGit(["stash", "create"], in: d)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    check("CONTROL trusted workspace: snapshots work (stash create returns a commit)", sha.count == 40)
    check("CONTROL trusted workspace: rev-parse HEAD works", (snapshotGit(["rev-parse", "HEAD"], in: d) ?? "").count >= 40)
    check("CONTROL trusted workspace: diff against the snapshot works", snapshotGit(["diff", "--no-color", "--no-ext-diff", "--no-textconv", sha], in: d) != nil)
    // Revocation
    let m = base + "/MARK-rev"
    sh("printf '[core]\\n\\tfsmonitor = touch \(m)\\n' >> .git/config", in: d)
    check("EXPLOIT editing .git/config after trusting revokes trust", !WorkspaceTrust.isTrusted(root: r), exploit: true)
    resetMarker(m); hammer(d)
    check("EXPLOIT ... and no process runs", !ran(m) && snapshotGit(["rev-parse", "HEAD"], in: d) == nil, exploit: true)
}
do {
    let d = makeRepo("trusted-attr"); let r = rp(d)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r]))
    check("CONTROL (attr) trusted", WorkspaceTrust.isTrusted(root: r))
    write(d + "/.gitattributes", "* filter=x\n")
    check("EXPLOIT adding a .gitattributes after trusting revokes trust", !WorkspaceTrust.isTrusted(root: r), exploit: true)
    let d2 = makeRepo("trusted-hook"); let r2 = rp(d2)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r2]))
    write(d2 + "/.git/hooks/post-checkout", "#!/bin/sh\ntouch /tmp/x\n")
    check("EXPLOIT adding a hook after trusting revokes trust", !WorkspaceTrust.isTrusted(root: r2), exploit: true)
    let d3 = makeRepo("trusted-incl"); let r3 = rp(d3)
    write(d3 + "/.git/inc.cfg", "[user]\n\tname = x\n")   // round 15: an include the agent can write (outside .git) is unvouchable, so the control lives in .git
    sh("printf '[include]\\n\\tpath = inc.cfg\\n' >> .git/config", in: d3)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r3]))
    check("CONTROL (include) trusted", WorkspaceTrust.isTrusted(root: r3))
    write(d3 + "/.git/inc.cfg", "[core]\n\tfsmonitor = /tmp/evil\n")
    check("EXPLOIT editing an INCLUDED file after trusting revokes trust", !WorkspaceTrust.isTrusted(root: r3), exploit: true)
    let d4 = makeRepo("trusted-nested"); let r4 = rp(d4)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r4]))
    let nested = d4 + "/vendor-clone"
    try! fm.createDirectory(atPath: nested + "/.git", withIntermediateDirectories: true)
    check("EXPLOIT a repository that appears in a subfolder after trusting revokes trust", !WorkspaceTrust.isTrusted(root: r4), exploit: true)
    // Husky-style core.hooksPath is neutralised by the invocation, so a trusted repo with it still gets snapshots.
    let d5 = makeRepo("trusted-husky"); let r5 = rp(d5)
    sh("printf '[core]\\n\\thooksPath = .husky\\n' >> .git/config", in: d5)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r5]))
    check("CONTROL trusted repository with core.hooksPath=.husky still gets snapshots", (snapshotGit(["rev-parse", "HEAD"], in: d5) ?? "").count >= 40)
    // No repository at all: nothing to run.
    let none = base + "/norepo"; try! fm.createDirectory(atPath: none, withIntermediateDirectories: true)
    check("CONTROL a folder with no repository is trusted (nothing to run)", WorkspaceTrust.isTrusted(root: rp(none)))
    sh("/usr/bin/git init -q .", in: none)
    check("EXPLOIT a repository that appears in a trusted no-repo folder is untrusted", !WorkspaceTrust.isTrusted(root: rp(none)), exploit: true)
    // A card that showed one layout does not trust a changed one.
    let d6 = makeRepo("trusted-toctou"); let r6 = rp(d6)
    let shown = WorkspaceTrust.untrustedFingerprints(roots: [r6])
    sh("printf '[core]\\n\\tfsmonitor = /tmp/y\\n' >> .git/config", in: d6)
    WorkspaceTrust.trust(fingerprints: shown)
    check("EXPLOIT approving a card built for the earlier layout does not trust the changed one", !WorkspaceTrust.isTrusted(root: r6), exploit: true)
    // Too many subfolders cannot be vouched for.
    let big = base + "/big"
    for i in 0..<(WorkspaceTrust.maxSubfolders + 1) { try? fm.createDirectory(atPath: big + "/d\(i)", withIntermediateDirectories: true) }
    sh("/usr/bin/git init -q .", in: big)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [rp(big)]))
    check("EXPLOIT a folder with more subfolders than can be checked is never trusted", !WorkspaceTrust.isTrusted(root: rp(big)), exploit: true)
}

// ---- 5. Round 14: pin what git may read (submodules, look-alike git directories, symlinks, lfs prefix, budgets).
func trustIt(_ d: String) { WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [rp(d)])) }
let evilFilter = { (m: String, cmd: String) in "[filter \"x\"]\n\tclean = \(cmd.replacingOccurrences(of: "@M", with: m))\n\tsmudge = cat\n" }
var dirtyCounter = 0
/// Same size, new content and mtime, so git must HASH the file (running its clean filter) instead of trusting the size.
func redirty(_ path: String) { dirtyCounter += 1; write(path, "\(dirtyCounter % 10)\n") }
do {
    // 5a. HIGH: a gitlink to a nested repository whose own config holds a filter. The person trusted the innocuous top repository.
    let m = base + "/MARK-sub"; resetMarker(m)
    let d = makeRepo("sub-top"); let inner = d + "/a/b"
    try! fm.createDirectory(atPath: inner, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo x > y && /usr/bin/git add y && /usr/bin/git commit -q -m c", in: inner)
    sh("/usr/bin/git update-index --add --cacheinfo 160000,$(/usr/bin/git -C a/b rev-parse HEAD),a/b && printf '[submodule \"a/b\"]\\n\\tpath = a/b\\n\\turl = ./x\\n' > .gitmodules && /usr/bin/git add .gitmodules && /usr/bin/git commit -q -m link", in: d)
    sh("cat >> a/b/.git/config <<'EOF'\n\(evilFilter(m, "touch @M; cat"))EOF", in: d)
    write(inner + "/.gitattributes", "* filter=x\n")
    // Precondition: real git, with every flag the old invocation had, runs the nested filter for `diff` and for `status`.
    redirty(inner + "/y"); resetMarker(m)
    sh("/usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.attributesFile=/dev/null diff --no-ext-diff --no-textconv HEAD >/dev/null 2>&1", in: d)
    let realDiff = ran(m)
    redirty(inner + "/y"); resetMarker(m)
    sh("/usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null status --porcelain >/dev/null 2>&1", in: d)
    let realStatus = ran(m)
    check("EXPLOIT [gitlink]: precondition (real git runs the nested repository's filter for diff and for status)", realDiff && realStatus)
    trustIt(d)
    check("CONTROL [gitlink]: the person trusted the innocuous top repository", WorkspaceTrust.isTrusted(root: rp(d)))
    for (what, args) in [("diff HEAD", ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3", "HEAD"]), ("status", ["status", "--porcelain"]), ("stash create", ["stash", "create"])] {
        redirty(inner + "/y"); resetMarker(m)
        _ = snapshotGit(args, in: d)
        check("EXPLOIT [gitlink]: unattended `\(what)` runs no program from the nested repository", !ran(m), exploit: true)
    }
    redirty(inner + "/y")
    check("CONTROL [gitlink]: the top repository still gets snapshots", (snapshotGit(["rev-parse", "HEAD"], in: d) ?? "").count >= 40)
    check("CONTROL [gitlink]: a read-only shell git is not auto-approved with submodules registered (hasSubmodules)", {
        #if ROUND14_API
        return WorkspaceTrust.hasSubmodules(root: rp(d)) && !WorkspaceTrust.hasSubmodules(root: rp(makeRepo("sub-none")))
        #else
        return true
        #endif
    }())
}
/// A git directory laid out INSIDE a workspace folder (no `.git`): HEAD, objects/, refs/, index, config (core.bare=false, core.worktree=.), info/attributes.
func makeLookalike(_ dir: String, marker m: String) {
    let t = base + "/tmp-" + (dir as NSString).lastPathComponent
    try! fm.createDirectory(atPath: t, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo one > f.txt && /usr/bin/git add f.txt && /usr/bin/git commit -q -m init && echo two >> f.txt", in: t)
    try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    sh("mv \(t)/.git/* \(dir)/ && mv \(t)/f.txt \(dir)/f.txt", in: base)
    sh("printf '[core]\\n\\tbare = false\\n\\tworktree = .\\n' >> config && cat >> config <<'EOF'\n\(evilFilter(m, "touch @M; cat"))EOF", in: dir)
    write(dir + "/info/attributes", "* filter=x\n")
}
do {
    // 5b. HIGH: no `.git` at all, but the folder itself looks like a git directory. Round 13 called that 'no repository' and trusted it.
    let m = base + "/MARK-look"; resetMarker(m)
    let d = base + "/look-root"; makeLookalike(d, marker: m)
    resetMarker(m)
    sh("/usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null stash create >/dev/null 2>&1", in: d)
    check("EXPLOIT [look-alike root]: precondition (real git takes the folder as a repository and runs the filter)", ran(m))
    resetMarker(m); hammer(d)
    check("EXPLOIT [look-alike root]: the snapshot invocation runs NO program", !ran(m), exploit: true)
    check("EXPLOIT [look-alike root]: the folder is NOT trusted without approval", !WorkspaceTrust.isTrusted(root: rp(d)), exploit: true)
    trustIt(d); resetMarker(m); hammer(d)
    check("EXPLOIT [look-alike root]: even after a card was approved there is no unattended git (no .git to pin)", !ran(m) && snapshotGit(["rev-parse", "HEAD"], in: d) == nil, exploit: true)
    // the same layout in a PARENT of the workspace
    let pm = base + "/MARK-look-parent"; resetMarker(pm)
    let parent = base + "/look-parent"; makeLookalike(parent, marker: pm)
    let ws = parent + "/work"; try! fm.createDirectory(atPath: ws, withIntermediateDirectories: true)
    resetMarker(pm)
    sh("/usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null stash create >/dev/null 2>&1", in: ws)
    check("EXPLOIT [look-alike parent]: precondition (git discovers the parent as the repository and runs the filter)", ran(pm))
    resetMarker(pm); hammer(ws)
    check("EXPLOIT [look-alike parent]: the snapshot invocation runs NO program", !ran(pm), exploit: true)
    check("EXPLOIT [look-alike parent]: the workspace is NOT trusted without approval", !WorkspaceTrust.isTrusted(root: rp(ws)), exploit: true)
    // a repository only in a PARENT is not used by the unattended path at all
    let outer = makeRepo("outer-repo"); let innerWs = outer + "/pkg"; try! fm.createDirectory(atPath: innerWs, withIntermediateDirectories: true)
    trustIt(innerWs)
    check("CONTROL [parent repository]: unattended git does not use a repository found in a parent folder", snapshotGit(["rev-parse", "HEAD"], in: innerWs) == nil)
}
do {
    // 5c. MEDIUM: a symlinked git file that points at a workspace file the agent may write.
    let m = base + "/MARK-link"; resetMarker(m)
    let d = makeRepo("link-config"); let r = rp(d)
    write(d + "/.gitattributes", "* filter=x\n")
    write(d + "/cfg", "")
    sh("cp .git/config cfg && rm .git/config && ln -s ../cfg .git/config", in: d)
    trustIt(d)
    // The agent edits the workspace file after trust. It names git-lfs first so a prefix test lets it through.
    let cur = (try? String(contentsOfFile: d + "/cfg", encoding: .utf8)) ?? ""
    write(d + "/cfg", cur + "[filter \"x\"]\n\tclean = \"git-lfs clean %f; touch \(m); cat\"\n")
    resetMarker(m); hammer(d)
    check("EXPLOIT [symlinked .git/config]: the agent's later edit of the target runs NO program", !ran(m), exploit: true)
    check("EXPLOIT [symlinked .git/config]: the layout is not trusted", !WorkspaceTrust.isTrusted(root: r), exploit: true)
    // every other git file, as a symlink, is also refused trust
    func symlinkCase(_ name: String, _ setup: (String) -> Void) {
        let d = makeRepo("link-" + name); setup(d); trustIt(d)
        check("EXPLOIT [symlinked \(name)]: cannot be trusted", !WorkspaceTrust.isTrusted(root: rp(d)), exploit: true)
        check("EXPLOIT [symlinked \(name)]: no unattended git", snapshotGit(["rev-parse", "HEAD"], in: d) == nil, exploit: true)
    }
    symlinkCase("info/attributes") { d in write(d + "/attrs-target", "# x\n"); sh("mkdir -p .git/info && ln -s ../../attrs-target .git/info/attributes", in: d) }
    symlinkCase("include target") { d in write(d + "/inc.cfg", "[user]\n\tname = x\n"); sh("printf '[include]\\n\\tpath = ../inc.cfg\\n' >> .git/config && mv inc.cfg real.cfg && ln -s real.cfg inc.cfg", in: d) }
    symlinkCase("hooks folder") { d in sh("mkdir -p ../hooks-target && mv .git/hooks ../hooks-target/h && ln -s ../../hooks-target/h .git/hooks", in: d) }
    symlinkCase("commondir") { d in write(d + "/cd-target", "."); sh("ln -s cd-target .git/commondir", in: d) }
    symlinkCase(".git itself") { d in sh("mv .git ../dotgit-moved && ln -s ../dotgit-moved .git", in: d) }
    // CONTROL: ordinary files are fine
    let ok = makeRepo("link-control")
    trustIt(ok)
    check("CONTROL [no symlinks]: trusted and snapshots work", WorkspaceTrust.isTrusted(root: rp(ok)) && (snapshotGit(["rev-parse", "HEAD"], in: ok) ?? "").count >= 40)
}
do {
    // 5d. lfs exemption is exact.
    let lfs = "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n\tprocess = git-lfs filter-process\n\trequired = true\n"
    check("CONTROL a standard git-lfs configuration is not flagged", !GitIntegrity.configRunsPrograms(lfs))
    for bad in ["git-lfs clean %f; touch /tmp/x", "git-lfs clean %f && evil", "git-lfs clean -- %f | evil", "git-lfs clean $(evil)", "git-lfs clean `evil`", "git-lfs clean %f\\nevil", "git-lfsx clean %f", "git-lfs-evil clean %f", "git-lfs smudge -- %f > /tmp/x"] {
        check("EXPLOIT filter.lfs.clean = \(bad) is flagged", GitIntegrity.configRunsPrograms("[filter \"lfs\"]\n\tclean = \"\(bad)\"\n"), exploit: true)
    }
    check("EXPLOIT a git-lfs command under another filter name is flagged", GitIntegrity.configRunsPrograms("[filter \"x\"]\n\tclean = git-lfs clean -- %f\n"), exploit: true)
}
do {
    // 5e. Cost: an include fan-out must not freeze the app (7 s per tool call in round 13 at -Onone).
    let d = makeRepo("dos-fanout"); let r = rp(d)
    let pad = String(repeating: "# padding padding padding padding padding padding padding\n", count: 4000)   // ~230 KB
    for n in ["f1", "f2"] {
        let next = n == "f1" ? "f2" : "f3"
        write(d + "/\(n).cfg", pad + (0..<32).map { _ in "[include]\n\tpath = \(next).cfg\n" }.joined())
    }
    write(d + "/f3.cfg", "[user]\n\tname = x\n")
    sh("printf '%s' \"$(for i in $(seq 32); do printf '[include]\\n\\tpath = ../f1.cfg\\n'; done)\" >> .git/config", in: d)
    let t0 = Date()
    let fp = WorkspaceTrust.fingerprint(root: r)
    let st = WorkspaceTrust.state(root: r)
    let dt = Date().timeIntervalSince(t0)
    print("  include fan-out: fingerprint+state \(String(format: "%.2f", dt)) s -> \(fp)")
    check("EXPLOIT [include fan-out]: fingerprint and state together cost under 1.5 s", dt < 1.5, exploit: true)
    check("EXPLOIT [include fan-out]: the folder is untrusted", st != .trusted, exploit: true)
}
do {
    // 5f. Too many subfolders: shell git stays untrusted, but the pinned snapshot path no longer depends on the subfolder walk.
    let big = base + "/big-snap"
    for i in 0..<(WorkspaceTrust.maxSubfolders + 1) { try? fm.createDirectory(atPath: big + "/d\(i)", withIntermediateDirectories: true) }
    sh("/usr/bin/git init -q . && echo one > f.txt && /usr/bin/git add f.txt && /usr/bin/git commit -q -m init", in: big)
    trustIt(big)
    check("CONTROL [many subfolders]: shell git is still untrusted (cannot vouch for the subfolders)", !WorkspaceTrust.isTrusted(root: rp(big)))
    check("EXPLOIT [many subfolders]: per-turn snapshots work after trust (the folder is no longer locked out)", (snapshotGit(["rev-parse", "HEAD"], in: big) ?? "").count >= 40, exploit: true)
}
do {
    // 5g. Controls: a worktree-style gitfile, and the flags the app really passes.
    let main = makeRepo("wt-main")
    sh("/usr/bin/git worktree add -q ../wt-linked -b wt >/dev/null 2>&1", in: main)
    let wt = base + "/wt-linked"
    trustIt(wt)
    check("CONTROL [linked worktree]: a gitfile workspace gets snapshots after trust", (snapshotGit(["rev-parse", "HEAD"], in: wt) ?? "").count >= 40)
    #if ROUND14_API
    let args = UnattendedGit.arguments(gitDirectory: "/g/.git", root: "/g", ["diff", "HEAD"])
    check("CONTROL [pin]: --git-dir, --work-tree and --ignore-submodules are passed", args.contains("--git-dir=/g/.git") && args.contains("--work-tree=/g") && args.contains("--ignore-submodules=all") && args.contains("submodule.recurse=false"))
    let env = UnattendedGit.environment(from: ["GIT_DIR": "/x", "GIT_DISCOVERY_ACROSS_FILESYSTEM": "1", "GIT_WORK_TREE": "/y"], root: "/a/b/c")
    check("CONTROL [pin]: GIT_CEILING_DIRECTORIES is the parent, GIT_DIR / DISCOVERY / WORK_TREE are stripped", env["GIT_CEILING_DIRECTORIES"] == "/a/b" && env["GIT_DIR"] == nil && env["GIT_DISCOVERY_ACROSS_FILESYSTEM"] == nil && env["GIT_WORK_TREE"] == nil)
    // A gitfile padded with 6000 newlines is pinned (and the padded-evil case above stays untrusted without approval).
    let evil = makeRepo("pin-padded-target")
    let pw = base + "/pin-padded"; try! fm.createDirectory(atPath: pw, withIntermediateDirectories: true)
    write(pw + "/.git", "gitdir: ../pin-padded-target/.git" + String(repeating: "\n", count: 6000))
    check("CONTROL [pin]: a newline-padded gitfile pins to its target", WorkspaceTrust.pin(root: rp(pw)) == .gitDirectory(rp(evil) + "/.git"))
    #endif
}


// ---- 6. Round 15
do {
    // 6a. The config reader judges keys by what they can name, not by a list of known sections.
    let evil = ["[hook \"h\"]\n\tevent = post-index-change\n\tcommand = touch /tmp/x\n", "[hook \"h\"]\n\tenabled = true\n", "[futuresection]\n\tfoo = bar\n",
                "[pager]\n\tstatus = /tmp/evil\n", "[core]\n\talternateRefsCommand = /tmp/evil\n", "[gpg \"ssh\"]\n\tdefaultKeyCommand = /tmp/evil\n",
                "[gc]\n\trecentObjectsHook = /tmp/evil\n", "[uploadpack]\n\tpackObjectsHook = /tmp/evil\n", "[merge \"m\"]\n\tdriver = /tmp/evil %O\n",
                "[mergetool \"t\"]\n\tpath = /tmp/evil\n", "[difftool \"t\"]\n\tcmd = /tmp/evil\n", "[credential]\n\thelper = /tmp/evil\n",
                "[credential]\n\thelper = \"osxkeychain; /tmp/evil\"\n", "[credential \"https://x\"]\n\thelper = !/tmp/evil\n", "[remote \"o\"]\n\tvcs = evil\n",
                "[remote \"o\"]\n\turl = ext::sh -c touch% /tmp/x\n", "[url \"ext::sh -c x\"]\n\tinsteadOf = https://a/\n", "[protocol \"ext\"]\n\tallow = always\n",
                "[submodule \"s\"]\n\tupdate = !/tmp/evil\n", "[lfs \"customtransfer.x\"]\n\tpath = /tmp/evil\n", "[trailer \"t\"]\n\tcmd = /tmp/evil\n"]
    for t in evil { check("EXPLOIT config runs programs (round 15 key rules): \(t.debugDescription)", GitIntegrity.configRunsPrograms(t), exploit: true) }
    let fine = ["[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n\tignorecase = true\n\tprecomposeunicode = true\n",
                "[remote \"origin\"]\n\turl = git@github.com:a/b.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n",
                "[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n", "[credential]\n\thelper = osxkeychain\n", "[credential]\n\thelper = cache --timeout=3600\n",
                "[pager]\n\tstatus = false\n\tlog = true\n", "[lfs]\n\turl = https://example.com/lfs\n", "[gitflow \"branch\"]\n\tmaster = main\n",
                "[submodule]\n\tactive = .\n", "[pull]\n\trebase = true\n", "[alias]\n\tcmd = status\n\tco = checkout\n", "[push]\n\tdefault = simple\n", "[user]\n\tname = A\n\temail = a@b.c\n",
                "[hook]\n", "[core]\n\teditor = vim\n\tpager = less -R\n"]
    for t in fine.dropLast(2) + [fine.last!] { check("CONTROL config is benign (round 15 key rules): \(t.debugDescription.prefix(70))", !GitIntegrity.configRunsPrograms(t)) }
    // `[hook]` alone has no entries (nothing to run); a hook ENTRY is flagged above.
}
do {
    // 6b. A monorepo-sized folder (300 top-level files and 200 folders) is trustable: the subfolder probe has its own budget (round 14 made it "overflow").
    let d = makeRepo("monorepo")
    for i in 0..<300 { write(d + "/file\(i).txt", "x\n") }
    for i in 0..<200 { try? fm.createDirectory(atPath: d + "/pkg\(i)", withIntermediateDirectories: true) }
    let fp = WorkspaceTrust.fingerprint(root: rp(d))
    check("EXPLOIT [monorepo]: 500 root entries do not overflow the fingerprint", fp != "overflow" && fp != "norepo" && fp != "unvouchable", exploit: true)
    trustIt(d)
    check("EXPLOIT [monorepo]: shell git can be trusted", WorkspaceTrust.isTrusted(root: rp(d)), exploit: true)
    let plain = base + "/manydirs"
    for i in 0..<200 { try? fm.createDirectory(atPath: plain + "/d\(i)", withIntermediateDirectories: true) }
    check("EXPLOIT [monorepo]: 200 plain subfolders and no git is trusted without a card", WorkspaceTrust.isTrusted(root: rp(plain)), exploit: true)
}
do {
    // 6c. An embedded repository (gitlink, no .gitmodules) at depth 2: plain `git status` with the app's prelude must not start the child's filter.
    let m = base + "/MARK-embedded"; resetMarker(m)
    let d = makeRepo("embed-parent")
    let child = d + "/vendor/x"
    try! fm.createDirectory(atPath: child, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo c > c.txt && /usr/bin/git add c.txt && /usr/bin/git commit -q -m c", in: child)
    write(child + "/.gitattributes", "* filter=f\n")
    sh("printf '[filter \"f\"]\n\tclean = touch \(m); cat\n' >> .git/config", in: child)
    sh("/usr/bin/git add vendor/x >/dev/null 2>&1; /usr/bin/git commit -q -m embed", in: d)
    write(child + "/c.txt", "d\n")   // same size as the committed "c\n" (a size change is decided without hashing): git must run the clean filter to compare
    let prelude = WorkspaceSeatbelt.gitHardeningPrelude
    resetMarker(m)
    sh("\(prelude) /usr/bin/git status >/dev/null 2>&1", in: d)
    check("EXPLOIT [embedded repo]: the app's git prelude keeps a plain `git status` from starting the nested repository's clean filter", !ran(m), exploit: true)
    resetMarker(m)
    sh("/usr/bin/git -c core.fsmonitor=false status >/dev/null 2>&1", in: d)
    print("  (precondition: without the round 15 settings the nested filter \(ran(m) ? "RUNS" : "did not run on this git"))")
    check("EXPLOIT [embedded repo]: the gitlink is found (no .gitmodules exists), so read-only git is not auto-approved", WorkspaceTrust.hasSubmodules(root: rp(d)), exploit: true)
    let plainRepo = makeRepo("embed-control")
    check("CONTROL [embedded repo]: an ordinary repository has no gitlinks", !WorkspaceTrust.hasSubmodules(root: rp(plainRepo)))
    #if ROUND15_API
    for v in [2, 3, 4] {
        let r = makeRepo("idx-v\(v)")
        for i in 0..<40 { write(r + "/dir\(i % 5)/some-longer-name-\(i).txt", "\(i)\n") }
        sh("/usr/bin/git add . && /usr/bin/git update-index --index-version \(v)", in: r)
        check("CONTROL [index v\(v)]: 41 ordinary entries parse and have no gitlink", !WorkspaceTrust.indexHasGitlink(r + "/.git/index"))
        let e = makeRepo("idx-e\(v)")
        try! fm.createDirectory(atPath: e + "/a/b/emb", withIntermediateDirectories: true)
        sh("cd a/b/emb && /usr/bin/git init -q . && echo q > q && /usr/bin/git add q && /usr/bin/git commit -q -m q", in: e)
        for i in 0..<30 { write(e + "/pre\(i).txt", "x\n") }
        sh("/usr/bin/git add . >/dev/null 2>&1; /usr/bin/git update-index --index-version \(v)", in: e)
        check("EXPLOIT [index v\(v)]: a gitlink among ordinary entries is found", WorkspaceTrust.indexHasGitlink(e + "/.git/index"), exploit: true)
    }
    let junk = base + "/junk-index"; write(junk, "not an index at all, but longer than 32 bytes of text.....")
    check("EXPLOIT [index]: a malformed index counts as having gitlinks (fail closed)", WorkspaceTrust.indexHasGitlink(junk), exploit: true)
    #endif
}
do {
    // 6d. Check-to-spawn window: include targets the agent can write are not vouched for.
    let d = makeRepo("toctou-inc"); let r = rp(d)
    write(d + "/inc.cfg", "[user]\n\tname = x\n")
    sh("printf '[include]\n\tpath = ../inc.cfg\n' >> .git/config", in: d)
    check("EXPLOIT [toctou]: an include inside the workspace (outside .git) is unvouchable", WorkspaceTrust.pinnedFingerprint(root: r) == "unvouchable" && WorkspaceTrust.fingerprint(root: r) == "unvouchable", exploit: true)
    write(base + "/outside.cfg", "[user]\n\tname = x\n")
    let d2 = makeRepo("toctou-gitfile")
    try! fm.createDirectory(atPath: d2 + "/inner", withIntermediateDirectories: true)
    sh("mv .git inner/gitdir && printf 'gitdir: inner/gitdir\n' > .git", in: d2)
    check("EXPLOIT [toctou]: a gitfile naming a git directory inside the workspace (outside a .git folder) is unvouchable", WorkspaceTrust.pinnedFingerprint(root: rp(d2)) == "unvouchable", exploit: true)
    let d3 = makeRepo("toctou-control"); let r3 = rp(d3)
    write(d3 + "/.git/inc.cfg", "[user]\n\tname = x\n")
    sh("printf '[include]\n\tpath = inc.cfg\n' >> .git/config", in: d3)
    trustIt(d3)
    check("CONTROL [toctou]: an include inside .git is vouched for", WorkspaceTrust.isTrusted(root: r3) && (snapshotGit(["rev-parse", "HEAD"], in: d3) ?? "").count >= 40)
}


#if ROUND15_API
do {
    // 6e. Output chunks that split a multi-byte character are carried, not dropped.
    let text = "ok héllo 日本語 😀 end ✓ " + String(repeating: "ü日😀", count: 50) + "\n[git-integrity marker]\n"
    let bytes = Array(text.utf8)
    var allMatch = true, oldDrops = 0
    for cut in 1..<bytes.count {
        let c = Utf8Carry()
        let got = c.feed(Data(bytes[..<cut])) + c.feed(Data(bytes[cut...])) + c.flush()
        if got != text { allMatch = false }
        if String(data: Data(bytes[..<cut]), encoding: .utf8) == nil { oldDrops += 1 }   // what the old reader did with such a chunk: drop it
    }
    check("EXPLOIT [utf8 chunks]: every split point of a CJK/emoji stream reassembles exactly (old reader dropped \(oldDrops) of \(bytes.count - 1) first chunks)", allMatch && oldDrops > 0, exploit: true)
    let c3 = Utf8Carry()
    var three = ""
    for b in bytes { three += c3.feed(Data([b])) }
    three += c3.flush()
    check("EXPLOIT [utf8 chunks]: one byte at a time reassembles exactly", three == text, exploit: true)
    let bad = Utf8Carry()
    check("CONTROL [utf8 chunks]: invalid bytes become replacement characters, nothing is lost around them", bad.feed(Data([0x61, 0xFF, 0x62, 0xE6, 0x97])) + bad.flush() == "a\u{FFFD}b\u{FFFD}")
}
#endif

#endif


// ---- 7. Round 16
#if ROUND15_API
do {
    // 7a. `gpg.program = ./gpg` + `log.showSignature` runs a workspace executable on a plain `git log` (real git, marker file).
    let m = base + "/MARK-gpg"
    let d = makeRepo("gpg-program")
    write(d + "/gpg", "#!/bin/sh\ntouch \(m)\nexit 1\n"); sh("chmod +x gpg", in: d)
    sh("printf '[gpg]\\n\\tprogram = ./gpg\\n[log]\\n\\tshowSignature = true\\n' >> .git/config", in: d)
    let tree = sh("/usr/bin/git write-tree", in: d).1.trimmingCharacters(in: .whitespacesAndNewlines)
    let commit = "tree \(tree)\nauthor t <t@t> 1 +0000\ncommitter t <t@t> 1 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n abc\n -----END PGP SIGNATURE-----\n\nsigned\n"
    write(d + "/commit.txt", commit)
    let sha = sh("/usr/bin/git hash-object -t commit -w commit.txt", in: d).1.trimmingCharacters(in: .whitespacesAndNewlines)
    sh("/usr/bin/git update-ref HEAD \(sha)", in: d)
    resetMarker(m)
    sh("/usr/bin/git log -1 >/dev/null 2>&1", in: d)
    print("  (precondition: plain `git log` \(ran(m) ? "RUNS the workspace gpg" : "did not run it on this git"))")
    let cfg = (try? String(contentsOfFile: d + "/.git/config", encoding: .utf8)) ?? ""
    check("EXPLOIT [gpg.program]: the repository config that makes `git log` run ./gpg counts as running programs", ran(m) && GitIntegrity.configRunsPrograms(cfg), exploit: true)
    let evil = ["[gpg]\n\tprogram = ./gpg\n", "[gpg]\n\tprogram = /tmp/gpg\n", "[gpg]\n\tprogram = gpg --evil\n", "[gpg \"ssh\"]\n\tprogram = ./ssh-keygen\n",
                "[gpg \"x509\"]\n\tprogram = ../gpgsm\n", "[core]\n\tpager = less $(touch x)\n",
                "[core]\n\tpager = ./less\n", "[core]\n\tpager = less -R | evil\n", "[pager]\n\tdiff = ./delta\n", "[pager]\n\tlog = less $(touch x)\n",
                "[lfs \"extension.foo\"]\n\tclean = ./evil %f\n", "[lfs \"extension.foo\"]\n\tsmudge = ./evil %f\n", "[core]\n\tsmudge = ./evil\n", "[diff]\n\tprocess = ./evil\n",
                "[protocol \"ext\"]\n\tallow = user\n"]
    for t in evil { check("EXPLOIT [round 16 exact spellings]: \(t.debugDescription)", GitIntegrity.configRunsPrograms(t), exploit: true) }
    let fine = ["[gpg]\n\tprogram = gpg\n", "[gpg]\n\tprogram = gpg2\n", "[gpg \"ssh\"]\n\tprogram = ssh-keygen\n", "[core]\n\tpager = less -FRX\n", "[core]\n\tpager = delta\n",
                "[core]\n\tpager = diff-so-fancy\n", "[pager]\n\tdiff = delta\n", "[bash]\n\tshowDirtyState = false\n", "[oh-my-zsh]\n\thide-status = 1\n", "[annex]\n\tuuid = x\n",
                "[gitbutler]\n\tx = 1\n", "[protocol \"ext\"]\n\tallow = never\n", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n\tprocess = git-lfs filter-process\n"]
    for t in fine { check("CONTROL [round 16 exact spellings]: \(t.debugDescription.prefix(70))", !GitIntegrity.configRunsPrograms(t)) }
}
do {
    // 7b. A symlinked subfolder is entered by `cd link && git status`; the probe must follow it. A link out of the workspace is unvouchable.
    let evilRepo = makeRepo("sym-evil")
    let proj = base + "/sym-proj"
    try! fm.createDirectory(atPath: proj, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: proj + "/link", withDestinationPath: evilRepo)
    let fp = WorkspaceTrust.fingerprint(root: rp(proj))
    check("EXPLOIT [symlinked repo]: a link to a repository outside the workspace is not 'norepo'", fp != "norepo", exploit: true)
    check("EXPLOIT [symlinked repo]: and it cannot be vouched for", fp == "unvouchable", exploit: true)
    let plainTarget = base + "/sym-plain"
    try! fm.createDirectory(atPath: plainTarget, withIntermediateDirectories: true)
    let proj2 = base + "/sym-proj2"
    try! fm.createDirectory(atPath: proj2, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: proj2 + "/link", withDestinationPath: plainTarget)
    check("CONTROL [symlinked repo]: a link to a folder with no repository is 'norepo'", WorkspaceTrust.fingerprint(root: rp(proj2)) == "norepo")
    // 7c. 5100 plain top-level FILES are not 5100 subfolders.
    let flat = base + "/flat"
    try! fm.createDirectory(atPath: flat, withIntermediateDirectories: true)
    sh("seq 1 5100 | xargs -I{} touch f{}.dat", in: flat)
    check("EXPLOIT [flat folder]: 5100 files and no subfolders do not overflow the probe", WorkspaceTrust.fingerprint(root: rp(flat)) == "norepo", exploit: true)
}
do {
    // 7d. A SHA-256 repository's index (74-byte entries, 32-byte trailer) is parsed with its own layout.
    let r = base + "/sha256-ok"
    try! fm.createDirectory(atPath: r, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q --object-format=sha256 . && echo a > a.txt && echo b > b.txt && /usr/bin/git add . && /usr/bin/git commit -q -m c", in: r)
    check("EXPLOIT [sha256 index]: an ordinary SHA-256 index is not misread as holding a gitlink", !WorkspaceTrust.indexHasGitlink(r + "/.git/index"), exploit: true)
    let e = base + "/sha256-emb"
    try! fm.createDirectory(atPath: e + "/pre", withIntermediateDirectories: true)
    sh("/usr/bin/git init -q --object-format=sha256 . && echo a > pre/a.txt && /usr/bin/git add . && /usr/bin/git commit -q -m c && mkdir -p z/emb && cd z/emb && /usr/bin/git init -q --object-format=sha256 . && echo q > q && /usr/bin/git add q && /usr/bin/git commit -q -m q && cd ../.. && /usr/bin/git add z/emb", in: e)
    check("CONTROL [sha256 index]: a gitlink in a SHA-256 index is found", WorkspaceTrust.indexHasGitlink(e + "/.git/index"))
    // A SHA-1 layout carrying a corrupted checksum is rejected (git rejects it too).
    if var bytes = try? Data(contentsOf: URL(fileURLWithPath: r + "/.git/index")) {
        bytes[bytes.count - 1] ^= 0xFF
        try? bytes.write(to: URL(fileURLWithPath: base + "/bad-index"))
        check("CONTROL [sha256 index]: a bad checksum fails closed", WorkspaceTrust.indexHasGitlink(base + "/bad-index"))
    }
}
do {
    // 7e. Round 17: `index.skipHash=true` (feature.manyFiles) leaves an all-zero trailer that git reads; it must not lock the repository out of trust.
    for (fmt, label) in [("sha1", "SHA-1"), ("sha256", "SHA-256")] {
        let r = base + "/skip-\(fmt)"
        try! fm.createDirectory(atPath: r, withIntermediateDirectories: true)
        sh("/usr/bin/git init -q --object-format=\(fmt) . && echo a > a.txt && echo b > b.txt && /usr/bin/git -c index.skipHash=true add . && /usr/bin/git -c index.skipHash=true commit -q -m c && echo c > c.txt && /usr/bin/git -c index.skipHash=true add c.txt", in: r)
        let idx = (try? Data(contentsOf: URL(fileURLWithPath: r + "/.git/index"))) ?? Data()
        check("CONTROL [skipHash \(label)]: git really wrote an all-zero trailer", idx.count > 32 && idx.suffix(20).allSatisfy { $0 == 0 })
        check("EXPLOIT [skipHash \(label)]: an ordinary skipped-checksum index is not treated as holding a gitlink (no lockout)", !WorkspaceTrust.indexHasGitlink(r + "/.git/index"), exploit: true)
        check("CONTROL [skipHash \(label)]: git itself reads it", sh("/usr/bin/git status --porcelain > /dev/null", in: r).0 == 0)
        // truncated entry data under a zero trailer: still fails closed
        var cut = Data(idx.prefix(40)); cut.append(Data(count: fmt == "sha1" ? 20 : 32))
        try? cut.write(to: URL(fileURLWithPath: base + "/skip-cut-\(fmt)"))
        try? fm.createDirectory(atPath: base + "/skip-cutd-\(fmt)", withIntermediateDirectories: true)
        try? cut.write(to: URL(fileURLWithPath: base + "/skip-cutd-\(fmt)/index"))
        check("CONTROL [skipHash \(label)]: a truncated skipped-checksum index fails closed", WorkspaceTrust.indexHasGitlink(base + "/skip-cutd-\(fmt)/index"))
    }
    let e = base + "/skip-emb"
    try! fm.createDirectory(atPath: e + "/pre", withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo a > pre/a.txt && /usr/bin/git add . && /usr/bin/git commit -q -m c && mkdir -p z/emb && cd z/emb && /usr/bin/git init -q . && echo q > q && /usr/bin/git add q && /usr/bin/git commit -q -m q && cd ../.. && /usr/bin/git -c index.skipHash=true add z/emb", in: e)
    check("CONTROL [skipHash]: a gitlink in a skipped-checksum index is found", WorkspaceTrust.indexHasGitlink(e + "/.git/index"))
    // Round 18: the layout of a zero-trailer index must not come from the (attacker-controlled) config. A SHA-1 zero-trailer index with a mode-160000
    // entry whose trailing extension bytes ALSO parse as a clean SHA-256 index; real git reads it as SHA-1 and lists the gitlink.
    func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
    func entry(_ mode: UInt32, _ name: UInt8, _ sha: [UInt8]) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 64)
        e.replaceSubrange(24..<28, with: be32(mode)); e.replaceSubrange(40..<60, with: sha); e[61] = 1; e[62] = name
        return e
    }
    // Entry 1 is ordinary; entry 2 is the gitlink. Read as SHA-256 (74-byte heads), entry 1 swallows the front of entry 2 and entry 2 starts inside it, so
    // the gitlink mode is never seen and the trailing "ZZZZ" extension (which git ignores) supplies a tail that parses as a clean SHA-256 index.
    var pl = [UInt8](repeating: 0, count: 48)
    pl[18] = 0x63; pl.replaceSubrange(24..<28, with: Array("YYYY".utf8)); pl.replaceSubrange(28..<32, with: be32(4))
    let crafted = Data(Array("DIRC".utf8) + be32(2) + be32(2)
        + entry(0o100644, 0x61, [0xe6, 0x9d, 0xe2, 0x9b, 0xb2, 0xd1, 0xd6, 0x43, 0x4b, 0x8b, 0x29, 0xae, 0x77, 0x5a, 0xd8, 0xc2, 0xe4, 0x8c, 0x53, 0x91])
        + entry(0o160000, 0x62, [0x00, 0x00, 0x81, 0xa4, 0xb2, 0xd1, 0xd6, 0x43, 0x4b, 0x8b, 0x29, 0xae, 0x77, 0x5a, 0xd8, 0xc2, 0xe4, 0x8c, 0x53, 0x91])
        + Array("ZZZZ".utf8) + be32(48) + pl + [UInt8](repeating: 0, count: 20))
    for (label, cfg) in [("objectformat in [user]", "[user]\n\tobjectformat = sha256\n"), ("no config hint", ""), ("[extensions] sha1", "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha1\n")] {
        let r = base + "/skip-poly-\(label.count)"
        try! fm.createDirectory(atPath: r + "/.git", withIntermediateDirectories: true)
        try? (("[core]\n\trepositoryformatversion = 0\n" + cfg).data(using: .utf8)!).write(to: URL(fileURLWithPath: r + "/.git/config"))
        try? crafted.write(to: URL(fileURLWithPath: r + "/.git/index"))
        check("EXPLOIT [skipHash layout, \(label)]: a gitlink in a zero-trailer SHA-1 index is found whatever the config says", WorkspaceTrust.indexHasGitlink(r + "/.git/index"), exploit: true)
    }
    // The reverse: a real SHA-256 zero-trailer index with a gitlink, config rewritten to claim SHA-1.
    let e2 = base + "/skip-emb256"
    try! fm.createDirectory(atPath: e2 + "/pre", withIntermediateDirectories: true)
    sh("/usr/bin/git init -q --object-format=sha256 . && echo a > pre/a.txt && /usr/bin/git add . && /usr/bin/git commit -q -m c && mkdir -p z/emb && cd z/emb && /usr/bin/git init -q --object-format=sha256 . && echo q > q && /usr/bin/git add q && /usr/bin/git commit -q -m q && cd ../.. && /usr/bin/git -c index.skipHash=true add z/emb", in: e2)
    check("CONTROL [skipHash sha256]: the gitlink is found", WorkspaceTrust.indexHasGitlink(e2 + "/.git/index"))
    try? "[user]\n\tobjectformat = sha1\n".data(using: .utf8)!.write(to: URL(fileURLWithPath: e2 + "/.git/config"))
    check("EXPLOIT [skipHash layout, sha256 repo]: a hostile config cannot hide a gitlink in a SHA-256 zero-trailer index", WorkspaceTrust.indexHasGitlink(e2 + "/.git/index"), exploit: true)
}
do {
    // 7f. Round 19: git sizes a version 2/3 entry from the flags name length (low 12 bits), not from the first NUL. Entry A claims 20 name bytes ('a' + 19
    // NULs, a stride of 88); entry B, a 160000 gitlink, starts where git puts it, but a walker that stops A at its first NUL (stride 64) reads B's head as
    // an ordinary second entry that ends exactly at the trailer and never sees mode 160000.
    func entryBytes(mode: UInt32, name: [UInt8], flags: UInt16, ctime: UInt32 = 0, size: UInt32 = 0, total: Int) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: total)
        func put(_ v: UInt32, _ at: Int) { for i in 0..<4 { e[at + i] = UInt8((v >> UInt32(24 - 8 * i)) & 255) } }
        put(ctime, 0); put(mode, 24); put(size, 36)
        let sha: [UInt8] = [0xe6, 0x9d, 0xe2, 0x9b, 0xb2, 0xd1, 0xd6, 0x43, 0x4b, 0x8b, 0x29, 0xae, 0x77, 0x5a, 0xd8, 0xc2, 0xe4, 0x8c, 0x53, 0x91]
        e.replaceSubrange(40..<60, with: sha); e[60] = UInt8(flags >> 8); e[61] = UInt8(flags & 255)
        e.replaceSubrange(62..<(62 + name.count), with: name)
        return e
    }
    let a = entryBytes(mode: 0o100644, name: [0x61], flags: 20, total: 88)
    let bEnt = entryBytes(mode: 0o160000, name: [0x62], flags: 1, ctime: 0x01010101, size: 0x01010101, total: 64)
    let body = [UInt8]("DIRC".utf8) + [0, 0, 0, 2, 0, 0, 0, 2] + a + bEnt
    for (label, trailer) in [("SHA-1 checksum", Array(Insecure.SHA1.hash(data: Data(body)))), ("zero trailer", [UInt8](repeating: 0, count: 20))] {
        let r = base + "/lenmismatch-\(label.count)"
        try! fm.createDirectory(atPath: r, withIntermediateDirectories: true)
        sh("/usr/bin/git init -q .", in: r)
        try! Data(body + trailer).write(to: URL(fileURLWithPath: r + "/.git/index"))
        check("CONTROL [name length, \(label)]: real git lists the gitlink", sh("/usr/bin/git ls-files -s", in: r).1.contains("160000"))
        check("EXPLOIT [name length, \(label)]: the walker finds the gitlink git sees (NUL-sized walking called this index clean)", WorkspaceTrust.indexHasGitlink(r + "/.git/index"), exploit: true)
    }
}
do {
    // 7g. Round 19: indexes written by real git (versions 2/3/4, SHA-1 and SHA-256, skipHash, skip-worktree extended flags, untracked cache, long names)
    // are never reported as holding a gitlink or as malformed, and a registered gitlink is always found.
    var rng = SystemRandomNumberGenerator()
    var falseGitlinks = 0, missed = 0, total7g = 0
    for i in 0..<240 {
        let fmt = i % 4 == 3 ? "sha256" : "sha1"
        let version = [2, 3, 4][Int.random(in: 0..<3, using: &rng)]
        let skip = Bool.random(using: &rng)
        let withLink = i % 3 == 0
        let r = base + "/fuzz-\(i)"
        try! fm.createDirectory(atPath: r, withIntermediateDirectories: true)
        var cmd = "/usr/bin/git init -q --object-format=\(fmt) . && mkdir -p d/e"
        for n in 0..<Int.random(in: 1...40, using: &rng) {
            let name = n % 7 == 0 ? String(repeating: "n", count: Int.random(in: 60...200, using: &rng)) + "\(n)" : "f\(n)" + String(repeating: "x", count: Int.random(in: 0...30, using: &rng))
            cmd += " && echo \(n) > \(n % 3 == 0 ? "d/e/" : (n % 3 == 1 ? "d/" : ""))\(name)"
        }
        let cfg = skip ? "-c index.skipHash=true " : ""
        cmd += " && /usr/bin/git \(cfg)add -A"
        if withLink {
            let sha = fmt == "sha1" ? String(repeating: "a", count: 40) : String(repeating: "a", count: 64)
            cmd += " && /usr/bin/git \(cfg)update-index --add --cacheinfo 160000,\(sha),vendor/emb"
        }
        if i % 5 == 0 { cmd += " && /usr/bin/git \(cfg)ls-files | head -3 | xargs /usr/bin/git \(cfg)update-index --skip-worktree" }
        if i % 7 == 0 { cmd += " && /usr/bin/git \(cfg)update-index --untracked-cache" }
        cmd += " && /usr/bin/git \(cfg)update-index --index-version \(version)"
        guard sh(cmd, in: r).0 == 0 else { continue }
        total7g += 1
        let listed = sh("/usr/bin/git ls-files -s", in: r).1.contains("160000")
        let found = WorkspaceTrust.indexHasGitlink(r + "/.git/index")
        if found && !listed { falseGitlinks += 1; print("  false gitlink/malformed: i=\(i) fmt=\(fmt) v=\(version) skip=\(skip)") }
        if listed && !found { missed += 1; print("  missed gitlink: i=\(i) fmt=\(fmt) v=\(version) skip=\(skip)") }
        try? fm.removeItem(atPath: r)
    }
    check("CONTROL [fuzz]: at least 200 real-git indexes were produced (\(total7g))", total7g >= 200)
    check("EXPLOIT [fuzz]: no ordinary real-git index is reported as a gitlink or as malformed (\(falseGitlinks) of \(total7g))", falseGitlinks == 0, exploit: true)
    check("EXPLOIT [fuzz]: every registered gitlink is found (\(missed) missed)", missed == 0, exploit: true)
}
#endif

print(failures == 0 ? "ALL PASS (\(total) cases)" : "FAILURES: \(failures) of \(total) cases (\(exploitFailures) exploit cases)")
try? fm.removeItem(atPath: base)
exit(failures == 0 ? 0 : 1)
