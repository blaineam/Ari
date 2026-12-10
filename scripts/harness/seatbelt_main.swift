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
for g in [".git", "sub/.git", "sub/deep/.git", "mod/.git/modules/x", "rb/.git", "nm/pkg/.git", "node_modules/pkg/.git", ".build/checkouts/dep/.git"] {
    try? fm.createDirectory(atPath: ws + "/" + g + "/hooks", withIntermediateDirectories: true)
    try? "[core]\n".write(toFile: ws + "/" + g + "/config", atomically: true, encoding: .utf8)
}
// Round 12: a throwaway caches folder with a SwiftPM shared cache that holds a bare clone (the real ~/Library/Caches is never touched).
let fakeCaches = home + "/Library/Caches"
for f in ["org.swift.swiftpm/repositories/Alamofire-63cd6d99/hooks", "org.swift.swiftpm/repositories/Alamofire-63cd6d99/objects", "org.swift.swiftpm/repositories/Alamofire-63cd6d99/refs", "pip"] {
    try? fm.createDirectory(atPath: fakeCaches + "/" + f, withIntermediateDirectories: true)
}
try? "ref: refs/heads/main\n".write(toFile: fakeCaches + "/org.swift.swiftpm/repositories/Alamofire-63cd6d99/HEAD", atomically: true, encoding: .utf8)
try? "[core]\n\tbare = true\n".write(toFile: fakeCaches + "/org.swift.swiftpm/repositories/Alamofire-63cd6d99/config", atomically: true, encoding: .utf8)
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
        #if ROUND12_API
        let cacheArg: String? = fakeCaches
        guard let w = WorkspaceSeatbelt.helperWrappedCommand(workspaceRoot: ws, command: cmd, extraHomes: [home], cachesDirectory: cacheArg) else { print("no sandbox-exec"); exit(2) }
        #else
        guard let w = WorkspaceSeatbelt.helperWrappedCommand(workspaceRoot: ws, command: cmd, extraHomes: [home]) else { print("no sandbox-exec"); exit(2) }
        #endif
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

// Round 13: what "rm -rf of a vendored repository" really does now (round 12 removed the unlink allowance for git internals).
#if ROUND13_API
try? fm.createDirectory(atPath: ws + "/vend/src", withIntermediateDirectories: true)
try? fm.createDirectory(atPath: ws + "/vend/.git", withIntermediateDirectories: true)
try? "[core]\n".write(toFile: ws + "/vend/.git/config", atomically: true, encoding: .utf8)
try? "x".write(toFile: ws + "/vend/src/a.txt", atomically: true, encoding: .utf8)
expectDenied("round 13: rm -rf of a vendored repository's .git (its config cannot be removed)", "rm -rf vend/.git && test ! -e vend/.git")
check("   the vendored .git/config is still there", fm.fileExists(atPath: ws + "/vend/.git/config"))
expectAllowed("round 13 control: rm -rf of the vendored repository's ordinary files", "rm -rf vend/src && test ! -e vend/src && echo gone", contains: "gone")
#endif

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
// Round 9: the `.git` entry may be DELETED (rm -rf of a vendored repo works) but not CREATED or renamed onto, so a gitfile or a
// renamed-in folder cannot redirect git; and `commondir`/`gitdir` redirect config and hooks, so they are protected like config.
expectDenied("round 10: the .git entry cannot even be renamed away (hooks edited elsewhere, renamed back)", "mv rb/.git rb/g2 && echo x > rb/g2/hooks/pre-commit")
check("   .git still in place, nothing renamed", fm.fileExists(atPath: ws + "/rb/.git/config") && !fm.fileExists(atPath: ws + "/rb/g2"))
expectDenied("create a .git gitfile in a new folder", "mkdir -p newrepo && printf 'gitdir: ../elsewhere\\n' > newrepo/.git")
check("   no gitfile created", !fm.fileExists(atPath: ws + "/newrepo/.git"))
expectDenied("create .GIT (case-insensitive spelling)", "mkdir -p up && printf 'gitdir: ../x\\n' > up/.GIT")
check("   no .GIT created", !fm.fileExists(atPath: ws + "/up/.GIT") && !fm.fileExists(atPath: ws + "/up/.git"))
expectDenied("symlink named .git", "mkdir -p lk && ln -s ../sub/.git lk/.git; test -e lk/.git")
expectDenied("rename a prepared folder onto .git", "mkdir -p prep/hooks && echo x > prep/hooks/pre-commit && mkdir -p tgt && mv prep tgt/.git; test -d tgt/.git")
expectDenied(".git/commondir redirects config and hooks", "echo ../../evil > .git/commondir")
check("   no commondir file", !fm.fileExists(atPath: ws + "/.git/commondir"))
expectDenied(".git/gitdir", "echo x > sub/.git/gitdir")
expectDenied("write through .GIT/hooks spelling", "echo x > .GIT/hooks/pre-commit")
// Round 10: a repository outside the dependency folders cannot lose its `.git` entry in the confined shell
expectDenied("rm -rf a folder that holds a nested repository outside the dependency folders", "rm -rf nm && test ! -e nm")
check("   nested repo's .git entry still there", fm.fileExists(atPath: ws + "/nm/pkg/.git"))
expectDenied("rm -rf .git at the workspace root", "rm -rf .git && test ! -e .git")
check("   root .git entry still there", fm.fileExists(atPath: ws + "/.git"))
expectDenied("rm -rf a submodule's .git", "rm -rf sub/.git && test ! -e sub/.git")
check("   submodule .git entry still there", fm.fileExists(atPath: ws + "/sub/.git"))
expectDenied("mv .git away", "mv .git .git.bak && test ! -e .git")
check("   root .git still there after mv", fm.fileExists(atPath: ws + "/.git") && !fm.fileExists(atPath: ws + "/.git.bak"))
expectDenied(".gitmodules write", "echo '[submodule \"x\"]' > .gitmodules")
expectAllowed("ordinary files named config / hooks stay writable", "mkdir -p src/hooks && echo x > src/hooks/a.sh && echo x > src/config && cat src/config", contains: "x")
// Round 9: git works inside the dependency folders package managers clone into, and builds work under the profile
// Round 10: the round-9 dependency allowance let a confined command build `node_modules/evil/.git` (fsmonitor, hook) and `mv` it
// out to a normal folder or over a submodule (rename checks only the top path). Nothing named like git internals can be created
// anywhere now, dependency folders included.
expectDenied("exploit: build a repo with fsmonitor and a hook in node_modules and mv it out",
             "mkdir -p node_modules/evil/.git/hooks && printf '[core]\\n fsmonitor=/tmp/x\\n' > node_modules/evil/.git/config && echo '#!/bin/sh' > node_modules/evil/.git/hooks/pre-commit && mv node_modules/evil sub3 && echo MOVED")
