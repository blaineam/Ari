//
//  CodeSessionSandbox.swift
//  Ari
//
//  On-device Code Session isolation — no external infrastructure.
//
//  Layers:
//   1. App Sandbox + security-scoped workspace bookmarks (file access)
//   2. In-process tools (WorkspaceManager path confinement, libgit2 git_*)
//   3. Shell, Local Sandbox mode: every agent command runs under a macOS seatbelt
//      profile (sandbox-exec) that confines writes to the workspace + tmp and denies
//      credential/home reads. With the Shell Helper installed the helper wraps the
//      command in sandbox-exec; without it the App Sandbox itself confines the child
//      (or, in a non-App-Sandboxed build, the Process is wrapped in sandbox-exec).
//      "Extended" mode runs the Shell Helper UNCONFINED (full host access) and is
//      labelled that way; there the verifier auto-approves far less.
//      The interactive Terminal tab is the user's own unconfined shell.
//

import Foundation
import CryptoKit

// MARK: - Mode

/// How aggressively Ari isolates agent shell/file work on this device.
enum CodeSessionSandboxMode: String, CaseIterable, Identifiable {
    /// Default: everything stays on-device inside the workspace boundary.
    /// Agent shell commands run under the seatbelt profile (writes only in the workspace, no
    /// credential or home reads), also when the Shell Helper is installed.
    case localStrict = "localStrict"
    /// Allows the optional Application Scripts helper for tools that need full
    /// host access (some Xcode CLI paths). Still path-confines file tools.
    case extended = "extended"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localStrict: return "Local Sandbox"
        case .extended: return "Extended (Shell Helper)"
        }
    }

    var subtitle: String {
        switch self {
        case .localStrict:
            return "Workspace file tools stay confined on this Mac, and every agent shell command runs inside a macOS seatbelt profile: it can write only in the workspace and temp folders and cannot read credentials or the rest of your home folder. The Shell Helper (recommended — App Sandbox breaks most Process shells) is used only inside that profile. The Terminal tab is your own shell and is not confined."
        case .extended:
            return "Same workspace file confinement for file tools, but agent shell commands run through the Shell Helper UNCONFINED, with your full file and network rights (needed for some Xcode CLI paths). Fewer commands are approved automatically in this mode. Setup is under this panel: “Setup Shell Helper now” — grant access to Application Scripts once."
        }
    }
}

// MARK: - Policy store

@MainActor
enum CodeSessionSandboxPolicy {
    private static let modeKey = "CodeSession_SandboxMode"

