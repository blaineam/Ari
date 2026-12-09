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
#endif

print(failures == 0 ? "ALL PASS (\(total) cases)" : "FAILURES: \(failures) of \(total) cases (\(exploitFailures) exploit cases)")
try? fm.removeItem(atPath: base)
exit(failures == 0 ? 0 : 1)
