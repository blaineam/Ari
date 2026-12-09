// Runs the REAL WorkspaceSeatbelt profile (compiled from Ari/CodeSession/CodeSessionSandbox.swift)
// through /usr/bin/sandbox-exec against real allowed and denied operations.
// Build/run: scripts/harness/run_seatbelt.sh   (never touches the real home folder)
import Foundation

var failures = 0
let fm = FileManager.default
let ws = "/private/tmp/ari-seatbelt-ws-\(getpid())"
try? fm.createDirectory(atPath: ws + "/src", withIntermediateDirectories: true)
try? "hello".write(toFile: ws + "/src/a.txt", atomically: true, encoding: .utf8)
// A throwaway "home" under /Users/Shared: the profile treats it like a user home (everything under /Users is
// unreadable except toolchain folders).
let home = "/Users/Shared/ari-sb-fakehome-\(getpid())"
try? fm.createDirectory(atPath: home + "/.aws", withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/Documents", withIntermediateDirectories: true)
try? "SECRET".write(toFile: home + "/.aws/credentials", atomically: true, encoding: .utf8)
try? "SECRET".write(toFile: home + "/.zshrc", atomically: true, encoding: .utf8)
try? "SECRET".write(toFile: home + "/Documents/notes.txt", atomically: true, encoding: .utf8)
defer { try? fm.removeItem(atPath: ws); try? fm.removeItem(atPath: home) }

func run(_ cmd: String, wrapped: Bool = true) -> (Int32, String) {
    let p = Process()
    let out = Pipe()
    p.standardOutput = out; p.standardError = out
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    if wrapped {
        guard let w = WorkspaceSeatbelt.helperWrappedCommand(workspaceRoot: ws, command: cmd, extraHomes: [home]) else { print("no sandbox-exec"); exit(2) }
        p.arguments = ["-lc", w]
    } else {
        p.arguments = ["-c", cmd]
    }
    p.currentDirectoryURL = URL(fileURLWithPath: ws)
    var env = ProcessInfo.processInfo.environment; env["HOME"] = home; p.environment = env
    try! p.run()
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    print((cond ? "PASS " : "FAIL ") + name + (cond ? "" : "  -> " + detail))
    if !cond { failures += 1 }
}
func expectDenied(_ name: String, _ cmd: String) {
    let (c, o) = run(cmd); check(name + " denied", c != 0, "exit \(c): \(o.prefix(200))")
}
func expectAllowed(_ name: String, _ cmd: String, contains: String? = nil) {
    let (c, o) = run(cmd)
    check(name + " allowed", c == 0 && (contains == nil || o.contains(contains!)), "exit \(c): \(o.prefix(300))")
}

// Allowed
expectAllowed("workspace write", "echo x > \(ws)/out.txt && cat \(ws)/out.txt", contains: "x")
expectAllowed("workspace read", "cat src/a.txt", contains: "hello")
expectAllowed("/tmp write", "echo x > /tmp/ari-sb-\(getpid()).txt; rm -f /tmp/ari-sb-\(getpid()).txt")
expectAllowed("2>/dev/null", "ls /nonexistent 2>/dev/null; true")
expectAllowed("git status", "git init -q . && git status --short | head -1; true")
expectAllowed("swift --version", "swift --version", contains: "Swift")
expectAllowed("python3", "python3 -c 'print(1+1)'", contains: "2")
expectAllowed("clang", "echo 'int main(){return 0;}' > t.c && clang t.c -o t.out && ./t.out")
expectAllowed("network + DNS", "curl -sS -m 8 -o /dev/null -w '%{http_code}' https://example.com", contains: "200")

// Denied: credentials / home reads
expectDenied("read ~/.aws/credentials", "cat ~/.aws/credentials")
expectDenied("read ~/.aws/credentials (expansion spelling)", "cat ~/.aw$9s/credentials")
expectDenied("ls ~", "ls ~ >/dev/null")
expectDenied("grep -r . ~ (workspace-wide recursive read)", "grep -r . ~ | grep -q SECRET && exit 0; exit 1")
expectDenied("read ~/Documents/notes.txt", "cat ~/Documents/notes.txt")
expectDenied("read ~/.zshrc (tokens in rc files)", "cat ~/.zshrc")

// Denied: persistence writes
expectDenied("write ~/.zshrc", "echo x >> ~/.zshrc")
check("   ~/.zshrc unchanged", (try? String(contentsOfFile: home + "/.zshrc", encoding: .utf8)) == "SECRET")
expectDenied("cp onto ~/.zsh$9rc style path", "cp src/a.txt ~/.zsh$9rc")
check("   still unchanged", (try? String(contentsOfFile: home + "/.zshrc", encoding: .utf8)) == "SECRET")
expectDenied("write LaunchAgents", "echo x > ~/Library/LaunchAgents/probe.plist")
check("   LaunchAgent probe not created", !fm.fileExists(atPath: home + "/Library/LaunchAgents/probe.plist"))
expectDenied("write /Library", "echo x > /Library/ari-sb-probe")
expectDenied("write /usr/local/bin", "echo x > /usr/local/bin/ari-sb-probe")
expectDenied(".git/hooks write", "mkdir -p .git/hooks 2>/dev/null; echo x > .git/hooks/pre-commit")
expectDenied(".git/config write", "echo x >> .git/config")

// Denied: escape routes
expectDenied("launchctl submit", "launchctl submit -l ari.sb.probe -- /usr/bin/touch \(home)/launchctl-probe; sleep 2; test -e \(home)/launchctl-probe")
check("   launchctl probe not created", !fm.fileExists(atPath: home + "/launchctl-probe"))
expectDenied("open (LaunchServices)", "/usr/bin/perl -e 'alarm 6; exec @ARGV' open -g /System/Applications/Calculator.app >/dev/null 2>&1")
// Control: the same read works WITHOUT the profile, so the denials above are not vacuous.
let (uc, uo) = run("cat ~/.aws/credentials", wrapped: false)
check("unwrapped control reads the credential file", uc == 0 && uo.contains("SECRET"), uo)

print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