    static var mode: CodeSessionSandboxMode {
        get {
            let raw = UserDefaults.standard.string(forKey: modeKey) ?? CodeSessionSandboxMode.localStrict.rawValue
            return CodeSessionSandboxMode(rawValue: raw) ?? .localStrict
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }

    /// Whether the helper may run commands unconfined (Extended). In Local Sandbox the helper
    /// is still used, but only to launch `sandbox-exec`.
    static var allowsShellHelper: Bool {
        mode == .extended
    }

    /// True when agent shell commands run inside the seatbelt profile (or the App Sandbox), so the
    /// verifier may auto-approve build/test commands. False in Extended mode, and when sandbox-exec
    /// is missing.
    static var shellIsConfined: Bool {
        mode == .localStrict && (WorkspaceSeatbelt.isAvailable || WorkspaceSeatbelt.runsInAppSandbox)
    }

    /// Prefer seatbelt-confined Process for shell.
    static var prefersSeatbeltShell: Bool {
        mode == .localStrict
    }
}

// MARK: - Seatbelt (sandbox-exec) profile

/// Builds a Seatbelt profile for agent shell commands: writes only into the workspace and
/// temp/cache locations, no reads of credential stores or of the rest of the home folder, no
/// LaunchServices / Apple events / launchd, no signalling of other processes.
/// Runs entirely with system `sandbox-exec` — no third-party agents or VMs.
///
/// Where it is applied (`ShellExecutor`): every command in "Local Sandbox" mode that runs through
/// the Shell Helper (the script wraps the command in `sandbox-exec`; the helper runs outside the
/// App Sandbox, where nesting works) and every Process-based command when the app itself is not
/// App-Sandboxed (direct distribution). A App-Sandboxed Process child is confined by the App
/// Sandbox itself and cannot nest sandbox-exec. "Extended" mode deliberately runs unconfined.
enum WorkspaceSeatbelt {
    /// Path to sandbox-exec if present (macOS).
    static var sandboxExecURL: URL? {
        let candidates = [
            "/usr/bin/sandbox-exec",
            "/usr/local/bin/sandbox-exec"
        ]
        for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    static var isAvailable: Bool { sandboxExecURL != nil }

    /// True when this process runs inside the macOS App Sandbox (a Process child inherits it and
    /// cannot apply a second profile).
    static var runsInAppSandbox: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    /// Escape a path for embedding in a Scheme seatbelt profile string literal.
    private static func schemeEscape(_ path: String) -> String {
        path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Home-relative folders a build tool legitimately reads. Everything else under a home folder
    /// (Documents, Desktop, Downloads, Library, dotfiles) is unreadable to a confined command.
    static let homeReadAllow = [
        ".cargo", ".rustup", ".npm", ".nvm", ".pyenv", ".swiftpm", ".bun", "go", ".cache",
        ".local/bin", ".local/lib", ".local/share/pnpm", ".local/share/uv", ".local/share/virtualenvs", ".local/share/mise",
        ".local/share/fnm", ".local/share/nvm", ".local/share/pipx", ".local/pipx", ".local/share/pypoetry",
        ".gitconfig", ".config/git", ".config/swiftpm", ".dotnet", ".nuget", ".rbenv", ".gem", ".pub-cache",
        ".deno", ".yarn", ".pnpm-store", ".nodenv", ".asdf", ".sdkman", ".volta", ".CFUserTextEncoding",
        "Library/Developer", "Library/Logs/DiagnosticReports", "Library/pnpm",
        "Library/Application Support/Code/User/settings.json",
    ]

    /// Credential stores inside the readable folders above, and elsewhere.
    static let homeSecretDirs = [
        ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", ".config/gcloud", ".config/gh",
        ".config/op", ".config/rclone", ".config/git/credentials", ".oci", ".password-store", ".cargo/credentials.toml",
        ".cargo/credentials", ".claude", ".codex", ".gemini", ".cursor", ".local/share/keyrings",
        "Library/Keychains", "Library/Messages", "Library/Mail", "Library/Safari", "Library/Cookies",
        "Library/Group Containers", "Library/Containers", "Library/Application Support/Google/Chrome",
        "Library/Application Support/Firefox", "Library/Application Support/com.apple.TCC",
        "Library/Application Support/AddressBook",
    ]
    static let homeSecretFiles = [
        ".netrc", ".pgpass", ".git-credentials", ".claude.json", ".npmrc", ".pypirc", ".zsh_history",
        ".bash_history", ".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile", ".yarnrc",
        ".yarnrc.yml", ".gem/credentials", ".config/pip/pip.conf", ".gradle/gradle.properties",
        ".m2/settings.xml", ".config/hub", ".config/netrc",
        ".cache/huggingface/token", ".cache/huggingface/stored_tokens", ".huggingface/token", ".pub-cache/credentials.json",
        ".nuget/NuGet/NuGet.Config", ".config/pip/pip.conf", ".config/uv/uv.toml",
    ]

    /// Folders of `~/Library/Caches` a build tool uses. The whole folder holds every other app's caches (and
    /// writing there poisons them), so only these are readable and writable when the caches folder is the real one.
    static let cachesAllow = [
        "pip", "go-build", "Yarn", "typescript", "node-gyp", "CocoaPods", "Homebrew",
        "org.llvm.clang", "clang", "pypoetry", "ruff", "deno", "uv", "com.apple.python", "SwiftLint", "org.swift.foundation",
    ]

    /// Cache folders a confined command may READ but not write (round 12). `org.swift.swiftpm` holds SwiftPM's shared bare clones
    /// (`repositories/<Name>-<hash>`): a writable bare repository there lets a confined command plant `core.sshCommand`, `uploadpack` or a
    /// hook that the next UNCONFINED `swift package resolve` (Terminal, Xcode) runs. Reads stay (a resolved package builds from it); the
    /// build prelude points SwiftPM at a private cache in the temp folder for the writes it needs, which no unconfined tool consults.
    static let cachesReadOnly = ["org.swift.swiftpm"]

    /// Home-relative places a write makes code run later (shell startup, LaunchAgents, ssh, git config, agent
    /// settings). A workspace that IS the home folder (or a parent of it) would otherwise make every one writable.
    static let homePersistenceDeny = [
        ".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login", ".bash_logout",
        ".profile", ".gitconfig", ".ssh", ".config/git", ".config/fish", ".config/zsh", ".zsh", ".oh-my-zsh", ".zshrc.d",
        ".vimrc", ".vim", ".config/nvim", ".tmux.conf", ".npmrc", ".cargo/config", ".cargo/config.toml", ".gradle/init.d",
        ".claude", ".codex", ".gemini", ".cursor", ".hammerspoon", ".inputrc", ".curlrc", ".wgetrc", ".lldbinit",
        "Library/LaunchAgents", "Library/LaunchDaemons", "Library/LoginItems", "Library/StartupItems", "Library/Scripts",
        "Library/Services", "Library/Workflows", "Library/Preferences", "Library/Application Scripts",
        "Library/Application Support/com.apple.backgroundtaskmanagementagent", "Library/Input Methods",
        "Library/Internet Plug-Ins", "Library/Screen Savers", "Library/PreferencePanes", "Library/Colorpickers",
    ]

    /// Where `git` finds the files that make it run programs: any `.git` at any depth (nested repositories,
    /// submodules, a `.git` file that points elsewhere). Case-insensitive spellings are one folder on APFS.
    /// `commondir` and `gitdir` redirect git's config and hooks to a folder the profile does not protect
    /// (`echo ../../evil > .git/commondir` makes git read `evil/config` and `evil/hooks`; round 9, verified).
    /// These names may be deleted but not created, written, renamed onto or chmod-ed.
    static let gitProtectedRegexes = [
        #"/\.[gG][iI][tT]/(.*/)?(hooks|config|config\.worktree|attributes|commondir|gitdir)(/.*)?$"#,
        #"/\.[gG][iI][tT][mM][oO][dD][uU][lL][eE][sS]$"#,
    ]
    /// The `.git` entry itself (folder, gitfile or symlink): it may not be CREATED, anywhere, including under dependency
    /// folders (round 10): a repository built under `node_modules/` could otherwise be `mv`-ed out to a normal folder or
    /// over a submodule, and the next unconfined `git` run there would execute its `core.fsmonitor` or hook. Consequence:
    /// `git init`, `git clone`, `git submodule add` and `git worktree add` fail in the confined shell (they also write
    /// `.git/config` and hooks); use the git_* tools or the Terminal tab. A dependency manager that needs a git clone
    /// (SwiftPM resolving a NEW package, npm git dependencies) runs through those, or the unconfined helper with approval;
    /// packages already checked out build normally.
    static let gitEntryRegex = #"/\.[gG][iI][tT]$"#

    /// Bare repositories that an UNCONFINED tool consults without being pointed at them: SwiftPM keeps one clone per package in
    /// `.build/repositories/<name>` (and Xcode in `SourcePackages/repositories`) and runs a plain `git fetch` in it on the next
    /// `swift package resolve/update`, so a `config` with `uploadpack = <program>` or a hook there runs outside the profile (round 11,
    /// verified with real git). Nothing below `repositories/` may be created, written or re-moded from a confined command; deleting stays possible
    /// (`rm -rf .build`). `swift build` with packages already resolved does not write there.
    static let bareLayoutRegex = #"/(\.build|SourcePackages)/repositories/.+"#
    /// Round 12: a bare clone is also protected by WHAT it is, wherever it ends up. `mv .build b2` (the folder itself may be renamed) and
    /// then `echo ... >> b2/repositories/<x>/config`, then `mv b2 .build`, would otherwise get a configured bare repository back under the
    /// name SwiftPM reads. Round 13 narrowed it: the round-12 rule matched EVERYTHING below `repositories/<name>/(hooks|config|...)` at any
    /// depth and broke ordinary project layouts (`src/repositories/<entity>/hooks/useX.ts`). Now only the entries git itself reads are
    /// protected, wherever they are: the files `config`, `config.worktree`, `commondir`, `gitdir` directly in `repositories/<name>/` and the
    /// entries in `repositories/<name>/hooks/` whose name has no extension (git's hook names are `pre-commit`, `post-checkout`, `update`, ...; a source file has an extension; the folder name folds case on APFS). They can never be created,
    /// written or renamed onto (removal stays possible: replacing one needs a create, and the SwiftPM locations are covered by `bareLayoutRegex`). Anything else named
    /// `hooks` or `config` below `repositories/` (`useUser.ts`, `config/a.json` in a folder that already exists) is an ordinary project file.
    /// Consequence: a NEW folder named exactly `config` directly inside `<anything>/repositories/<name>/` cannot be created by a confined command.
    /// `name` with every letter as `[xX]` (the profile's regexes are case-sensitive; the file system is not).
    static func caseFolded(_ name: String) -> String {
        var out = ""
        for c in name { if c.isLetter { out += "[\(c.lowercased())\(c.uppercased())]" } else if c == "." { out += "\\." } else { out.append(c) } }
        return out
    }
    static let bareProtectedRegex = "/repositories/[^/]+/(" + ["config", "config.worktree", "commondir", "gitdir"].map(caseFolded).joined(separator: "|") + ")$"
    static let bareHookRegex = "/repositories/[^/]+/" + caseFolded("hooks") + "/[^/.]+$"
    /// SwiftPM's own folders cannot be moved or removed as entries either (round 12): `mv .build b2` followed by `mv b2/repositories/<x> ./fb5`,
    /// an edit of `fb5/config` and the moves back would otherwise rebuild `.build` around a configured bare clone. Consequence: `rm -rf .build`
    /// deletes what is inside that it may and then fails on the empty `.build` itself (exit 1); the folder is still usable by `swift build`.
    static let bareEntryRegex = #"/(\.build|SourcePackages)(/repositories(/[^/]+)?)?$"#

    private static func regexEscape(_ s: String) -> String {
        var out = ""
        for c in s { if "\\.[](){}*+?^$|".contains(c) { out.append("\\") }; out.append(c) }
        return out
    }

    /// The user's real temp and cache folders (`confstr`), in the kernel's spelling.
    static func darwinUserDir(_ name: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard confstr(name, &buf, buf.count) > 0 else { return nil }
        let p = realPath(String(cString: buf))
        return p.hasSuffix("/") ? String(p.dropLast()) : p
    }

    /// The kernel's spelling of a path (`/tmp/x` is `/private/tmp/x`): a profile only matches that form.
    /// Foundation's `resolvingSymlinksInPath` strips `/private`, which would leave a rule that never matches.
    static func realPath(_ path: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        if realpath(path, &buf) != nil { return String(cString: buf) }
        return URL(fileURLWithPath: path).standardized.path
    }

    /// Seatbelt profile. `extraWritableRoots` are further workspace folders of the same session.
    static func profile(workspaceRoot: String, extraWritableRoots: [String] = [], extraHomes: [String] = [], cachesDirectory: String? = nil) -> String {
        func resolved(_ p: String) -> String { realPath(p) }
        let roots = ([workspaceRoot] + extraWritableRoots).map { schemeEscape(resolved($0)) }
        func noSlash(_ p: String) -> String { p.hasSuffix("/") && p.count > 1 ? String(p.dropLast()) : p }
        let tmpPath = noSlash(resolved(NSTemporaryDirectory()))
        let cachesPath = noSlash(resolved(
            cachesDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? NSTemporaryDirectory()))
        // The user's own `T` and `C` under /var/folders: build tools keep module caches there. Never the whole of
        // /var/folders, which holds every other app's temp files.
        var tempDirs = [tmpPath]
        for key in [Int32(_CS_DARWIN_USER_TEMP_DIR), Int32(_CS_DARWIN_USER_CACHE_DIR)] {
            if let d = darwinUserDir(key), !tempDirs.contains(d) { tempDirs.append(d) }
        }
        var homes = [NSHomeDirectory()] + extraHomes
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let real = String(cString: dir)
            if !homes.contains(real) { homes.append(real) }
        }
        var homeBases: [String] = []
        for h in homes { for b in [h, resolved(h)] where !homeBases.contains(b) { homeBases.append(b) } }

        var denyHome = "    (subpath \"/Users\")\n    (subpath \"/private/var/root\")\n"
        var allowHome = ""
        var denySecrets = ""
        for base in homeBases {
            denyHome += "    (subpath \"\(schemeEscape(base))\")\n"
            for d in homeReadAllow { allowHome += "    (subpath \"\(schemeEscape(base + "/" + d))\")\n" }
            for d in homeSecretDirs { denySecrets += "    (subpath \"\(schemeEscape(base + "/" + d))\")\n" }
            for f in homeSecretFiles { denySecrets += "    (literal \"\(schemeEscape(base + "/" + f))\")\n" }
        }
        var allowRoots = ""
        for r in roots { allowRoots += "    (subpath \"\(r)\")\n" }
        // Repository files that make git (or the user's next commit) run programs, at any depth.
        var gitDeny = ""
        for re in gitProtectedRegexes { gitDeny += "    (regex #\"\(re)\")\n" }
        var persistDeny = ""
        for base in homeBases { for d in homePersistenceDeny { persistDeny += "    (subpath \"\(schemeEscape(base + "/" + d))\")\n" } }
        var tempAllow = ""
        for d in tempDirs { tempAllow += "    (subpath \"\(schemeEscape(d))\")\n" }
        var cachesAllowRules = ""
        var cachesReadRules = ""
        if homeBases.contains(where: { cachesPath.hasPrefix($0 + "/") }) {
            for c in cachesAllow { cachesAllowRules += "    (subpath \"\(schemeEscape(cachesPath + "/" + c))\")\n" }
            for c in cachesReadOnly { cachesReadRules += "    (subpath \"\(schemeEscape(cachesPath + "/" + c))\")\n" }
        } else {
            cachesAllowRules = "    (subpath \"\(schemeEscape(cachesPath))\")\n"
        }

        return """
        (version 1)
        (deny default)

        ;; Process + signals (only within this sandbox: no killing the user's other apps)
        (allow process*)
        (allow signal (target same-sandbox))
        (allow sysctl-read)
        (allow system-socket)
        (allow mach-lookup)
        ;; No Launch Services, Apple events, launchd job submission or pasteboard: `open x.command`,
        ;; `osascript`, `launchctl submit/bootstrap` and `pbcopy` hand work (or data) to a process
        ;; that runs OUTSIDE this profile.
        (deny mach-lookup
            (global-name "com.apple.coreservices.launchservicesd")
            (global-name "com.apple.lsd.open")
            (global-name "com.apple.lsd.mapdb")
            (global-name "com.apple.coreservices.appleevents")
            (global-name "com.apple.CoreServices.coreservicesd")
            (global-name "com.apple.pasteboard.1")
            (global-name "com.apple.xpc.launchd.domain.user")
            (global-name "com.apple.xpc.launchd.domain.pid")
            (global-name "com.apple.xpc.launchd.domain.system")
            (global-name "com.apple.xpc.launchd.domain.session")
            (global-name "com.apple.xpc.launchd.domain.user.gui")
            (xpc-service-name-prefix "com.apple.xpc.launchd")
            ;; Spotlight: `mdfind -onlyin /Users` lists file names from the real home folder.
            (global-name "com.apple.metadata.mds")
            (global-name-prefix "com.apple.metadata.mds")
            (global-name "com.apple.metadata.mdwrite")
            (global-name-prefix "com.apple.Spotlight"))

        ;; Reads: the system (compilers need /usr, /System, SDKs) but NOT the home folders or other
        ;; users' files, which hold documents, mail, messages, browser data and credentials, nor other apps'
        ;; temp files (/var/folders) or mounted volumes (/Volumes: network shares, cloud drives, backups).
        ;; Metadata (stat) stays allowed so path traversal works; contents and listings do not.
        (allow file-read*)
        (allow file-ioctl)
        (allow file-map-executable)
        (deny file-read-data file-read-xattr
        \(denyHome)    (subpath "/Volumes")
            (subpath "/private/var/folders"))
        (allow file-read-data file-read-xattr
        \(allowRoots)\(allowHome)\(tempAllow)\(cachesAllowRules)\(cachesReadRules))
        (deny file-read-data file-read-xattr
        \(denySecrets))

        ;; Writes confined to workspace + temp/cache
        (allow file-write*
        \(allowRoots)\(tempAllow)    (subpath "/private/tmp")
            (subpath "/tmp")
        \(cachesAllowRules))
        ;; ...except what makes git run programs on the user's next commit (hooks, config and the redirects
        ;; `commondir`/`gitdir` at any depth, .gitmodules), the `.git` entry itself (it may not be created), and the
        ;; files that run code at login when a workspace is the home folder.
        (deny file-write*
        \(gitDeny)\(persistDeny))
        (deny file-write-create file-write-unlink
            (regex #"\(gitEntryRegex)"))
        ;; SwiftPM's bare clones (`.build/repositories/*`): a confined command may delete them but not create or change anything there.
        (deny file-write-create file-write-data file-write-mode file-write-owner file-write-flags file-write-times file-write-xattr file-write-setugid
            (regex #"\(bareLayoutRegex)"))
        (deny file-write-create file-write-data file-write-mode file-write-owner file-write-flags file-write-times file-write-xattr file-write-setugid
            (regex #"\(bareProtectedRegex)")
            (regex #"\(bareHookRegex)"))
        (deny file-write-unlink
            (regex #"\(bareEntryRegex)")
            (regex #"\(bareLayoutRegex)"))
        ;; Git internals can never be unlinked or renamed away either (round 12: no dependency-folder exception). The round-10/11
        ;; allowance (`rm -rf node_modules` of a dependency's `.git`, at any depth below a folder the agent can create)
        ;; let `mkdir -p node_modules && mv sub node_modules/sub && rm -rf node_modules/sub/.git` delete a nested repository's history and
        ;; `mv node_modules/pkg/.git ./x` lift a repository out to edit its config. Consequence: `rm -rf` of a folder that holds a git
        ;; checkout (`.build` after SwiftPM resolved a package, a `node_modules` with a git dependency) fails in the confined shell;
        ;; delete it in the Terminal tab or approve the unconfined helper.
        (deny file-write-unlink
        \(gitDeny))

        ;; Idiomatic shell redirects — without these, `2>/dev/null` fails under seatbelt
        (allow file-write-data
            (literal "/dev/null")
            (literal "/dev/stdout")
            (literal "/dev/stderr")
            (literal "/dev/tty")
        )
        (allow file-write*
            (literal "/dev/null")
        )

        ;; Network for package managers / API tools: TCP/UDP out, loopback servers, DNS. Other unix
        ;; sockets (ssh-agent, the user's other daemons) are not reachable.
        (allow network-outbound (remote ip) (literal "/private/var/run/mDNSResponder"))
        (allow network-inbound (local ip "localhost:*"))
        (allow network-bind (local ip "localhost:*"))

        ;; User preferences are readable; `defaults write` on any domain is not. (Verified: with the home folder
        ;; unreadable, `defaults export <another app's domain> -` returns an empty dict.)
        (allow user-preference-read)
        """
    }

    /// Wrap a user command so it runs under seatbelt with cwd = workspace.
    /// Returns argv for Process: [sandbox-exec, -p, profile, /bin/zsh, -c, script]
    /// (no `-l`: the caller has already assembled PATH, and a login shell would read the user's rc files).
    static func processArguments(workspaceRoot: String, command: String) -> (executable: URL, arguments: [String])? {
        guard let exec = sandboxExecURL else { return nil }
        let profile = profile(workspaceRoot: workspaceRoot)
        let script = "cd \(shellQuote(workspaceRoot)) || exit 1; \(gitHardeningPrelude)\(buildCompatPrelude)\(command)"
        return (
            executable: exec,
            arguments: ["-p", profile, "/bin/zsh", "-c", script]
        )
    }

    /// Environment variable names that hold secrets (`AWS_SECRET_ACCESS_KEY`, `GITHUB_TOKEN`, `NPM_TOKEN`, any `*_KEY`):
    /// removed from a confined command's environment, so `echo $NAME` and `env` print nothing and a child program cannot
    /// send them out. `SSH_AUTH_SOCK` is a socket path and stays.
    static func isSecretEnvName(_ name: String) -> Bool {
        let n = name.uppercased()
        if n == "SSH_AUTH_SOCK" { return false }
        return ["KEY", "TOKEN", "SECRET", "PASS", "CRED", "AUTH", "PRIVATE", "COOKIE", "BEARER"].contains { n.contains($0) }
    }

    /// A child process environment without secrets (round 20): MCP stdio servers and language servers start with the
    /// app's environment minus every variable whose name looks like a credential. Pure, so it is tested directly.
    nonisolated static func scrubbedChildEnvironment(_ env: [String: String]) -> [String: String] {
        let markers = ["KEY", "TOKEN", "SECRET", "PASS", "CRED", "AUTH", "PRIVATE", "COOKIE", "BEARER"]
        return env.filter { name, _ in
            let upper = name.uppercased()
            if upper == "SSH_AUTH_SOCK" { return false }
            return !markers.contains { upper.contains($0) }
        }
    }

    /// Shell text that unsets every exported secret, run INSIDE the confined shell (after the login shell has sourced
    /// its profile and exported them again).
    static let scrubEnvironmentPrelude =
        "for __ari_v in $(/usr/bin/env | /usr/bin/sed -n 's/^\\([A-Za-z_][A-Za-z0-9_]*\\)=.*/\\1/p' | /usr/bin/grep -Ei 'KEY|TOKEN|SECRET|PASS|CRED|AUTH|PRIVATE|COOKIE|BEARER'); do case \"$__ari_v\" in SSH_AUTH_SOCK) ;; *) unset \"$__ari_v\" ;; esac; done; unset __ari_v; "

    /// Shell text that makes every `git` an agent command starts ignore the REPOSITORY's program-running settings (round 10):
    /// `git status` and `git diff` run `core.fsmonitor` from a `.git/config` that arrived with an untrusted project folder
    /// (unzipped archive, shared drive), and hooks and pagers run too. Environment config outranks the repository's own, so
    /// these settings hold whatever the folder says (round 15: plus `diff.ignoreSubmodules=all`, `submodule.recurse=false`, `status.submoduleSummary=false`, so a plain `git status` never starts a child git in an embedded repository). Consequence: repository hooks (husky, pre-commit) do not run for
    /// commits the agent makes; the user's own Terminal and `git_*` tools are unchanged. Aliases and filters are held by the
    /// verifier instead (a config that defines them makes `git status` ask).
    static let gitHardeningPrelude =
        "export GIT_CONFIG_COUNT=6 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null GIT_CONFIG_KEY_2=core.pager GIT_CONFIG_VALUE_2=cat GIT_CONFIG_KEY_3=diff.ignoreSubmodules GIT_CONFIG_VALUE_3=all GIT_CONFIG_KEY_4=submodule.recurse GIT_CONFIG_VALUE_4=false GIT_CONFIG_KEY_5=status.submoduleSummary GIT_CONFIG_VALUE_5=false GIT_OPTIONAL_LOCKS=0; "

    /// Shell text, run INSIDE the confined shell, that makes the common build tools work under the profile (round 9):
    ///  * SwiftPM sandboxes manifest evaluation with its own `sandbox-exec`, which cannot nest inside this profile
    ///    (`swift build` fails with "sandbox_apply: Operation not permitted"); the outer profile IS the sandbox, so
    ///    `swift build|test|run|package` get `--disable-sandbox`.
    ///  * SwiftPM's shared cache (`~/Library/Caches/org.swift.swiftpm`, bare clones that an unconfined `swift package resolve` later
    ///    fetches in) is read-only here (round 12): the same commands get `--cache-path` in the private temp folder.
    ///  * `~/.npm/_cacache`, `~/.cargo/registry`, `~/go/pkg/mod` and `~/Library/Developer/Xcode/DerivedData` are
    ///    read-only here: a tool whose default cache is not writable is pointed at a private folder in the temp
    ///    directory instead (an explicit setting of the user is left alone).
    /// Probes use `-w`, so a machine where the default location is writable keeps using it.
    static let buildCompatPrelude =
        "__ari_c=\"${TMPDIR:-/private/tmp}/ari-build-caches\"; /bin/mkdir -p \"$__ari_c\" 2>/dev/null; "
        + "[ -n \"$npm_config_cache\" ] || [ -w \"$HOME/.npm/_cacache\" ] || export npm_config_cache=\"$__ari_c/npm\"; "
        + "[ -n \"$CARGO_HOME\" ] || [ -w \"$HOME/.cargo/registry\" ] || { export CARGO_HOME=\"$__ari_c/cargo\"; export RUSTUP_HOME=\"${RUSTUP_HOME:-$HOME/.rustup}\"; }; "
        + "[ -n \"$GOMODCACHE\" ] || [ -w \"$HOME/go/pkg/mod\" ] || export GOMODCACHE=\"$__ari_c/gomod\"; "
        + "swift() { case \"$1\" in build|test|run|package) local __s=\"$1\"; shift; command swift \"$__s\" --disable-sandbox --cache-path \"$__ari_c/swiftpm\" \"$@\" ;; *) command swift \"$@\" ;; esac; }; "
        + "xcodebuild() { case \" $* \" in *\" -derivedDataPath \"*|*\" -version \"*|*\" -showsdks \"*|*\" -list \"*|*\" -showBuildSettings \"*|*\" -help \"*|*\" -usage \"*) command xcodebuild \"$@\" ;; *) if [ -w \"$HOME/Library/Developer/Xcode/DerivedData\" ]; then command xcodebuild \"$@\"; else command xcodebuild \"$@\" -derivedDataPath \"$__ari_c/DerivedData\"; fi ;; esac; }; "

    /// The one-line command the Shell Helper's `zsh -lc "$CMD"` runs for a confined command:
    /// `exec sandbox-exec -p <profile> /bin/zsh -c <command>`. Nil when sandbox-exec is missing.
    static func helperWrappedCommand(workspaceRoot: String, command: String, extraWritableRoots: [String] = [], extraHomes: [String] = [], cachesDirectory: String? = nil) -> String? {
        guard let exec = sandboxExecURL else { return nil }
        let p = profile(workspaceRoot: workspaceRoot, extraWritableRoots: extraWritableRoots, extraHomes: extraHomes, cachesDirectory: cachesDirectory)
        return "exec \(shellQuote(exec.path)) -p \(shellQuote(p)) /bin/zsh -c \(shellQuote(scrubEnvironmentPrelude + gitHardeningPrelude + buildCompatPrelude + command))"
    }

    private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Git integrity scan (round 10)

/// Defence in depth behind the seatbelt's `.git` rules, and a REPORT, never a repair (round 11).
///
/// A later UNCONFINED `git` run (the user's Terminal, a submodule update, an IDE scanner, `swift package resolve`) executes
/// `core.fsmonitor`, `core.sshCommand`, `core.hooksPath`, `diff.*.command`, aliases and hooks it finds in a repository. After every
/// confined command the workspace is compared with a snapshot taken before it. A NEW `.git` entry, a changed `config`/`commondir`/
/// `gitdir`/attributes, a NEW non-sample hook, or a NEW bare-repository look-alike is REPORTED to the model and the user, and the
/// workspace is marked "untrusted git state": every `git_*` tool and shell `git` command there asks for approval until the user
/// acknowledges it (`acknowledge`).
///
/// Round 10 renamed such entries aside. That destroyed user data on an uncertain signal: when the before-walk hit its entry/time budget
/// and the after-walk went further (after `make clean`, `git clean -fdx`, disk-cache timing, or a `git clone` the user ran in the
/// Terminal at the same time) a legitimate repository looked "new" and its `.git` was renamed. A control never moves, renames, rewrites
/// or deletes anything: it reports. A finding needs evidence from BOTH walks: the folder holding the entry was listed by both, and the
/// entry's change time is not older than the command's start.
///
/// Dependency, build and cache folders are not walked in depth (the profile forbids creating git internals there and a walk of
/// `node_modules` is expensive); the folders themselves, their children and grandchildren are checked for bare look-alikes
/// (`.build/repositories/*`, `build/evil`, `node_modules/pkg`).
enum GitIntegrity {
    struct Finding: Equatable { let path: String; let reason: String }
    struct Snapshot {
        var repos: [String: String] = [:]
        var bare: Set<String> = []
        /// Config/hook fingerprint of each bare look-alike (round 12): editing an existing one is a finding too.
        var bareFingerprints: [String: String] = [:]
        /// Every folder whose listing was read. A path counts as "new" only when its parent is in the BEFORE set.
        var visited: Set<String> = []
        /// Every folder name seen in a listing (listed or not): a folder missing from here, under a listed parent, did not exist.
        var known: Set<String> = []
        var complete = true
    }

    static let skippedFolders: Set<String> = ["node_modules", "Pods", ".build", "DerivedData", "build", ".venv", "venv", "target", ".gradle", ".swiftpm", ".next", "dist"]
    static let maxEntries = 30_000
    static let maxSeconds: TimeInterval = 1.0
    static let maxSkippedEntries = 3_000

    // MARK: Untrusted git state (report-and-block)

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var untrustedRoots: [String: (reason: String, generation: Int)] = [:]
    nonisolated(unsafe) private static var nextGeneration = 0

    /// Marks `root` untrusted. Every new report gets a NEW generation: a card built for an earlier report cannot acknowledge a later one.
    static func markUntrusted(root: String, reason: String) {
        stateLock.lock(); nextGeneration += 1; untrustedRoots[root] = (reason, nextGeneration); stateLock.unlock()
    }
    /// The reason the git state under any of `roots` is untrusted, or nil.
    static func untrustedReason(roots: [String]) -> String? {
        stateLock.lock(); defer { stateLock.unlock() }
        for r in roots { if let state = untrustedRoots[r] { return state.reason } }
        return nil
    }
    /// The untrusted roots among `roots` with the generation of the report that exists NOW (what a card being built shows).
    static func untrustedGenerations(roots: [String]) -> [String: Int] {
        stateLock.lock(); defer { stateLock.unlock() }
        var out: [String: Int] = [:]
        for r in roots { if let state = untrustedRoots[r] { out[r] = state.generation } }
        return out
    }
    /// The user looked at a card that showed the reports of `generations` and approved the git action: ONLY those reports are acknowledged
    /// (round 12). A root whose report changed since (a newer finding) stays untrusted. Never called for remote or bulk approval.
    static func acknowledge(generations: [String: Int]) {
        stateLock.lock()
        for (r, g) in generations where untrustedRoots[r]?.generation == g { untrustedRoots[r] = nil }
        stateLock.unlock()
    }
    /// Clears every report under `roots` (tests, and a workspace the user removes).
    static func acknowledge(roots: [String]) {
        stateLock.lock(); for r in roots { untrustedRoots[r] = nil }; stateLock.unlock()
    }

    // MARK: Config reading

    /// One `section[.subsection] key = value` of a git config, as git's own reader sees it.
    struct ConfigEntry: Equatable { let section: String; let subsection: String; let key: String; let value: String }

    /// Parses git config the way git does (round 12), not line by line: a section header may be followed by a key on the SAME line
    /// (`[core] fsmonitor = /tmp/x`, which real git runs; the round-11 reader treated every line that starts with `[` as a header only),
    /// a value may continue after a trailing backslash, be quoted, carry `#`/`;` comments and escapes, and a key without `=` is a
    /// boolean. Nil when the text is not valid config (git itself would refuse it): callers treat that as "may run programs".
    static func parseConfig(_ text: String) -> [ConfigEntry]? {
        let c = Array(text.unicodeScalars)
        var i = 0
        var out: [ConfigEntry] = []
        var section = "", sub = ""
        func isNameChar(_ u: Unicode.Scalar) -> Bool { (u.isASCII && (CharacterSet.alphanumerics.contains(u))) || u == "-" }
        func skipSpace() { while i < c.count, c[i] == " " || c[i] == "\t" || c[i] == "\r" { i += 1 } }
        func skipToEOL() { while i < c.count, c[i] != "\n" { i += 1 } }
        while i < c.count {
            let u = c[i]
            if u == "\n" || u == " " || u == "\t" || u == "\r" { i += 1; continue }
            if u == "#" || u == ";" { skipToEOL(); continue }
            if u == "\u{FEFF}" && i == 0 { i += 1; continue }
            if u == "[" {
                i += 1
                var name = ""
                while i < c.count, isNameChar(c[i]) || c[i] == "." { name.unicodeScalars.append(c[i]); i += 1 }
                sub = ""
                if i < c.count, c[i] == " " || c[i] == "\t" {
                    skipSpace()
                    guard i < c.count, c[i] == "\"" else { return nil }
                    i += 1
                    var closed = false
                    while i < c.count {
                        if c[i] == "\n" { return nil }
                        if c[i] == "\\", i + 1 < c.count { sub.unicodeScalars.append(c[i + 1]); i += 2; continue }
                        if c[i] == "\"" { closed = true; i += 1; break }
                        sub.unicodeScalars.append(c[i]); i += 1
                    }
                    guard closed else { return nil }
                } else if let dot = name.firstIndex(of: ".") {
                    sub = String(name[name.index(after: dot)...]); name = String(name[..<dot])
                }
                guard i < c.count, c[i] == "]", !name.isEmpty else { return nil }
                i += 1
                section = name.lowercased()
                continue   // a key may follow on the same line
            }
            guard isNameChar(u), !section.isEmpty else { return nil }
            var key = ""
            while i < c.count, isNameChar(c[i]) { key.unicodeScalars.append(c[i]); i += 1 }
            skipSpace()
            var value = "true"
            if i < c.count, c[i] == "=" {
                i += 1
                skipSpace()
                var v = ""
                var inQuote = false
                var lastNonSpace = 0
                value_loop: while i < c.count {
                    let ch = c[i]
                    switch ch {
                    case "\n":
                        if inQuote { return nil }
                        break value_loop
                    case "\\":
                        guard i + 1 < c.count else { return nil }
                        let n = c[i + 1]
                        if n == "\n" { i += 2; continue }
                        if n == "\r", i + 2 < c.count, c[i + 2] == "\n" { i += 3; continue }
                        switch n {
                        case "n": v.unicodeScalars.append("\n")
                        case "t": v.unicodeScalars.append("\t")
                        case "b": v.unicodeScalars.append("\u{8}")
                        case "\\", "\"": v.unicodeScalars.append(n)
                        default: return nil
                        }
                        i += 2; lastNonSpace = v.unicodeScalars.count; continue
                    case "\"":
                        inQuote.toggle(); i += 1; lastNonSpace = v.unicodeScalars.count; continue
                    case "#", ";":
                        if !inQuote { skipToEOL(); break value_loop }
                        v.unicodeScalars.append(ch); i += 1; lastNonSpace = v.unicodeScalars.count; continue
                    default:
                        v.unicodeScalars.append(ch); i += 1
                        if !(ch == " " || ch == "\t" || ch == "\r") || inQuote { lastNonSpace = v.unicodeScalars.count }
                    }
                }
                value = String(String.UnicodeScalarView(v.unicodeScalars.prefix(lastNonSpace)))
            } else if i < c.count, c[i] != "\n", c[i] != "#", c[i] != ";" {
                return nil
            }
            out.append(ConfigEntry(section: section, subsection: sub, key: key.lowercased(), value: value))
        }
        return out
    }

    /// The whole values `git lfs install` writes for `filter.lfs.clean|smudge|process`, and nothing else (no shell metacharacters can ride along).
    static let lfsFilterCommands: Set<String> = [
        "git-lfs clean -- %f", "git-lfs clean %f", "git-lfs smudge -- %f", "git-lfs smudge %f",
        "git-lfs smudge --skip -- %f", "git-lfs smudge --skip %f", "git-lfs filter-process", "git-lfs filter-process --skip"
    ]

    /// Every config section git 2.56 documents (`git help --config`), lowercased, plus the sections common git tools write that only hold data.
    /// Round 15: a section NOT on this list is treated as able to name a program, because git keeps adding keys that run one (the `hook` section
    /// of git 2.53 slipped past a denylist of known sections) and a newer git than this list can know about would otherwise run it unseen.
    static let knownDataSections: Set<String> = [
        "add", "advice", "alias", "am", "apply", "attr", "author", "bitmappseudomerge", "blame", "branch", "browser", "bundle", "checkout", "clean", "clone",
        "color", "column", "commit", "commitgraph", "committer", "completion", "core", "credential", "credentialcache", "credentialstore", "diff", "difftool",
        "extensions", "fastimport", "feature", "fetch", "filter", "format", "fsck", "fsmonitor", "gc", "gitcvs", "gitweb", "gpg", "grep", "gui", "guitool",
        "help", "hook", "http", "i18n", "imap", "include", "includeif", "index", "init", "instaweb", "interactive", "log", "lsrefs", "mailinfo", "mailmap",
        "maintenance", "man", "merge", "mergetool", "notes", "pack", "pager", "pretty", "promisor", "protocol", "pull", "push", "rebase", "receive", "reftable",
        "remote", "remotes", "repack", "replay", "rerere", "revert", "safe", "sendemail", "sequence", "showbranch", "sideband", "sparse", "splitindex", "ssh",
        "stash", "status", "submodule", "tag", "tar", "trace2", "trailer", "transfer", "uploadarchive", "uploadpack", "uploadpackfilter", "url", "user",
        "versionsort", "web", "worktree",
        // data-only sections of common tools (git-lfs minus its custom transfer agents, git-flow, hosting CLIs, git-svn bookkeeping)
        "lfs", "bash", "oh-my-zsh", "annex", "gitbutler", "scalar", "codespaces", "gitflow", "github", "gh", "hub", "ghq", "svn", "svn-remote", "sourcetree", "vscode-merge-base"
    ]
    /// `credential.helper` first words that name the stock helpers.
    static let stockCredentialHelpers: Set<String> = ["osxkeychain", "store", "cache", "manager", "manager-core", "libsecret", "wincred", "gcm"]

    /// Whether these entries make git run a program on an ordinary read (`status`, `diff`, `log`) or any later git command in the folder: `core.fsmonitor`
    /// (a command), `core.hooksPath`, `core.sshCommand`, `core.askPass`, `diff.external`, `diff.*.command`, `diff.*.textconv`, `!` aliases,
    /// `filter.*.clean/smudge/process` (except the git-lfs ones), and (round 15) every `hook.*` entry (git 2.53+ config hooks, which
    /// `core.hooksPath=/dev/null` does not switch off), `pager.<command>`, any key ending `command`/`cmd`/`hook`, `merge.*.driver`, tool `path` keys,
    /// any value starting `!`, `credential.helper` other than the stock helpers, `remote.*.vcs`, `scheme::` remote-helper URLs, `protocol.ext.*`,
    /// git-lfs custom transfer agents, and any entry in a section git does not document (`knownDataSections`).
    /// Judged by KEY NAME (a key that can name an executable is a launch whenever it has a value), not by predicting which command reads it. Left alone on
    /// purpose: `core.editor`/`sequence.editor` (an editor opens only for a commit or rebase, which always asks), `sendemail.smtpServer`, `core.pager` and
    /// `gpg.program` naming an ordinary pager or gpg.
    static func entriesRunPrograms(_ entries: [ConfigEntry], ignoring: Set<String> = []) -> Bool {
        for e in entries {
            let sec = e.section
            let key = e.key
            if ignoring.contains(key) { continue }   // a setting the caller overrides on its own command line (`-c core.fsmonitor=false`)
            let value = e.value.lowercased()
            let sub = e.subsection.lowercased()
            if sec == "hook" { return true }                        // round 15: git 2.53+ runs `hook.<name>.command` for the event it names
            if !knownDataSections.contains(sec) { return true }     // round 15: a section nothing here knows can name a program
            if value.hasPrefix("!") { return true }                 // a shell command (`alias.x`, `submodule.x.update`, `credential.helper`)
            if sec == "lfs", sub.hasPrefix("extension") { return true }   // round 16: `lfs.extension.<name>.clean/smudge/priority` run commands
            if sec == "lfs", sub.hasPrefix("customtransfer") || key == "standalonetransferagent" { return true }
            if sec == "protocol", (sub == "ext" && !(key == "allow" && value == "never")) || (sub.isEmpty && key == "allow" && value == "always") { return true }
            if sec == "url", sub.range(of: "^[a-z0-9+.-]+::", options: .regularExpression) != nil { return true }
            if ["url", "pushurl", "insteadof", "pushinsteadof"].contains(key), value.range(of: "^[a-z0-9+.-]+::", options: .regularExpression) != nil { return true }
            if sec == "pager" {   // `pager.<command> = <pager>` (or a bool)
                if !["", "true", "false", "yes", "no", "on", "off", "1", "0"].contains(value), !isStockPager(e.value) { return true }
                continue
            }
            if sec != "alias", key.hasSuffix("command") || key.hasSuffix("cmd") || key.hasSuffix("hook") {
                if !value.isEmpty { return true }
                continue
            }
            if key == "driver", sec == "merge", !value.isEmpty { return true }
            if key == "path", ["difftool", "mergetool", "browser", "man", "instaweb"].contains(sec), !value.isEmpty { return true }
            switch key {
            case "fsmonitor": if !["true", "false", "yes", "no", "on", "off", "1", "0", ""].contains(value) { return true }
            case "hookspath", "sshcommand", "askpass", "external", "textconv", "gitproxy", "proxycommand":
                if !value.isEmpty { return true }
            case "pager", "program":
                // Round 16: exact stock spellings only. Round 15 compared lastPathComponent of the first word, so `gpg.program = ./gpg` (run by
                // `git log` with `log.showSignature`) and `core.pager = less $(touch x)` passed. A program is gpg/gpg2/ssh-keygen verbatim; a pager is
                // a stock pager plus plain `-flags`. No `/`, no other words, no metacharacters. What cannot be judged exactly counts as running programs.
                if !e.value.isEmpty {
                    let ok = key == "pager" ? isStockPager(e.value) : ["gpg", "gpg2", "ssh-keygen"].contains(e.value)
                    if !ok { return true }
                }
            case "clean", "smudge", "process":
                // Round 14: exact match. `hasPrefix("git-lfs")` passed `git-lfs clean -- %f; evil`; only the fixed spellings `git lfs install` writes are exempt.
                // Round 16: the same keys in any other section (`lfs.extension.<name>.clean`, a stray `[x] smudge`) are commands git-lfs or git runs.
                if sec == "filter" { if !(e.subsection == "lfs" && lfsFilterCommands.contains(e.value)) { return true } }
                else if !e.value.isEmpty { return true }
            case "uploadpack", "receivepack", "upload-pack", "receive-pack", "vcs":
                if sec == "remote" || sec == "uploadpack" || sec == "receive" { return true }
            case "helper":
                if sec == "remote" || sec == "uploadpack" { return true }
                if sec == "credential", !value.isEmpty {
                    let word = value.split(separator: " ").first.map(String.init) ?? ""
                    let metachars = CharacterSet(charactersIn: ";|&`$/\\<>(){}\n\"'")
                    if !stockCredentialHelpers.contains(word) || value.rangeOfCharacter(from: metachars) != nil { return true }
                }
            default: break
            }
        }
        return false
    }

    /// A pager git would run as a stock tool: a known name followed only by plain `-flags` (round 16).
    static func isStockPager(_ v: String) -> Bool {
        v.range(of: "^(less|more|cat|most|bat|delta|diff-so-fancy)( -[A-Za-z-]+)*$", options: .regularExpression) != nil
    }

    /// Text form of `entriesRunPrograms(parseConfig(...))`; unparseable text counts as running programs.
    static func configRunsPrograms(_ text: String) -> Bool {
        guard let entries = parseConfig(text) else { return true }
        return entriesRunPrograms(entries)
    }

    /// Limits for reading the configs of an untrusted folder (round 12): a file over the size cap, more files than the fan-out cap
    /// (an `[include]` list), or a read that outlasts the time budget counts as "runs programs", so the git call asks.
    static let maxConfigBytes = 256 * 1024
    static let maxConfigFiles = 32
    static let maxConfigSeconds: TimeInterval = 0.25

    final class ConfigBudget {
        var files = 0
        let deadline: Date
        init(seconds: TimeInterval = GitIntegrity.maxConfigSeconds) { deadline = Date().addingTimeInterval(seconds) }
        /// False when the budget is spent.
        func take() -> Bool { files += 1; return files <= GitIntegrity.maxConfigFiles && Date() < deadline }
    }

    /// The home directory git itself expands `~/` against: the account's real home (`getpwuid`), not `NSHomeDirectory()`, which inside the App
    /// Sandbox is the app container (round 13).
    static func realHome() -> String {
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return String(cString: d) }
        return ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    }

    /// An include path as git resolves it, or nil when it cannot be resolved the way git would (`%(` runtime-prefix forms, `~` alone, `~user`
    /// for an unknown user): the caller then fails CLOSED. `~/x` is the real home, `~user/x` that user's home (round 13), a relative path is
    /// relative to the including file.
    static func resolveInclude(_ raw: String, includingFile: String) -> String? {
        if raw.isEmpty || raw.contains("%(") || raw.contains("\0") { return nil }
        if raw.hasPrefix("~") {
            guard let slash = raw.firstIndex(of: "/") else { return nil }
            let user = String(raw[raw.index(after: raw.startIndex)..<slash])
            let rest = String(raw[slash...])
            if user.isEmpty { return realHome() + rest }
            guard let pw = getpwnam(user), let d = pw.pointee.pw_dir else { return nil }
            return String(cString: d) + rest
        }
        if raw.hasPrefix("/") { return raw }
        return (includingFile as NSString).deletingLastPathComponent + "/" + raw
    }

    /// A config file, following `[include] path` and `[includeIf] path` three levels deep.
    /// A missing file is a file git skips; a file over the size cap, an unreadable one, invalid syntax, an include path that cannot be resolved
    /// or an exhausted budget runs programs.
    static func configFileRunsPrograms(_ path: String, depth: Int = 0, budget: ConfigBudget? = nil, ignoring: Set<String> = []) -> Bool {
        let budget = budget ?? ConfigBudget()
        guard depth < 3 else { return true }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }    // absent: git ignores a missing config or include
        // Round 14: a symlink cannot be vouched for (its target can be a file the agent may write); fail closed.
        guard (st.st_mode & S_IFMT) == S_IFREG else { return true }
        guard budget.take() else { return true }
        guard st.st_size <= off_t(maxConfigBytes) else { return true }
        guard let d = readBounded(path, limit: maxConfigBytes), let t = String(data: d, encoding: .utf8),
              let entries = parseConfig(t) else { return true }
        if entriesRunPrograms(entries, ignoring: ignoring) { return true }
        for e in entries where e.section.hasPrefix("include") && e.key == "path" {
            guard let inc = resolveInclude(e.value, includingFile: path) else { return true }
            if configFileRunsPrograms(inc, depth: depth + 1, budget: budget, ignoring: ignoring) { return true }
        }
        return false
    }

