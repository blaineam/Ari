//
//  CodeSessionSandbox.swift
//  Ari
//
//  On-device Code Session isolation — no external infrastructure.
//
//  Layers:
//   1. App Sandbox + security-scoped workspace bookmarks (file access)
//   2. In-process tools (WorkspaceManager path confinement, libgit2 git_*)
//   3. Shell: macOS seatbelt profile (sandbox-exec) confining writes to the
//      workspace + tmp, OR plain Process with workspace cwd when seatbelt
//      is unavailable. "Extended" mode may use the optional Shell Helper.
//

import Foundation

// MARK: - Mode

/// How aggressively Ari isolates agent shell/file work on this device.
enum CodeSessionSandboxMode: String, CaseIterable, Identifiable {
    /// Default: everything stays on-device inside the workspace boundary.
    /// Shell uses seatbelt (when available) and never escapes via Shell Helper.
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
            return "Workspace file tools stay confined on this Mac. Shell still uses the Shell Helper when installed (recommended — App Sandbox breaks most Process shells). Without the helper, only limited sandboxed process fallback is used."
        case .extended:
            return "Same workspace file confinement. Shell prefers the Shell Helper for full host PATH (swift, xcodebuild, npm). Setup is under this panel: “Setup Shell Helper now” — grant access to Application Scripts once."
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

    /// Whether NSUserUnixTask helper is allowed for this session.
    static var allowsShellHelper: Bool {
        mode == .extended
    }

    /// Prefer seatbelt-confined Process for shell.
    static var prefersSeatbeltShell: Bool {
        mode == .localStrict
    }
}

// MARK: - Seatbelt (sandbox-exec) profile

/// Builds a Seatbelt profile that denies writes outside the workspace and tmp.
/// Runs entirely with system `sandbox-exec` — no third-party agents or VMs.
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

    /// Escape a path for embedding in a Scheme seatbelt profile string literal.
    private static func schemeEscape(_ path: String) -> String {
        path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Seatbelt profile: allow reads broadly (tools need system frameworks),
    /// write only into workspace + temp/cache locations.
    static func profile(workspaceRoot: String) -> String {
        let root = schemeEscape(URL(fileURLWithPath: workspaceRoot).resolvingSymlinksInPath().path)
        let tmp = schemeEscape(NSTemporaryDirectory())
        let caches = schemeEscape(
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path
                ?? NSTemporaryDirectory()
        )
        // Credential stores a confined command must not read (its output goes to the model
        // provider, and with network allowed it could be sent anywhere). Both the sandbox
        // container's home and the real one.
        var homes = [NSHomeDirectory()]
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let real = String(cString: dir)
            if !homes.contains(real) { homes.append(real) }
        }
        let secretDirs = [".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", ".config/gcloud", ".config/gh",
                          ".config/op", ".config/rclone", ".oci", ".password-store", ".cargo/credentials.toml",
                          "Library/Keychains", "Library/Messages", "Library/Mail", "Library/Safari", "Library/Cookies",
                          "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox",
                          "Library/Application Support/com.apple.TCC", "Library/Application Support/AddressBook"]
        let secretFiles = [".netrc", ".pgpass", ".git-credentials", ".claude.json", ".npmrc", ".pypirc"]
        var denyRead = ""
        for home in homes {
            let base = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
            for d in secretDirs { denyRead += "    (subpath \"\(schemeEscape(base + "/" + d))\")\n" }
            for f in secretFiles { denyRead += "    (literal \"\(schemeEscape(base + "/" + f))\")\n" }
        }

        return """
        (version 1)
        (deny default)

        ;; Process + signals
        (allow process*)
        (allow signal)
        (allow sysctl-read)
        (allow system-socket)
        (allow mach-lookup)
        ;; No Launch Services or Apple events: `open x.command`, `osascript` and `launchctl submit`
        ;; hand work to a process that runs OUTSIDE this profile.
        (deny mach-lookup
            (global-name "com.apple.coreservices.launchservicesd")
            (global-name "com.apple.lsd.open")
            (global-name "com.apple.lsd.mapdb")
            (global-name "com.apple.coreservices.appleevents")
            (global-name "com.apple.CoreServices.coreservicesd")
            (global-name "com.apple.pasteboard.1"))

        ;; Broad reads — compilers and tools need /usr, /System, SDKs
        (allow file-read*)
        (allow file-ioctl)
        (allow file-map-executable)
        (deny file-read*
        \(denyRead))

        ;; Writes confined to workspace + temp/cache
        (allow file-write*
            (subpath "\(root)")
            (subpath "\(tmp)")
            (subpath "/private/tmp")
            (subpath "/tmp")
            (subpath "/private/var/folders")
            (subpath "/var/folders")
            (subpath "\(caches)")
        )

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

        ;; Network for package managers / API tools (still on-device process)
        (allow network*)

        ;; User preferences are readable; `defaults write` on any domain is not.
        (allow user-preference-read)
        """
    }

    /// Wrap a user command so it runs under seatbelt with cwd = workspace.
    /// Returns argv for Process: [sandbox-exec, -p, profile, /bin/zsh, -c, script]
    static func processArguments(workspaceRoot: String, command: String) -> (executable: URL, arguments: [String])? {
        guard let exec = sandboxExecURL else { return nil }
        let profile = profile(workspaceRoot: workspaceRoot)
        // zsh -c runs inside the seatbelt. cd first so relative paths resolve correctly.
        let escapedCmd = command
            .replacingOccurrences(of: "'", with: "'\\''")
        let script = "cd \(shellQuote(workspaceRoot)) || exit 1; \(command)"
        // Use -c with the full script; avoid nested quoting issues via single-quoted outer form in zsh -c
        _ = escapedCmd
        return (
            executable: exec,
            arguments: ["-p", profile, "/bin/zsh", "-lc", script]
        )
    }

    private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
