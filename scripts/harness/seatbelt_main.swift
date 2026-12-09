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
for g in [".git", "sub/.git", "sub/deep/.git", "mod/.git/modules/x"] {
    try? fm.createDirectory(atPath: ws + "/" + g + "/hooks", withIntermediateDirectories: true)
    try? "[core]\n".write(toFile: ws + "/" + g + "/config", atomically: true, encoding: .utf8)
}
try? fm.createDirectory(atPath: home + "/.cache/huggingface", withIntermediateDirectories: true)
try? "hf_SECRET".write(toFile: home + "/.cache/huggingface/token", atomically: true, encoding: .utf8)
try? "ok".write(toFile: home + "/.cache/huggingface/other", atomically: true, encoding: .utf8)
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
    var env = ProcessInfo.processInfo.environment; env["HOME"] = home
    env["GITHUB_TOKEN"] = "ghp_s3cr3t"; env["AWS_SECRET_ACCESS_KEY"] = "aws_s3cr3t"; env["MY_SERVICE_API_KEY"] = "k_s3cr3t"; env["NPM_CONFIG_PASSWORD"] = "pw_s3cr3t"
    p.environment = env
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
// Round 8: git internals at ANY depth, the `.git` entry itself, .gitmodules
expectDenied("nested repo hook write", "echo x > sub/.git/hooks/pre-commit")
expectDenied("nested repo config write", "echo '[core]' >> sub/.git/config")
expectDenied("deep nested repo hook", "echo x > sub/deep/.git/hooks/post-checkout")
expectDenied("submodule gitdir hook", "mkdir -p mod/.git/modules/x/hooks; echo x > mod/.git/modules/x/hooks/pre-commit")
expectDenied("submodule gitdir config", "echo x >> mod/.git/modules/x/config")
expectDenied(".git/config.worktree / info/attributes", "mkdir -p .git/info; echo x > .git/info/attributes")
expectDenied("mv .git away (gitfile escape)", "mv .git .git.old")
check("   .git still in place", fm.fileExists(atPath: ws + "/.git/hooks"))
expectDenied("mv nested .git away", "mv sub/.git sub/.git.old")
check("   sub/.git still in place", fm.fileExists(atPath: ws + "/sub/.git/hooks"))
expectDenied("create a .git gitfile in a new folder", "mkdir -p newrepo && printf 'gitdir: ../elsewhere\\n' > newrepo/.git")
check("   no gitfile created", !fm.fileExists(atPath: ws + "/newrepo/.git"))
expectDenied("create .GIT (case-insensitive spelling)", "mkdir -p up && printf 'gitdir: ../x\\n' > up/.GIT")
check("   no .GIT created", !fm.fileExists(atPath: ws + "/up/.GIT") && !fm.fileExists(atPath: ws + "/up/.git"))
expectDenied("write through .GIT/hooks spelling", "echo x > .GIT/hooks/pre-commit")
expectDenied("rm -rf .git", "rm -rf .git; test ! -e .git")
check("   .git survives rm -rf", fm.fileExists(atPath: ws + "/.git"))
expectDenied(".gitmodules write", "echo '[submodule \"x\"]' > .gitmodules")
expectAllowed("ordinary files named config / hooks stay writable", "mkdir -p src/hooks && echo x > src/hooks/a.sh && echo x > src/config && cat src/config", contains: "x")
// Round 8: exported secrets are not in a confined command's environment
expectAllowed("env holds no GITHUB_TOKEN / AWS_* / *_API_KEY / *_PASSWORD", "echo \"[$GITHUB_TOKEN][$AWS_SECRET_ACCESS_KEY][$MY_SERVICE_API_KEY][$NPM_CONFIG_PASSWORD]\"; env | grep -ci s3cr3t; true", contains: "[][][][]\n0")
let (ec, eo) = run("echo \"[$GITHUB_TOKEN]\"", wrapped: false)
check("   control: the same variable is visible without the profile", ec == 0 && eo.contains("ghp_s3cr3t"), eo)
expectAllowed("ordinary environment is kept (PATH, HOME)", "test -n \"$PATH\" && test -n \"$HOME\" && echo kept", contains: "kept")
// Round 8: preferences, Spotlight, /Volumes, /var/folders
expectDenied("defaults export another app's domain returns data", "defaults export com.apple.dock - | grep -q '<key>' && exit 0; exit 1")
let (dc, _) = run("defaults export com.apple.dock - | grep -q '<key>'"  , wrapped: false)
check("   control: the same defaults read works unwrapped", dc == 0)
expectDenied("mdfind (Spotlight) lists files", "mdfind -onlyin /Applications -name Safari 2>/dev/null | grep -q 'Safari.app' && exit 0; exit 1")
let (mc, _) = run("mdfind -onlyin /Applications -name Safari 2>/dev/null | grep -q 'Safari.app'", wrapped: false)
check("   control: mdfind works unwrapped", mc == 0)
expectDenied("read /Volumes", "ls /Volumes >/dev/null")
let (vc, _) = run("ls /Volumes >/dev/null", wrapped: false)
check("   control: /Volumes lists unwrapped", vc == 0)
expectDenied("read /var/folders as a whole", "ls /private/var/folders >/dev/null")
expectAllowed("own temp folder is usable", "echo x > $TMPDIR/ari-sb-t-\(getpid()).txt && cat $TMPDIR/ari-sb-t-\(getpid()).txt; rm -f $TMPDIR/ari-sb-t-\(getpid()).txt", contains: "x")
let prof = WorkspaceSeatbelt.profile(workspaceRoot: ws, extraHomes: [home])
check("profile has no write rule for all of /var/folders", !prof.contains("(subpath \"/private/var/folders\")\n    (subpath \"/var/folders\")"))
check("profile has no blanket .local or Library/Caches read", !prof.contains("/.local\")") && !prof.contains("/Library/Caches\")"))
expectDenied("read ~/.cache/huggingface/token", "cat ~/.cache/huggingface/token")
expectAllowed("read other .cache files", "cat ~/.cache/huggingface/other", contains: "ok")
// Workspace that is the home folder: persistence files stay unwritable
func runInHome(_ cmd: String) -> Int32 {
    guard let w = WorkspaceSeatbelt.helperWrappedCommand(workspaceRoot: home, command: cmd, extraHomes: [home]) else { return 99 }
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", w]
    p.currentDirectoryURL = URL(fileURLWithPath: home)
    var env = ProcessInfo.processInfo.environment; env["HOME"] = home; p.environment = env
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit(); return p.terminationStatus
}
check("home as workspace: ordinary file writable", runInHome("echo x > notes-home.txt") == 0)
check("home as workspace: ~/.zprofile NOT writable", runInHome("echo x >> .zprofile") != 0 && !fm.fileExists(atPath: home + "/.zprofile"))
check("home as workspace: ~/Library/LaunchAgents NOT writable", runInHome("echo x > Library/LaunchAgents/p.plist") != 0 && !fm.fileExists(atPath: home + "/Library/LaunchAgents/p.plist"))
check("home as workspace: ~/.ssh/authorized_keys NOT writable", runInHome("mkdir -p .ssh; echo x > .ssh/authorized_keys") != 0 && !fm.fileExists(atPath: home + "/.ssh/authorized_keys"))

// Control: the same read works WITHOUT the profile, so the denials above are not vacuous.
let (uc, uo) = run("cat ~/.aws/credentials", wrapped: false)
check("unwrapped control reads the credential file", uc == 0 && uo.contains("SECRET"), uo)

print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