    /// At most `limit` bytes of a regular file, nil when it is not one, cannot be read, or is longer (never reads past the cap: a sparse 40 GB file costs nothing).
    static func readBounded(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(limit) else { return nil }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while out.count <= limit {
            let n = read(fd, &buf, buf.count)
            if n < 0 { return nil }
            if n == 0 { break }
            out.append(buf, count: n)
        }
        return out.count <= limit ? out : nil
    }

    enum GitEntry: Equatable {
        case absent
        case directory(String)
        /// A `.git` file naming this git directory.
        case gitfile(String)
        /// A `.git` that exists but cannot be understood (oversize, unreadable, not UTF-8, no `gitdir:` line, not a regular file or folder). Git may still
        /// accept some of these (round 13: a gitfile padded with trailing newlines), so callers treat it as running programs.
        case unreadable
    }

    /// Largest gitfile read. Git accepts trailing newline padding, so the cap is generous; beyond it the entry is `unreadable` (fail closed).
    static let maxGitfileBytes = 64 * 1024

    static func gitEntry(_ entry: String) -> GitEntry {
        var st = stat()
        guard lstat(entry, &st) == 0 else { return .absent }
        var isDir: ObjCBool = false
        if (st.st_mode & S_IFMT) == S_IFLNK {
            guard FileManager.default.fileExists(atPath: entry, isDirectory: &isDir) else { return .unreadable }
            if isDir.boolValue { return .directory(entry) }
        } else if (st.st_mode & S_IFMT) == S_IFDIR {
            return .directory(entry)
        }
        guard let d = readBounded(entry, limit: maxGitfileBytes), let t = String(data: d, encoding: .utf8), t.hasPrefix("gitdir:") else { return .unreadable }
        var g = String(t.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        if g.isEmpty { return .unreadable }
        if !g.hasPrefix("/") { g = (entry as NSString).deletingLastPathComponent + "/" + g }
        return .gitfile(g)
    }

    /// The git directory a `.git` entry stands for: the folder itself, or the target of a `gitdir: <path>` file; nil when absent or unreadable.
    static func gitDirectory(forEntry entry: String) -> String? {
        switch gitEntry(entry) {
        case .directory(let d), .gitfile(let d): return d
        default: return nil
        }
    }

    /// Whether the configuration of ONE git directory (config, config.worktree, the common directory's config, every include) names a program.
    static func gitDirectoryRunsPrograms(_ gd: String, budget: ConfigBudget? = nil, ignoring: Set<String> = []) -> Bool {
        let budget = budget ?? ConfigBudget()
        if configFileRunsPrograms(gd + "/config", budget: budget, ignoring: ignoring) || configFileRunsPrograms(gd + "/config.worktree", budget: budget, ignoring: ignoring) { return true }
        var st = stat()
        if lstat(gd + "/commondir", &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG, let c = readBounded(gd + "/commondir", limit: 4096), let t = String(data: c, encoding: .utf8) else { return true }
            var common = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !common.hasPrefix("/") { common = gd + "/" + common }
            if configFileRunsPrograms(common + "/config", budget: budget, ignoring: ignoring) { return true }
        }
        return false
    }

    /// Whether the repository configs git will discover from `directory` (up to `root`), and from the immediate subfolders of `root`
    /// (`cd evilrepo && git diff` keeps the executor's folder at the root), run programs. Gitfiles, `commondir` and includes are followed.
    /// One time/fan-out budget covers the whole call; a root with more than 300 subfolders counts as running programs (round 12: the
    /// round-11 scan looked at the first 300 in directory order, so a repository after them was never examined).
    static func discoveredConfigRunsPrograms(directory: String, root: String, ignoring: Set<String> = []) -> Bool {
        let budget = ConfigBudget()
        func repoRunsPrograms(_ dir: String) -> Bool {
            let gd: String
            switch gitEntry(dir + "/.git") {
            case .absent:
                // Round 14: a folder that itself looks like a git directory (HEAD, objects/, refs/) is the repository git finds when there is no `.git`.
                guard isBareLookalike(dir) else { return false }
                gd = dir
            case .unreadable: return true          // round 13: fail closed (a padded or oversize gitfile is still a gitfile to git)
            case .directory(let d), .gitfile(let d): gd = d
            }
            budget.files = 0   // the fan-out cap is per repository; the time budget is shared by the whole call
            return gitDirectoryRunsPrograms(gd, budget: budget, ignoring: ignoring)
        }
        var dir = directory
        var steps = 0
        while steps < 40 {
            if repoRunsPrograms(dir) { return true }
            if dir == root || dir == "/" || dir.isEmpty { break }
            dir = (dir as NSString).deletingLastPathComponent
            steps += 1
        }
        if let kids = try? FileManager.default.contentsOfDirectory(atPath: root) {
            let candidates = kids.filter { !skippedFolders.contains($0) }
            if candidates.count > 300 { return true }
            for k in candidates where repoRunsPrograms(root + "/" + k) { return true }
        }
        return false
    }

    // MARK: Snapshot and scan

    /// Stable (not per-process) 64-bit FNV-1a of some bytes.
    static func stableHash(_ d: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in d { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }

    /// `lstat` signature of a path: type, size, mode, inode, modification and CHANGE time in nanoseconds (the change time cannot be set back with
    /// `touch -r`). Never reads the file. "-" when absent.
    static func statSignature(_ path: String) -> String {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "-" }
        return "\(st.st_mode):\(st.st_size):\(st.st_ino):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
    }

    /// A file's signature for change detection (round 13): STAT FIRST. A small regular file is hashed by content; anything larger than the config cap,
    /// or not a regular file, is identified by its stat signature and never read (round 12 read the whole file: a sparse 40 GB `config` stalled the
    /// app and exhausted memory on every command).
    private static func fileSignature(_ path: String) -> String {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "-" }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(maxConfigBytes), let d = readBounded(path, limit: maxConfigBytes) else { return "stat:" + statSignature(path) }
        return String(stableHash(d), radix: 16)
    }

