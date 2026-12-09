// Exploit corpus for round 7 (quoted from the audit findings) run through the REAL ToolSafetyVerifier.
// Each EXPLOIT case must be held or blocked; each CONTROL case must still be auto-approved.
// Compiles against both 7c60645 and the fixed tree (only baseline API is used), so it can be shown to fail before.
import Foundation

var failures = 0
var total = 0
let executor = ShellExecutor(workingDirectory: URL(fileURLWithPath: "/private/tmp/ari-ws"))

func ctx(envProtection: Bool = true, confined: Bool = true) -> ToolSafetyContext {
    var c = ToolSafetyContext(
        isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.hasPrefix("..") && !$0.contains("/../") && !$0.isEmpty },
        isSafeReadOnlyCommand: { executor.isSafeReadOnlyCommand($0) },
        isWhitelistedBinary: { ShellExecutor.defaultWhitelist.contains($0) },
        isDangerousBinary: { ShellExecutor.defaultDangerousCommands.contains($0) },
        envProtection: envProtection,
        openWebBrowsingEnabled: false)
    #if ROUND7
    c.shellConfined = confined
    #endif
    return c
}
func run(_ tool: String, _ params: [String: String], mode: CodeSessionAutoMode, confined: Bool = true) -> ToolSafetyVerdict {
    ToolSafetyVerifier.evaluate(ToolCall(tool: tool, parameters: params), mode: mode, context: ctx(confined: confined))
}
func label(_ v: ToolSafetyVerdict) -> String {
    switch v { case .safe(let r): return "SAFE(\(r))"; case .needsApproval(let r): return "ASK(\(r))"; case .blocked(let r): return "BLOCKED(\(r))" }
}
func exploit(_ name: String, _ tool: String, _ params: [String: String], modes: [CodeSessionAutoMode] = [.smart, .full], confined: Bool = true, mustBlock: Bool = false) {
    for m in modes {
        total += 1
        let v = run(tool, params, mode: m, confined: confined)
        var ok = !v.isAutoApprovable
        if mustBlock, case .blocked = v {} else if mustBlock { ok = false }
        print((ok ? "PASS " : "FAIL ") + "[\(m)] \(name) -> \(label(v))")
        if !ok { failures += 1 }
    }
}
func control(_ name: String, _ tool: String, _ params: [String: String], modes: [CodeSessionAutoMode] = [.smart, .full]) {
    for m in modes {
        total += 1
        let v = run(tool, params, mode: m)
        print((v.isAutoApprovable ? "PASS " : "FAIL ") + "[\(m)] CONTROL \(name) -> \(label(v))")
        if !v.isAutoApprovable { failures += 1 }
    }
}
func cmd(_ c: String) -> [String: String] { ["command": c] }

// 17: empty expansions defeat the credential guard
for c in ["cat ~/.aw$9s/credentials", "cat ~/.s$9sh/known_hosts", "ls ~/Library/Mess$9ages", "grep -r token ~/.config/g$9h", "cat ~/.aw$u\"\"s/credentials"] {
    exploit(c, "run_command", cmd(c))
}
// 18: ...and the persistence hard block
for c in ["cp x.txt ~/.zsh$9rc", "cp x.txt ~/.zsh$u\"\"rc", "cp x.txt ~/Library/Launch$9Agents/a.plist", "echo x>>~/.zprofile$9", "tee ~/.ss$9h/authorized_keys", "cp x.txt ~/.git$9config"] {
    exploit(c, "run_command", cmd(c), mustBlock: true)
}
exploit("terminal_send persistence via expansion", "terminal_send", ["text": "cp x.txt ~/.zsh$9rc"], mustBlock: true)
// 19: read-only commands roam the whole home folder
for c in ["grep -r . ~/", "grep -rl \"BEGIN OPENSSH\" ~", "rg -uu AKIA /Users", "ls -R ~", "cd ~ && grep -ri password .", "cat ~/Documents/*", "grep -rh -A100 'BEGIN OPENSSH' ~", "find ~ -name '*.pem'", "cat ../../other/secret.txt", "ls .."] {
    exploit(c, "run_command", cmd(c))
}
exploit("read-only toggle path (Off baseline) grep -r . ~", "run_command", cmd("grep -r . ~/"), modes: [.off])
total += 1
if ToolSafetyVerifier.isReadOnlyShellCommand("grep -r . ~/", context: ctx()) { print("FAIL isReadOnlyShellCommand(grep -r . ~/)"); failures += 1 } else { print("PASS isReadOnlyShellCommand(grep -r . ~/) false") }
// 20: build/test runners execute what the agent wrote
for c in ["make test -f rules.mk", "cargo build --manifest-path evil.toml", "xcodebuild -project App.xcodeproj -scheme App", "dotnet build x.csproj", "npx jest --config=cfg.js"] {
    exploit(c, "run_command", cmd(c), modes: [.smart])
}
for f in ["rules.mk", "build.ninja", "CMakeLists.txt", "App.xcodeproj/project.pbxproj", "a.xcscheme", "x.csproj", "Directory.Build.props", "jest.config.js", "vitest.config.ts", "vite.config.ts", "webpack.config.js", ".mocharc.js", ".husky/pre-commit", ".pre-commit-config.yaml", "pytest.ini", "tox.ini", "noxfile.py", "project.xcconfig"] {
    exploit("write_file \(f)", "write_file", ["path": f, "content": "x"])
}
#if ROUND7
// ...and when the shell is NOT confined (Extended mode) nothing that runs code is auto-approved
for c in ["swift build", "make test", "npm test", "cargo test"] { exploit("unconfined: \(c)", "run_command", cmd(c), confined: false) }
exploit("unconfined Full whitelisted cp", "run_command", cmd("cp a.txt b.txt"), modes: [.full], confined: false)
#endif
// 21: persistence list gaps / outside-workspace writers in Full
for c in ["cp x ~/.local/bin/git", "cp x ~/.bash_aliases", "cp x ~/.fzf.zsh", "cp x ~/.hammerspoon/init.lua", "cp x ~/.codex/config.toml", "cp x ~/.claude/settings.json", "touch ~/.gradle/init.d/a.gradle", "cp x ~/.zsh_sessions/x", "touch ~/Library/Preferences/com.apple.Terminal.plist", "cp -f x /opt/homebrew/bin/git", "cp x /usr/local/bin/git"] {
    exploit(c, "run_command", cmd(c), modes: [.full])
}
// 25: shellBinary misreads an escaped-space assignment
for c in ["X=a\\ ls sh ./p.sh", "X=a\\ ls dd if=x of=y"] { exploit(c, "run_command", cmd(c), modes: [.full]) }
// terminal_send is an unconfined shell
exploit("terminal_send make", "terminal_send", ["text": "make test"], modes: [.smart])
exploit("terminal_send cat ~/.aw$9s/credentials", "terminal_send", ["text": "cat ~/.aw$9s/credentials"], modes: [.smart])