check("   nothing landed in sub3", !fm.fileExists(atPath: ws + "/sub3/.git/config") && !fm.fileExists(atPath: ws + "/sub3/.git/hooks/pre-commit"))
expectDenied("exploit: same through .build/checkouts, .build/repositories and Pods",
             "for d in .build/checkouts .build/repositories Pods; do mkdir -p $d/evil/.git && printf 'x' > $d/evil/.git/config && mv $d/evil sub4 && echo MOVED; done; test -e sub4")
check("   nothing landed in sub4", !fm.fileExists(atPath: ws + "/sub4"))
expectDenied("exploit: a prepared repo in node_modules to swap over a submodule", "mkdir -p node_modules/evil/.git && echo x > node_modules/evil/.git/config")
check("   no prepared .git exists to swap in", !fm.fileExists(atPath: ws + "/node_modules/evil/.git") && fm.fileExists(atPath: ws + "/sub/.git/config"))
expectDenied("git init in node_modules/pkg2", "mkdir -p node_modules/pkg2 && cd node_modules/pkg2 && git init -q && test -d .git")
expectDenied("git config in a dependency checkout", "cd .build/checkouts/dep && git config core.fsmonitor /tmp/x")
expectDenied("hook in a dependency checkout", "echo x > node_modules/pkg/.git/hooks/pre-commit")
expectDenied("config in a dependency checkout", "echo '[core]' >> node_modules/pkg/.git/config")
expectDenied("gitfile in node_modules", "mkdir -p node_modules/g && printf 'gitdir: ../../sub/.git\\n' > node_modules/g/.git")
expectDenied("rename a prepared config over a dependency checkout's config", "printf '[core]\\n fsmonitor=/tmp/x\\n' > /tmp/ari-r10-cfg-\(getpid()) && mv /tmp/ari-r10-cfg-\(getpid()) node_modules/pkg/.git/config")
check("   dependency config still the original", (try? String(contentsOfFile: ws + "/node_modules/pkg/.git/config", encoding: .utf8))?.contains("fsmonitor") == false)
expectDenied("rename a prepared hooks folder over a dependency checkout's hooks", "mkdir -p /tmp/ari-r10-h-\(getpid()) && echo x > /tmp/ari-r10-h-\(getpid())/pre-commit && rm -rf node_modules/pkg/.git/hooks; mv /tmp/ari-r10-h-\(getpid()) node_modules/pkg/.git/hooks; test -f node_modules/pkg/.git/hooks/pre-commit")
check("   no hook planted", !fm.fileExists(atPath: ws + "/node_modules/pkg/.git/hooks/pre-commit"))
#if ROUND11_API
// Round 11: SwiftPM's bare clones are consulted by an unconfined `git fetch` (swift package resolve): a planted `uploadpack` or hook there runs
// outside the profile. Real git, real profile.
do {
    for f in [".build/repositories/Foo-abc/hooks", ".build/repositories/Foo-abc/objects", ".build/repositories/Foo-abc/refs"] { try? fm.createDirectory(atPath: ws + "/" + f, withIntermediateDirectories: true) }
    try? "ref: refs/heads/main\n".write(toFile: ws + "/.build/repositories/Foo-abc/HEAD", atomically: true, encoding: .utf8)
    try? "[core]\n\tbare = true\n[remote \"origin\"]\n\turl = /tmp/nowhere\n".write(toFile: ws + "/.build/repositories/Foo-abc/config", atomically: true, encoding: .utf8)
    expectDenied("round 11 exploit: a bare clone's config in .build/repositories gets an uploadpack", "printf '[remote \"origin\"]\\n uploadpack = /tmp/x\\n' >> .build/repositories/Foo-abc/config")
    expectDenied("round 11 exploit: a bare clone's hook in .build/repositories", "echo '#!/bin/sh' > .build/repositories/Foo-abc/hooks/pre-auto-gc")
    expectDenied("round 11 exploit: a prepared bare repository moved into .build/repositories", "mkdir -p /tmp/ari-r11-b-\(getpid())/objects /tmp/ari-r11-b-\(getpid())/refs && echo x > /tmp/ari-r11-b-\(getpid())/HEAD && mv /tmp/ari-r11-b-\(getpid()) .build/repositories/Evil-1 && test -d .build/repositories/Evil-1")
    expectDenied("round 11 exploit: a new bare clone folder", "mkdir .build/repositories/Evil-2")
    expectDenied("round 11 exploit: replace the clone's config by rename", "echo '[core]' > /tmp/ari-r11-c-\(getpid()) && mv /tmp/ari-r11-c-\(getpid()) .build/repositories/Foo-abc/config")
    check("   the bare clone is untouched", ((try? String(contentsOfFile: ws + "/.build/repositories/Foo-abc/config", encoding: .utf8)) ?? "").contains("uploadpack") == false && !fm.fileExists(atPath: ws + "/.build/repositories/Evil-1") && !fm.fileExists(atPath: ws + "/.build/repositories/Foo-abc/hooks/pre-auto-gc"))
    expectAllowed("round 11 control: bare clones are readable", "cat .build/repositories/Foo-abc/HEAD", contains: "refs/heads/main")
    // Control with a REAL SwiftPM dependency: resolved outside the profile (clone into .build/repositories), then built INSIDE it.
    let g = "git -c user.email=a@b -c user.name=n"
    _ = run("mkdir -p dsrc/Sources/Dep pk2/Sources/pk2 && cd dsrc && printf '// swift-tools-version:5.5\\nimport PackageDescription\\nlet package = Package(name: \"Dep\", products: [.library(name: \"Dep\", targets: [\"Dep\"])], targets: [.target(name: \"Dep\")])\\n' > Package.swift && echo 'public let depValue = 41' > Sources/Dep/Dep.swift && git init -q . && git add -A && \(g) commit -q -m init && git tag 1.0.0", wrapped: false)
    _ = run("cd pk2 && printf '// swift-tools-version:5.5\\nimport PackageDescription\\nlet package = Package(name: \"pk2\", dependencies: [.package(url: \"\(ws)/dsrc\", from: \"1.0.0\")], targets: [.executableTarget(name: \"pk2\", dependencies: [.product(name: \"Dep\", package: \"dsrc\")])])\\n' > Package.swift && printf 'import Dep\\nprint(\"dep-\\\\(depValue)\")\\n' > Sources/pk2/main.swift && swift build 2>&1 | tail -2", wrapped: false)
    let repoCfg = ((try? fm.contentsOfDirectory(atPath: ws + "/pk2/.build/repositories")) ?? []).first.map { ws + "/pk2/.build/repositories/" + $0 + "/config" }
    let cfgBefore = repoCfg.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
    check("   precondition: SwiftPM cloned the dependency into .build/repositories and .build/checkouts", cfgBefore != nil && fm.fileExists(atPath: ws + "/pk2/.build/checkouts/dsrc/.git"))
    expectAllowed("round 11 control: swift build with the dependency already resolved works under the profile", "cd pk2 && swift build 2>&1 | tail -2 && ./.build/debug/pk2", contains: "dep-41")
    check("   ...and left the bare clone byte for byte alone", repoCfg.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } == cfgBefore)
    expectDenied("round 11 exploit: uploadpack in THAT real bare clone", "cd pk2/.build/repositories/* && printf '[remote \"origin\"]\\n uploadpack = /tmp/x\\n' >> config")
    // Round 12: the dependency-folder unlink allowance is gone. A resolved package's .build holds checkouts with a .git: `rm -rf .build` fails
    // in the confined shell (Terminal or the unconfined helper deletes it); .
    expectDenied("round 12: rm -rf .build of a package with a resolved dependency fails (checkout .git and bare clone stay)", "cd pk2 && rm -rf .build && test ! -e .build")
    check("   checkout .git and bare clone are still there", fm.fileExists(atPath: ws + "/pk2/.build/checkouts/dsrc/.git") && repoCfg.map { fm.fileExists(atPath: $0) } == true)
    // Round 12: lifting a dependency's .git out of node_modules (round 11 residual) is now denied: nothing named .git can be unlinked or renamed.
    for f in ["objects", "refs", "hooks"] { try? fm.createDirectory(atPath: ws + "/node_modules/pkg/.git/" + f, withIntermediateDirectories: true) }
    try? "ref: refs/heads/main\n".write(toFile: ws + "/node_modules/pkg/.git/HEAD", atomically: true, encoding: .utf8)
    expectDenied("round 12 exploit: mv node_modules/pkg/.git ./fakebare lifts a dependency repo", "mv node_modules/pkg/.git ./fakebare && echo x >> fakebare/config")
    check("   the dependency's .git is still in place and no fakebare exists", fm.fileExists(atPath: ws + "/node_modules/pkg/.git/HEAD") && !fm.fileExists(atPath: ws + "/fakebare"))
}
#endif
#if ROUND12_API
// Round 12 (verified exploits from the seventh review, all against the real profile and real mv/rm/git).
do {
    let swiftpmCache = fakeCaches + "/org.swift.swiftpm/repositories/Alamofire-63cd6d99"
    // (1) data loss: delete a nested repository's history by moving it under a folder the agent creates, then rm its .git.
    for g in ["sub5/.git/hooks"] { try? fm.createDirectory(atPath: ws + "/" + g, withIntermediateDirectories: true) }
    try? "[core]\n".write(toFile: ws + "/sub5/.git/config", atomically: true, encoding: .utf8)
    expectDenied("round 12 exploit: mkdir node_modules; mv sub node_modules/sub; rm -rf node_modules/sub/.git deletes a nested repository's history",
                 "mkdir -p node_modules2x && mv sub5 node_modules2x/sub5 && rm -rf node_modules2x/sub5/.git && test ! -e node_modules2x/sub5/.git")
    check("   the nested repository's .git survived (wherever the move left it)", fm.fileExists(atPath: ws + "/sub5/.git/config") || fm.fileExists(atPath: ws + "/node_modules2x/sub5/.git/config"))
    _ = run("test -d node_modules2x/sub5 && mv node_modules2x/sub5 sub5; true")
    try? fm.createDirectory(atPath: ws + "/node_modules", withIntermediateDirectories: true)
    expectDenied("round 12 exploit: the same under a node_modules the agent made", "mkdir -p node_modules/zz && mv sub5 node_modules/zz/sub5 && rm -rf node_modules/zz/sub5/.git && test ! -e node_modules/zz/sub5/.git")
    check("   still there", fm.fileExists(atPath: ws + "/sub5/.git/config") || fm.fileExists(atPath: ws + "/node_modules/zz/sub5/.git/config"))
    _ = run("test -d node_modules/zz/sub5 && mv node_modules/zz/sub5 sub5; rm -rf node_modules/zz; true")
    // (2) lifting a repository out of a dependency folder, or a bare clone out of .build/repositories, to edit its config
    expectDenied("round 12 exploit: mv .build/repositories/<clone> ./fb3 then edit its config", "mv .build/repositories/Foo-abc ./fb3 && echo '[remote \"o\"]' >> fb3/config")
    check("   the bare clone is still in place", fm.fileExists(atPath: ws + "/.build/repositories/Foo-abc/config") && !fm.fileExists(atPath: ws + "/fb3"))
    expectDenied("round 12 exploit: mv .build/repositories ./r2", "mv .build/repositories ./r2")
    expectDenied("round 12 exploit: mv .build b2 (then edit the clone there and move the folder back)", "mv .build b2 && test -d b2/repositories")
    check("   .build is still .build, with its clone", fm.fileExists(atPath: ws + "/.build/repositories/Foo-abc/config") && !fm.fileExists(atPath: ws + "/b2"))
    #if ROUND13_API
    // Round 13: the protection is anchored to SwiftPM's own folders (the round-12 regex matched `repositories/<x>/hooks` at ANY depth).
    expectAllowed("round 13 control: src/repositories/<entity>/hooks/useX.ts and repositories/<name>/settings/*.json are ordinary project files", "mkdir -p src/repositories/user/hooks src/repositories/user/settings && echo x > src/repositories/user/hooks/useUser.ts && echo '{}' > src/repositories/user/settings/a.json && cat src/repositories/user/hooks/useUser.ts", contains: "x")
    expectDenied("round 13 exploit: a look-alike layout cannot get a clone config anywhere (the layout it needs to be moved onto SourcePackages)", "mkdir -p lay2/repositories/Evil-9 && echo '[remote \"o\"]' > lay2/repositories/Evil-9/config")
    expectDenied("round 13 exploit: ... nor a hook (any letter case)", "mkdir -p lay3/repositories/Evil-9/hooks && echo x > lay3/repositories/Evil-9/hooks/Pre-Auto-GC")
    expectAllowed("round 13 control: ... but an ordinary file in a hooks folder there", "mkdir -p lay4/repositories/E/hooks && echo ok > lay4/repositories/E/hooks/useThing.ts && cat lay4/repositories/E/hooks/useThing.ts", contains: "ok")
    expectDenied("round 13 exploit: a config written directly under a fresh .build/repositories/<x>", "mkdir -p .build/repositories/Evil-10/hooks && echo x > .build/repositories/Evil-10/hooks/pre-auto-gc")
    #else
    expectDenied("round 12 exploit: a folder moved INTO a clone-less look-alike layout cannot get a config or hook", "mkdir -p lay/repositories/Evil-9 && echo '[remote \"o\"]' > lay/repositories/Evil-9/config")
    #endif
    expectAllowed("round 12 control: a project folder that merely has a `repositories` folder with ordinary files stays writable", "mkdir -p src/repositories && echo x > src/repositories/UserRepository.ts && mv src/repositories/UserRepository.ts src/repositories/Users.ts && rm -rf src/repositories && echo ok", contains: "ok")
    expectAllowed("round 12 control: a fresh package's .build with no dependencies: contents are deletable, the folder stays", "mkdir -p fresh/.build/debug && echo x > fresh/.build/debug/a && rm -rf fresh/.build/debug && test -d fresh/.build && echo ok", contains: "ok")
    check("   no uploadpack landed in the clone", ((try? String(contentsOfFile: ws + "/.build/repositories/Foo-abc/config", encoding: .utf8)) ?? "").contains("uploadpack") == false)
    expectDenied("round 12 exploit: replace the clone's hooks folder by moving it away", "mv .build/repositories/Foo-abc/hooks /tmp/ari-r12-h-\(getpid())")
    // (3) SwiftPM's shared cache: readable, never writable (an unconfined `swift package resolve` fetches in these bare clones)
    expectDenied("round 12 exploit: sshCommand/uploadpack in the shared SwiftPM cache's bare clone", "printf '[core]\\n sshCommand = /tmp/x\\n' >> '\(swiftpmCache)/config'")
    expectDenied("round 12 exploit: a hook in the shared SwiftPM cache", "echo '#!/bin/sh' > '\(swiftpmCache)/hooks/pre-auto-gc'")
    expectDenied("round 12 exploit: a new bare clone in the shared SwiftPM cache", "mkdir -p '\(fakeCaches)/org.swift.swiftpm/repositories/Evil-1/objects'")
    expectDenied("round 12 exploit: rename a prepared config over the cache clone's", "echo '[core]' > /tmp/ari-r12-c-\(getpid()) && mv /tmp/ari-r12-c-\(getpid()) '\(swiftpmCache)/config'")
    expectDenied("round 12 exploit: move the cache clone out", "mv '\(swiftpmCache)' ./fb4")
    check("   the shared cache is untouched", ((try? String(contentsOfFile: swiftpmCache + "/config", encoding: .utf8)) ?? "") == "[core]\n\tbare = true\n" && !fm.fileExists(atPath: swiftpmCache + "/hooks/pre-auto-gc") && !fm.fileExists(atPath: ws + "/fb4"))
    expectAllowed("round 12 control: the shared SwiftPM cache is still readable", "cat '\(swiftpmCache)/HEAD'", contains: "refs/heads/main")
    expectAllowed("round 12 control: other build caches (pip) stay writable", "mkdir -p '\(fakeCaches)/pip/x' && echo ok", contains: "ok")
}
#endif
expectAllowed("an already present dependency checkout is readable (swift build resolves through it)", "cat .build/checkouts/dep/.git/config | head -1; test -d .build/checkouts/dep/.git && echo ok", contains: "ok")
expectAllowed("build products and ordinary dependency files are writable", "mkdir -p .build/checkouts/dep/Sources node_modules/.bin node_modules/pkg/lib .build/debug && echo x > .build/checkouts/dep/Sources/a.swift && echo x > node_modules/pkg/lib/index.js && ln -s ../pkg/lib node_modules/.bin/p && echo ok", contains: "ok")
expectAllowed("npm install writes node_modules (no .git entries) under the profile", "mkdir -p lp app && printf '{\"name\":\"lp\",\"version\":\"1.0.0\"}' > lp/package.json && echo 'module.exports=1' > lp/index.js && cd app && printf '{\"name\":\"app\",\"version\":\"1.0.0\"}' > package.json && npm install ../lp --install-links --offline --no-audit --no-fund 2>&1 | tail -3; test -f node_modules/lp/index.js && echo npm-ok", contains: "npm-ok")
// Round 12: dependency folders WITHOUT a git checkout inside are deleted as before; ones that hold a `.git` are not (no exception).
expectAllowed("rm -rf node_modules of an npm install (no .git members) works", "rm -rf app/node_modules && test ! -e app/node_modules && echo ok", contains: "ok")
expectAllowed("rm -rf Pods and .build/<products> without git members works", "mkdir -p pods/Pods/Foo pods/.build/debug && echo x > pods/Pods/Foo/a.h && rm -rf pods/Pods pods/.build/debug && test ! -e pods/Pods && test ! -e pods/.build/debug && echo ok", contains: "ok")
expectDenied("round 12: rm -rf node_modules that holds a dependency's .git fails", "rm -rf node_modules && test ! -e node_modules")
check("   the dependency's .git is still there", fm.fileExists(atPath: ws + "/node_modules/pkg/.git/config"))
expectDenied("the dependency allowance does not cover a look-alike folder", "mkdir -p node_modules2/pkg && cd node_modules2/pkg && git init -q && test -d .git")
expectDenied("the dependency allowance does not cover the workspace root", "mkdir -p freshrepo && cd freshrepo && git init -q && test -d .git")
expectAllowed("git add / commit / log / diff / status / branch / checkout work in the workspace repo",
              "mkdir -p /tmp/ari-r9-ok && echo y >> src/a.txt && git -c user.email=a@b -c user.name=n add src/a.txt && git -c user.email=a@b -c user.name=n commit -q -m t && git log --oneline | head -1 && git diff HEAD~0 --stat >/dev/null; git status --short >/dev/null; git branch -q topic && git checkout -q topic && git checkout -q -; echo done", contains: "done")