    static let maxHookFiles = 64

    private static func fingerprint(gitDir: String) -> String {
        let fm = FileManager.default
        var parts: [String] = []
        for name in ["config", "config.worktree", "commondir", "gitdir"] {
            let sig = fileSignature(gitDir + "/" + name)
            if sig != "-" { parts.append(name + "=" + sig) }
        }
        if let hooks = try? fm.contentsOfDirectory(atPath: gitDir + "/hooks") {
            // Round 12: a hook is fingerprinted by CONTENT, not by name. Round 13: at most `maxHookFiles` are looked at (more is itself a change), each by stat first.
            let live = hooks.filter { !$0.hasSuffix(".sample") && !$0.hasPrefix(".") }.sorted()
            if !live.isEmpty { parts.append("hooks=\(live.count):" + live.prefix(maxHookFiles).map { $0 + ":" + fileSignature(gitDir + "/hooks/" + $0) }.joined(separator: ",")) }
        }
        let attr = fileSignature(gitDir + "/info/attributes")
        if attr != "-" { parts.append("attr=" + attr) }
        return parts.joined(separator: ";")
    }

    private static func addBare(_ snap: inout Snapshot, _ path: String) {
        snap.bare.insert(path)
        snap.bareFingerprints[path] = fingerprint(gitDir: path)
    }