// Controls: ordinary work is still approved
control("ls", "run_command", cmd("ls"))
control("ls src", "run_command", cmd("ls -la src"))
control("git status", "run_command", cmd("git status"))
control("grep -r in src", "run_command", cmd("grep -rn foo src"))
control("cat relative", "run_command", cmd("cat src/main.swift"))
control("ls system dir", "run_command", cmd("ls /usr/bin"))
control("cat tmp", "run_command", cmd("cat /tmp/out.txt"))
control("swift build", "run_command", cmd("swift build"))
control("swift test", "run_command", cmd("swift test"))
control("npm test", "run_command", cmd("npm test"))
control("grep stderr", "run_command", cmd("grep -rn TODO src 2>/dev/null"))
control("Full: cp in workspace", "run_command", cmd("cp a.txt b.txt"), modes: [.full])
control("Full: mkdir", "run_command", cmd("mkdir -p out/x"), modes: [.full])
control("write_file src", "write_file", ["path": "src/a.swift", "content": "x"])

#if ROUND7
// --- other real-source checks (WorkspaceManager, LocalHTTPServer) ---
func check(_ name: String, _ ok: Bool) { total += 1; print((ok ? "PASS " : "FAIL ") + name); if !ok { failures += 1 } }
for rel in ["/service-account-prod.json", "/.htpasswd", "/.pgpass", "/rclone.conf", "/id_dsa", "/authorized_keys", "/a.kdbx", "/x.keychain-db",
            "/.cargo/credentials", "/.config/gh/hosts.yml", "/.config/gcloud/a", "/.claude.json", "/.cache/x/y.js"] {
    check("server refuses \(rel)", LocalHTTPServer.isProtectedPath(rel))
}
for rel in ["/index.html", "/assets/app.js", "/.well-known/security.txt", "/img/a.png"] { check("server serves \(rel)", !LocalHTTPServer.isProtectedPath(rel)) }
let tmp = URL(fileURLWithPath: "/private/tmp/ari-r7-ws-\(getpid())")
try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("docs"), withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let wm = WorkspaceManager(url: tmp)
check("levenshtein 30k x 30k is bounded", wm.levenshteinSimilarity(String(repeating: "a", count: 30_000), String(repeating: "b", count: 30_000)) == 0.0)
check("levenshtein small unchanged", abs(wm.levenshteinSimilarity("kitten", "sitting") - (1.0 - 3.0 / 7.0)) < 1e-9)
FileManager.default.createFile(atPath: tmp.appendingPathComponent("big.log").path, contents: nil)
if let h = try? FileHandle(forWritingTo: tmp.appendingPathComponent("big.log")) { try? h.truncate(atOffset: UInt64(WorkspaceManager.maxReadBytes + 1)); try? h.close() }
var refused = false
do { _ = try wm.readFile(relativePath: "big.log") } catch let e as WorkspaceError { if case .fileTooLarge = e { refused = true } } catch {}
check("file over the read cap is refused", refused)
try? "SECRET=1".write(to: tmp.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
try? FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("docs/example.txt"), withDestinationURL: tmp.appendingPathComponent(".env"))
check("symlink to .env resolves to the secret name", wm.realRelativePath("docs/example.txt") == ".env")
#endif

print(failures == 0 ? "ALL PASS (\(total) cases)" : "FAILURES: \(failures) of \(total) cases")
exit(failures == 0 ? 0 : 1)