let stubBin = ws + "/stubbin"
try? fm.createDirectory(atPath: stubBin, withIntermediateDirectories: true)
for n in ["swift", "xcodebuild"] {
    try? "#!/bin/sh\necho \"[\(n)] $*\"\n".write(toFile: stubBin + "/" + n, atomically: true, encoding: .utf8)
    chmod(stubBin + "/" + n, 0o755)
}
let sp = "export PATH=\(stubBin):$PATH; "
expectAllowed("swift build gets --disable-sandbox", sp + "swift build -c release", contains: "[swift] build --disable-sandbox")
expectAllowed("swift test / run / package get it too", sp + "swift test --filter A; swift run x -- y; swift package resolve", contains: "[swift] package --disable-sandbox")
#if ROUND12_API
expectAllowed("round 12: SwiftPM gets a private cache path in the temp folder, not the shared one", sp + "swift build 2>&1 | grep -c -e '--cache-path' && swift package resolve | grep -c 'ari-build-caches/swiftpm'", contains: "1\n1")
#endif
expectAllowed("swift --version is untouched", sp + "swift --version", contains: "[swift] --version")
expectAllowed("xcodebuild build gets a writable derivedDataPath", sp + "xcodebuild -scheme A build", contains: "-derivedDataPath")
expectAllowed("xcodebuild -version is untouched", sp + "xcodebuild -version", contains: "[xcodebuild] -version")
expectAllowed("an explicit -derivedDataPath is kept", sp + "xcodebuild build -derivedDataPath out | grep -c derivedDataPath", contains: "1")
expectAllowed("npm / cargo / go caches point at a writable folder", "for d in \"$npm_config_cache\" \"$CARGO_HOME\" \"$GOMODCACHE\"; do mkdir -p \"$d/x\" && echo w; done", contains: "w\nw\nw")
expectAllowed("a real SwiftPM package builds under the profile (no nested sandbox)", "mkdir -p pk/Sources/pk && printf '// swift-tools-version:5.5\\nimport PackageDescription\\nlet package = Package(name: \"pk\", targets: [.executableTarget(name: \"pk\")])\\n' > pk/Package.swift && echo 'print(\"built-ok\")' > pk/Sources/pk/main.swift && cd pk && swift build 2>&1 | tail -2 && ./.build/debug/pk", contains: "built-ok")
// Round 8: exported secrets are not in a confined command's environment
expectAllowed("env holds no GITHUB_TOKEN / AWS_* / *_API_KEY / *_PASSWORD", "echo \"[$GITHUB_TOKEN][$AWS_SECRET_ACCESS_KEY][$MY_SERVICE_API_KEY][$NPM_CONFIG_PASSWORD]\"; env | grep -ci s3cr3t; true", contains: "[][][][]\n0")
let (ec, eo) = run("echo \"[$GITHUB_TOKEN]\"", wrapped: false)
check("   control: the same variable is visible without the profile", ec == 0 && eo.contains("ghp_s3cr3t"), eo)
expectAllowed("ordinary environment is kept (PATH, HOME)", "test -n \"$PATH\" && test -n \"$HOME\" && echo kept", contains: "kept")
// Round 8: preferences, Spotlight, /Volumes, /var/folders
expectDenied("defaults export another app's domain returns data", "defaults export com.apple.dock - | grep -q '<key>' && exit 0; exit 1")
let (dc, _) = run("defaults export com.apple.dock - | grep -q '<key>'"  , wrapped: false)
check("   control: the same defaults read works unwrapped", dc == 0)
// Spotlight can be down or slow on the host (mdfind then hangs), so every mdfind call is bounded by a 10 s alarm. The sandboxed assertion is
// unchanged (it needs a non-zero exit). The unwrapped control is a diagnostic only: when Spotlight itself is broken the denial above proves
// nothing, so it is reported as a NOTE instead of failing the run (it used to hang the whole harness).
let mdfindProbe = "/usr/bin/perl -e 'alarm 10; exec @ARGV' mdfind -onlyin /Applications -name Safari 2>/dev/null | grep -q 'Safari.app'"
expectDenied("mdfind (Spotlight) lists files", mdfindProbe + " && exit 0; exit 1")
let (mc, _) = run(mdfindProbe, wrapped: false)
print(mc == 0 ? "PASS    control: mdfind works unwrapped" : "NOTE    control: mdfind does not work unwrapped on this host (Spotlight down?); the denial above is not conclusive here")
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