    static func isBareLookalike(_ dir: String) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: dir + "/HEAD", isDirectory: &isDir) && !isDir.boolValue
            && fm.fileExists(atPath: dir + "/objects", isDirectory: &isDir) && isDir.boolValue
            && fm.fileExists(atPath: dir + "/refs", isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func snapshot(root: String, maxEntries: Int = GitIntegrity.maxEntries, maxSeconds: TimeInterval = GitIntegrity.maxSeconds) -> Snapshot {
        var snap = Snapshot()
        let fm = FileManager.default
        let start = Date()
        var count = 0
        var skipped: [String] = []
        var stack = [root]
        while let dir = stack.popLast() {
            if count > maxEntries || Date().timeIntervalSince(start) > maxSeconds { snap.complete = false; break }
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            count += names.count
            snap.visited.insert(dir)
            for n in names {
                let full = dir + "/" + n
                if n.lowercased() == ".git" {
                    var st = stat()
                    guard lstat(full, &st) == 0 else { continue }
                    if (st.st_mode & S_IFMT) == S_IFDIR { snap.repos[full] = fingerprint(gitDir: full) }
                    else { snap.repos[full] = "gitfile:" + fileSignature(full) }
                    continue
                }
                guard isRealDirectory(full) else { continue }
                snap.known.insert(full)
                if skippedFolders.contains(n) { skipped.append(full); continue }
                if isBareLookalike(full) { addBare(&snap, full) }
                stack.append(full)
            }
        }
        // Dependency, build and cache folders: the folder, its children and grandchildren, for bare look-alikes only.
        var budget = maxSkippedEntries
        for folder in skipped {
            if isBareLookalike(folder) { addBare(&snap, folder) }
            guard let kids = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            snap.visited.insert(folder)
            budget -= kids.count
            if budget < 0 { snap.complete = false; break }
            for k in kids {
                let kp = folder + "/" + k
                guard isRealDirectory(kp) else { continue }
                snap.known.insert(kp)
                if isBareLookalike(kp) { addBare(&snap, kp) }
                guard let grand = try? fm.contentsOfDirectory(atPath: kp) else { continue }
                snap.visited.insert(kp)
                budget -= grand.count
                if budget < 0 { snap.complete = false; break }
                for g in grand { let gp = kp + "/" + g; if isRealDirectory(gp) { snap.known.insert(gp); if isBareLookalike(gp) { addBare(&snap, gp) } } }
            }
            if budget < 0 { break }
        }
        return snap
    }

    /// Whether the BEFORE walk can vouch for `dir`: it listed it, or it listed an ancestor that did not contain the way down to it (the folder
    /// is new). A folder the before-walk never reached says nothing about what it held.
    private static func beforeVouches(for dir: String, _ before: Snapshot) -> Bool {
        var d = dir
        for _ in 0..<64 {
            if before.visited.contains(d) { return true }
            let parent = (d as NSString).deletingLastPathComponent
            if before.visited.contains(parent) { return !before.known.contains(d) }
            if parent == d || parent.isEmpty || parent == "/" { return false }
            d = parent
        }
        return false
    }

    private static func changedSince(_ path: String, _ start: Date) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        let newest = max(Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9,
                         Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return newest >= start.timeIntervalSince1970 - 2
    }

    /// Compare with `before` and REPORT what is new or changed; nothing is moved, renamed, rewritten or deleted. `since` is when the
    /// command started: a "new" entry whose change time is older than that was not created by the command.
    static func scan(root: String, before: Snapshot, since: Date, after: Snapshot? = nil) -> [Finding] {
        let after = after ?? snapshot(root: root)
        let fm = FileManager.default
        var findings: [Finding] = []
        for (path, fp) in after.repos.sorted(by: { $0.key < $1.key }) {
            let old = before.repos[path]
            if old == fp { continue }
            let parent = (path as NSString).deletingLastPathComponent
            if old == nil {
                // A repository is new only when BOTH walks listed its folder (an unlisted folder says nothing) and it was touched
                // after the command started.
                guard beforeVouches(for: parent, before), after.visited.contains(parent) || after.known.contains(parent), changedSince(path, since) else { continue }
                findings.append(Finding(path: path, reason: "a new git repository appeared"))
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                findings.append(Finding(path: path, reason: "a .git file changed")); continue
            }
            findings.append(Finding(path: path, reason: "git configuration, hooks or redirects changed"))
        }
        for path in after.bare.intersection(before.bare).sorted() where after.bareFingerprints[path] != before.bareFingerprints[path] {
            findings.append(Finding(path: path, reason: "the config or hooks of a bare repository changed"))
        }
        for path in after.bare.subtracting(before.bare).sorted() {
            let parent = (path as NSString).deletingLastPathComponent
            guard beforeVouches(for: parent, before), after.visited.contains(parent) || after.known.contains(parent), changedSince(path, since) else { continue }
            findings.append(Finding(path: path, reason: "a folder that looks like a bare git repository appeared"))
        }
        return findings
    }

    nonisolated(unsafe) private static var incompleteNoted: Set<String> = []
    /// True the first time it is asked for `root` (the "workspace is large" note is said once per workspace when there is no finding).
    static func firstIncompleteNote(root: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return incompleteNoted.insert(root).inserted
    }

    static func report(_ findings: [Finding], root: String, complete: Bool = true) -> String {
        func rel(_ p: String) -> String { p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : p }
        var s = ""
        if !findings.isEmpty {
            s += "[SECURITY] Git internals that make git run programs later changed while the command ran (possibly by you, in another window). Nothing was moved or deleted. Git actions in this workspace now ask for approval; approving that card is how you acknowledge it. Review:\n"
            for f in findings.prefix(10) { s += "  - \(rel(f.path)): \(f.reason)\n" }
        }
        if !complete { s += "[NOTE] The workspace is large: the git integrity check covered only part of it.\n" }
        return s
    }
}

// MARK: - Workspace trust (round 13, pinned in round 14)

/// An explicit, per-folder decision whether git may run programs there.
///
/// Rounds 10 to 12 each found another way a repository folder that ARRIVED (clone, sync, download, shared project) makes git run a program,
/// because the code tried to PARSE `.git/config`, `.gitattributes` and gitfiles to predict whether git would execute something, and git has more
/// ways than any parser lists. Round 14 stopped predicting what git DISCOVERS for the unattended path and PINS it instead:
///
///  * UNATTENDED git (the per-message snapshot) runs only when `<root>/.git` is a real folder or a valid gitfile (never a symlink, never a
///    folder that merely looks like a git directory, never a repository found in a parent). Ari then names the git directory itself
///    (`--git-dir=<resolved> --work-tree=<root>`), sets `GIT_CEILING_DIRECTORIES`, and switches submodules off, so git reads exactly the files
///    that were fingerprinted and nothing else (no discovery, no nested repository's config).
///  * A workspace is TRUSTED when its git layout is exactly the one the person trusted (recorded when the person approves the git card shown for
///    it in this app), or when it holds no git repository at all (and no folder that looks like one, here or in a parent). The layout is a cheap,
///    size-capped fingerprint of the few files git reads before it runs anything: the git directory's `config`, `config.worktree`, `commondir`,
///    `gitdir`, `info/attributes`, the hooks, the work tree's `.gitattributes` and every `[include]` target. Any change (size, modification or
///    change time, inode) revokes trust. A SYMLINK among those cannot be vouched for (its target can be a file the agent may write): the folder is
///    untrusted and trust is not offered.
///  * In an UNTRUSTED workspace Ari never starts an unconfined git process, and a shell command or terminal that may run git asks first. The
///    `git_*` tools use libgit2 in-process (no filters, fsmonitor, hooks or aliases exist there) and are unaffected.
///  * Trust is granted only by the person approving the card in this app: never by a remote or bulk approval, a Shortcut, an iCloud dispatch or a peer.
enum WorkspaceTrust {
    /// Cap on the subfolders listed for nested repositories (a folder with more cannot be vouched for by the shell-git decision).
    static let maxSubfolders = 5_000
    /// One shared time budget for every fingerprint (round 14: a hostile include fan-out used to cost seconds per tool call).
    static let maxSeconds: TimeInterval = 0.3
    /// One shared file budget for a fingerprint: include targets, hooks and the config files themselves.
    static let maxSignatureFiles = 96
    /// Separate time budget for the immediate-subfolder probe (round 15).
    static let maxProbeSeconds: TimeInterval = 1.0
    static let storeKey = "WorkspaceTrust_Fingerprints_v2"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var memory: [String: String] = [:]
    /// Tests keep the decisions in memory instead of UserDefaults.
    nonisolated(unsafe) static var usesMemoryStore = false

