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
    /// name SwiftPM reads. Its `config`, `hooks`, `commondir`, `gitdir` can never be written, renamed onto or removed under any
    /// `repositories/<name>/`, and nothing directly below `repositories/` can be unlinked (moved out). Consequence: `rm -rf .build` of a
    /// package that resolved dependencies fails in the confined shell (the Terminal tab or the unconfined helper deletes it).
    static let bareProtectedRegex = #"/repositories/[^/]+/(hooks|config|config\.worktree|commondir|gitdir)(/.*)?$"#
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
        (deny file-write-create file-write-data file-write-mode file-write-owner file-write-flags file-write-times file-write-xattr file-write-setugid file-write-unlink
            (regex #"\(bareProtectedRegex)"))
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

    /// Shell text that unsets every exported secret, run INSIDE the confined shell (after the login shell has sourced
    /// its profile and exported them again).
    static let scrubEnvironmentPrelude =
        "for __ari_v in $(/usr/bin/env | /usr/bin/sed -n 's/^\\([A-Za-z_][A-Za-z0-9_]*\\)=.*/\\1/p' | /usr/bin/grep -Ei 'KEY|TOKEN|SECRET|PASS|CRED|AUTH|PRIVATE|COOKIE|BEARER'); do case \"$__ari_v\" in SSH_AUTH_SOCK) ;; *) unset \"$__ari_v\" ;; esac; done; unset __ari_v; "

    /// Shell text that makes every `git` an agent command starts ignore the REPOSITORY's program-running settings (round 10):
    /// `git status` and `git diff` run `core.fsmonitor` from a `.git/config` that arrived with an untrusted project folder
    /// (unzipped archive, shared drive), and hooks and pagers run too. Environment config outranks the repository's own, so
    /// these three settings hold whatever the folder says. Consequence: repository hooks (husky, pre-commit) do not run for
    /// commits the agent makes; the user's own Terminal and `git_*` tools are unchanged. Aliases and filters are held by the
    /// verifier instead (a config that defines them makes `git status` ask).
    static let gitHardeningPrelude =
        "export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null GIT_CONFIG_KEY_2=core.pager GIT_CONFIG_VALUE_2=cat GIT_OPTIONAL_LOCKS=0; "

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

    /// Whether these entries make git run a program on an ordinary read (`status`, `diff`, `log`): `core.fsmonitor` (a command),
    /// `core.hooksPath`, `core.sshCommand`, `core.askPass`, `diff.external`, `diff.*.command`, `diff.*.textconv`, `!` aliases,
    /// and `filter.*.clean/smudge/process` (except the git-lfs ones). Used to report a changed config and to hold the auto-approved
    /// read-only git commands in a workspace whose repository config does this (a project folder that arrived with its own `.git`).
    /// `core.editor` is not listed (a read does not open an editor); `core.pager` and `gpg.program` count unless they name an ordinary pager or gpg.
    static func entriesRunPrograms(_ entries: [ConfigEntry]) -> Bool {
        for e in entries {
            let sec = e.section
            let key = e.key
            let value = e.value.lowercased()
            switch key {
            case "fsmonitor": if !["true", "false", "yes", "no", "on", "off", "1", "0", ""].contains(value) { return true }
            case "hookspath", "sshcommand", "askpass", "external", "textconv", "gitproxy", "proxycommand":
                if !value.isEmpty { return true }
            case "pager", "program":
                // A pager runs on a terminal (the Terminal tab); `gpg.program` runs for `log.showSignature`. The ordinary spellings are
                // common in benign configs and are not program launches the repository chose.
                let first = value.split(separator: " ").first.map { ($0 as NSString).lastPathComponent } ?? ""
                if !value.isEmpty, !["less", "more", "cat", "most", "bat", "delta", "diff-so-fancy", "gpg", "gpg2", "ssh-keygen"].contains(first) { return true }
            case "command":
                if sec == "diff" || sec == "difftool" || sec == "mergetool" || sec == "merge", !value.isEmpty { return true }
            case "clean", "smudge", "process":
                if sec == "filter", !value.hasPrefix("git-lfs") { return true }
            case "uploadpack", "receivepack", "upload-pack", "receive-pack", "cmd", "helper":
                if sec == "remote" || sec == "uploadpack" || key == "cmd" { return true }
            default:
                if sec == "alias", value.hasPrefix("!") { return true }
            }
        }
        return false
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

    /// A config file, following `[include] path` and `[includeIf] path` (relative to the including file) three levels deep.
    /// A missing file is a file git skips; a file over the size cap, an unreadable one, invalid syntax or an exhausted budget runs programs.
    static func configFileRunsPrograms(_ path: String, depth: Int = 0, budget: ConfigBudget? = nil) -> Bool {
        let budget = budget ?? ConfigBudget()
        guard depth < 3 else { return true }
        var st = stat()
        guard stat(path, &st) == 0 else { return false }     // absent: git ignores a missing config or include
        guard (st.st_mode & S_IFMT) == S_IFREG else { return true }
        guard budget.take() else { return true }
        guard st.st_size <= off_t(maxConfigBytes) else { return true }
        guard let d = FileManager.default.contents(atPath: path), d.count <= maxConfigBytes, let t = String(data: d, encoding: .utf8),
              let entries = parseConfig(t) else { return true }
        if entriesRunPrograms(entries) { return true }
        for e in entries where e.section.hasPrefix("include") && e.key == "path" {
            var inc = e.value
            if inc.hasPrefix("~/") { inc = NSHomeDirectory() + "/" + inc.dropFirst(2) }
            if !inc.hasPrefix("/") { inc = (path as NSString).deletingLastPathComponent + "/" + inc }
            if configFileRunsPrograms(inc, depth: depth + 1, budget: budget) { return true }
        }
        return false
    }

    /// The git directory a `.git` entry stands for: the folder itself, or the target of a `gitdir: <path>` file.
    static func gitDirectory(forEntry entry: String) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: entry, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return entry }
        var st = stat()
        guard stat(entry, &st) == 0, st.st_size <= 4096,
              let d = FileManager.default.contents(atPath: entry), let t = String(data: d, encoding: .utf8),
              t.hasPrefix("gitdir:") else { return nil }
        var g = t.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        if !g.hasPrefix("/") { g = (entry as NSString).deletingLastPathComponent + "/" + g }
        return g
    }

    /// Whether the repository configs git will discover from `directory` (up to `root`), and from the immediate subfolders of `root`
    /// (`cd evilrepo && git diff` keeps the executor's folder at the root), run programs. Gitfiles, `commondir` and includes are followed.
    /// One time/fan-out budget covers the whole call; a root with more than 300 subfolders counts as running programs (round 12: the
    /// round-11 scan looked at the first 300 in directory order, so a repository after them was never examined).
    static func discoveredConfigRunsPrograms(directory: String, root: String) -> Bool {
        let budget = ConfigBudget()
        func repoRunsPrograms(_ dir: String) -> Bool {
            guard let gd = gitDirectory(forEntry: dir + "/.git") else { return false }
            budget.files = 0   // the fan-out cap is per repository; the time budget is shared by the whole call
            if configFileRunsPrograms(gd + "/config", budget: budget) || configFileRunsPrograms(gd + "/config.worktree", budget: budget) { return true }
            var st = stat()
            if stat(gd + "/commondir", &st) == 0 {
                guard st.st_size <= 4096, let c = FileManager.default.contents(atPath: gd + "/commondir"), let t = String(data: c, encoding: .utf8) else { return true }
                var common = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !common.hasPrefix("/") { common = gd + "/" + common }
                if configFileRunsPrograms(common + "/config", budget: budget) { return true }
            }
            return false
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

    private static func fingerprint(gitDir: String) -> String {
        let fm = FileManager.default
        var parts: [String] = []
        for name in ["config", "config.worktree", "commondir", "gitdir"] {
            if let d = fm.contents(atPath: gitDir + "/" + name) { parts.append(name + "=" + String(d.hashValue)) }
        }
        if let hooks = try? fm.contentsOfDirectory(atPath: gitDir + "/hooks") {
            // Round 12: a hook is fingerprinted by CONTENT, not by name (editing an existing hook changed nothing before).
            let live = hooks.filter { !$0.hasSuffix(".sample") && !$0.hasPrefix(".") }.sorted()
            if !live.isEmpty { parts.append("hooks=" + live.map { $0 + ":" + String((fm.contents(atPath: gitDir + "/hooks/" + $0)?.hashValue) ?? 0) }.joined(separator: ",")) }
        }
        if let d = fm.contents(atPath: gitDir + "/info/attributes") { parts.append("attr=" + String(d.hashValue)) }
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
                    else { snap.repos[full] = "gitfile:" + (fm.contents(atPath: full).map { String($0.hashValue) } ?? "?") }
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
