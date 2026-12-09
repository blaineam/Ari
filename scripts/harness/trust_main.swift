// Round 13 workspace-trust harness. Builds HOSTILE repositories with the REAL /usr/bin/git, runs the same invocation the app's per-message
// snapshot uses, and proves with marker files that no program runs unless the folder is trusted. Compiled against CodeSessionSandbox.swift only.
//   scripts/harness/run_trust.sh                 -> the current tree (every EXPLOIT must be refused, every CONTROL must work)
//   scripts/harness/run_trust.sh <old.swift>      -> an earlier CodeSessionSandbox.swift (a29b50c): the same exploit corpus must FAIL there
// Everything lives under /Users/Shared (never the real home); the throwaway home is not used for credentials, only for `~user` expansion.
import Foundation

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
    write(d3 + "/inc.cfg", "[user]\n\tname = x\n")
    sh("printf '[include]\\n\\tpath = ../inc.cfg\\n' >> .git/config", in: d3)
    WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [r3]))
    check("CONTROL (include) trusted", WorkspaceTrust.isTrusted(root: r3))
    write(d3 + "/inc.cfg", "[core]\n\tfsmonitor = /tmp/evil\n")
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

#endif

print(failures == 0 ? "ALL PASS (\(total) cases)" : "FAILURES: \(failures) of \(total) cases (\(exploitFailures) exploit cases)")
try? fm.removeItem(atPath: base)
exit(failures == 0 ? 0 : 1)