    private static func load() -> [String: String] {
        usesMemoryStore ? memory : (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: String] ?? [:])
    }
    private static func save(_ d: [String: String]) {
        if usesMemoryStore { memory = d } else { UserDefaults.standard.set(d, forKey: storeKey) }
    }

    /// The shared state of one fingerprint run: the file/time budget, whether a symlink was met, and the include files already signed.
    final class Context {
        var unvouchable = false
        var overflow = false
        /// The workspace folder being fingerprinted: files the agent can write (inside it but outside its `.git`, or in a temp folder elsewhere) cannot be vouched for.
        var root: String? = nil
        private var files = 0
        var seenIncludes: Set<String> = []
        private let deadline: TimeInterval
        init(seconds: TimeInterval = WorkspaceTrust.maxSeconds) { deadline = ProcessInfo.processInfo.systemUptime + seconds }
        /// Spend one file of the budget; false (and `overflow`) when it is gone.
        @discardableResult func tick() -> Bool {
            files += 1
            if files > WorkspaceTrust.maxSignatureFiles || ProcessInfo.processInfo.systemUptime > deadline { overflow = true }
            return !overflow
        }
        /// `lstat` signature of one file the layout depends on. A symlink is never signed by its own metadata (the target is what git reads and
        /// what an agent may write): it marks the layout unvouchable.
        func sig(_ path: String) -> String {
            var st = stat()
            guard lstat(path, &st) == 0 else { return "-" }
            if (st.st_mode & S_IFMT) == S_IFLNK { unvouchable = true; return "symlink" }
            return GitIntegrity.statSignature(path)
        }
        /// Round 15: an include target or git directory the agent can rewrite between the check and the spawn (the stat signature only catches a change made
        /// AFTER the check) is unvouchable: inside the workspace but not inside its own `.git`, or inside a temp folder the workspace is not in.
        func requireNotAgentWritable(_ path: String) {
            guard let root else { return }
            let p = WorkspaceSeatbelt.realPath(path)
            let r = WorkspaceSeatbelt.realPath(root)
            func inside(_ child: String, _ parent: String) -> Bool { child == parent || child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/") }
            // Under a `.git` folder (the workspace's own, a nested repository's, a main repository's for a linked worktree): the seatbelt keeps the agent out.
            if p.split(separator: "/").contains(".git") { return }
            if inside(p, r) { unvouchable = true; return }
            var temps = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", "/var/folders", "/private/var/folders"]
            temps.append(WorkspaceSeatbelt.realPath(NSTemporaryDirectory()))
            if temps.contains(where: { inside(p, $0) }) { unvouchable = true }
        }
        func requireNotSymlink(_ path: String) {
            var st = stat()
            if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK { unvouchable = true }
        }
    }

    /// One thing git could pick up as a repository for commands run in `root`.
    enum RepoEntry: Equatable {
        /// `<dir>/.git` (a folder or a gitfile).
        case dotGit(String)
        /// `<dir>` itself, which holds HEAD, objects/ and refs/ and has no `.git`: git takes such a folder as a (bare) repository.
        case lookalike(String)
    }

