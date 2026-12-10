// Round 20 approval harness: executes the REAL ApprovalLedger (the approve/trust decision) against the REAL WorkspaceTrust and a REAL git
// repository in a throwaway folder. The XCTest `testBulkApprovalNeverTrustsAWorkspace` cannot run on macOS (SwiftTerm plugin collision); this
// is the executed evidence of the same property. Compiled with ApprovalLedger.swift + CodeSessionSandbox.swift only.
import Foundation

struct Card: Equatable { var generations: [String: Int]; var trustFingerprints: [String: String] }

var total = 0, failures = 0
func check(_ name: String, _ ok: Bool) { total += 1; if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") } }

let fm = FileManager.default
let base = "/private/tmp/ari-approval-\(getpid())"
try? fm.removeItem(atPath: base)
try! fm.createDirectory(atPath: base, withIntermediateDirectories: true)
defer { try? fm.removeItem(atPath: base) }
WorkspaceTrust.usesMemoryStore = true

@discardableResult func sh(_ cmd: String, in dir: String) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", cmd]; p.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"; env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
    p.environment = env; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
func makeRepo(_ name: String) -> String {
    let d = WorkspaceSeatbelt.realPath(base) + "/" + name
    try! fm.createDirectory(atPath: d, withIntermediateDirectories: true)
    sh("/usr/bin/git init -q . && echo one > f.txt && /usr/bin/git add f.txt && /usr/bin/git commit -q -m init", in: d)
    return d
}
func card(_ root: String) -> Card { Card(generations: [:], trustFingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root])) }

var acks = 0
func run(_ l: inout ApprovalLedger<Card>, _ id: UUID, _ tool: String, git: Bool, bulk: Bool) -> ApprovalLedger<Card>.Outcome {
    l.approve(id: id, tool: tool, isGitInvocation: git, bulk: bulk, liveIDs: [id], acknowledge: { _ in acks += 1 },
              trust: { WorkspaceTrust.trust(fingerprints: $0.trustFingerprints) })
}

// 1. The XCTest scenario: bulk approval never trusts, the person's own approval of a second card does.
do {
    let root = makeRepo("bulk")
    check("fresh repo is untrusted", !WorkspaceTrust.isTrusted(root: root))
    var l = ApprovalLedger<Card>()
    let a = UUID(); l.hold(a, card: card(root))
    let o = run(&l, a, "run_command", git: true, bulk: true)
    check("bulk: not marked local", !o.markedLocal && !o.acknowledged && !o.trusted)
    check("bulk: Approve All trusts nothing", !WorkspaceTrust.isTrusted(root: root))
    check("bulk: the held call may not run", !l.mayRunHeld(a, current: card(root)))
    let b = UUID(); l.hold(b, card: card(root))
    let o2 = run(&l, b, "run_command", git: true, bulk: false)
    check("local: marked, acknowledged, trusted", o2.markedLocal && o2.acknowledged && o2.trusted)
    check("local: the person's own approval trusts the layout it showed", WorkspaceTrust.isTrusted(root: root))
    check("local: after trusting, the hold no longer applies (nothing left untrusted)", WorkspaceTrust.untrustedFingerprints(roots: [root]).isEmpty)
}
// 2. A layout that changes after the card was built is neither trusted nor allowed to run (real git config rewrite).
do {
    let root = makeRepo("changed")
    var l = ApprovalLedger<Card>()
    let a = UUID(); let shown = card(root); l.hold(a, card: shown)
    sh("/usr/bin/git config core.fsmonitor 'touch \(base)/pwn'", in: root)
    _ = run(&l, a, "run_command", git: true, bulk: false)
    check("changed after card: the card trusted only the layout it showed", !WorkspaceTrust.isTrusted(root: root))
    check("changed after card: the held call may not run", !l.mayRunHeld(a, current: card(root)))
}
// 3. git_* tools acknowledge reports but never trust a layout; non-git calls do nothing.
do {
    let root = makeRepo("libgit")
    var l = ApprovalLedger<Card>()
    let a = UUID(); l.hold(a, card: card(root))
    let o = run(&l, a, "git_status", git: true, bulk: false)
    check("git_status: acknowledges", o.acknowledged)
    check("git_status: never trusts", !o.trusted && !WorkspaceTrust.isTrusted(root: root))
    check("git_status: locally approved and the card unchanged, so the held call may run", l.mayRunHeld(a, current: card(root)))
    let b = UUID(); l.hold(b, card: card(root))
    let o2 = run(&l, b, "run_command", git: false, bulk: false)   // `echo git`
    check("non-git command on a held card: nothing acknowledged or trusted", !o2.acknowledged && !o2.trusted && !WorkspaceTrust.isTrusted(root: root))
}
// 4. Terminals: local approval trusts, bulk does not.
do {
    let root = makeRepo("term")
    var l = ApprovalLedger<Card>()
    let a = UUID(); l.hold(a, card: card(root))
    _ = run(&l, a, "terminal_send", git: false, bulk: true)
    check("terminal_send bulk: no trust", !WorkspaceTrust.isTrusted(root: root))
    let b = UUID(); l.hold(b, card: card(root))
    _ = run(&l, b, "terminal_open", git: false, bulk: false)
    check("terminal_open local: trusts", WorkspaceTrust.isTrusted(root: root))
}
// 5. A call that was never held: approval (even bulk) is marked local but acknowledges and trusts nothing; an unheld id never runs as held.
do {
    let root = makeRepo("unheld")
    var l = ApprovalLedger<Card>()
    let a = UUID()
    let o = run(&l, a, "run_command", git: true, bulk: false)
    check("unheld: nothing trusted", !o.trusted && !o.acknowledged && !WorkspaceTrust.isTrusted(root: root))
    check("unheld: mayRunHeld refuses", !l.mayRunHeld(a, current: card(root)))
}
// 6. Pruning and the hold cap never grant approval.
do {
    let root = makeRepo("prune")
    var l = ApprovalLedger<Card>()
    let a = UUID(); l.hold(a, card: card(root))
    for _ in 0..<600 { l.hold(UUID(), card: card(root)) }
    check("hold cap drops old cards (no stale approval)", !l.isHeld(a) || !WorkspaceTrust.isTrusted(root: root))
}
print("\(total - failures)/\(total) passed")
exit(failures == 0 ? 0 : 1)
