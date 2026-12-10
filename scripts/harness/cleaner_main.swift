// Round 20 harness for DependencyCleaner: real folders, real symlinks, real git, throwaway dir.
import Foundation
var total = 0, failures = 0
func check(_ n: String, _ ok: Bool) { total += 1; if ok { print("PASS \(n)") } else { failures += 1; print("FAIL \(n)") } }
let fm = FileManager.default
let base = ((("/private/tmp/ari-clean-\(getpid())") as NSString).resolvingSymlinksInPath)
try? fm.removeItem(atPath: base); try! fm.createDirectory(atPath: base, withIntermediateDirectories: true)
defer { try? fm.removeItem(atPath: base) }
func mk(_ p: String, _ text: String = "x") { try! fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true); try! text.write(toFile: p, atomically: true, encoding: .utf8) }
func exists(_ p: String) -> Bool { fm.fileExists(atPath: p) }

let ws = base + "/ws", outside = base + "/outside"
mk(ws + "/node_modules/a/index.js"); mk(ws + "/node_modules/a/.git/config", "[core]\n"); mk(ws + "/.build/x.o"); mk(ws + "/Pods/p.h")
mk(ws + "/Carthage/Build/c.a"); mk(ws + "/app/node_modules/b.js"); mk(ws + "/src/keep.swift"); mk(ws + "/.git/node_modules/trap")
mk(outside + "/secret.txt", "precious")
try! fm.createSymbolicLink(atPath: ws + "/linkdir", withDestinationPath: outside)
mk(outside + "/node_modules/z.js")
try! fm.createSymbolicLink(atPath: ws + "/web", withDestinationPath: outside)   // a symlinked subfolder holding node_modules at its target
mk(ws + "/svc/x"); try! fm.createSymbolicLink(atPath: ws + "/svc/node_modules", withDestinationPath: outside)

let plan = DependencyCleaner.plan(roots: [ws])
let rel = Set(plan.items.map(\.relative))
check("finds the four fixed names at the root", ["node_modules", ".build", "Pods", "Carthage/Build"].allSatisfy(rel.contains))
check("finds an immediate subfolder's node_modules", rel.contains("app/node_modules"))
check("never lists anything inside .git", !plan.items.contains { $0.path.contains("/.git/") })
check("never enters a symlinked subfolder", !plan.items.contains { $0.path.hasPrefix(outside) } && !rel.contains("web/node_modules"))
check("a symlinked node_modules is skipped and reported", !rel.contains("svc/node_modules") && plan.skipped.contains { $0.hasPrefix("svc/node_modules") })
check("the card text lists every folder and its absolute path", plan.items.allSatisfy { DependencyCleaner.describe(plan).contains($0.path) })

// Approve, then change the layout between card and run: a swapped-in symlink and a new folder must survive.
let approved = plan.items
try! fm.removeItem(atPath: ws + "/Pods"); try! fm.createSymbolicLink(atPath: ws + "/Pods", withDestinationPath: outside)
mk(ws + "/lib/node_modules/new.js")
let report = DependencyCleaner.execute(approved: approved, roots: [ws])
check("removed the approved folders", !exists(ws + "/node_modules") && !exists(ws + "/.build") && !exists(ws + "/Carthage/Build") && !exists(ws + "/app/node_modules"))
check("a folder that became a symlink is not removed and its target survives", exists(outside + "/secret.txt") && exists(outside + "/node_modules/z.js"))
check("a folder that appeared after the card is left alone", exists(ws + "/lib/node_modules/new.js"))
check("unrelated files survive", exists(ws + "/src/keep.swift") && exists(ws + "/.git/node_modules/trap"))
check("the report says what changed", report.contains("changed since the card was shown"))
check("an empty plan says so", DependencyCleaner.describe(.init()).hasPrefix("Nothing to clean"))
print("\(total - failures)/\(total) passed"); exit(failures == 0 ? 0 : 1)