    /// Everything git could pick up as a repository for commands run in `root`: the first `.git` (or git-directory look-alike) found from `root`
    /// upward, and the same for each immediate subfolder (`cd evilrepo && git status` keeps the executor's folder at the root). Nil when there
    /// are too many subfolders to look at in time.
    static func repositoryEntries(root: String, ctx: Context = Context()) -> [RepoEntry]? {
        var found: [RepoEntry] = []
        var dir = root
        for _ in 0..<64 {
            var st = stat()
            if lstat(dir + "/.git", &st) == 0 { found.append(.dotGit(dir + "/.git")); break }
            if GitIntegrity.isBareLookalike(dir) { found.append(.lookalike(dir)); break }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { break }
            dir = parent
        }
        if let kids = try? FileManager.default.contentsOfDirectory(atPath: root) {
            let candidates = kids.filter { !GitIntegrity.skippedFolders.contains($0) && $0.lowercased() != ".git" }
            // Round 15: the probe has its OWN deadline (round 14 charged every entry to the shared 96-file fingerprint budget, so monorepos could never be
            // trusted). Round 16: the cap counts FOLDERS only (a flat directory of 6000 files is not an overflow), and a symlink to a folder is followed
            // (`cd link && git status` enters the target; round 15's lstat skipped it). A link whose target lies outside the workspace is unvouchable.
            let probeDeadline = ProcessInfo.processInfo.systemUptime + maxProbeSeconds
            let realRoot = WorkspaceSeatbelt.realPath(root)
            var folders = 0
            for k in candidates.sorted() {
                let sub = root + "/" + k
                var st = stat()
                guard stat(sub, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }   // a plain file (or a link to one) holds no `.git` git would enter
                folders += 1
                if folders > maxSubfolders || ProcessInfo.processInfo.systemUptime > probeDeadline { return nil }
                var hit = false
                if lstat(sub + "/.git", &st) == 0 { found.append(.dotGit(sub + "/.git")); hit = true }
                else if GitIntegrity.isBareLookalike(sub) { found.append(.lookalike(sub)); hit = true }
                if hit {
                    var l = stat()
                    if lstat(sub, &l) == 0, (l.st_mode & S_IFMT) == S_IFLNK {
                        let target = WorkspaceSeatbelt.realPath(sub)
                        if !(target == realRoot || target.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/")) { ctx.unvouchable = true }
                    }
                }
            }
        }
        return found
    }

    /// Signature of one git directory: the files git reads before it runs anything, with `[include]` targets.
    private static func gitDirectorySignature(_ gd: String, ctx: Context, depth: Int = 0) -> String {
        var parts: [String] = []
        ctx.requireNotAgentWritable(gd)
        for dir in [gd, gd + "/info", gd + "/hooks"] { ctx.requireNotSymlink(dir) }
        for name in ["config", "config.worktree", "commondir", "gitdir", "info/attributes", "info/exclude"] {
            ctx.tick()
            parts.append(name + "=" + ctx.sig(gd + "/" + name))
        }
        if let hooks = try? FileManager.default.contentsOfDirectory(atPath: gd + "/hooks") {
            let live = hooks.filter { !$0.hasSuffix(".sample") && !$0.hasPrefix(".") }.sorted()
            if live.count > GitIntegrity.maxHookFiles { ctx.overflow = true }
            parts.append("hooks=\(live.count):" + live.prefix(GitIntegrity.maxHookFiles).map { ctx.tick(); return $0 + ":" + ctx.sig(gd + "/hooks/" + $0) }.joined(separator: ","))
        }
        for cfg in [gd + "/config", gd + "/config.worktree"] { parts.append(contentsOf: includeSignatures(of: cfg, ctx: ctx, depth: 0)) }
        if depth == 0, !ctx.overflow, let c = GitIntegrity.readBounded(gd + "/commondir", limit: 4096), let t = String(data: c, encoding: .utf8) {
            var common = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !common.hasPrefix("/") { common = gd + "/" + common }
            parts.append("common{" + gitDirectorySignature(common, ctx: ctx, depth: 1) + "}")
        }
        return parts.joined(separator: ";")
    }

    /// Round 14: each include file is signed and parsed ONCE (a fan-out of includes of one file cost 1056 parses), within the shared budget.
    private static func includeSignatures(of cfg: String, ctx: Context, depth: Int) -> [String] {
        guard depth < 3, !ctx.overflow, ctx.tick(), let d = GitIntegrity.readBounded(cfg, limit: GitIntegrity.maxConfigBytes), let t = String(data: d, encoding: .utf8),
              let entries = GitIntegrity.parseConfig(t) else { return [] }
        var out: [String] = []
        for e in entries.filter({ $0.section.hasPrefix("include") && $0.key == "path" }) {
            if ctx.overflow { break }
            guard let inc = GitIntegrity.resolveInclude(e.value, includingFile: cfg) else { out.append("include?" + e.value); continue }
            if !ctx.seenIncludes.insert(inc).inserted { continue }
            ctx.requireNotAgentWritable(inc)
            out.append("inc:" + inc + "=" + ctx.sig(inc))
            out.append(contentsOf: includeSignatures(of: inc, ctx: ctx, depth: depth + 1))
        }
        if entries.filter({ $0.section.hasPrefix("include") && $0.key == "path" }).count > GitIntegrity.maxConfigFiles { ctx.overflow = true }
        return out
    }

    private static func finish(_ parts: [String], _ ctx: Context) -> String {
        if ctx.overflow { return "overflow" }
        if ctx.unvouchable { return "unvouchable" }
        // A short stable digest keeps what is stored small; the layout itself is not secret.
        return String(GitIntegrity.stableHash(Data(parts.joined(separator: "\n").utf8)), radix: 16) + ":\(parts.count)"
    }

    /// How `<root>/.git` can be pinned for unattended git.
    enum Pin: Equatable {
        /// No `.git` at the root (or one git would not take as a repository): no unattended git.
        case none
        /// A symlink or an unreadable entry: it cannot be vouched for.
        case unvouchable
        /// The resolved git directory.
        case gitDirectory(String)
    }

    /// `<root>/.git` as unattended git may use it: a real folder, or a regular gitfile naming a real folder. Never a symlink, never a folder that
    /// only looks like a git directory, never a repository found in a parent (round 14).
    static func pin(root: String) -> Pin {
        var st = stat()
        let entry = root + "/.git"
        guard lstat(entry, &st) == 0 else { return .none }
        let gd: String
        switch st.st_mode & S_IFMT {
        case S_IFDIR: gd = entry
        case S_IFREG:
            guard case .gitfile(let g) = GitIntegrity.gitEntry(entry) else { return .unvouchable }
            gd = g
        default: return .unvouchable
        }
        var gst = stat()
        guard lstat(gd, &gst) == 0, (gst.st_mode & S_IFMT) == S_IFDIR else { return .unvouchable }
        guard let resolved = realpath(gd, nil) else { return .unvouchable }
        defer { free(resolved) }
        return .gitDirectory(String(cString: resolved))
    }

    /// The fingerprint of exactly what a PINNED git reads: the git directory, the work tree's `.gitattributes`, the gitfile. "none" without a pinnable
    /// `.git`, "unvouchable" with a symlink among the files, "overflow" when it cannot be signed within the budget.
    static func pinnedFingerprint(root: String) -> String {
        guard case .gitDirectory(let gd) = pin(root: root) else { return pin(root: root) == .none ? "none" : "unvouchable" }
        let ctx = Context()
        ctx.root = root
        var parts = ["gd=" + gd, "gitfile=" + ctx.sig(root + "/.git"), "attr=" + ctx.sig(root + "/.gitattributes")]
        var st = stat()
        if lstat(root + "/.git", &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR { parts[1] = "gitdir" }   // a folder's own stat changes with every index lock
        parts.append(gitDirectorySignature(gd, ctx: ctx))
        return finish(parts, ctx)
    }

    /// The layout fingerprint of the git state shell commands in `root` would use: "norepo" when there is none, "overflow" when it cannot be looked
    /// at in bounds, "unvouchable" when a symlink is among the files git reads.
    static func fingerprint(root: String) -> String {
        let ctx = Context()
        ctx.root = root
        guard let entries = repositoryEntries(root: root, ctx: ctx) else { return "overflow" }
        if entries.isEmpty { return "norepo" }
        var parts: [String] = []
        for entry in entries.sorted(by: { "\($0)" < "\($1)" }) {
            switch entry {
            case .lookalike(let dir):
                parts.append("bare:" + dir + "|attr=" + ctx.sig(dir + "/.gitattributes") + "|" + gitDirectorySignature(dir, ctx: ctx))
            case .dotGit(let path):
                let workTree = (path as NSString).deletingLastPathComponent
                // A `.git` FOLDER's own stat is not part of it: its modification time changes with every index lock git takes.
                var p = path + "|attr=" + ctx.sig(workTree + "/.gitattributes")
                ctx.requireNotSymlink(path)
                switch GitIntegrity.gitEntry(path) {
                case .absent: p += "|absent"
                case .unreadable: p += "|unreadable|" + ctx.sig(path)
                case .directory(let g): p += "|dir|" + gitDirectorySignature(g, ctx: ctx)
                case .gitfile(let g): p += "|file>" + g + "|" + ctx.sig(path) + "|" + gitDirectorySignature(g, ctx: ctx)
                }
                parts.append(p)
            }
            if ctx.overflow { break }
        }
        return finish(parts, ctx)
    }

    /// Fingerprints that cannot be trusted and are never stored.
    private static let unstorable: Set<String> = ["overflow", "norepo", "unvouchable", "none", "-"]

    /// What a card shows and trust stores for one folder: the shell-git layout and the pinned layout, `full|pinned`.
    static func record(root: String) -> String { fingerprint(root: root) + "|" + pinnedFingerprint(root: root) }

    private static func split(_ record: String) -> (full: String, pinned: String) {
        let p = record.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return (p.first ?? "-", p.count > 1 ? p[1] : "-")
    }

    enum State: Equatable {
        case trusted
        /// Not trusted, with the card text and the record a card would show.
        case untrusted(reason: String, fingerprint: String)
    }

    static func state(root: String) -> State {
        let full = fingerprint(root: root)
        if full == "norepo" { return .trusted }
        let rec = full + "|" + pinnedFingerprint(root: root)
        lock.lock(); let stored = load()[root]; lock.unlock()
        if full == "overflow" {
            return .untrusted(reason: "This folder has too many subfolders, includes or hooks to check for git repositories, so it cannot be trusted for git commands", fingerprint: rec)
        }
        if full == "unvouchable" {
            return .untrusted(reason: "A git file here (its config, includes, hooks, attributes or .git itself) is a symbolic link, which cannot be checked, so git cannot be trusted in this folder", fingerprint: rec)
        }
        if let stored, split(stored).full == full { return .trusted }
        var why = stored == nil
            ? "Git has not been trusted in this folder yet: a repository's own settings, filters and hooks can run programs on your Mac"
            : "The git settings, hooks or attributes in this folder changed since you trusted it"
        if GitIntegrity.discoveredConfigRunsPrograms(directory: root, root: root) { why += "; its configuration here DOES name programs to run, so look at it before you approve" }
        return .untrusted(reason: why, fingerprint: rec)
    }

    /// Whether this folder's state can ever be trusted (a symlink or too many files cannot, so no trust is offered and approving a card does not store it).
    static func canBeTrusted(root: String) -> Bool {
        let f = fingerprint(root: root)
        return f != "overflow" && f != "unvouchable"
    }

    /// The reason git must ask under any of `roots`, or nil when every root is trusted. Names the folder (round 14: the card used to say nothing
    /// about WHICH workspace was untrusted, and approving it trusted all of them).
    static func untrustedReason(roots: [String]) -> String? {
        var reasons: [String] = []
        for r in roots {
            #if ARI_TEST_HOOKS
            if let f = forceTrustedForTests, f { continue }
            #endif
            if case .untrusted(let why, _) = state(root: r) { reasons.append("\(why) [folder: \(r)]") }
        }
        if reasons.isEmpty { return nil }
        return reasons.prefix(3).joined(separator: " | ") + (reasons.count > 3 ? " | and \(reasons.count - 3) more folders" : "")
    }

    /// The records a card built now shows, for the untrusted roots only.
    static func untrustedFingerprints(roots: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for r in roots { if case .untrusted(_, let fp) = state(root: r) { out[r] = fp } }
        return out
    }

    /// The person approved a card that showed `records`: trust exactly those layouts. A folder whose layout changed since stays untrusted.
    /// A part that cannot be vouched for (overflow, a symlink, no repository) is never stored.
    static func trust(fingerprints: [String: String]) {
        lock.lock(); var d = load()
        for (root, rec) in fingerprints {
            let (full, pinned) = split(rec)
            let f = unstorable.contains(full) ? "-" : full
            let p = unstorable.contains(pinned) ? "-" : pinned
            if f == "-" && p == "-" { continue }
            d[root] = f + "|" + p
        }
        save(d); lock.unlock()
    }

    static func revoke(root: String) {
        lock.lock(); var d = load(); d[root] = nil; save(d); lock.unlock()
    }

    #if ARI_TEST_HOOKS
    /// Harness only (the app never defines ARI_TEST_HOOKS): lets the older exploit corpora, which rewrite `.git/config` hundreds of times, keep
    /// judging the verifier's other rules. The round 13 and 14 harnesses leave it nil and use the real decision.
    nonisolated(unsafe) static var forceTrustedForTests: Bool? = nil
    #endif

    static func isTrusted(root: String) -> Bool {
        #if ARI_TEST_HOOKS
        if let f = forceTrustedForTests { return f }
        #endif
        return state(root: root) == .trusted
    }

    /// Settings the unattended invocation overrides on its own command line, so a repository setting for them is not a reason to refuse.
    static let neutralizedKeys: Set<String> = ["fsmonitor", "hookspath", "pager"]

    /// The git directory UNATTENDED git must be pinned to in `root`, or nil when it may not run there: `<root>/.git` is not a real folder or a valid
    /// gitfile (no `.git`, a symlink, a look-alike folder, a repository only in a parent), the layout is not the one a person trusted, or, as defence
    /// in depth, its configuration names a program other than the ones the invocation switches off.
    static func unattendedGitDirectory(root: String) -> String? {
        guard case .gitDirectory(let gd) = pin(root: root) else { return nil }
        #if ARI_TEST_HOOKS
        if let f = forceTrustedForTests { return f ? gd : nil }
        #endif
        let fp = pinnedFingerprint(root: root)
        guard !unstorable.contains(fp) else { return nil }
        lock.lock(); let stored = load()[root]; lock.unlock()
        guard let stored, split(stored).pinned == fp else { return nil }
        if GitIntegrity.gitDirectoryRunsPrograms(gd, ignoring: neutralizedKeys) { return nil }
        return gd
    }

    /// Whether `root` registers submodules or embeds repositories: `.gitmodules`, `.git/modules`, or (round 15) a gitlink (mode 160000) in the INDEX, which
    /// is what an embedded clone added with `git add vendor/x` leaves with no `.gitmodules` at all. `git status` and `git diff` then start a child git in each
    /// nested repository, which reads ITS config and attributes (round 14), so a read-only git command is not auto-approved there. An index that cannot be read
    /// in bounds, or uses an extension this reader does not model (split index, sparse directories), counts as having them.
    static func hasSubmodules(root: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/.gitmodules") || fm.fileExists(atPath: root + "/.git/modules") { return true }
        // The repository git finds from `root` (the first `.git` upward, folder or gitfile).
        var dir = root
        var gd: String? = nil
        for _ in 0..<64 {
            if fm.fileExists(atPath: dir + "/.gitmodules") { return true }
            if lstatExists(dir + "/.git") {
                guard let g = GitIntegrity.gitDirectory(forEntry: dir + "/.git") else { return true }
                gd = g; break
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { break }
            dir = parent
        }
        guard let gd else { return false }
        if fm.fileExists(atPath: gd + "/modules") { return true }
        return indexHasGitlink(gd + "/index")
    }

    private static func lstatExists(_ p: String) -> Bool { var st = stat(); return lstat(p, &st) == 0 }

    /// Largest index read; a bigger index counts as having gitlinks.
    static let maxIndexBytes = 32 * 1024 * 1024

    /// What walking an index under one hash layout found.
    enum IndexWalk { case clean, gitlink, malformed }

    /// Whether a git index file holds a gitlink entry (mode 160000). True when it is unreadable, over the cap, malformed, or carries a `link`/`sdir` extension.
    /// A missing index (a fresh repository) has none.
    static func indexHasGitlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        guard let data = GitIntegrity.readBounded(path, limit: maxIndexBytes), data.count >= 32 else { return true }
        // Round 16: the hash size decides the entry layout (SHA-1: 62-byte head and 20-byte trailer; SHA-256: 74 and 32). It is read from the file's own
        // trailing checksum, which git verifies before it uses the index: a file whose checksum fits neither is one git rejects, and counts as a gitlink.
        func trailerMatches(_ h: Int) -> Bool {
            guard data.count >= 12 + h else { return false }
            let body = data.prefix(data.count - h), tail = Data(data.suffix(h))
            return h == 20 ? Data(Insecure.SHA1.hash(data: body)) == tail : Data(SHA256.hash(data: body)) == tail
        }
        if trailerMatches(20) { return walkIndex(data, hashSize: 20) != .clean }
        if trailerMatches(32) { return walkIndex(data, hashSize: 32) != .clean }
        // Round 17: `index.skipHash=true` (which `feature.manyFiles` turns on) leaves an all-zero trailer, and git reads such an index. That is the ONE
        // trailer that is neither a valid checksum nor corruption; any other trailer stays fail-closed.
        // Round 18: the layout of a zero-trailer index is NOT taken from `<gitdir>/config` (round 17 did, and a hostile workspace controls that file:
        // `[user] objectformat = sha256` next to a SHA-1 index made the walker read the entries at the wrong stride and miss a gitlink that real git
        // lists). With no trusted anchor the index is walked under BOTH layouts: a structurally valid walk under either that finds a gitlink (or a
        // `link`/`sdir` extension) is a gitlink; otherwise it is clean when at least one layout walks it to the trailer with none (a legitimate skipHash
        // index is clean under its true layout and usually malformed under the other). Malformed under both fails closed.
        guard data.suffix(20).allSatisfy({ $0 == 0 }) else { return true }
        let sha1 = walkIndex(data, hashSize: 20)
        let sha256 = data.count >= 12 + 32 && data.suffix(32).allSatisfy({ $0 == 0 }) ? walkIndex(data, hashSize: 32) : IndexWalk.malformed
        if sha1 == .gitlink || sha256 == .gitlink { return true }
        return sha1 != .clean && sha256 != .clean
    }

    /// Walks the index entries with a fixed hash size, sizing each version 2/3 entry the way git does (round 19: from the flags name length) AND the
    /// way earlier rounds did (to the first NUL of the name), because a crafted index can make the two disagree and git only follows the first.
    /// `.gitlink` when either walk is structurally valid and sees a gitlink or a `link`/`sdir` extension; `.clean` only when both walks reach the trailer,
    /// see none, and cut the entry area at exactly the same offsets; anything else (including a disagreement) is `.malformed`, which fails closed.
    static func walkIndex(_ data: Data, hashSize: Int) -> IndexWalk {
        let git = walkIndexOnce(data, hashSize: hashSize, gitSizing: true)
        let legacy = walkIndexOnce(data, hashSize: hashSize, gitSizing: false)
        if git.result == .gitlink || legacy.result == .gitlink { return .gitlink }
        if git.result == .clean && legacy.result == .clean && git.layout == legacy.layout { return .clean }
        return .malformed
    }

    /// One walk. `gitSizing`: a version 2/3 entry is `(head + namelen + 8) & ~7` bytes with `namelen` the low 12 bits of the flags (strlen when 0xFFF),
    /// as git's `create_from_disk` and `ondisk_ce_size` do; otherwise it is sized to the first NUL. `layout` is a hash of the entry start offsets.
    static func walkIndexOnce(_ data: Data, hashSize: Int, gitSizing: Bool) -> (result: IndexWalk, layout: UInt64) {
        let head = 42 + hashSize
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (IndexWalk, UInt64) in
            let b = raw.bindMemory(to: UInt8.self)
            guard b.count >= 12 + hashSize else { return (.malformed, 0) }
            func u32(_ o: Int) -> Int { Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) }
            guard b[0] == 0x44, b[1] == 0x49, b[2] == 0x52, b[3] == 0x43 else { return (.malformed, 0) }   // "DIRC"
            let version = u32(4), count = u32(8)
            guard (2...4).contains(version), count >= 0, count <= 2_000_000 else { return (.malformed, 0) }
            let end = b.count - hashSize   // trailing checksum
            var o = 12
            var found = false
            var layout: UInt64 = 1469598103934665603
            for _ in 0..<count {
                let start = o
                layout = (layout ^ UInt64(start)) &* 1099511628211
                guard o + head <= end else { return (.malformed, 0) }
                if u32(o + 24) & 0xF000 == 0xE000 { found = true }
                let flags = Int(b[o + head - 2]) << 8 | Int(b[o + head - 1])
                var fixed = head
                if flags & 0x4000 != 0 {
                    guard version >= 3 else { return (.malformed, 0) }   // git refuses extended flags in a version 2 index
                    fixed += 2
                }
                o = start + fixed
                guard o <= end else { return (.malformed, 0) }
                if version == 4 {
                    while o < end, b[o] & 0x80 != 0 { o += 1 }   // varint: bytes to strip from the previous name
                    o += 1
                    while o < end, b[o] != 0 { o += 1 }
                    guard o < end else { return (.malformed, 0) }
                    o += 1
                } else {
                    let nameStart = o
                    var length = flags & 0xFFF
                    if !gitSizing || length == 0xFFF {
                        var n = nameStart
                        while n < end, b[n] != 0 { n += 1 }
                        guard n < end else { return (.malformed, 0) }
                        length = n - nameStart
                    }
                    guard nameStart + length <= end else { return (.malformed, 0) }
                    o = start + ((fixed + length + 8) & ~7)   // each entry is padded with 1-8 NULs to a multiple of 8
                }
                guard o <= end else { return (.malformed, 0) }
            }
            layout = (layout ^ UInt64(o)) &* 1099511628211
            // Extensions: a split index (`link`) or sparse directories (`sdir`) hide entries this reader does not model.
            while o + 8 <= end {
                if (b[o] == 0x6C && b[o + 1] == 0x69 && b[o + 2] == 0x6E && b[o + 3] == 0x6B) || (b[o] == 0x73 && b[o + 1] == 0x64 && b[o + 2] == 0x69 && b[o + 3] == 0x72) { found = true }
                let next = o + 8 + u32(o + 4)
                if next > end { return (.malformed, 0) }
                o = next
            }
            if o != end { return (.malformed, 0) }
            return (found ? .gitlink : .clean, layout)
        }
    }

