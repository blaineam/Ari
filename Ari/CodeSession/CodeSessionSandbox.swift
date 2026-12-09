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
        ".cargo", ".rustup", ".npm", ".nvm", ".pyenv", ".swiftpm", ".bun", "go", ".local", ".cache",
        ".gitconfig", ".config/git", ".config/swiftpm", ".dotnet", ".nuget", ".rbenv", ".gem", ".pub-cache",
        ".deno", ".yarn", ".pnpm-store", ".nodenv", ".asdf", ".sdkman", ".volta", ".CFUserTextEncoding",
        "Library/Developer", "Library/Caches", "Library/Logs/DiagnosticReports", "Library/pnpm",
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
    ]

    /// The kernel's spelling of a path (`/tmp/x` is `/private/tmp/x`): a profile only matches that form.
    /// Foundation's `resolvingSymlinksInPath` strips `/private`, which would leave a rule that never matches.
    static func realPath(_ path: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        if realpath(path, &buf) != nil { return String(cString: buf) }
        return URL(fileURLWithPath: path).standardized.path
    }

    /// Seatbelt profile. `extraWritableRoots` are further workspace folders of the same session.
    static func profile(workspaceRoot: String, extraWritableRoots: [String] = [], extraHomes: [String] = []) -> String {
        func resolved(_ p: String) -> String { realPath(p) }
        let roots = ([workspaceRoot] + extraWritableRoots).map { schemeEscape(resolved($0)) }
        let tmp = schemeEscape(NSTemporaryDirectory())
        let caches = schemeEscape(
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path
                ?? NSTemporaryDirectory()
        )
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
        var gitDeny = ""
        for r in roots {
            allowRoots += "    (subpath \"\(r)\")\n"
            // Repository files that make git (or the user's next commit) run programs.
            gitDeny += "    (subpath \"\(r)/.git/hooks\")\n    (literal \"\(r)/.git/config\")\n"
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
            (xpc-service-name-prefix "com.apple.xpc.launchd"))

        ;; Reads: the system (compilers need /usr, /System, SDKs) but NOT the home folders or other
        ;; users' files, which hold documents, mail, messages, browser data and credentials. Metadata
        ;; (stat) stays allowed so path traversal works; contents and listings do not.
        (allow file-read*)
        (allow file-ioctl)
        (allow file-map-executable)
        (deny file-read-data file-read-xattr
        \(denyHome))
        (allow file-read-data file-read-xattr
        \(allowRoots)\(allowHome)    (subpath "\(tmp)")
            (subpath "\(caches)"))
        (deny file-read-data file-read-xattr
        \(denySecrets))

        ;; Writes confined to workspace + temp/cache
        (allow file-write*
        \(allowRoots)    (subpath "\(tmp)")
            (subpath "/private/tmp")
            (subpath "/tmp")
            (subpath "/private/var/folders")
            (subpath "/var/folders")
            (subpath "\(caches)")
        )
        ;; ...except what makes git run programs on the user's next commit.
        (deny file-write*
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

        ;; User preferences are readable; `defaults write` on any domain is not.
        (allow user-preference-read)
        """
    }

    /// Wrap a user command so it runs under seatbelt with cwd = workspace.
    /// Returns argv for Process: [sandbox-exec, -p, profile, /bin/zsh, -c, script]
    /// (no `-l`: the caller has already assembled PATH, and a login shell would read the user's rc files).
    static func processArguments(workspaceRoot: String, command: String) -> (executable: URL, arguments: [String])? {
        guard let exec = sandboxExecURL else { return nil }
        let profile = profile(workspaceRoot: workspaceRoot)
        let script = "cd \(shellQuote(workspaceRoot)) || exit 1; \(command)"
        return (
            executable: exec,
            arguments: ["-p", profile, "/bin/zsh", "-c", script]
        )
    }

    /// The one-line command the Shell Helper's `zsh -lc "$CMD"` runs for a confined command:
    /// `exec sandbox-exec -p <profile> /bin/zsh -c <command>`. Nil when sandbox-exec is missing.
    static func helperWrappedCommand(workspaceRoot: String, command: String, extraWritableRoots: [String] = [], extraHomes: [String] = []) -> String? {
        guard let exec = sandboxExecURL else { return nil }
        let p = profile(workspaceRoot: workspaceRoot, extraWritableRoots: extraWritableRoots, extraHomes: extraHomes)
        return "exec \(shellQuote(exec.path)) -p \(shellQuote(p)) /bin/zsh -c \(shellQuote(command))"
    }

    private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