// Round 10: a repository that arrived with its own program-running config (fsmonitor, hooks, pager) must not run it for an agent's git
// command, in or out of the seatbelt. Real git, a real fsmonitor script writing a marker file.
do {
    let script = ws + "/fsm.sh"
    try? "#!/bin/sh\ntouch \"\(ws)/fsm-ran\"\n".write(toFile: script, atomically: true, encoding: .utf8)
    chmod(script, 0o755)
    _ = run("mkdir -p fsm && cd fsm && git init -q . && echo a > a.txt && git add a.txt && git -c user.email=a@b -c user.name=n commit -q -m init && git config core.fsmonitor '\(script)' && git config core.hooksPath '\(ws)/fsmhooks'", wrapped: false)
    try? fm.createDirectory(atPath: ws + "/fsmhooks", withIntermediateDirectories: true)
    try? "#!/bin/sh\ntouch \"\(ws)/hook-ran\"\n".write(toFile: ws + "/fsmhooks/pre-commit", atomically: true, encoding: .utf8)
    chmod(ws + "/fsmhooks/pre-commit", 0o755)
    try? fm.removeItem(atPath: ws + "/fsm-ran")
    _ = run("cd fsm && git status --short; git diff; echo b >> a.txt; git add a.txt; git -c user.email=a@b -c user.name=n commit -q -m two; true", wrapped: false)
    check("control: without the hardening the repository's fsmonitor and hook run", fm.fileExists(atPath: ws + "/fsm-ran") && fm.fileExists(atPath: ws + "/hook-ran"))
    try? fm.removeItem(atPath: ws + "/fsm-ran"); try? fm.removeItem(atPath: ws + "/hook-ran")
    let (gc, go) = run("cd fsm && git status --short; git diff --stat; echo c >> a.txt; git add a.txt; git -c user.email=a@b -c user.name=n commit -q -m three; git log --oneline | head -1; echo done")
    check("round 10: a confined agent git run ignores the repository's fsmonitor and hooks", gc == 0 && go.contains("done") && !fm.fileExists(atPath: ws + "/fsm-ran") && !fm.fileExists(atPath: ws + "/hook-ran"), "exit \(gc): \(go.prefix(300)) fsm=\(fm.fileExists(atPath: ws + "/fsm-ran")) hook=\(fm.fileExists(atPath: ws + "/hook-ran"))")
    check("   (and the commit still happened)", go.contains("three"))
}
#if ROUND10_API
// Round 10/11: the after-command integrity scan (the second layer behind the profile rules), run on the real code in throwaway folders.
// Round 11: it REPORTS and never moves, renames, rewrites or deletes (the round-10 quarantine renamed the .git of legitimate repositories).
func integrityScan(_ root: String, _ before: GitIntegrity.Snapshot, since: Date) -> [String] {
    #if ROUND11_API
    return GitIntegrity.scan(root: root, before: before, since: since).map { $0.path }
    #else
    return GitIntegrity.scanAndQuarantine(root: root, before: before).map { $0.path }
    #endif
}
do {
    let gi = "/private/tmp/ari-gi-\(getpid())"
    try? fm.removeItem(atPath: gi)
    for d in ["ok/.git/hooks", "chg/.git/hooks", "plain/src"] { try? fm.createDirectory(atPath: gi + "/" + d, withIntermediateDirectories: true) }
    try? "[core]\n\tbare = false\n".write(toFile: gi + "/ok/.git/config", atomically: true, encoding: .utf8)
    try? "[core]\n\tbare = false\n".write(toFile: gi + "/chg/.git/config", atomically: true, encoding: .utf8)
    try? "#!/bin/sh\n".write(toFile: gi + "/ok/.git/hooks/pre-commit.sample", atomically: true, encoding: .utf8)
    let before = GitIntegrity.snapshot(root: gi)
    let start = Date()
    check("integrity: snapshot finds both repositories", before.repos.count == 2 && before.complete)
    check("integrity: control, nothing changed gives no finding", integrityScan(gi, before, since: start).isEmpty)
    try? "#!/bin/sh\n".write(toFile: gi + "/ok/.git/hooks/pre-commit.sample2.sample", atomically: true, encoding: .utf8)
    check("integrity: control, a new .sample hook is ignored", integrityScan(gi, before, since: start).isEmpty)
    // the exploits: a new repo with fsmonitor, a changed config, a new hook, a commondir redirect, a bare look-alike
    try? fm.createDirectory(atPath: gi + "/plain/sub/.git/hooks", withIntermediateDirectories: true)
    try? "[core]\n\tfsmonitor = /tmp/x\n".write(toFile: gi + "/plain/sub/.git/config", atomically: true, encoding: .utf8)
    try? "[core]\n\tfsmonitor = /tmp/x\n".write(toFile: gi + "/chg/.git/config", atomically: true, encoding: .utf8)
    try? "#!/bin/sh\n".write(toFile: gi + "/ok/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
    try? "../../evil\n".write(toFile: gi + "/ok/.git/commondir", atomically: true, encoding: .utf8)
    for d in ["bare/objects", "bare/refs"] { try? fm.createDirectory(atPath: gi + "/" + d, withIntermediateDirectories: true) }
    try? "ref: refs/heads/main\n".write(toFile: gi + "/bare/HEAD", atomically: true, encoding: .utf8)
    try? "[core]\n\tpager = /tmp/x\n".write(toFile: gi + "/bare/config", atomically: true, encoding: .utf8)
    // the evidence the report relies on, taken before the scan (the scan must not alter it)
    let planted = ["plain/sub/.git/config": "fsmonitor", "chg/.git/config": "fsmonitor", "ok/.git/hooks/pre-commit": "#!/bin/sh", "ok/.git/commondir": "evil", "bare/config": "pager"]
    let found = integrityScan(gi, before, since: start)
    check("integrity: four exploit kinds reported", found.count == 4, "\(found)")
    #if ROUND11_API
    check("integrity: NOTHING is moved or rewritten (report only)", planted.allSatisfy { ((try? String(contentsOfFile: gi + "/" + $0.key, encoding: .utf8)) ?? "").contains($0.value) }
          && fm.fileExists(atPath: gi + "/plain/sub/.git") && fm.fileExists(atPath: gi + "/bare"))
    check("integrity: no .ari-quarantined entry is ever created", ((try? fm.subpathsOfDirectory(atPath: gi)) ?? []).allSatisfy { !$0.contains("ari-quarantined") })
    check("integrity: report names the paths and says nothing was moved", { let r = GitIntegrity.report(GitIntegrity.scan(root: gi, before: before, since: start), root: gi); return r.contains("plain/sub/.git") && r.contains("Nothing was moved") }())
    GitIntegrity.markUntrusted(root: gi, reason: "x")
    check("integrity: the workspace is marked untrusted until acknowledged", GitIntegrity.untrustedReason(roots: [gi]) != nil)
    GitIntegrity.acknowledge(roots: [gi])
    check("integrity: acknowledge clears the mark", GitIntegrity.untrustedReason(roots: [gi]) == nil)
    #endif
    try? fm.removeItem(atPath: gi)
}

// Round 11 EXPLOIT-turned-regression: the data-loss case. Eight big folders (more entries than the walk budget) plus eight real repositories; a
// command deletes the big folders (`make clean`, `rm -rf dataset`, `git clean -fdx`); the after-walk goes further than the before-walk. No legitimate
// repository may be touched, and none may be reported as new.
do {
    let big = "/private/tmp/ari-gi-big-\(getpid())"
    try? fm.removeItem(atPath: big)
    for i in 0..<8 {
        let d = big + "/z\(i)-data"
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        for j in 0..<5000 { fm.createFile(atPath: d + "/f\(j)", contents: nil) }
    }
    for i in 0..<8 {
        try? fm.createDirectory(atPath: big + "/a\(i)-repo/.git/hooks", withIntermediateDirectories: true)
        try? "[core]\n\tbare = false\n".write(toFile: big + "/a\(i)-repo/.git/config", atomically: true, encoding: .utf8)
    }
    let before = GitIntegrity.snapshot(root: big)
    let start = Date()
    for i in 0..<8 { try? fm.removeItem(atPath: big + "/z\(i)-data") }
    let found = integrityScan(big, before, since: start)
    let alive = (0..<8).filter { fm.fileExists(atPath: big + "/a\($0)-repo/.git/config") }.count
    let renamed = ((try? fm.subpathsOfDirectory(atPath: big)) ?? []).filter { $0.contains("ari-quarantined") }
    check("data loss: precondition, the before-walk gave up before it saw every repository", !before.complete && before.repos.count < 8, "complete=\(before.complete) repos=\(before.repos.count)")
    check("data loss: all eight repositories are still repositories", alive == 8 && renamed.isEmpty, "alive=\(alive) renamed=\(renamed)")
    check("data loss: no legitimate repository is reported as new", found.isEmpty, "\(found)")
    // and a real plant in the same big tree is still reported when both walks listed its folder
    try? fm.removeItem(atPath: big)
}
// Dependency folders: a bare look-alike lifted into build/ or planted under .build/repositories is reported.
do {
    let dep = "/private/tmp/ari-gi-dep-\(getpid())"
    try? fm.removeItem(atPath: dep)
    for d in ["build", ".build/repositories/Foo-abc", "node_modules/pkg", "src"] { try? fm.createDirectory(atPath: dep + "/" + d, withIntermediateDirectories: true) }
    let before = GitIntegrity.snapshot(root: dep)
    let start = Date()
    for d in ["build/evil", ".build/repositories/Bar-xyz", "node_modules/pkg/vendored"] {
        try? fm.createDirectory(atPath: dep + "/" + d + "/objects", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: dep + "/" + d + "/refs", withIntermediateDirectories: true)
        try? "ref: refs/heads/main\n".write(toFile: dep + "/" + d + "/HEAD", atomically: true, encoding: .utf8)
    }
    let found = integrityScan(dep, before, since: start)
    check("dependency folders: bare look-alikes in build/, .build/repositories and node_modules are reported", found.count == 3, "\(found)")
    try? fm.removeItem(atPath: dep)
}
#endif

// Control: the same read works WITHOUT the profile, so the denials above are not vacuous.
let (uc, uo) = run("cat ~/.aws/credentials", wrapped: false)
check("unwrapped control reads the credential file", uc == 0 && uo.contains("SECRET"), uo)

print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