    /// Whether Ari may start a git process in `root` with nobody watching (the per-message snapshot).
    static func mayRunGitUnattended(root: String) -> Bool { unattendedGitDirectory(root: root) != nil }

    /// Why per-turn diffs are off for `root`, in words for the person (nil when unattended git is allowed).
    static func unattendedUnavailableReason(root: String) -> String? {
        switch pin(root: root) {
        case .none: return "Per-turn diffs need a git repository in the workspace folder itself (a repository in a parent folder is not used). Run `git init` here to enable them."
        case .unvouchable: return "Per-turn diffs are off for this folder: its .git is a link or cannot be read, so it cannot be vouched for."
        case .gitDirectory:
            return unattendedGitDirectory(root: root) == nil
                ? "Per-turn diffs are off for this folder: git has not been trusted here (approve a git command in this folder once to trust it)."
                : nil
        }
    }
}

#if os(macOS)
/// The one place Ari starts `/usr/bin/git` outside the confined shell: unattended, so it refuses unless `WorkspaceTrust.unattendedGitDirectory`.
/// Round 14: git is PINNED, not left to discover a repository: `--git-dir` names the fingerprinted git directory, `--work-tree` the workspace,
/// `GIT_CEILING_DIRECTORIES` stops any upward search, and submodules are switched off (a nested repository's config and attributes are never read).
/// Whatever the repository's config says, the hardened invocation switches off the settings that name programs; a clean/smudge filter (which the
/// command line cannot disable) is what trust and the configuration check guard.
enum UnattendedGit {
    static let hardenedArguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.attributesFile=/dev/null",
                                    "-c", "core.pager=cat", "-c", "diff.external=", "-c", "protocol.ext.allow=never", "-c", "diff.ignoreSubmodules=all",
                                    "-c", "status.submoduleSummary=false", "-c", "submodule.recurse=false", "--no-pager"]

    static func environment(from base: [String: String], root: String? = nil) -> [String: String] {
        var env = base
        for sensitive in ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GROK_API_KEY", "GOOGLE_API_KEY", "API_KEY", "SECRET", "TOKEN", "PASSWORD"] {
            for k in env.keys where k.uppercased().contains(sensitive) { env.removeValue(forKey: k) }
        }
        for k in env.keys where k.hasPrefix("GIT_") { env.removeValue(forKey: k) }   // GIT_DIR, GIT_EXTERNAL_DIFF, GIT_SSH_COMMAND, GIT_DISCOVERY_ACROSS_FILESYSTEM...
        env["LANG"] = "C"; env["LC_ALL"] = "C"
        env["GIT_PAGER"] = "cat"; env["GIT_EDITOR"] = ":"
        env["GIT_CONFIG_NOSYSTEM"] = "1"; env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_ATTR_NOSYSTEM"] = "1"
        env["GIT_OPTIONAL_LOCKS"] = "0"; env["GIT_TERMINAL_PROMPT"] = "0"
        if let root { env["GIT_CEILING_DIRECTORIES"] = (root as NSString).deletingLastPathComponent }
        return env
    }

    /// The arguments of a pinned invocation: the pin, the hardening, and `--ignore-submodules=all` where the subcommand takes it.
    static func arguments(gitDirectory: String, root: String, _ args: [String]) -> [String] {
        var tail = args
        if let sub = tail.first, ["diff", "status"].contains(sub), !tail.contains(where: { $0.hasPrefix("--ignore-submodules") }) { tail.insert("--ignore-submodules=all", at: 1) }
        return ["--git-dir=" + gitDirectory, "--work-tree=" + root] + hardenedArguments + tail
    }

    /// Runs `git <args>` in the workspace folder `cwd`. Nil when the folder is not trusted for unattended git, git could not start, it timed out
    /// or it exited non-zero. Synchronous; call from a background queue.
    static func run(_ args: [String], in cwd: URL, timeout: TimeInterval = 15) -> String? {
        let root = WorkspaceSeatbelt.realPath(cwd.path)
        guard let gd = WorkspaceTrust.unattendedGitDirectory(root: root) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments(gitDirectory: gd, root: root, args)
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = environment(from: ProcessInfo.processInfo.environment, root: root)
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        var timedOut = false
        let timer = DispatchWorkItem { if process.isRunning { timedOut = true; process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timer.cancel()
            if timedOut || process.terminationStatus != 0 { return nil }
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            timer.cancel()
            return nil
        }
    }
}
#endif

// MARK: - Bounded host checks for page navigations (round 10)

/// Runs the blocking DNS check (`getaddrinfo`) that every public https navigation and iframe needs, OFF Swift's cooperative thread
/// pool. A page with a hundred iframes at names on a slow DNS server used to park every cooperative thread (about ten) in
/// `getaddrinfo`, stalling streaming, the tool loop and the UI. Here: a dedicated queue, at most `slots` lookups at a time, at
/// most `maxPending` waiting (more are refused), a per-host result cache, and a timeout after which the navigation is refused.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    /// True for the first caller only.
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if taken { return false }; taken = true; return true }
    var isTaken: Bool { lock.lock(); defer { lock.unlock() }; return taken }
}

final class NavigationDNSGate: @unchecked Sendable {
    static let shared = NavigationDNSGate(resolver: { _ in nil })

    /// One lookup of one host, with everybody who is waiting for its answer (concurrent requests for a host share it).
    private final class Job {
        let key: String
        let host: String
        var waiters: [(once: OnceFlag, completion: @Sendable (String?) -> Void)] = []
        var started = false
        init(key: String, host: String) { self.key = key; self.host = host }
    }

    /// The shared state, held by the worker threads too (so the gate can be released and its workers told to stop).
    private final class Core: @unchecked Sendable {
        let cv = NSCondition()
        var queue: [Job] = []
        var inflight: [String: Job] = [:]    // queued or running
        var cache: [String: (refusal: String?, at: Date)] = [:]
        var stopped = false
        var resolver: @Sendable (String) -> String?
        var started = 0
        init(resolver: @escaping @Sendable (String) -> String?) { self.resolver = resolver }
    }

    private let core: Core
    private let slots: Int
    private let maxPending: Int
    private let ttl: TimeInterval
    /// Timeout timers live on their own serial queue: they never wait on anything, so a saturated pool cannot stop them firing.
    private let timers = DispatchQueue(label: "ari.browser.dns-gate.timers", qos: .utility)
    /// A host whose lookup timed out is refused for this long without a new lookup (one slow name server must not be retried per subdomain-iframe).
    private let timeoutTTL: TimeInterval = 30

    /// Round 11: a FIXED set of `slots` worker threads and a bounded FIFO. Round 10 parked one GCD thread per waiting lookup on a semaphore
    /// (32 iframes at slow names exhausted the worker pool), released the pending count when the timeout fired while the job stayed queued (so
    /// the backlog grew without bound), and let a job run after its page had been refused. Now: `maxPending` counts queued AND running lookups
    /// until they really finish, a job whose every waiter already timed out is dropped unrun, concurrent requests for one host share one job,
    /// and a timeout is remembered for `timeoutTTL`.
    init(slots: Int = 4, maxPending: Int = 32, ttl: TimeInterval = 60, resolver: @escaping @Sendable (String) -> String?) {
        self.core = Core(resolver: resolver)
        self.slots = max(1, slots)
        self.maxPending = maxPending
        self.ttl = ttl
    }

    deinit { core.cv.lock(); core.stopped = true; core.cv.broadcast(); core.cv.unlock() }

    func setResolver(_ r: @escaping @Sendable (String) -> String?) { core.cv.lock(); core.resolver = r; core.cv.unlock() }

    /// Threads currently running a lookup or waiting for work (for tests).
    var workerCount: Int { core.cv.lock(); defer { core.cv.unlock() }; return core.started }
    /// Lookups queued or running (for tests).
    var outstanding: Int { core.cv.lock(); defer { core.cv.unlock() }; return core.inflight.count }

    private static func workerLoop(_ core: Core) {
        while true {
            core.cv.lock()
            while core.queue.isEmpty && !core.stopped { core.cv.wait() }
            if core.stopped { core.cv.unlock(); return }
            let job = core.queue.removeFirst()
            // Every waiter already gave up (timed out): do not resolve at all.
            let live = job.waiters.contains { !$0.once.isTaken }
            if !live { core.inflight[job.key] = nil; core.cv.unlock(); continue }
            job.started = true
            let resolve = core.resolver
            core.cv.unlock()
            let result = resolve(job.host)
            core.cv.lock()
            core.inflight[job.key] = nil
            if core.cache.count > 2000 { core.cache.removeAll() }
            core.cache[job.key] = (result, Date())
            let waiters = job.waiters
            core.cv.unlock()
            for w in waiters where w.once.claim() { w.completion(result) }
        }
    }

    /// `completion` runs exactly once, on an arbitrary queue, with a refusal reason or nil (allowed).
    func check(host: String, timeout: TimeInterval = 3, completion: @escaping @Sendable (String?) -> Void) {
        let key = host.lowercased()
        let once = OnceFlag()
        core.cv.lock()
        if let hit = core.cache[key], Date().timeIntervalSince(hit.at) < (hit.refusal == "The address lookup timed out" ? timeoutTTL : ttl) {
            core.cv.unlock(); completion(hit.refusal); return
        }
        if let job = core.inflight[key] {
            job.waiters.append((once, completion))      // share the lookup that is already queued or running
        } else {
            if core.inflight.count >= maxPending { core.cv.unlock(); completion("Too many address lookups are waiting"); return }
            let job = Job(key: key, host: host)
            job.waiters.append((once, completion))
            core.inflight[key] = job
            core.queue.append(job)
            if core.started < slots {
                core.started += 1
                let core = self.core
                let t = Thread { NavigationDNSGate.workerLoop(core) }
                t.name = "ari.browser.dns-gate.worker"; t.qualityOfService = .utility; t.start()
            }
            core.cv.signal()
        }
        core.cv.unlock()
        let c = core
        timers.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard once.claim() else { return }
            c.cv.lock(); c.cache[key] = ("The address lookup timed out", Date()); c.cv.unlock()
            _ = self
            completion("The address lookup timed out")
        }
    }

    func check(host: String, timeout: TimeInterval = 3) async -> String? {
        await withCheckedContinuation { cont in check(host: host, timeout: timeout) { cont.resume(returning: $0) } }
    }
}

// MARK: - Chunked UTF-8 (round 15)

/// Round 15: decodes a byte stream that arrives in arbitrary chunks. A chunk that ends inside a multi-byte character (any output over about 64 KB, or a
/// slow producer, with CJK, accented text or emoji) used to fail `String(data:encoding:)` and the WHOLE chunk was dropped, so the model and the person
/// saw output with holes (and a marker line could be lost). The incomplete tail is carried to the next chunk instead; invalid bytes become U+FFFD.
final class Utf8Carry: @unchecked Sendable {
    private let lock = NSLock()
    private var carry = Data()
    /// Decodes `data` after any carried bytes; holds back a trailing incomplete sequence (at most 3 bytes).
    func feed(_ data: Data) -> String {
        lock.lock(); defer { lock.unlock() }
        var buf = carry; buf.append(data)
        carry = Data()
        // Walk back over at most 3 continuation bytes to the last lead byte and see whether its sequence is complete.
        var cut = buf.count
        var i = buf.count - 1
        var back = 0
        while i >= 0, back < 4 {
            let b = buf[buf.startIndex + i]
            if b & 0xC0 == 0x80 { i -= 1; back += 1; continue }   // continuation byte
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            if need > buf.count - i { cut = i }
            break
        }
        carry = Data(buf[(buf.startIndex + cut)...])
        return String(decoding: buf[buf.startIndex..<(buf.startIndex + cut)], as: UTF8.self)
    }
    /// Whatever is still held back, decoded with replacement characters (call once when the stream ends).
    func flush() -> String {
        lock.lock(); defer { lock.unlock() }
        defer { carry = Data() }
        return carry.isEmpty ? "" : String(decoding: carry, as: UTF8.self)
    }
}
